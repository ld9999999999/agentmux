package main

import (
	"fmt"
	"strconv"
	"strings"
)

type vtState uint8

const (
	vtGround vtState = iota
	vtEsc
	vtEscInter
	vtCSI
	vtString
)

// Tracked DEC private modes in the order they are restored on replay.
var (
	decDefaultOff = []int{
		1,    // application cursor keys
		9,    // X10 mouse reporting
		1000, // normal mouse tracking
		1001, // highlight mouse tracking
		1002, // button-event mouse tracking
		1003, // any-event mouse tracking
		1004, // focus reporting
		1005, // UTF-8 mouse encoding
		1006, // SGR mouse encoding
		1007, // alternate scroll mode
		1015, // urxvt mouse encoding
		1016, // SGR pixel mouse encoding
		2004, // bracketed paste
		2048, // in-band resize reports
	}
	decDefaultOn = []int{
		7,  // auto-wrap
		25, // visible cursor
	}
)

const maxKittyStack = 8

// termModes tracks persistent terminal modes from evicted PTY output so
// attaching clients restore bracketed paste, alternate screen, mouse, and
// extended keyboard state even after the ring rolls over.
type termModes struct {
	state           vtState
	stringBel       bool
	csiBuf          []byte
	csiOverflow     bool
	altScreen       int
	dec             map[int]bool
	appKeypad       bool
	kittyPrimary    []int
	kittyAlt        []int
	modifyOtherKeys int
}

func (m *termModes) inSequence() bool {
	return m.state != vtGround
}

func (m *termModes) feed(data []byte) {
	for _, b := range data {
		m.feedByte(b)
	}
}

func (m *termModes) feedByte(b byte) {
	switch m.state {
	case vtGround:
		if b == 0x1b {
			m.state = vtEsc
		}
	case vtEsc:
		switch {
		case b == '[':
			m.state = vtCSI
			m.csiBuf = m.csiBuf[:0]
			m.csiOverflow = false
		case b == ']':
			m.state = vtString
			m.stringBel = true
		case b == 'P' || b == '_' || b == '^' || b == 'X':
			m.state = vtString
			m.stringBel = false
		case b == 'c':
			m.reset()
			m.state = vtGround
		case b == '=':
			m.appKeypad = true
			m.state = vtGround
		case b == '>':
			m.appKeypad = false
			m.state = vtGround
		case b >= 0x20 && b <= 0x2f:
			m.state = vtEscInter
		case b == 0x1b:
			m.state = vtEsc
		default:
			m.state = vtGround
		}
	case vtEscInter:
		switch {
		case b >= 0x20 && b <= 0x2f:
		case b == 0x1b:
			m.state = vtEsc
		case b == 0x18 || b == 0x1a:
			m.state = vtGround
		case b < 0x20:
		default:
			m.state = vtGround
		}
	case vtCSI:
		switch {
		case b == 0x1b:
			m.state = vtEsc
		case b == 0x18 || b == 0x1a:
			m.state = vtGround
		case b < 0x20:
		case b >= 0x20 && b <= 0x3f:
			if len(m.csiBuf) < 128 {
				m.csiBuf = append(m.csiBuf, b)
			} else {
				m.csiOverflow = true
			}
		case b >= 0x40 && b <= 0x7e:
			if !m.csiOverflow {
				m.handleCSI(b)
			}
			m.state = vtGround
		default:
			m.state = vtGround
		}
	case vtString:
		switch {
		case b == 0x1b:
			// ESC ends string bodies in VT500, covering ST (ESC \) and recovery.
			m.state = vtEsc
		case b == 0x07 && m.stringBel:
			m.state = vtGround
		case b == 0x18 || b == 0x1a:
			m.state = vtGround
		}
	}
}

func (m *termModes) reset() {
	m.altScreen = 0
	clear(m.dec)
	m.appKeypad = false
	m.kittyPrimary = m.kittyPrimary[:0]
	m.kittyAlt = m.kittyAlt[:0]
	m.modifyOtherKeys = 0
}

func (m *termModes) softReset() {
	clear(m.dec)
	m.appKeypad = false
	m.modifyOtherKeys = 0
}

func (m *termModes) handleCSI(final byte) {
	raw := string(m.csiBuf)
	switch final {
	case 'h', 'l':
		if len(raw) < 2 || raw[0] != '?' {
			return
		}
		m.handleDECPrivate(raw[1:], final == 'h')
	case 'p':
		if raw == "!" {
			m.softReset()
		}
	case 'u':
		if len(raw) > 0 {
			m.handleKitty(raw)
		}
	case 'm':
		if len(raw) > 0 && raw[0] == '>' {
			m.handleModifyOtherKeys(raw[1:])
		}
	}
}

func (m *termModes) handleDECPrivate(params string, on bool) {
	for _, part := range strings.Split(params, ";") {
		if part == "" {
			continue
		}
		p, err := strconv.Atoi(part)
		if err != nil {
			return
		}
		switch p {
		case 47, 1047, 1049:
			if on {
				m.altScreen = p
			} else {
				m.altScreen = 0
			}
		case 66:
			m.appKeypad = on
		default:
			if isTrackedDEC(p) {
				if m.dec == nil {
					m.dec = map[int]bool{}
				}
				m.dec[p] = on
			}
		}
	}
}

func isTrackedDEC(p int) bool {
	for _, k := range decDefaultOff {
		if k == p {
			return true
		}
	}
	for _, k := range decDefaultOn {
		if k == p {
			return true
		}
	}
	return false
}

func (m *termModes) handleKitty(raw string) {
	stack := &m.kittyPrimary
	if m.altScreen != 0 {
		stack = &m.kittyAlt
	}
	prefix := raw[0]
	rest := raw[1:]
	switch prefix {
	case '>':
		flags := 0
		if rest != "" {
			v, err := strconv.Atoi(rest)
			if err != nil || v < 0 {
				return
			}
			flags = v
		}
		if len(*stack) >= maxKittyStack {
			copy(*stack, (*stack)[1:])
			(*stack)[len(*stack)-1] = flags
		} else {
			*stack = append(*stack, flags)
		}
	case '<':
		count := 1
		if rest != "" {
			v, err := strconv.Atoi(rest)
			if err != nil || v < 0 {
				return
			}
			if v > 0 {
				count = v
			}
		}
		if count >= len(*stack) {
			*stack = (*stack)[:0]
		} else {
			*stack = (*stack)[:len(*stack)-count]
		}
	case '=':
		flags, mode := 0, 1
		a, b, hasSemi := strings.Cut(rest, ";")
		if a != "" {
			v, err := strconv.Atoi(a)
			if err != nil || v < 0 {
				return
			}
			flags = v
		}
		if hasSemi && b != "" {
			v, err := strconv.Atoi(b)
			if err != nil {
				return
			}
			mode = v
		}
		cur := 0
		if len(*stack) > 0 {
			cur = (*stack)[len(*stack)-1]
		}
		switch mode {
		case 1:
			cur = flags
		case 2:
			cur |= flags
		case 3:
			cur &^= flags
		default:
			return
		}
		if len(*stack) == 0 {
			*stack = append(*stack, cur)
		} else {
			(*stack)[len(*stack)-1] = cur
		}
	}
}

func (m *termModes) handleModifyOtherKeys(rest string) {
	if rest == "" || rest == "4" {
		m.modifyOtherKeys = 0
		return
	}
	a, b, ok := strings.Cut(rest, ";")
	if !ok || a != "4" {
		return
	}
	if b == "" {
		m.modifyOtherKeys = 0
		return
	}
	v, err := strconv.Atoi(b)
	if err != nil || v < 0 {
		return
	}
	m.modifyOtherKeys = v
}

// restore returns escape sequences that reproduce all tracked active modes.
func (m *termModes) restore() []byte {
	var b strings.Builder
	for _, f := range m.kittyPrimary {
		fmt.Fprintf(&b, "\x1b[>%du", f)
	}
	if m.altScreen != 0 {
		fmt.Fprintf(&b, "\x1b[?%dh", m.altScreen)
		for _, f := range m.kittyAlt {
			fmt.Fprintf(&b, "\x1b[>%du", f)
		}
	}
	for _, p := range decDefaultOff {
		if m.dec[p] {
			fmt.Fprintf(&b, "\x1b[?%dh", p)
		}
	}
	for _, p := range decDefaultOn {
		if v, ok := m.dec[p]; ok && !v {
			fmt.Fprintf(&b, "\x1b[?%dl", p)
		}
	}
	if m.appKeypad {
		b.WriteString("\x1b=")
	}
	if m.modifyOtherKeys > 0 {
		fmt.Fprintf(&b, "\x1b[>4;%dm", m.modifyOtherKeys)
	}
	if b.Len() == 0 {
		return nil
	}
	return []byte(b.String())
}

// ptyRing keeps the tail of PTY output up to limit bytes and tracks terminal
// modes from trimmed bytes so new clients start in the right mode state.
type ptyRing struct {
	buf   []byte
	limit int
	modes termModes
}

func (r *ptyRing) append(chunk []byte) {
	r.buf = append(r.buf, chunk...)
	if len(r.buf) <= r.limit {
		return
	}
	drop := len(r.buf) - r.limit
	r.modes.feed(r.buf[:drop])
	// Advance past a split escape sequence or UTF-8 rune so replay starts cleanly.
	const maxExtra = 4096
	for extra := 0; drop < len(r.buf) && extra < maxExtra && (r.modes.inSequence() || r.buf[drop]&0xc0 == 0x80); extra++ {
		r.modes.feedByte(r.buf[drop])
		drop++
	}
	r.buf = append([]byte(nil), r.buf[drop:]...)
}

func (r *ptyRing) replay() []byte {
	prefix := r.modes.restore()
	out := make([]byte, len(prefix)+len(r.buf))
	copy(out, prefix)
	copy(out[len(prefix):], r.buf)
	return out
}
