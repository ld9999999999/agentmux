package ngam

// Quitting nvim asks first. :qa, :q in the last window, :wq or ZZ would
// end nvim, and with it ngam's window. nvim cannot be told to stop a quit,
// but it gives up when the window being quit is closed during ExitPre. So
// QUIT_LUA puts an identical window in its place, closes the old one, and
// tells ngam, which asks:
//
//   Close ngam   ngam closes as if its window were closed. agentmux keeps
//                the session, unsaved edits and all, for the next time.
//   Cancel       nothing more: nvim is still running as it was.
//
// :cq is not caught; it closes the session's editor as before. Nor is
// :AgentSession switch, new, delete or detach: the agentmux plugin
// removes the ngam_quit group before it quits.

import mu "vendor:microui"
import sdl "vendor:sdl3"

@(private = "file")
QUIT_LUA :: `
local function ngam_chan()
  for _, ui in ipairs(vim.api.nvim_list_uis()) do
    if ui.chan and ui.chan > 0 then
      local info = vim.api.nvim_get_chan_info(ui.chan)
      if info.client and info.client.name == 'ngam' then return ui.chan end
    end
  end
end

local group = vim.api.nvim_create_augroup('ngam_quit', {clear = true})
vim.api.nvim_create_autocmd('ExitPre', {group = group, callback = function()
  local chan = ngam_chan()
  if not chan then return end -- no ngam to ask: let nvim quit
  local w = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_config(w).relative ~= '' then
    -- A floating window can simply close.
    pcall(vim.api.nvim_win_close, w, true)
  else
    -- A new window just before the old one takes its place and its number,
    -- so the saved sizes and view put the layout back as it was.
    local view, sizes = vim.fn.winsaveview(), vim.fn.winrestcmd()
    local ea = vim.o.equalalways
    vim.o.equalalways = false
    vim.cmd('aboveleft split')
    pcall(vim.api.nvim_win_close, w, true)
    vim.o.equalalways = ea
    pcall(vim.cmd, sizes)
    vim.fn.winrestview(view)
  end
  vim.rpcnotify(chan, 'ngam', 'quit')
end})
`

Quit_Ask :: struct {
	open:   bool,
	height: i32, // the dialog's height, measured last frame
}

// quit_session_started has nvim ask ngam before it quits.
quit_session_started :: proc(app: ^App) {
	app.quit_ask = {}
	exec_lua(app, QUIT_LUA, {})
}

// quit_ask_show opens the dialog, after nvim gave up a quit.
quit_ask_show :: proc(app: ^App) {
	app.quit_ask.open = true
	app.need_draw = true
}

quit_ask_open :: proc(app: ^App) -> bool {
	return app.quit_ask.open
}

// quit_ask_key takes every key while the dialog is open.
quit_ask_key :: proc(app: ^App, key: sdl.Keycode) {
	switch key {
	case sdl.K_RETURN, sdl.K_KP_ENTER:
		quit_ask_answer(app, true)
	case sdl.K_ESCAPE:
		quit_ask_answer(app, false)
	}
}

@(private = "file")
quit_ask_answer :: proc(app: ^App, close: bool) {
	app.quit_ask.open = false
	if close {
		app.quit = true // the same as closing the window
	}
	app.need_draw = true
}

// quit_ask_frame draws the dialog over a dimmed window.
quit_ask_frame :: proc(app: ^App) {
	q := &app.quit_ask
	if !q.open {
		return
	}
	ctx := &app.ui.ctx
	ui := &app.ui
	d := app.density
	w, h := window_pixels(app)
	if fixed_window(ctx, "!quitdim", {0, 0, w, h}, {.NO_TITLE, .NO_RESIZE, .NO_SCROLL, .NO_CLOSE, .NO_FRAME, .NO_INTERACT}, Z_QUIT - 1) {
		mu.draw_rect(ctx, {0, 0, w, h}, ui.colors.overlay)
		mu.end_window(ctx)
	}
	ww := min(i32(460 * d), w - i32(32 * d))
	wh := q.height > 0 ? q.height : i32(160 * d)
	r := mu.Rect{(w - ww) / 2, max((h - wh) / 3, i32(16 * d)), ww, wh}
	if !fixed_window(ctx, "!quit", r, {.NO_TITLE, .NO_RESIZE, .NO_CLOSE, .NO_SCROLL}, Z_QUIT) {
		return
	}
	defer mu.end_window(ctx)
	row_h := ui.font.cell_h + ctx.style.padding * 2
	btn_w := i32(120 * d)

	multi := len(g.windows) > 1
	group_begin(ui, "Quit")
	mu.layout_row(ctx, {-1}, ui.font.cell_h)
	inner := mu.get_layout(ctx).body.w - ctx.style.padding * 2
	text := multi ? "Close this window? agentmux keeps this session, with any unsaved edits, so you can open it again later." : "Close ngam? agentmux keeps this session, with any unsaved edits, so you can open it again later."
	for line in wrap_lines(&ui.font, text, inner) {
		mu.label(ctx, line)
	}
	group_end(ui)

	mu.layout_row(ctx, {-(btn_w * 2 + ctx.style.spacing), btn_w, -1}, row_h)
	_ = mu.layout_next(ctx)
	if .SUBMIT in mu.button(ctx, "Cancel (Esc)") {
		quit_ask_answer(app, false)
	}
	if .SUBMIT in mu.button(ctx, multi ? "Close window" : "Close ngam") {
		quit_ask_answer(app, true)
	}
	// Fit the window to what it holds, from the next frame on.
	l := mu.get_layout(ctx)
	need := l.body.y + l.next_row - r.y + ctx.style.padding
	if need != q.height {
		q.height = need
		app.need_draw = true
	}
}
