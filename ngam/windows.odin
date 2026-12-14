package ngam

// Restoring windows. Each window showing a session keeps a record of the
// session, its host and the window's place and size in
// <config>/windows/<pid>-<n>.json, written again whenever the window moves
// or is resized, and once more when ngam quits.
//
// With the restore_sessions setting on, ngam started with no session
// reopens the windows that were open when ngam last quit: the records of
// processes that have exited whose last write is within RESTORE_SPAN of
// the newest one. All restored windows open inside this ngam process.
//
// Closing a single window while others stay open, ending a session with
// :qa, or leaving it for the setup screen drops its window's record, so a
// restore skips that window.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import sdl "vendor:sdl3"

RESTORE_SPAN :: 10 // seconds

Window_Record :: struct {
	host:      string, // "" for this machine
	session:   string,
	x, y:      i32, // points
	w, h:      i32,
	maximized: bool,
	saved:     i64, // unix seconds of the last write
}

@(private = "file")
windows_dir :: proc() -> string {
	dir, _ := filepath.join({config_dir(context.temp_allocator), "windows"}, context.temp_allocator)
	_ = os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User})
	return dir
}

@(private = "file")
record_path :: proc(pid, win_num: int) -> string {
	p, _ := filepath.join({windows_dir(), fmt.tprintf("%d-%d.json", pid, win_num)}, context.temp_allocator)
	return p
}

// window_record_save writes this window's record, if it shows a session.
// force writes it even when nothing changed, to mark when it closed.
window_record_save :: proc(app: ^App, force := false) {
	if app.link == nil || app.session.id == "" {
		return
	}
	r := Window_Record {
		host    = app.host,
		session = app.session.id,
	}
	flags := sdl.GetWindowFlags(app.window)
	r.maximized = .MAXIMIZED in flags
	if r.maximized || .FULLSCREEN in flags {
		// Keep the size it had before, for when it is restored again.
		old := app.window_record
		r.x, r.y, r.w, r.h = old.x, old.y, old.w, old.h
	} else {
		_ = sdl.GetWindowPosition(app.window, &r.x, &r.y)
		_ = sdl.GetWindowSize(app.window, &r.w, &r.h)
	}
	old := app.window_record
	if !force && old.session == r.session && old.host == r.host && old.x == r.x && old.y == r.y &&
	   old.w == r.w && old.h == r.h && old.maximized == r.maximized {
		return
	}
	r.saved = time.to_unix_seconds(time.now())
	data, err := json.marshal(r, allocator = context.temp_allocator)
	if err != nil {
		return
	}
	_ = write_atomic(record_path(os.get_pid(), app.win_num), data)
	delete(app.window_record.host)
	delete(app.window_record.session)
	app.window_record = r
	app.window_record.host = strings.clone(r.host)
	app.window_record.session = strings.clone(r.session)
}

// window_record_drop removes this window's record: its session ended or
// the window was closed while other windows stayed open.
window_record_drop :: proc(app: ^App) {
	_ = os.remove(record_path(os.get_pid(), app.win_num))
	delete(app.window_record.host)
	delete(app.window_record.session)
	app.window_record = {}
}

// windows_restore takes the records of the windows open when ngam last
// quit and removes every record of a process that has exited. It returns
// the deduplicated list of window records to reopen in this process.
windows_restore :: proc() -> []Window_Record {
	dir := windows_dir()
	infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {
		return nil
	}
	found := make([dynamic]Window_Record, context.temp_allocator)
	newest: i64 = 0
	for fi in infos {
		name := fi.name
		if !strings.has_suffix(name, ".json") {
			continue
		}
		stem := strings.trim_suffix(name, ".json")
		// Support both "<pid>-<win_num>.json" and legacy "<pid>.json".
		pid_str := stem
		if dash := strings.index_byte(stem, '-'); dash >= 0 {
			pid_str = stem[:dash]
		}
		pid, is_num := strconv.parse_int(pid_str)
		if !is_num || pid == os.get_pid() {
			continue
		}
		if pid > 0 && posix.kill(posix.pid_t(pid), posix.Signal(0)) == .OK {
			continue // a window still open
		}
		path, _ := filepath.join({dir, name}, context.temp_allocator)
		data, rerr := os.read_entire_file(path, context.temp_allocator)
		_ = os.remove(path)
		if rerr != nil {
			continue
		}
		r: Window_Record
		if json.unmarshal(data, &r, allocator = context.temp_allocator) != nil || r.session == "" {
			continue
		}
		append(&found, r)
		newest = max(newest, r.saved)
	}
	res := make([dynamic]Window_Record, context.temp_allocator)
	for r in found {
		if r.saved < newest - RESTORE_SPAN {
			continue // closed well before the rest
		}
		// Keep each (host, session) unique.
		dup := false
		for prev in res {
			if prev.host == r.host && prev.session == r.session {
				dup = true
				break
			}
		}
		if !dup {
			append(&res, r)
		}
	}
	return res[:]
}

// window_spec is -window's argument: "x,y,w,h", with ",max" when the
// window was maximized.
window_spec :: proc(r: Window_Record) -> string {
	s := fmt.tprintf("%d,%d,%d,%d", r.x, r.y, r.w, r.h)
	return r.maximized ? strings.concatenate({s, ",max"}, context.temp_allocator) : s
}

// parse_window_spec reads -window's argument.
parse_window_spec :: proc(s: string) -> (r: Window_Record, ok: bool) {
	parts := strings.split(s, ",", context.temp_allocator)
	if len(parts) != 4 && len(parts) != 5 {
		return
	}
	v: [4]i32
	for i in 0 ..< 4 {
		n, is_num := strconv.parse_int(parts[i])
		if !is_num {
			return
		}
		v[i] = i32(n)
	}
	if len(parts) == 5 && parts[4] != "max" {
		return
	}
	r.x, r.y, r.w, r.h = v[0], v[1], v[2], v[3]
	r.maximized = len(parts) == 5
	return r, v[2] > 0 && v[3] > 0
}

// window_place puts the window where r says, before it is shown. When the
// place is off every display (say, a display was unplugged), the system
// picks the place.
window_place :: proc(app: ^App, r: Window_Record) {
	if r.w >= 200 && r.h >= 150 {
		_ = sdl.SetWindowSize(app.window, r.w, r.h)
	}
	if sdl.GetDisplayForPoint(sdl.Point{r.x + 20, r.y + 20}) != 0 {
		_ = sdl.SetWindowPosition(app.window, r.x, r.y)
	}
	app.window_record.x, app.window_record.y, app.window_record.w, app.window_record.h = r.x, r.y, r.w, r.h
}
