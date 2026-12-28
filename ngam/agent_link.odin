package ngam

// File link detection in the agent pane.
//
// As agent_draw draws the visible terminal rows, it snapshots each cell's
// rune into Agent_Link. When the mouse hovers or right-clicks a cell, we
// extract the candidate file path around that cell (handling wrapped rows,
// quotes/brackets, trailing sentence punctuation, and :line[:col] suffixes),
// and verify it on the session's machine through nvim (exec_lua +
// vim.uv.fs_stat) so local and SSH sessions behave identically.
//
// Hovering a verified file underlines it and shows a pointer cursor.
// Right-clicking it checks its current git status and opens a context menu
// with Open, Show Diff (when modified in git), and Copy Path.

import "core:strconv"
import "core:strings"
import "core:time"
import sdl "vendor:sdl3"
import mp "msgpack"

@(private = "file")
LINK_CACHE_TTL :: 3 * time.Second

@(private = "file")
LINK_MAX_CACHE :: 256

@(private = "file")
LINK_MAX_LEN :: 512

Link_Candidate :: struct {
	raw:       string, // cleaned path without :line:col (temp-allocated by agent_link_at_cell)
	line:      int, // 1-based line number, or 0
	col_num:   int, // 1-based column number, or 0
	start_row: int,
	start_col: int,
	end_row:   int,
	end_col:   int, // inclusive
}

Link_Hover :: struct {
	valid:     bool, // verified to exist as a file
	raw:       string, // owned
	resolved:  string, // owned; absolute path on the session's machine
	line:      int,
	col_num:   int,
	start_row: int,
	start_col: int,
	end_row:   int,
	end_col:   int, // inclusive
}

@(private = "file")
Link_Cache_Entry :: struct {
	exists:   bool,
	resolved: string, // owned
	checked:  time.Tick,
}

Agent_Link :: struct {
	// Snapshot of the visible viewport runes, updated by agent_draw.
	runes:      []rune,
	cols:       int,
	rows:       int,

	hover:      Link_Hover,
	hover_raw:  string, // last syntactic candidate under mouse (owned), to avoid re-probing on same token
	hover_gen:  int, // bumped whenever hover target changes or session resets
	menu_gen:   int, // bumped whenever a right-click probe is started or cancelled
	cursor_set: bool, // true while we set the pointer cursor for a hovered link

	cache:      map[string]Link_Cache_Entry,
}

// Lua run in nvim: resolve raw to an existing file on the session's machine,
// and when check_git is true, check its git status so the menu knows whether
// to offer Show Diff.
// Returns {exists, resolved_path, modified, staged, old_path}.
@(private = "file")
LINK_PROBE_LUA :: `
local raw, scwd, groot, check_git = ...
local function try_file(p)
  if not p or p == '' then return nil end
  local st = vim.uv.fs_stat(p)
  if st and st.type == 'file' then
    return vim.uv.fs_realpath(p) or p
  end
  return nil
end

local resolved = nil
if raw:sub(1, 1) == '/' then
  resolved = try_file(raw)
elseif raw:sub(1, 2) == '~/' then
  local home = vim.uv.os_homedir() or ''
  if home ~= '' then resolved = try_file(home .. raw:sub(2)) end
else
  local cwd = vim.fn.getcwd()
  local bases = {cwd}
  if scwd and scwd ~= '' and scwd ~= cwd then bases[#bases + 1] = scwd end
  if groot and groot ~= '' and groot ~= cwd and groot ~= scwd then bases[#bases + 1] = groot end
  for _, b in ipairs(bases) do
    resolved = try_file(b .. '/' .. raw)
    if resolved then break end
  end
  if not resolved and (raw:sub(1, 2) == 'a/' or raw:sub(1, 2) == 'b/') then
    local stripped = raw:sub(3)
    for _, b in ipairs(bases) do
      resolved = try_file(b .. '/' .. stripped)
      if resolved then break end
    end
  end
end

if not resolved then
  return {false, '', false, false, ''}
end
if not check_git then
  return {true, resolved, false, false, ''}
end

local dir = vim.fs.dirname(resolved)
local base = vim.fs.basename(resolved)
local st = vim.system({'git', '-C', dir, 'status', '--porcelain=v1', '-z', '--', base}, {}):wait()
if st.code ~= 0 or not st.stdout or st.stdout == '' then
  return {true, resolved, false, false, ''}
end

local out = st.stdout
local nul1 = out:find('\0', 1, true)
local entry = nul1 and out:sub(1, nul1 - 1) or out
if #entry < 4 then
  return {true, resolved, false, false, ''}
end
local x, y = entry:sub(1, 1), entry:sub(2, 2)
if x == '?' or x == '!' then
  return {true, resolved, false, false, ''}
end
if x == 'U' or y == 'U' or (x == y and (x == 'A' or x == 'D')) then
  return {true, resolved, false, false, ''}
end
local old = ''
if (x == 'R' or x == 'C') and nul1 then
  local nul2 = out:find('\0', nul1 + 1, true)
  if nul2 then old = out:sub(nul1 + 1, nul2 - 1) end
end
if y ~= ' ' then
  return {true, resolved, true, false, ''}
elseif x ~= ' ' then
  return {true, resolved, true, true, old}
end
return {true, resolved, false, false, ''}
`

agent_link_reset :: proc(l: ^Agent_Link) {
	l.hover_gen += 1
	l.menu_gen += 1
	l.hover.valid = false
	delete(l.hover.raw)
	l.hover.raw = ""
	delete(l.hover.resolved)
	l.hover.resolved = ""
	delete(l.hover_raw)
	l.hover_raw = ""
	l.cursor_set = false
	for k, v in l.cache {
		delete(k)
		delete(v.resolved)
	}
	clear(&l.cache)
}

agent_link_destroy :: proc(l: ^Agent_Link) {
	agent_link_reset(l)
	delete(l.runes)
	l.runes = nil
	l.cols, l.rows = 0, 0
	delete(l.cache)
}

agent_link_cancel_menu :: proc(app: ^App) {
	app.agent.link.menu_gen += 1
}

// agent_link_begin_frame prepares the rune snapshot buffer for agent_draw.
agent_link_begin_frame :: proc(l: ^Agent_Link, cols, rows: int) {
	need := max(cols, 0) * max(rows, 0)
	if len(l.runes) != need {
		delete(l.runes)
		l.runes = need > 0 ? make([]rune, need) : nil
	}
	l.cols = cols
	l.rows = rows
	for i in 0 ..< len(l.runes) {
		l.runes[i] = 0
	}
}

agent_link_set_cell :: proc(l: ^Agent_Link, col, row: int, r: rune) {
	if row >= 0 && row < l.rows && col >= 0 && col < l.cols {
		l.runes[row * l.cols + col] = r
	}
}

// agent_link_after_draw checks whether a hovered link's text shifted (e.g.
// after scrolling or new output) and clears the stale underline if so.
agent_link_after_draw :: proc(app: ^App) {
	l := &app.agent.link
	if !l.hover.valid {
		return
	}
	cand, ok := agent_link_at_cell(l, l.hover.start_col, l.hover.start_row)
	if !ok || cand.raw != l.hover.raw || cand.start_row != l.hover.start_row || cand.start_col != l.hover.start_col || cand.end_row != l.hover.end_row || cand.end_col != l.hover.end_col {
		l.hover.valid = false
		if l.cursor_set {
			l.cursor_set = false
			if !app.agent.over_divider && !app.panel.over_edge {
				_ = sdl.SetCursor(app.panel.cursor_arrow)
			}
		}
		app.need_draw = true
	}
}

// agent_link_clear_hover clears hover state and restores the arrow cursor.
agent_link_clear_hover :: proc(app: ^App) {
	l := &app.agent.link
	changed := l.hover.valid
	if l.hover_raw != "" {
		delete(l.hover_raw)
		l.hover_raw = ""
		l.hover_gen += 1
	}
	l.hover.valid = false
	if l.cursor_set {
		l.cursor_set = false
		if !app.agent.over_divider && !app.panel.over_edge {
			_ = sdl.SetCursor(app.panel.cursor_arrow)
		}
	}
	if changed {
		app.need_draw = true
	}
}

// agent_link_cell_underlined reports whether cell (col, row) is part of
// the currently hovered verified file link.
agent_link_cell_underlined :: proc(l: ^Agent_Link, col, row: int) -> bool {
	if !l.hover.valid {
		return false
	}
	if row < l.hover.start_row || row > l.hover.end_row {
		return false
	}
	if row == l.hover.start_row && col < l.hover.start_col {
		return false
	}
	if row == l.hover.end_row && col > l.hover.end_col {
		return false
	}
	return true
}

// ---- Hover and right-click handling ----

@(private = "file")
Probe_Ctx :: struct {
	gen:       int,
	is_menu:   bool,
	raw:       string,
	line:      int,
	col_num:   int,
	start_row: int,
	start_col: int,
	end_row:   int,
	end_col:   int,
	menu_at:   [2]i32,
}

// agent_link_mouse_move updates file-link hover state under the mouse.
agent_link_mouse_move :: proc(app: ^App) {
	a := &app.agent
	l := &a.link
	if !agent_visible(app) || app.setup_open || app.menu.open || app.quick.open ||
	   a.dragging || a.selecting || a.over_divider ||
	   app.mouse.x < agent_left(app) || app.mouse.y < agent_header_h(app) {
		agent_link_clear_hover(app)
		return
	}
	col, row := agent_cell(app)
	cand, ok := agent_link_at_cell(l, col, row)
	if !ok {
		agent_link_clear_hover(app)
		return
	}

	// Same candidate span already verified: keep it.
	if l.hover.valid && l.hover.raw == cand.raw &&
	   l.hover.start_row == cand.start_row && l.hover.start_col == cand.start_col &&
	   l.hover.end_row == cand.end_row && l.hover.end_col == cand.end_col {
		return
	}

	// Same syntactic token already being probed or already known.
	if cand.raw == l.hover_raw {
		if entry, cached := l.cache[cand.raw]; cached && time.tick_since(entry.checked) < LINK_CACHE_TTL {
			if entry.exists {
				apply_hover(app, cand, entry.resolved)
			}
		}
		return
	}

	delete(l.hover_raw)
	l.hover_raw = strings.clone(cand.raw)
	l.hover_gen += 1
	l.hover.valid = false

	// Check cache first.
	if entry, cached := l.cache[cand.raw]; cached && time.tick_since(entry.checked) < LINK_CACHE_TTL {
		if entry.exists {
			apply_hover(app, cand, entry.resolved)
		} else if l.cursor_set {
			l.cursor_set = false
			_ = sdl.SetCursor(app.panel.cursor_arrow)
			app.need_draw = true
		}
		return
	}

	if l.cursor_set {
		l.cursor_set = false
		_ = sdl.SetCursor(app.panel.cursor_arrow)
		app.need_draw = true
	}

	p := new(Probe_Ctx)
	p^ = Probe_Ctx {
		gen       = l.hover_gen,
		is_menu   = false,
		raw       = strings.clone(cand.raw),
		line      = cand.line,
		col_num   = cand.col_num,
		start_row = cand.start_row,
		start_col = cand.start_col,
		end_row   = cand.end_row,
		end_col   = cand.end_col,
	}
	if !exec_lua(app, LINK_PROBE_LUA, {cand.raw, app.session.cwd, app.git.root, false}, link_probe_done, p) {
		delete(p.raw)
		free(p)
	}
}

// agent_link_right_click probes any candidate file path under the mouse and
// opens the file context menu if it resolves to an existing file.
// Returns true when a file candidate was found and claimed the right-click.
agent_link_right_click :: proc(app: ^App) -> bool {
	l := &app.agent.link
	col, row := agent_cell(app)
	cand, ok := agent_link_at_cell(l, col, row)
	if !ok {
		return false
	}
	// If we very recently verified this exact token does NOT exist, let the
	// right-click fall through to the terminal.
	if entry, cached := l.cache[cand.raw]; cached && !entry.exists && time.tick_since(entry.checked) < LINK_CACHE_TTL {
		return false
	}
	l.menu_gen += 1
	p := new(Probe_Ctx)
	p^ = Probe_Ctx {
		gen       = l.menu_gen,
		is_menu   = true,
		raw       = strings.clone(cand.raw),
		line      = cand.line,
		col_num   = cand.col_num,
		start_row = cand.start_row,
		start_col = cand.start_col,
		end_row   = cand.end_row,
		end_col   = cand.end_col,
		menu_at   = app.mouse,
	}
	if !exec_lua(app, LINK_PROBE_LUA, {cand.raw, app.session.cwd, app.git.root, true}, link_probe_done, p) {
		delete(p.raw)
		free(p)
		return false
	}
	return true
}

@(private = "file")
apply_hover :: proc(app: ^App, cand: Link_Candidate, resolved: string) {
	l := &app.agent.link
	delete(l.hover.raw)
	delete(l.hover.resolved)
	l.hover = Link_Hover {
		valid     = true,
		raw       = strings.clone(cand.raw),
		resolved  = strings.clone(resolved),
		line      = cand.line,
		col_num   = cand.col_num,
		start_row = cand.start_row,
		start_col = cand.start_col,
		end_row   = cand.end_row,
		end_col   = cand.end_col,
	}
	if !l.cursor_set && app.panel.cursor_hand != nil {
		l.cursor_set = true
		_ = sdl.SetCursor(app.panel.cursor_hand)
	}
	app.need_draw = true
}

@(private = "file")
cache_put :: proc(l: ^Agent_Link, raw: string, exists: bool, resolved: string) {
	if old, ok := l.cache[raw]; ok {
		delete(old.resolved)
		l.cache[raw] = Link_Cache_Entry{exists, strings.clone(resolved), time.tick_now()}
		return
	}
	if len(l.cache) >= LINK_MAX_CACHE {
		for k, v in l.cache {
			delete(k)
			delete(v.resolved)
		}
		clear(&l.cache)
	}
	l.cache[strings.clone(raw)] = Link_Cache_Entry{exists, strings.clone(resolved), time.tick_now()}
}

@(private = "file")
link_probe_done :: proc(app: ^App, result: mp.Value, failed: bool, user: rawptr) {
	p := (^Probe_Ctx)(user)
	defer {
		delete(p.raw)
		free(p)
	}
	if failed {
		return
	}
	r := mp.as_array(result)
	exists := mp.as_bool(mp.at(r, 0))
	resolved := mp.as_str(mp.at(r, 1))
	modified := mp.as_bool(mp.at(r, 2))
	staged := mp.as_bool(mp.at(r, 3))
	old_path := mp.as_str(mp.at(r, 4))

	l := &app.agent.link
	cache_put(l, p.raw, exists, resolved)

	if p.is_menu {
		if p.gen != l.menu_gen || !exists || resolved == "" {
			return
		}
		menu_open_agent_file(app, resolved, p.line, p.col_num, modified, staged, old_path, p.menu_at)
		return
	}

	if p.gen != l.hover_gen {
		return
	}
	if !exists || resolved == "" {
		return
	}
	// Make sure the mouse is still over the same pane and candidate.
	if !agent_visible(app) || app.setup_open || app.menu.open || app.quick.open ||
	   app.mouse.x < agent_left(app) || app.mouse.y < agent_header_h(app) {
		return
	}
	cand := Link_Candidate {
		raw       = p.raw,
		line      = p.line,
		col_num   = p.col_num,
		start_row = p.start_row,
		start_col = p.start_col,
		end_row   = p.end_row,
		end_col   = p.end_col,
	}
	apply_hover(app, cand, resolved)
}

// ---- Token & path extraction ----

// is_token_rune reports whether r can be part of a raw path token on screen.
@(private = "file")
is_token_rune :: proc(r: rune) -> bool {
	if r <= ' ' || r == 0x7f {
		return false
	}
	// Box-drawing and block characters used by TUIs for borders/frames.
	if r >= 0x2500 && r <= 0x259f {
		return false
	}
	switch r {
	case '(', ')', '[', ']', '{', '}', '<', '>', '"', '\'', '`', ',', ';', '|', '*', '?':
		return false
	}
	return true
}

@(private = "file")
cell_rune :: proc(l: ^Agent_Link, col, row: int) -> rune {
	if row < 0 || row >= l.rows || col < 0 || col >= l.cols {
		return 0
	}
	return l.runes[row * l.cols + col]
}

// agent_link_at_cell extracts a syntactic file-path candidate around (col, row),
// following soft-wrapped rows at column boundaries.
agent_link_at_cell :: proc(l: ^Agent_Link, col, row: int) -> (cand: Link_Candidate, ok: bool) {
	if l.cols <= 0 || l.rows <= 0 || row < 0 || row >= l.rows || col < 0 || col >= l.cols {
		return
	}
	if !is_token_rune(cell_rune(l, col, row)) {
		return
	}

	// Expand backwards from (col, row), crossing row boundaries only when the
	// token touches col 0 and the previous row ends with a token rune at cols-1.
	sr, sc := row, col
	steps := 0
	for steps < LINK_MAX_LEN {
		if sc > 0 {
			if !is_token_rune(cell_rune(l, sc - 1, sr)) {
				break
			}
			sc -= 1
		} else if sr > 0 && is_token_rune(cell_rune(l, l.cols - 1, sr - 1)) {
			sr -= 1
			sc = l.cols - 1
		} else {
			break
		}
		steps += 1
	}

	// Expand forwards from (col, row).
	er, ec := row, col
	steps = 0
	for steps < LINK_MAX_LEN {
		if ec + 1 < l.cols {
			if !is_token_rune(cell_rune(l, ec + 1, er)) {
				break
			}
			ec += 1
		} else if er + 1 < l.rows && is_token_rune(cell_rune(l, 0, er + 1)) {
			er += 1
			ec = 0
		} else {
			break
		}
		steps += 1
	}

	// Collect the raw token runes and their (row, col) positions.
	Span_Cell :: struct {
		r:        rune,
		row, col: int,
	}
	cells := make([dynamic]Span_Cell, 0, 64, context.temp_allocator)
	cr, cc := sr, sc
	for {
		append(&cells, Span_Cell{cell_rune(l, cc, cr), cr, cc})
		if cr == er && cc == ec {
			break
		}
		cc += 1
		if cc >= l.cols {
			cc = 0
			cr += 1
		}
	}

	// Trim leading punctuation that is not part of a path (keep '/', '.', '~').
	lo := 0
	hi := len(cells) // exclusive
	for lo < hi {
		r := cells[lo].r
		if r == ':' || r == '!' || r == '@' || r == '#' {
			lo += 1
			continue
		}
		break
	}

	// Trim trailing sentence punctuation (e.g. "RouteTable.cs." or "foo.odin:").
	for hi > lo {
		r := cells[hi - 1].r
		if r == '.' || r == ':' || r == '!' {
			hi -= 1
			continue
		}
		break
	}
	if hi <= lo {
		return
	}

	// Ensure the cursor (row, col) is still inside the trimmed span.
	in_span := false
	for c in cells[lo:hi] {
		if c.row == row && c.col == col {
			in_span = true
			break
		}
	}
	if !in_span {
		return
	}

	b := strings.builder_make(context.temp_allocator)
	for c in cells[lo:hi] {
		strings.write_rune(&b, c.r)
	}
	token := strings.to_string(b)

	path, line, col_num, plausible := parse_path_token(token)
	if !plausible {
		return
	}
	cand = Link_Candidate {
		raw       = path,
		line      = line,
		col_num   = col_num,
		start_row = cells[lo].row,
		start_col = cells[lo].col,
		end_row   = cells[hi - 1].row,
		end_col   = cells[hi - 1].col,
	}
	return cand, true
}

// parse_path_token splits an optional :line[:col] suffix (or :line-end) off
// token and reports whether the remaining string looks plausibly like a file
// path (as opposed to ordinary prose or a URL).
parse_path_token :: proc(token: string) -> (path: string, line, col_num: int, ok: bool) {
	if len(token) < 2 {
		return
	}
	// Reject URLs (http://, https://, etc.).
	if strings.contains(token, "://") {
		return
	}

	s := token
	// Strip optional :line, :line:col, or :line-endline suffix.
	if i := strings.last_index_byte(s, ':'); i > 0 {
		tail := s[i + 1:]
		// Handle :line-endline (e.g. foo.cs:10-20).
		if dash := strings.index_byte(tail, '-'); dash > 0 {
			if n1, ok1 := parse_pos_int(tail[:dash]); ok1 {
				if _, ok2 := parse_pos_int(tail[dash + 1:]); ok2 {
					line = n1
					s = s[:i]
				}
			}
		} else if n, ok1 := parse_pos_int(tail); ok1 {
			prefix := s[:i]
			// Check for :line:col.
			if j := strings.last_index_byte(prefix, ':'); j > 0 {
				if ln, ok2 := parse_pos_int(prefix[j + 1:]); ok2 {
					line = ln
					col_num = n
					s = prefix[:j]
				} else {
					line = n
					s = prefix
				}
			} else {
				line = n
				s = prefix
			}
		}
	}

	// Trim any trailing slash or dot left after stripping :line.
	s = strings.trim_right(s, ".")
	if len(s) < 2 || s == "." || s == ".." || s == "/" || strings.has_suffix(s, "/") {
		return
	}

	// Plausibility check:
	// 1. Contains '/' (e.g. csharp/Linux/Network/RouteTable.cs, ./foo, /etc/hosts)
	// 2. Or looks like filename.ext with a short alphanumeric extension (e.g. README.md)
	if strings.index_byte(s, '/') >= 0 {
		// Reject things like "a/b" where it's just digits like "1/2" or "12/31/2026".
		if is_date_or_fraction(s) {
			return
		}
		return s, line, col_num, true
	}

	if dot := strings.last_index_byte(s, '.'); dot > 0 && dot < len(s) - 1 {
		ext := s[dot + 1:]
		if len(ext) >= 1 && len(ext) <= 10 && is_ascii_alnum(ext) {
			// Avoid matching version numbers like "1.2.3" or floats like "3.14".
			if !is_all_digits(ext) {
				return s, line, col_num, true
			}
		}
	}
	return
}

@(private = "file")
parse_pos_int :: proc(s: string) -> (int, bool) {
	if len(s) == 0 || len(s) > 7 {
		return 0, false
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
	}
	v, ok := strconv.parse_int(s)
	return v, ok && v > 0
}

@(private = "file")
is_ascii_alnum :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if !ok {
			return false
		}
	}
	return true
}

@(private = "file")
is_all_digits :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

@(private = "file")
is_date_or_fraction :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if (c < '0' || c > '9') && c != '/' {
			return false
		}
	}
	return true
}
