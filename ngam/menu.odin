package ngam

// The right-click menu for a file or folder in the side panel (Explorer
// and Git rows). It is a small window at the mouse; a click outside it or
// Escape closes it.
//
//   Preview in Browser   the file (or the folder's index.html) through the
//                        preview server
//   Download             a remote session's file, copied through nvim
//                        into ~/Downloads
//   Open Folder          a local session's file shown in Finder (or the
//                        folder opened in the file manager)
//   Copy Path            the path on the session's machine
//   Close Buffer         for a row of the Explorer's Buffers area: closes
//                        that buffer in nvim, asking first when it has
//                        unsaved changes; windows showing it stay open
//
// The same window also drops down from the editor strip's terminal
// button: nvim's terminals, and New Terminal.

import "core:fmt"
import "core:strings"
import mu "vendor:microui"
import sdl "vendor:sdl3"

Menu_Kind :: enum {
	File,
	Terms,
	Agent_Tmp,
	Agent_File,
}

Menu :: struct {
	open:     bool,
	path:     string, // "" for an unnamed buffer
	dir:      bool,
	buf:      int, // the nvim buffer the row stands for, or 0
	line:     int, // 1-based line to jump to on Open (Agent_File), or 0
	col_num:  int, // 1-based column to jump to on Open (Agent_File), or 0
	modified: bool, // file has git changes (Agent_File)
	staged:   bool, // diff is HEAD vs index (Agent_File)
	old_path: string, // rename source path in HEAD (Agent_File)
	at:       [2]i32, // the top left (or top right for Terms / Agent_Tmp), in window pixels
	kind:     Menu_Kind,
}

@(private = "file")
Menu_Item :: enum {
	Preview,
	Download,
	Open_Folder,
	Copy_Path,
	Close_Buffer,
}

@(private = "file")
ITEM_LABELS := [Menu_Item]string {
	.Preview     = "Preview in Browser",
	.Download    = "Download",
	.Open_Folder = "Open Folder",
	.Copy_Path   = "Copy Path",
	.Close_Buffer = "Close Buffer",
}

// To test Download on a local session, build with
// -define:NGAM_TEST_REMOTE=true.
@(private = "file")
TEST_REMOTE :: #config(NGAM_TEST_REMOTE, false)

// session_is_remote says whether the session runs on an ssh host.
session_is_remote :: proc(app: ^App) -> bool {
	return TEST_REMOTE || (app.host != "" && app.host != "local")
}

menu_open :: proc(app: ^App, path: string, dir: bool, buf := 0) {
	m := &app.menu
	delete(m.path)
	m.path = strings.clone(path)
	m.dir = dir
	m.buf = buf
	m.at = {app.mouse.x, app.mouse.y}
	m.kind = .File
	m.open = true
	app.need_draw = true
}

// menu_open_terms drops the terminal list down from under a button; right
// is the button's right edge, which the list lines up with.
menu_open_terms :: proc(app: ^App, right, top: i32) {
	m := &app.menu
	m.at = {right, top}
	m.kind = .Terms
	m.open = true
	app.need_draw = true
}

// menu_open_agent_tmp drops the .tmp files menu down from the agent
// header's hamburger button; right is the button's right edge.
menu_open_agent_tmp :: proc(app: ^App, right, top: i32) {
	m := &app.menu
	m.at = {right, top}
	m.kind = .Agent_Tmp
	m.open = true
	app.need_draw = true
}

// menu_open_agent_file opens the right-click menu for a detected file link
// in the agent pane, offering Open, Show Diff (if modified in git), and Copy Path.
menu_open_agent_file :: proc(app: ^App, path: string, line, col_num: int, modified, staged: bool, old_path: string, at: [2]i32) {
	m := &app.menu
	delete(m.path)
	delete(m.old_path)
	m.path = strings.clone(path)
	m.dir = false
	m.buf = 0
	m.line = line
	m.col_num = col_num
	m.modified = modified
	m.staged = staged
	m.old_path = strings.clone(old_path)
	m.at = at
	m.kind = .Agent_File
	m.open = true
	app.need_draw = true
}

menu_close :: proc(app: ^App) {
	app.menu.open = false
	app.need_draw = true
}

// menu_items are the items that apply to the menu's file.
@(private = "file")
menu_items :: proc(app: ^App) -> []Menu_Item {
	m := &app.menu
	items := make([dynamic]Menu_Item, context.temp_allocator)
	if m.path != "" {
		if m.dir || previewable(m.path) {
			append(&items, Menu_Item.Preview)
		}
		if session_is_remote(app) {
			if !m.dir {
				append(&items, Menu_Item.Download)
			}
		} else {
			append(&items, Menu_Item.Open_Folder)
		}
		append(&items, Menu_Item.Copy_Path)
	}
	if m.buf > 0 {
		append(&items, Menu_Item.Close_Buffer)
	}
	return items[:]
}

// menu_frame builds the menu for this frame, when it is open.
menu_frame :: proc(app: ^App) {
	m := &app.menu
	if !m.open {
		return
	}
	switch m.kind {
	case .Terms:
		terms_frame(app)
		return
	case .Agent_Tmp:
		agent_tmp_frame(app)
		return
	case .Agent_File:
		agent_file_frame(app)
		return
	case .File:
	}
	ui := &app.ui
	ctx := &ui.ctx
	items := menu_items(app)
	pad := ctx.style.padding
	row_h := ui.font.cell_h + pad
	w: i32 = 0
	for it in items {
		w = max(w, text_width(&ui.font, ITEM_LABELS[it]))
	}
	w += pad * 6
	h := i32(len(items)) * (row_h + ctx.style.spacing) + pad * 2
	ww, wh := window_pixels(app)
	r := mu.Rect{min(m.at.x, ww - w - 1), min(m.at.y, wh - h - 1), w, h}

	// A press outside the menu closes it. microui hears of presses one
	// frame late, so the press that opened the menu counts as a press on
	// the panel row.
	if ctx.mouse_pressed_bits != {} && !point_in(r, ctx.mouse_pos) {
		menu_close(app)
		return
	}
	if fixed_window(ctx, "!menu", r, {.NO_TITLE, .NO_RESIZE, .NO_CLOSE, .NO_SCROLL}, Z_OVERLAY) {
		for it in items {
			if list_row(ui, ITEM_LABELS[it], 0, ITEM_LABELS[it]) && !ui.right_click {
				menu_close(app)
				menu_do(app, it)
			}
			ui.right_click = false
		}
		mu.end_window(ctx)
	}
}

@(private = "file")
point_in :: proc(r: mu.Rect, p: mu.Vec2) -> bool {
	return p.x >= r.x && p.y >= r.y && p.x < r.x + r.w && p.y < r.y + r.h
}

@(private = "file")
menu_do :: proc(app: ^App, it: Menu_Item) {
	m := &app.menu
	switch it {
	case .Preview:
		preview_open(app, m.path, m.dir)
	case .Download:
		download_start(app, m.path)
	case .Open_Folder:
		reveal(app.window_id, m.path, m.dir)
	case .Copy_Path:
		clipboard_set(m.path)
		show_toast(app, "Copied the path.")
	case .Close_Buffer:
		buffer_close(app, m.buf)
	}
}

// reveal shows a local file in the file manager: selected in its folder
// in Finder, or its folder opened elsewhere. A folder opens itself.
@(private = "file")
reveal :: proc(window_id: sdl.WindowID, path: string, dir: bool) {
	when ODIN_OS == .Darwin {
		if dir {
			job_start(.Open_Url, {"open", path}, window_id = window_id)
		} else {
			job_start(.Open_Url, {"open", "-R", path}, window_id = window_id)
		}
	} else {
		job_start(.Open_Url, {"xdg-open", dir ? path : path[:max(strings.last_index_byte(path, '/'), 1)]}, window_id = window_id)
	}
}

// Lua run in nvim: show terminal buffer nr in the current window, or a new
// terminal when nr is 0. A running one takes the keys straight away.
@(private = "file")
TERM_SHOW_LUA :: `
local nr = ...
if nr == 0 then vim.cmd('terminal') else vim.api.nvim_set_current_buf(nr) end
local ch = vim.bo.channel
if ch > 0 and vim.fn.jobwait({ch}, 0)[1] == -1 then vim.cmd('startinsert') end
`

// terms_frame draws the terminal list under the strip's button.
@(private = "file")
terms_frame :: proc(app: ^App) {
	m := &app.menu
	ui := &app.ui
	ctx := &ui.ctx
	terms := app.explorer.bufs.terms[:]
	pad := ctx.style.padding
	row_h := ui.font.cell_h + pad
	new_label := "New Terminal"
	widest := 0
	for t in terms {
		widest = max(widest, len(fmt.tprint(t.nr)))
	}
	num_w := text_width(&ui.font, strings.repeat("0", widest, context.temp_allocator))
	w := text_width(&ui.font, new_label)
	for t in terms {
		tw := num_w + text_width(&ui.font, t.title) + pad * 2
		if !t.running {
			tw += text_width(&ui.font, "exited") + pad * 2
		}
		w = max(w, tw)
	}
	ww, wh := window_pixels(app)
	w = min(w + pad * 6, ww / 2)
	n := len(terms) + 1
	h := i32(n) * (row_h + ctx.style.spacing) + pad * 2
	r := mu.Rect{max(m.at.x - w, 0), m.at.y, w, min(h, wh - m.at.y - 1)}

	if ctx.mouse_pressed_bits != {} && !point_in(r, ctx.mouse_pos) {
		menu_close(app)
		return
	}
	if fixed_window(ctx, "!terms", r, {.NO_TITLE, .NO_RESIZE, .NO_CLOSE}, Z_OVERLAY) {
		for t in terms {
			key := fmt.tprintf("term%d", t.nr)
			if list_row(ui, key, 0, t.title, detail = t.running ? "" : "exited", selected = t.current, number = fmt.tprint(t.nr), number_w = num_w) && !ui.right_click {
				menu_close(app)
				exec_lua(app, TERM_SHOW_LUA, {i64(t.nr)})
			}
			ui.right_click = false
		}
		if list_row(ui, "!newterm", 0, new_label) && !ui.right_click {
			menu_close(app)
			exec_lua(app, TERM_SHOW_LUA, {i64(0)})
		}
		ui.right_click = false
		mu.end_window(ctx)
	}
}

// agent_tmp_frame draws the .tmp files dropdown under the agent header's
// hamburger button: lists .tmp entries (click to paste path into the
// agent, × to delete one file) and offers "Erase .tmp" to remove .tmp.
@(private = "file")
agent_tmp_frame :: proc(app: ^App) {
	m := &app.menu
	ui := &app.ui
	ctx := &ui.ctx
	t := &app.agent.tmp
	d := app.density
	pad := ctx.style.padding
	row_h := ui.font.cell_h + pad
	del_w := row_h
	head_h := ui.small.cell_h + pad

	title := len(t.entries) > 0 ? fmt.tprintf(".tmp (%d)", len(t.entries)) : ".tmp"
	erase_label := "Erase .tmp"
	empty_label := t.loading ? "Loading…" : (t.error != "" ? t.error : "No files in .tmp")

	w := max(text_width(&ui.font, erase_label), text_width(&ui.font, empty_label)) + pad * 6
	w = max(w, i32(220 * d))
	for e in t.entries {
		size_s := e.dir ? "dir" : format_bytes(e.size)
		icon_w := ui.font.cell_h * 3 / 4 + pad
		rw := pad * 4 + icon_w + text_width(&ui.font, e.name) + pad * 2 + text_width(&ui.small, size_s) + del_w
		w = max(w, rw)
	}
	ww, wh := window_pixels(app)
	w = min(w, max(ww / 2, i32(220 * d)))

	has_erase := len(t.entries) > 0 || t.exists
	rows := max(len(t.entries), 1)
	h := head_h + ctx.style.spacing + i32(rows) * (row_h + ctx.style.spacing) + pad * 2
	if has_erase {
		h += i32(6 * d) + row_h + ctx.style.spacing
	}
	r := mu.Rect{max(m.at.x - w, 0), m.at.y, w, min(h, max(wh - m.at.y - pad, row_h * 2))}

	if ctx.mouse_pressed_bits != {} && !point_in(r, ctx.mouse_pos) {
		menu_close(app)
		return
	}
	if !fixed_window(ctx, "!agent_tmp", r, {.NO_TITLE, .NO_RESIZE, .NO_CLOSE}, Z_OVERLAY) {
		return
	}
	defer mu.end_window(ctx)

	// Header label.
	mu.layout_row(ctx, {-1}, head_h)
	hr := mu.layout_next(ctx)
	hy := hr.y + (hr.h - ui.small.cell_h) / 2
	mu.draw_text(ctx, mu.Font(&ui.small), title, {hr.x + pad, hy}, ui.colors.dim)

	if len(t.entries) == 0 {
		mu.layout_row(ctx, {-1}, row_h)
		er := mu.layout_next(ctx)
		ey := er.y + (er.h - ui.font.cell_h) / 2
		col := t.error != "" ? ui.colors.conflict : ui.colors.dim
		mu.draw_text(ctx, mu.Font(&ui.font), empty_label, {er.x + pad, ey}, col)
	} else {
		for e, i in t.entries {
			mu.layout_row(ctx, {-(del_w + ctx.style.spacing), -1}, row_h)
			row_r := mu.layout_next(ctx)
			del_r := mu.layout_next(ctx)

			row_id := mu.get_id(ctx, fmt.tprintf("tmp_row_%d", i))
			mu.update_control(ctx, row_id, row_r)
			row_clicked := .LEFT in ctx.mouse_pressed_bits && ctx.focus_id == row_id
			if ctx.hover_id == row_id {
				mu.draw_rect(ctx, row_r, ui.colors.hover)
			}

			size_s := e.dir ? "dir" : format_bytes(e.size)
			sw := text_width(&ui.small, size_s)
			x := row_r.x + pad
			icon_sz := ui.font.cell_h * 3 / 4
			draw_row_icon(ui, e.dir ? .Folder : .File, {x, row_r.y + (row_r.h - icon_sz) / 2}, icon_sz)
			x += icon_sz + pad
			ty := row_r.y + (row_r.h - ui.font.cell_h) / 2
			name_max := max(row_r.x + row_r.w - x - sw - pad * 2, 0)
			mu.push_clip_rect(ctx, {x, row_r.y, name_max, row_r.h})
			mu.draw_text(ctx, mu.Font(&ui.font), e.name, {x, ty}, ctx.style.colors[.TEXT])
			mu.pop_clip_rect(ctx)
			sy := row_r.y + (row_r.h - ui.small.cell_h) / 2
			mu.draw_text(ctx, mu.Font(&ui.small), size_s, {row_r.x + row_r.w - sw - pad, sy}, ui.colors.dim)

			// Delete (×) button for this file.
			del_id := mu.get_id(ctx, fmt.tprintf("tmp_del_%d", i))
			mu.update_control(ctx, del_id, del_r)
			del_clicked := .LEFT in ctx.mouse_pressed_bits && ctx.focus_id == del_id
			del_col := ui.colors.dim
			if ctx.hover_id == del_id {
				mu.draw_rect(ctx, del_r, ui.colors.hover)
				del_col = ui.colors.deleted
			}
			xw := text_width(&ui.font, "×")
			mu.draw_text(ctx, mu.Font(&ui.font), "×", {del_r.x + (del_r.w - xw) / 2, del_r.y + (del_r.h - ui.font.cell_h) / 2}, del_col)

			if del_clicked {
				agent_tmp_delete(app, strings.clone(e.name, context.temp_allocator))
			} else if row_clicked {
				rel := fmt.tprintf("%s/%s", AGENT_TMP_DIR, e.name)
				menu_close(app)
				agent_focus(app)
				agent_paste_paths(app, {rel})
			}
		}
	}

	if has_erase {
		mu.layout_row(ctx, {-1}, max(i32(6 * d), 4))
		sr := mu.layout_next(ctx)
		mu.draw_rect(ctx, {sr.x + pad, sr.y + sr.h / 2, max(sr.w - pad * 2, 0), max(i32(d), 1)}, ctx.style.colors[.BORDER])
		if list_row(ui, "!tmp_erase", 0, erase_label, label_color = ui.colors.deleted) && !ui.right_click {
			menu_close(app)
			agent_tmp_erase(app)
		}
		ui.right_click = false
	}
}

// agent_file_frame draws the right-click menu for a file link in the agent
// pane: Open, Show Diff (when the file is modified in git), and Copy Path.
@(private = "file")
agent_file_frame :: proc(app: ^App) {
	m := &app.menu
	ui := &app.ui
	ctx := &ui.ctx
	Agent_File_Item :: enum {
		Open,
		Show_Diff,
		Copy_Path,
	}
	LABELS := [Agent_File_Item]string {
		.Open      = "Open",
		.Show_Diff = "Show Diff",
		.Copy_Path = "Copy Path",
	}
	items := make([dynamic]Agent_File_Item, context.temp_allocator)
	append(&items, Agent_File_Item.Open)
	if m.modified {
		append(&items, Agent_File_Item.Show_Diff)
	}
	append(&items, Agent_File_Item.Copy_Path)

	pad := ctx.style.padding
	row_h := ui.font.cell_h + pad
	w: i32 = 0
	for it in items {
		w = max(w, text_width(&ui.font, LABELS[it]))
	}
	w += pad * 6
	h := i32(len(items)) * (row_h + ctx.style.spacing) + pad * 2
	ww, wh := window_pixels(app)
	r := mu.Rect{max(min(m.at.x, ww - w - 1), 0), max(min(m.at.y, wh - h - 1), 0), w, h}

	if ctx.mouse_pressed_bits != {} && !point_in(r, ctx.mouse_pos) {
		menu_close(app)
		return
	}
	if fixed_window(ctx, "!agent_file", r, {.NO_TITLE, .NO_RESIZE, .NO_CLOSE, .NO_SCROLL}, Z_OVERLAY) {
		for it in items {
			if list_row(ui, LABELS[it], 0, LABELS[it]) && !ui.right_click {
				menu_close(app)
				switch it {
				case .Open:
					edit_file(app, m.path, line = m.line, col_num = m.col_num)
					app.focus = .Editor
				case .Show_Diff:
					git_diff(app, m.path, m.staged, m.old_path)
					app.focus = .Editor
				case .Copy_Path:
					clipboard_set(m.path)
					show_toast(app, "Copied the path.")
				}
			}
			ui.right_click = false
		}
		mu.end_window(ctx)
	}
}
