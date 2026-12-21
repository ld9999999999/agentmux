package main

import (
	"bytes"
	"strings"
	"testing"
)

func TestPtyRingPreservesAgyStartupModesAfterRollover(t *testing.T) {
	r := ptyRing{limit: 64}
	// Exact sequence emitted by agy on startup before drawing the screen.
	startup := "\x1b]7501;?\x07\x1b]11;?\x07\x1b[>4m\x1b[?1049h\x1b[?25l\x1b[?5W\x1b[?2004h\x1b[>4;2m\x1b[>5u\x1b[?u"
	r.append([]byte(startup))
	r.append([]byte(strings.Repeat("x", 200)))

	got := string(r.replay())
	for _, want := range []string{
		"\x1b[?1049h",
		"\x1b[>5u",
		"\x1b[?2004h",
		"\x1b[?25l",
		"\x1b[>4;2m",
	} {
		if !strings.Contains(got, want) {
			t.Errorf("replay missing %q; got %q", want, got)
		}
	}
	// Alternate screen must precede its kitty keyboard flags so the flags land on the alternate stack.
	if strings.Index(got, "\x1b[?1049h") > strings.Index(got, "\x1b[>5u") {
		t.Errorf("alt screen must be restored before alt kitty stack; got %q", got)
	}
	if !strings.HasSuffix(got, strings.Repeat("x", 64)) {
		t.Errorf("replay tail mismatch; got %q", got)
	}
}

func TestPtyRingNoPrefixBeforeRollover(t *testing.T) {
	r := ptyRing{limit: 256}
	in := []byte("\x1b[?2004hhello")
	r.append(in)
	if got := r.replay(); !bytes.Equal(got, in) {
		t.Fatalf("replay before rollover = %q, want %q", got, in)
	}
}

func TestPtyRingSplitEscapeAndUTF8AtBoundary(t *testing.T) {
	// Place ESC[?2004h so the raw cut at len-limit lands right between "?200" and "4h".
	r := ptyRing{limit: 10}
	r.append([]byte("aaaa\x1b[?2004h12345678"))
	got := string(r.replay())
	if got != "\x1b[?2004h12345678" {
		t.Fatalf("replay = %q, want %q", got, "\x1b[?2004h12345678")
	}

	// Place a 3-byte UTF-8 rune ("─" = E2 94 80) across the cut boundary.
	r2 := ptyRing{limit: 5}
	r2.append([]byte("abc─defg"))
	got2 := string(r2.replay())
	if got2 != "defg" {
		t.Fatalf("split UTF-8 rune left continuation bytes: %q", got2)
	}
}

func TestTermModesToggleCombinedAndResets(t *testing.T) {
	var m termModes
	// Combined DEC private modes enable mouse tracking, SGR mouse, and bracketed paste.
	m.feed([]byte("\x1b[?1000;1006;2004h"))
	if got := string(m.restore()); got != "\x1b[?1000h\x1b[?1006h\x1b[?2004h" {
		t.Fatalf("combined enable = %q", got)
	}

	// Disabling bracketed paste removes it from restore.
	m.feed([]byte("\x1b[?2004l"))
	if got := string(m.restore()); got != "\x1b[?1000h\x1b[?1006h" {
		t.Fatalf("after disable 2004 = %q", got)
	}

	// Default-on modes (auto-wrap, cursor visible) restore only when disabled.
	m.feed([]byte("\x1b[?25l\x1b[?7l"))
	if got := string(m.restore()); !strings.Contains(got, "\x1b[?7l\x1b[?25l") {
		t.Fatalf("default-on disabled modes missing: %q", got)
	}
	m.feed([]byte("\x1b[?25h\x1b[?7h"))
	if got := string(m.restore()); strings.Contains(got, "?25l") || strings.Contains(got, "?7l") {
		t.Fatalf("re-enabled default-on modes still restored: %q", got)
	}

	// Soft reset clears DEC modes and modifyOtherKeys while keeping alternate screen.
	m.feed([]byte("\x1b[?1049h\x1b[?2004h\x1b[>4;2m\x1b[!p"))
	if got := string(m.restore()); got != "\x1b[?1049h" {
		t.Fatalf("after soft reset = %q, want alt screen only", got)
	}

	// Full reset clears everything including alternate screen and kitty stacks.
	m.feed([]byte("\x1b[>5u\x1b[?2004h\x1bc"))
	if got := m.restore(); len(got) != 0 {
		t.Fatalf("after full reset = %q, want empty", got)
	}
}

func TestTermModesIgnoresOscAndDcsBodies(t *testing.T) {
	var m termModes
	// OSC ended with BEL and OSC/DCS ended with ST must ignore interior sequences.
	m.feed([]byte("\x1b]0;title [?2004h\x07\x1b]52;c;abc\x1b\\\x1bP+q\x1b\\"))
	if got := m.restore(); len(got) != 0 {
		t.Fatalf("osc/dcs body polluted modes: %q", got)
	}
	// Real sequence immediately after ST still applies.
	m.feed([]byte("\x1b]0;hi\x1b\\\x1b[?2004h"))
	if got := string(m.restore()); got != "\x1b[?2004h" {
		t.Fatalf("after OSC+ST = %q, want bracketed paste", got)
	}
}

func TestTermModesKittyStackPerScreen(t *testing.T) {
	var m termModes
	m.feed([]byte("\x1b[>1u\x1b[?1049h\x1b[>5u\x1b[=3;2u"))
	// Alt top should be 5 | 3 = 7, primary should remain 1.
	if got := string(m.restore()); got != "\x1b[>1u\x1b[?1049h\x1b[>7u" {
		t.Fatalf("kitty stacks = %q", got)
	}
	// Popping on alt screen leaves primary intact after leaving alt screen.
	m.feed([]byte("\x1b[<1u\x1b[?1049l"))
	if got := string(m.restore()); got != "\x1b[>1u" {
		t.Fatalf("after alt pop and leave = %q, want primary stack", got)
	}
}
