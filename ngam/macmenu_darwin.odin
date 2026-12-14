#+build darwin
package ngam

// The macOS app menu's Settings and Reconnect items, and File → New Window.
// SDL makes the app menu (About, Hide, Quit...) and Window menu, so ngam
// adds "Settings…" with Cmd-, and "Reconnect" to the app menu, and a File
// menu with "New Window" (Cmd-N). Each action pushes an SDL event handled
// by the main loop.

import NS "core:sys/darwin/Foundation"
import AK "vendor:darwin/AppKit"
import sdl "vendor:sdl3"

@(private = "file")
settings_event: u32

@(private = "file")
reconnect_event: u32

@(private = "file")
new_win_event: u32

// mac_menu_init adds the items; settings_ev, reconnect_ev and new_win_ev
// are the SDL event types they push. Call it after SDL has made the menu
// (after SDL_Init).
mac_menu_init :: proc(settings_ev, reconnect_ev, new_win_ev: u32) {
	settings_event, reconnect_event, new_win_event = settings_ev, reconnect_ev, new_win_ev
	nsapp := AK.Application_sharedApplication()
	main_menu := nsapp->mainMenu()
	if main_menu == nil || main_menu->numberOfItems() == 0 {
		return
	}
	app_menu := main_menu->itemAtIndex(0)->submenu()
	if app_menu == nil {
		return
	}
	sel := AK.MenuItem_registerActionCallback("ngamShowSettings", on_settings)
	comma := NS.AT(",")
	at := -1
	for i in 0 ..< app_menu->numberOfItems() {
		item := app_menu->itemAtIndex(i)
		if key := item->keyEquivalent(); key != nil && key->isEqualToString(comma) {
			item->setAction(sel)
			at = int(i) + 1
			break
		}
	}
	if at < 0 {
		item := NS.alloc(AK.MenuItem)->initWithTitle(NS.AT("Settings…"), sel, comma)
		// After "About ngam" and its separator, where macOS apps keep it.
		at = min(int(app_menu->numberOfItems()), 2)
		app_menu->insertItem(item, NS.Integer(at))
		app_menu->insertItem(AK.MenuItem_separatorItem(), NS.Integer(at + 1))
		at += 1
	}
	rsel := AK.MenuItem_registerActionCallback("ngamReconnect", on_reconnect)
	reconnect := NS.alloc(AK.MenuItem)->initWithTitle(NS.AT("Reconnect"), rsel, NS.AT(""))
	app_menu->insertItem(reconnect, NS.Integer(at))

	// Add File → New Window (Cmd-N) after the app menu.
	file_title := NS.AT("File")
	file_menu: ^AK.Menu
	for i in 1 ..< main_menu->numberOfItems() {
		item := main_menu->itemAtIndex(i)
		if t := item->title(); t != nil && t->isEqualToString(file_title) {
			file_menu = item->submenu()
			break
		}
	}
	if file_menu == nil {
		file_menu = NS.alloc(AK.Menu)->initWithTitle(file_title)
		file_item := NS.alloc(AK.MenuItem)->initWithTitle(file_title, nil, NS.AT(""))
		file_item->setSubmenu(file_menu)
		main_menu->insertItem(file_item, 1)
	}
	nwsel := AK.MenuItem_registerActionCallback("ngamNewWindow", on_new_window)
	new_win := NS.alloc(AK.MenuItem)->initWithTitle(NS.AT("New Window"), nwsel, NS.AT("n"))
	file_menu->insertItem(new_win, 0)
}

@(private = "file")
on_new_window :: proc "c" (unused: rawptr, name: NS.SEL, sender: ^NS.Object) {
	ev: sdl.Event
	ev.type = sdl.EventType(new_win_event)
	_ = sdl.PushEvent(&ev)
}

@(private = "file")
on_reconnect :: proc "c" (unused: rawptr, name: NS.SEL, sender: ^NS.Object) {
	ev: sdl.Event
	ev.type = sdl.EventType(reconnect_event)
	_ = sdl.PushEvent(&ev)
}

@(private = "file")
on_settings :: proc "c" (unused: rawptr, name: NS.SEL, sender: ^NS.Object) {
	ev: sdl.Event
	ev.type = sdl.EventType(settings_event)
	_ = sdl.PushEvent(&ev)
}
