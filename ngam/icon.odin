package ngam

// ngam's icon, drawn in code so its corners stay clear of a background:
// two upright rounded panels side by side, aqua on the left (the editor)
// and a pale blue on the right (the agent), with a darker band falling
// from the editor's top right corner across the agent's panel. On macOS
// the window icon is also the Dock's.

import "core:math"
import sdl "vendor:sdl3"

@(private = "file")
ICON_SIZE :: 512

@(private = "file")
ICON_LEFT :: [3]u8{0x21, 0xb6, 0xdc} // aqua blue

@(private = "file")
ICON_RIGHT :: [3]u8{0xb3, 0xe6, 0xf3} // a pale blue

@(private = "file")
ICON_BAND :: [3]u8{0x1a, 0x8e, 0xbd} // a deeper blue

// set_app_icon gives the window (and on macOS the app) ngam's icon.
set_app_icon :: proc(window: ^sdl.Window) {
	s := sdl.CreateSurface(ICON_SIZE, ICON_SIZE, .RGBA32)
	if s == nil {
		return
	}
	defer sdl.DestroySurface(s)
	px := ([^]u8)(s.pixels)
	// The shapes are laid out on a 1024 square, as the design was drawn.
	k: f32 = ICON_SIZE / 1024.0
	r: f32 = 20 * k
	left := [4]f32{195 * k, 177 * k, 525 * k, 826 * k}
	right := [4]f32{546 * k, 177 * k, 876 * k, 826 * k}
	// The band's top edge falls 1.395 for each step right, through
	// (600, 298), and the band is 127 tall.
	slope: f32 = 1.395
	top0: f32 = (298 - 600 * slope) * k
	thick: f32 = 127 * k
	across := 1 / math.sqrt(1 + slope * slope) // turns a height into a distance
	for y in 0 ..< ICON_SIZE {
		row := px[int(s.pitch) * y:]
		for x in 0 ..< ICON_SIZE {
			p := [2]f32{f32(x) + 0.5, f32(y) + 0.5}
			color := ICON_LEFT
			a := coverage(p, left, r)
			if b := coverage(p, right, r); b > 0 {
				color, a = ICON_RIGHT, b
			}
			// The band covers the gap and the right panel, from the left
			// panel's edge on.
			if p.x >= left[2] && p.x <= right[2] {
				below := (p.y - (top0 + slope * p.x)) * across
				band := clamp(0.5 + below, 0, 1) * clamp(0.5 + thick * across - below, 0, 1)
				if p.x < right[0] {
					band *= clamp(p.y - left[1], 0, 1) * clamp(left[3] - p.y, 0, 1)
				} else {
					band *= coverage(p, right, r)
				}
				if band > 0 {
					color = mix_rgb(color, ICON_BAND, a > 0 ? band : 1)
					a = max(a, band)
				}
			}
			o := row[x * 4:]
			o[0], o[1], o[2], o[3] = color.r, color.g, color.b, u8(a * 255)
		}
	}
	_ = sdl.SetWindowIcon(window, s)
}

// mix_rgb is a colour t of the way from a to b.
@(private = "file")
mix_rgb :: proc(a, b: [3]u8, t: f32) -> [3]u8 {
	m :: proc(x, y: u8, t: f32) -> u8 {return u8(f32(x) + (f32(y) - f32(x)) * t + 0.5)}
	return {m(a.r, b.r, t), m(a.g, b.g, t), m(a.b, b.b, t)}
}

// coverage is how much of the pixel at p a rounded rectangle (x0, y0, x1,
// y1, corner radius r) covers, from 0 to 1, for smooth edges.
@(private = "file")
coverage :: proc(p: [2]f32, rect: [4]f32, r: f32) -> f32 {
	c := [2]f32{(rect[0] + rect[2]) / 2, (rect[1] + rect[3]) / 2}
	half := [2]f32{(rect[2] - rect[0]) / 2 - r, (rect[3] - rect[1]) / 2 - r}
	q := [2]f32{abs(p.x - c.x) - half.x, abs(p.y - c.y) - half.y}
	outside := math.sqrt(max(q.x, 0) * max(q.x, 0) + max(q.y, 0) * max(q.y, 0))
	d := outside + min(max(q.x, q.y), 0) - r // signed distance to the edge
	return clamp(0.5 - d, 0, 1)
}
