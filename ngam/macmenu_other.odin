#+build !darwin
package ngam

// Only macOS has an app menu with Settings, Reconnect and File → New Window
// items; elsewhere Ctrl-, opens the settings, Ctrl-Shift-N opens a new
// window, and the setup screen has Reconnect.
mac_menu_init :: proc(settings_ev, reconnect_ev, new_win_ev: u32) {}
