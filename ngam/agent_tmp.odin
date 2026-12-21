package ngam

// Drag-and-drop and clipboard image/file attachments for the agent pane.
//
// Files dropped onto the agent pane (or screenshots/files pasted with
// Cmd-V / Ctrl-Shift-V while the agent pane has focus) are made visible to
// the agent CLI by pasting their paths into the agent terminal:
//   * For a local session, a dropped/pasted file that is already inside the
//     session's workspace is referenced directly by its relative path.
//   * Otherwise (files outside the workspace, any remote SSH session, or
//     clipboard screenshots in memory), ngam streams the bytes through nvim
//     (exec_lua + vim.uv.fs_write) into <workspace>/.tmp/, creating .tmp and
//     .tmp/.gitignore ("*") if they do not exist yet, and pastes .tmp/<name>.
//
// The hamburger menu button on the right of the agent header lists the
// contents of .tmp, lets the user re-insert a file path, delete individual
// files, or erase .tmp altogether.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import sdl "vendor:sdl3"
import mp "msgpack"

AGENT_TMP_DIR :: ".tmp"
UPLOAD_CHUNK :: 512 << 10 // bytes per exec_lua write (well under 4 MiB MAX_PAYLOAD)
MAX_UPLOAD_BYTES :: 100 << 20

Tmp_Entry :: struct {
	name: string,
	size: i64,
	dir:  bool,
}

Agent_Tmp :: struct {
	entries:     [dynamic]Tmp_Entry,
	exists:      bool, // .tmp directory exists in workspace
	loading:     bool,
	error:       string,
	menu_hover:  bool, // mouse is over the hamburger button in the agent header
	drop_active: bool, // an OS drag is in progress over the window
	drop_over:   bool, // the drag cursor is over the agent pane
	drop_files:  [dynamic]string,
}

@(private = "file")
Upload_Item :: struct {
	name:       string, // desired filename in .tmp
	local_path: string, // non-empty when reading from local disk
	data:       []byte, // non-empty when uploading bytes from memory (owned)
	direct:     string, // non-empty when already local inside workspace
}

@(private = "file")
Upload_Job :: struct {
	items:      [dynamic]Upload_Item,
	index:      int,
	file:       ^os.File,
	offset:     i64,
	total:      i64,
	remote_rel: string, // ".tmp/<chosen>"
	remote_abs: string, // full path on nvim's machine
	pasted:     [dynamic]string,
	skipped:    int,
	buf:        []byte, // reusable read buffer
}

// ---- Lua helpers (run on nvim's machine, so SSH sessions work too) ----

@(private = "file")
TMP_START_LUA :: `
local cwd, raw_name = ...
if cwd == '' then cwd = vim.fn.getcwd() end
if #cwd > 1 and cwd:sub(-1) == '/' then cwd = cwd:sub(1, -2) end
local dir = cwd .. '/.tmp'
if vim.fn.mkdir(dir, 'p') == 0 and not vim.uv.fs_stat(dir) then
  return {'error', 'cannot create ' .. dir}
end
local gi = dir .. '/.gitignore'
if not vim.uv.fs_stat(gi) then
  local gfd = vim.uv.fs_open(gi, 'w', 420)
  if gfd then
    vim.uv.fs_write(gfd, '*\n', 0)
    vim.uv.fs_close(gfd)
  end
end
local name = (raw_name or ''):gsub('^.*[/\\]', ''):gsub('[%z\1-\31]', '_')
if name == '' or name == '.' or name == '..' or name == '.gitignore' then
  name = 'file'
end
local stem, ext = name:match('^(.+)(%.[^%.]+)$')
if not stem then stem, ext = name, '' end
for n = 0, 9999 do
  local cand = n == 0 and name or (stem .. '-' .. n .. ext)
  local full = dir .. '/' .. cand
  local fd, err = vim.uv.fs_open(full, 'wx', 420)
  if fd then
    vim.uv.fs_close(fd)
    return {'ok', '.tmp/' .. cand, full}
  end
  if err and not err:find('EEXIST') then
    return {'error', err}
  end
end
return {'error', 'cannot pick a free filename in .tmp'}
`

@(private = "file")
TMP_WRITE_LUA :: `
local path, off, data = ...
local fd, err = vim.uv.fs_open(path, 'r+', 420)
if not fd then return {'error', err or ('cannot open ' .. path)} end
local ok, werr = vim.uv.fs_write(fd, data, off)
vim.uv.fs_close(fd)
if not ok then return {'error', werr or ('cannot write ' .. path)} end
return {'ok'}
`

@(private = "file")
TMP_LIST_LUA :: `
local cwd = ...
if cwd == '' then cwd = vim.fn.getcwd() end
if #cwd > 1 and cwd:sub(-1) == '/' then cwd = cwd:sub(1, -2) end
local dir = cwd .. '/.tmp'
local st = vim.uv.fs_stat(dir)
if not st or st.type ~= 'directory' then return {'ok', false, {}} end
local h = vim.uv.fs_scandir(dir)
if not h then return {'error', 'cannot read ' .. dir} end
local out = {}
while true do
  local name, kind = vim.uv.fs_scandir_next(h)
  if not name then break end
  if name ~= '.gitignore' then
    local fst = vim.uv.fs_stat(dir .. '/' .. name)
    local is_dir = (kind == 'directory') or (fst and fst.type == 'directory') or false
    local size = (fst and fst.size) or 0
    local mtime = (fst and fst.mtime and fst.mtime.sec) or 0
    out[#out + 1] = {name, size, is_dir, mtime}
  end
end
table.sort(out, function(a, b)
  if a[4] ~= b[4] then return a[4] > b[4] end
  return a[1]:lower() < b[1]:lower()
end)
return {'ok', true, out}
`

@(private = "file")
TMP_DELETE_LUA :: `
local cwd, name = ...
if cwd == '' then cwd = vim.fn.getcwd() end
if #cwd > 1 and cwd:sub(-1) == '/' then cwd = cwd:sub(1, -2) end
if not name or name == '' or name == '.' or name == '..' or name:find('[/\\]') then
  return {'error', 'invalid file name'}
end
local full = cwd .. '/.tmp/' .. name
if vim.fn.delete(full, 'rf') ~= 0 then
  return {'error', 'cannot delete ' .. name}
end
return {'ok'}
`

@(private = "file")
TMP_ERASE_LUA :: `
local cwd = ...
if cwd == '' then cwd = vim.fn.getcwd() end
if #cwd > 1 and cwd:sub(-1) == '/' then cwd = cwd:sub(1, -2) end
local dir = cwd .. '/.tmp'
if vim.uv.fs_stat(dir) then
  if vim.fn.delete(dir, 'rf') ~= 0 then
    return {'error', 'cannot erase .tmp'}
  end
end
return {'ok'}
`

// ---- Lifecycle ----

agent_tmp_reset :: proc(t: ^Agent_Tmp) {
	for e in t.entries {
		delete(e.name)
	}
	clear(&t.entries)
	t.exists = false
	t.loading = false
	delete(t.error)
	t.error = ""
	t.menu_hover = false
	agent_tmp_clear_drop(t)
}

agent_tmp_destroy :: proc(t: ^Agent_Tmp) {
	agent_tmp_reset(t)
	delete(t.entries)
	delete(t.drop_files)
}

@(private = "file")
agent_tmp_clear_drop :: proc(t: ^Agent_Tmp) {
	for p in t.drop_files {
		delete(p)
	}
	clear(&t.drop_files)
	t.drop_active = false
	t.drop_over = false
}

// ---- Drag and drop ----

agent_drop_begin :: proc(app: ^App) {
	t := &app.agent.tmp
	agent_tmp_clear_drop(t)
	t.drop_active = true
}

agent_drop_position :: proc(app: ^App, x, y: f32) {
	_ = y
	t := &app.agent.tmp
	mx := i32(x * app.density)
	over := agent_over(app, mx)
	if over != t.drop_over {
		t.drop_over = over
		app.need_draw = true
	}
}

agent_drop_file :: proc(app: ^App, x, y: f32, path: string) {
	if path == "" {
		return
	}
	t := &app.agent.tmp
	if x > 0 || y > 0 {
		t.drop_over = agent_over(app, i32(x * app.density))
	} else if !t.drop_over {
		t.drop_over = agent_over(app, app.mouse.x)
	}
	append(&t.drop_files, strings.clone(path))
}

agent_drop_complete :: proc(app: ^App, x, y: f32) {
	t := &app.agent.tmp
	over := t.drop_over
	if x > 0 || y > 0 {
		over = agent_over(app, i32(x * app.density))
	}
	files := make([dynamic]string, 0, len(t.drop_files), context.temp_allocator)
	for p in t.drop_files {
		append(&files, strings.clone(p, context.temp_allocator))
	}
	agent_tmp_clear_drop(t)
	app.need_draw = true

	if !over || len(files) == 0 || app.link == nil || app.setup_open {
		return
	}
	agent_focus(app)
	agent_attach_files(app, files[:])
}

// ---- Clipboard paste (screenshots, copied files, or plain text) ----

@(private = "file")
Image_Mime :: struct {
	mime: cstring,
	ext:  string,
}

@(private = "file")
IMAGE_MIMES := [?]Image_Mime{
	{"image/png", ".png"},
	{"image/jpeg", ".jpg"},
	{"image/webp", ".webp"},
	{"image/gif", ".gif"},
	{"image/bmp", ".bmp"},
	{"image/tiff", ".tiff"},
}

// agent_paste_clipboard handles Cmd-V / Ctrl-Shift-V in the agent pane.
// It checks for copied files (text/uri-list) first, then clipboard images
// (when no plain text is present), and falls back to plain-text paste.
agent_paste_clipboard :: proc(app: ^App) {
	if app.agent.state == .Closed || app.link == nil {
		return
	}
	// 1. Files copied in a file manager (text/uri-list).
	if files := clipboard_uri_files(); len(files) > 0 {
		agent_attach_files(app, files)
		return
	}
	// 2. Plain text vs image screenshot. If there is no non-empty plain text,
	//    check for image data on the clipboard.
	text := clipboard_get()
	if strings.trim_space(text) == "" {
		if data, ext, ok := clipboard_image(); ok {
			name := screenshot_name(ext)
			agent_attach_bytes(app, name, data)
			return
		}
	}
	// 3. Ordinary text paste.
	if text != "" {
		agent_paste(app, text)
	}
}

@(private = "file")
clipboard_image :: proc() -> (data: []byte, ext: string, ok: bool) {
	for im in IMAGE_MIMES {
		if !sdl.HasClipboardData(im.mime) {
			continue
		}
		size: uint
		raw := sdl.GetClipboardData(im.mime, &size)
		if raw == nil || size == 0 {
			if raw != nil {
				sdl.free(raw)
			}
			continue
		}
		buf := make([]byte, size)
		copy(buf, ([^]byte)(raw)[:size])
		sdl.free(raw)
		return buf, im.ext, true
	}
	return nil, "", false
}

// clipboard_uri_files parses a text/uri-list clipboard payload into existing
// local file paths (allocated with temp_allocator).
@(private = "file")
clipboard_uri_files :: proc() -> []string {
	if !sdl.HasClipboardData("text/uri-list") {
		return nil
	}
	size: uint
	raw := sdl.GetClipboardData("text/uri-list", &size)
	if raw == nil || size == 0 {
		if raw != nil {
			sdl.free(raw)
		}
		return nil
	}
	defer sdl.free(raw)
	content := string(([^]byte)(raw)[:size])
	out := make([dynamic]string, context.temp_allocator)
	for line in strings.split_lines_iterator(&content) {
		trimmed := strings.trim_space(line)
		if trimmed == "" || strings.has_prefix(trimmed, "#") {
			continue
		}
		path, ok := parse_file_uri(trimmed)
		if ok && os.exists(path) {
			append(&out, path)
		}
	}
	return out[:]
}

@(private = "file")
parse_file_uri :: proc(uri: string) -> (string, bool) {
	rest: string
	switch {
	case strings.has_prefix(uri, "file:///"):
		rest = uri[len("file://"):] // keep leading '/'
	case strings.has_prefix(uri, "file://localhost/"):
		rest = uri[len("file://localhost"):] // keep leading '/'
	case:
		return "", false
	}
	// Strip query or fragment if any.
	if idx := strings.index_any(rest, "?#"); idx >= 0 {
		rest = rest[:idx]
	}
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(rest); i += 1 {
		if rest[i] == '%' && i + 2 < len(rest) {
			hi, ok1 := hex_val(rest[i + 1])
			lo, ok2 := hex_val(rest[i + 2])
			if ok1 && ok2 {
				strings.write_byte(&b, (hi << 4) | lo)
				i += 2
				continue
			}
		}
		strings.write_byte(&b, rest[i])
	}
	return strings.to_string(b), true
}

@(private = "file")
hex_val :: proc(c: byte) -> (byte, bool) {
	switch c {
	case '0' ..= '9':
		return c - '0', true
	case 'a' ..= 'f':
		return c - 'a' + 10, true
	case 'A' ..= 'F':
		return c - 'A' + 10, true
	}
	return 0, false
}

@(private = "file")
screenshot_name :: proc(ext: string) -> string {
	now := time.now()
	y, m, d := time.date(now)
	h, min_, s := time.clock_from_time(now)
	return fmt.tprintf("paste-%04d%02d%02d-%02d%02d%02d%s", y, int(m), d, h, min_, s, ext)
}

// ---- Attaching files or bytes ----

// local_workspace_rel returns path relative to app.session.cwd when this is
// a local session and path lies inside the workspace.
@(private = "file")
local_workspace_rel :: proc(app: ^App, path: string) -> (rel: string, ok: bool) {
	if session_is_remote(app) || app.session.cwd == "" {
		return "", false
	}
	abs_path, err1 := os.get_absolute_path(path, context.temp_allocator)
	if err1 != nil {
		abs_path, _ = filepath.clean(path, context.temp_allocator)
	}
	abs_cwd, err2 := os.get_absolute_path(app.session.cwd, context.temp_allocator)
	if err2 != nil {
		abs_cwd, _ = filepath.clean(app.session.cwd, context.temp_allocator)
	}
	cwd := strings.trim_right(abs_cwd, "/")
	if cwd == "" {
		return "", false
	}
	if abs_path == cwd {
		return ".", true
	}
	if strings.has_prefix(abs_path, cwd) && len(abs_path) > len(cwd) && abs_path[len(cwd)] == '/' {
		return abs_path[len(cwd) + 1:], true
	}
	return "", false
}

// agent_attach_files makes each local file in paths available to the agent
// and pastes all resulting paths into the agent pane.
agent_attach_files :: proc(app: ^App, paths: []string) {
	if app.link == nil || len(paths) == 0 {
		return
	}
	job := new(Upload_Job)
	for p in paths {
		if rel, inside := local_workspace_rel(app, p); inside {
			append(&job.items, Upload_Item{direct = strings.clone(rel)})
			continue
		}
		fi, err := os.stat(p, context.temp_allocator)
		if err != nil {
			show_toast(app, fmt.tprintf("Cannot read %s.", filepath.base(p)))
			job.skipped += 1
			continue
		}
		if fi.type == .Directory {
			show_toast(app, "Folders outside the workspace cannot be dropped into .tmp.")
			job.skipped += 1
			continue
		}
		if fi.size > MAX_UPLOAD_BYTES {
			show_toast(app, fmt.tprintf("%s is too large (max %d MB).", filepath.base(p), MAX_UPLOAD_BYTES >> 20))
			job.skipped += 1
			continue
		}
		append(&job.items, Upload_Item{
			name       = strings.clone(filepath.base(p)),
			local_path = strings.clone(p),
		})
	}
	if len(job.items) == 0 {
		upload_free(job)
		return
	}
	upload_next_item(app, job)
}

// agent_attach_bytes uploads in-memory bytes (such as a pasted screenshot)
// into <workspace>/.tmp/<name> and pastes the path into the agent pane.
// Takes ownership of data.
agent_attach_bytes :: proc(app: ^App, name: string, data: []byte) {
	if app.link == nil || len(data) == 0 {
		delete(data)
		return
	}
	if len(data) > MAX_UPLOAD_BYTES {
		delete(data)
		show_toast(app, fmt.tprintf("Clipboard image is too large (max %d MB).", MAX_UPLOAD_BYTES >> 20))
		return
	}
	job := new(Upload_Job)
	append(&job.items, Upload_Item{
		name = strings.clone(name),
		data = data,
	})
	upload_next_item(app, job)
}

@(private = "file")
upload_next_item :: proc(app: ^App, job: ^Upload_Job) {
	if job.file != nil {
		os.close(job.file)
		job.file = nil
	}
	delete(job.remote_rel)
	job.remote_rel = ""
	delete(job.remote_abs)
	job.remote_abs = ""
	job.offset = 0
	job.total = 0

	for job.index < len(job.items) {
		it := &job.items[job.index]
		if it.direct != "" {
			append(&job.pasted, strings.clone(it.direct))
			job.index += 1
			continue
		}
		if it.local_path != "" {
			f, err := os.open(it.local_path)
			if err != nil {
				show_toast(app, fmt.tprintf("Cannot open %s.", it.name))
				job.skipped += 1
				job.index += 1
				continue
			}
			fi, serr := os.stat(it.local_path, context.temp_allocator)
			if serr != nil {
				os.close(f)
				show_toast(app, fmt.tprintf("Cannot stat %s.", it.name))
				job.skipped += 1
				job.index += 1
				continue
			}
			job.file = f
			job.total = fi.size
		} else {
			job.total = i64(len(it.data))
		}
		show_toast(app, fmt.tprintf("Uploading %s to .tmp…", it.name))
		if !exec_lua(app, TMP_START_LUA, {app.session.cwd, it.name}, upload_start_done, job) {
			upload_finish(app, job, "The session closed before the upload finished.")
		}
		return
	}
	upload_finish(app, job, "")
}

@(private = "file")
upload_start_done :: proc(app: ^App, result: mp.Value, failed: bool, user: rawptr) {
	job := (^Upload_Job)(user)
	r := mp.as_array(result)
	if failed {
		upload_finish(app, job, "Upload failed; see nvim's messages (:messages).")
		return
	}
	if mp.as_str(mp.at(r, 0)) != "ok" {
		upload_finish(app, job, fmt.tprintf("Upload failed: %s.", mp.as_str(mp.at(r, 1))))
		return
	}
	job.remote_rel = strings.clone(mp.as_str(mp.at(r, 1)))
	job.remote_abs = strings.clone(mp.as_str(mp.at(r, 2)))
	upload_next_chunk(app, job)
}

@(private = "file")
upload_next_chunk :: proc(app: ^App, job: ^Upload_Job) {
	it := &job.items[job.index]
	if job.offset >= job.total {
		append(&job.pasted, strings.clone(job.remote_rel))
		job.index += 1
		upload_next_item(app, job)
		return
	}
	chunk: []byte
	if job.file != nil {
		if len(job.buf) == 0 {
			job.buf = make([]byte, UPLOAD_CHUNK)
		}
		n, err := os.read(job.file, job.buf)
		if n <= 0 {
			if err != nil && err != .EOF {
				upload_finish(app, job, fmt.tprintf("Cannot read %s.", it.name))
				return
			}
			append(&job.pasted, strings.clone(job.remote_rel))
			job.index += 1
			upload_next_item(app, job)
			return
		}
		chunk = job.buf[:n]
	} else {
		end := min(int(job.offset) + UPLOAD_CHUNK, len(it.data))
		chunk = it.data[job.offset:end]
	}
	off := job.offset
	job.offset += i64(len(chunk))
	if !exec_lua(app, TMP_WRITE_LUA, {job.remote_abs, off, mp.Bin(chunk)}, upload_chunk_done, job) {
		upload_finish(app, job, "The session closed before the upload finished.")
	}
}

@(private = "file")
upload_chunk_done :: proc(app: ^App, result: mp.Value, failed: bool, user: rawptr) {
	job := (^Upload_Job)(user)
	r := mp.as_array(result)
	if failed {
		upload_finish(app, job, "Upload failed; see nvim's messages (:messages).")
		return
	}
	if mp.as_str(mp.at(r, 0)) != "ok" {
		upload_finish(app, job, fmt.tprintf("Upload failed: %s.", mp.as_str(mp.at(r, 1))))
		return
	}
	upload_next_chunk(app, job)
}

@(private = "file")
upload_finish :: proc(app: ^App, job: ^Upload_Job, failure: string) {
	if len(job.pasted) > 0 {
		agent_paste_paths(app, job.pasted[:])
		if failure == "" {
			if len(job.pasted) == 1 {
				show_toast(app, fmt.tprintf("Attached %s", job.pasted[0]))
			} else {
				show_toast(app, fmt.tprintf("Attached %d files", len(job.pasted)))
			}
		}
		if app.menu.open && app.menu.kind == .Agent_Tmp {
			agent_tmp_refresh(app)
		}
	}
	if failure != "" {
		show_toast(app, failure)
	}
	upload_free(job)
}

@(private = "file")
upload_free :: proc(job: ^Upload_Job) {
	if job.file != nil {
		os.close(job.file)
	}
	for it in job.items {
		delete(it.name)
		delete(it.local_path)
		delete(it.data)
		delete(it.direct)
	}
	delete(job.items)
	for p in job.pasted {
		delete(p)
	}
	delete(job.pasted)
	delete(job.remote_rel)
	delete(job.remote_abs)
	delete(job.buf)
	free(job)
}

// agent_paste_paths formats paths safely for a terminal/agent prompt and
// pastes them into the agent pane with a trailing space.
agent_paste_paths :: proc(app: ^App, paths: []string) {
	if len(paths) == 0 {
		return
	}
	b := strings.builder_make(context.temp_allocator)
	for p, i in paths {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		write_quoted_path(&b, p)
	}
	strings.write_byte(&b, ' ')
	agent_paste(app, strings.to_string(b))
}

@(private = "file")
write_quoted_path :: proc(b: ^strings.Builder, p: string) {
	needs_quote := false
	for i in 0 ..< len(p) {
		switch p[i] {
		case ' ', '\t', '\n', '\r', '\'', '"', '\\', '(', ')', '[', ']', '{', '}', '$', '`', ';', '&', '|', '<', '>', '*', '?', '!', '#':
			needs_quote = true
		}
		if needs_quote {
			break
		}
	}
	if !needs_quote {
		strings.write_string(b, p)
		return
	}
	strings.write_byte(b, '\'')
	for i in 0 ..< len(p) {
		if p[i] == '\'' {
			strings.write_string(b, `'\''`)
		} else {
			strings.write_byte(b, p[i])
		}
	}
	strings.write_byte(b, '\'')
}

// ---- Listing, deleting, and erasing .tmp ----

agent_tmp_refresh :: proc(app: ^App) {
	t := &app.agent.tmp
	if app.link == nil || !app.rpc.attached {
		return
	}
	t.loading = true
	delete(t.error)
	t.error = ""
	if !exec_lua(app, TMP_LIST_LUA, {app.session.cwd}, tmp_list_done, nil) {
		t.loading = false
	}
	app.need_draw = true
}

@(private = "file")
tmp_list_done :: proc(app: ^App, result: mp.Value, failed: bool, user: rawptr) {
	_ = user
	t := &app.agent.tmp
	t.loading = false
	for e in t.entries {
		delete(e.name)
	}
	clear(&t.entries)
	delete(t.error)
	t.error = ""
	r := mp.as_array(result)
	if failed {
		t.error = strings.clone("Cannot list .tmp.")
		app.need_draw = true
		return
	}
	if mp.as_str(mp.at(r, 0)) != "ok" {
		t.error = strings.clone(mp.as_str(mp.at(r, 1)))
		app.need_draw = true
		return
	}
	t.exists = mp.as_bool(mp.at(r, 1))
	for item in mp.as_array(mp.at(r, 2)) {
		a := mp.as_array(item)
		name := mp.as_str(mp.at(a, 0))
		if name == "" {
			continue
		}
		append(&t.entries, Tmp_Entry{
			name = strings.clone(name),
			size = mp.as_int(mp.at(a, 1)),
			dir  = mp.as_bool(mp.at(a, 2)),
		})
	}
	app.need_draw = true
}

@(private = "file")
Delete_Req :: struct {
	name: string,
}

agent_tmp_delete :: proc(app: ^App, name: string) {
	if app.link == nil || !app.rpc.attached || name == "" {
		return
	}
	req := new(Delete_Req)
	req.name = strings.clone(name)
	if !exec_lua(app, TMP_DELETE_LUA, {app.session.cwd, name}, tmp_delete_done, req) {
		delete(req.name)
		free(req)
	}
}

@(private = "file")
tmp_delete_done :: proc(app: ^App, result: mp.Value, failed: bool, user: rawptr) {
	req := (^Delete_Req)(user)
	defer {
		delete(req.name)
		free(req)
	}
	r := mp.as_array(result)
	if failed || mp.as_str(mp.at(r, 0)) != "ok" {
		msg := failed ? "Cannot delete file." : mp.as_str(mp.at(r, 1))
		show_toast(app, msg)
		return
	}
	show_toast(app, fmt.tprintf("Deleted .tmp/%s", req.name))
	agent_tmp_refresh(app)
}

agent_tmp_erase :: proc(app: ^App) {
	if app.link == nil || !app.rpc.attached {
		return
	}
	_ = exec_lua(app, TMP_ERASE_LUA, {app.session.cwd}, tmp_erase_done, nil)
}

@(private = "file")
tmp_erase_done :: proc(app: ^App, result: mp.Value, failed: bool, user: rawptr) {
	_ = user
	r := mp.as_array(result)
	if failed || mp.as_str(mp.at(r, 0)) != "ok" {
		msg := failed ? "Cannot erase .tmp." : mp.as_str(mp.at(r, 1))
		show_toast(app, msg)
		return
	}
	t := &app.agent.tmp
	for e in t.entries {
		delete(e.name)
	}
	clear(&t.entries)
	t.exists = false
	show_toast(app, "Erased .tmp")
	app.need_draw = true
}

// format_bytes turns a byte count into a short human-readable string.
format_bytes :: proc(n: i64) -> string {
	switch {
	case n < 1024:
		return fmt.tprintf("%d B", n)
	case n < 1024 * 1024:
		return fmt.tprintf("%d KB", (n + 512) / 1024)
	case:
		tenths := (n * 10 + 512 * 1024) / (1024 * 1024)
		return fmt.tprintf("%d.%d MB", tenths / 10, tenths % 10)
	}
}
