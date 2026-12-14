package main

import (
	"bytes"
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestEnsureAgyPlugin(t *testing.T) {
	homeDir := t.TempDir()
	t.Setenv("HOME", homeDir)

	if err := ensureAgyPlugin(); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(homeDir, ".gemini", "config", "plugins", "agentmux")

	var manifest map[string]any
	pb, err := os.ReadFile(filepath.Join(dir, "plugin.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(pb, &manifest); err != nil || manifest["name"] != "agentmux" {
		t.Fatalf("bad plugin.json: %q err=%v", pb, err)
	}

	var hooks map[string]struct {
		PreInvocation []struct {
			Type    string `json:"type"`
			Command string `json:"command"`
			Timeout int    `json:"timeout"`
		} `json:"PreInvocation"`
	}
	hb, err := os.ReadFile(filepath.Join(dir, "hooks.json"))
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(hb, &hooks); err != nil {
		t.Fatalf("bad hooks.json: %q err=%v", hb, err)
	}
	h := hooks["agentmux-editor-context"].PreInvocation
	if len(h) != 1 || h[0].Type != "command" || !strings.Contains(h[0].Command, "agentmux agy-hook") {
		t.Fatalf("unexpected PreInvocation hook: %+v", hooks)
	}

	// Idempotent second call leaves mtime untouched.
	st1, err := os.Stat(filepath.Join(dir, "hooks.json"))
	if err != nil {
		t.Fatal(err)
	}
	time.Sleep(10 * time.Millisecond)
	if err := ensureAgyPlugin(); err != nil {
		t.Fatal(err)
	}
	st2, err := os.Stat(filepath.Join(dir, "hooks.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !st1.ModTime().Equal(st2.ModTime()) {
		t.Fatalf("ensureAgyPlugin rewrote unchanged hooks.json")
	}
}

func TestFormatEditorContext(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		want string
	}{
		{
			name: "empty",
			raw:  "",
			want: "",
		},
		{
			name: "cursor only",
			raw:  `{"filePath":"/work/a.go","text":"","selection":{"start":{"line":9,"character":4},"end":{"line":9,"character":4},"isEmpty":true}}`,
			want: "Currently open in Neovim: /work/a.go (line 10).",
		},
		{
			name: "whole line selection uses exclusive next-line col 0",
			raw:  `{"filePath":"/work/a.go","text":"foo\nbar","selection":{"start":{"line":4,"character":0},"end":{"line":6,"character":0},"isEmpty":false}}`,
			want: "Currently open in Neovim: /work/a.go (lines 5-6 selected):\nfoo\nbar",
		},
		{
			name: "single whole line selection",
			raw:  `{"filePath":"/work/a.go","text":"foo","selection":{"start":{"line":4,"character":0},"end":{"line":5,"character":0},"isEmpty":false}}`,
			want: "Currently open in Neovim: /work/a.go (line 5 selected):\nfoo",
		},
		{
			name: "character selection across lines",
			raw:  `{"filePath":"/work/a.go","text":"a\nb","selection":{"start":{"line":1,"character":2},"end":{"line":2,"character":5},"isEmpty":false}}`,
			want: "Currently open in Neovim: /work/a.go (lines 2-3 selected):\na\nb",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := formatEditorContext(json.RawMessage(tc.raw)); got != tc.want {
				t.Fatalf("got %q, want %q", got, tc.want)
			}
		})
	}

	// Huge selections are truncated.
	big := strings.Repeat("x", agyMaxSelectionBytes+100)
	b, _ := json.Marshal(map[string]any{
		"filePath": "/work/big.go",
		"text":     big,
		"selection": map[string]any{
			"start":   map[string]int{"line": 0, "character": 0},
			"end":     map[string]int{"line": 100, "character": 0},
			"isEmpty": false,
		},
	})
	got := formatEditorContext(b)
	if !strings.HasSuffix(got, "\n...(truncated)") {
		t.Fatalf("expected truncation suffix, got len=%d", len(got))
	}
}

func TestAgyIDEAndHookEndToEnd(t *testing.T) {
	t.Setenv("AGENTMUX_HOME", t.TempDir())
	t.Setenv("HOME", t.TempDir())
	if err := ensureSocketDir(); err != nil {
		t.Fatal(err)
	}
	s, err := createSession("agy", t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	ide, err := startIDE(s, "agy")
	if err != nil {
		t.Fatal(err)
	}
	defer ide.close()

	sock := s.Sock("holder")
	_ = os.Remove(sock)
	ln, err := net.Listen("unix", sock)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		ln.Close()
		os.Remove(sock)
	}()
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				typ, payload, err := readFrame(c)
				if err != nil || typ != frameHello {
					return
				}
				switch string(payload) {
				case "editor":
					ide.serveEditor(c)
				case "agy-context":
					ide.serveAgyContext(c)
				}
			}(conn)
		}
	}()

	runHook := func(sessionEnv string, input string) agyHookOutput {
		t.Helper()
		t.Setenv("AGENTMUX_SESSION", sessionEnv)
		var out bytes.Buffer
		if err := cmdAgyHook(strings.NewReader(input), &out); err != nil {
			t.Fatalf("cmdAgyHook: %v", err)
		}
		var res agyHookOutput
		if err := json.Unmarshal(out.Bytes(), &res); err != nil {
			t.Fatalf("invalid hook JSON %q: %v", out.String(), err)
		}
		return res
	}

	// Outside agentmux: immediate no-op.
	if res := runHook("", `{"conversationId":"c1","invocationNum":0}`); len(res.InjectSteps) != 0 {
		t.Fatalf("outside session injected %+v", res)
	}

	// Connect fake nvim editor.
	ed, err := holderLink(s, "editor")
	if err != nil {
		t.Fatal(err)
	}
	typ, payload, err := readFrame(ed)
	if err != nil || typ != frameEditor {
		t.Fatalf("initial ide message: typ=%q err=%v", typ, err)
	}
	var status editorMsg
	if err := json.Unmarshal(payload, &status); err != nil {
		t.Fatal(err)
	}
	if status.Type != "ide" || status.Connected == nil || !*status.Connected || status.Mentions || status.IDE != "agy" {
		t.Fatalf("unexpected initial ide status: %+v", status)
	}

	sendSel := func(raw string) {
		b, _ := json.Marshal(editorMsg{Type: "selection", Params: json.RawMessage(raw)})
		if err := writeFrame(ed, frameEditor, b); err != nil {
			t.Fatal(err)
		}
		time.Sleep(30 * time.Millisecond)
	}

	sendSel(`{"filePath":"/work/proj/main.go","text":"","selection":{"start":{"line":41,"character":0},"end":{"line":41,"character":0},"isEmpty":true}}`)

	// Mid-turn invocation (>0) is skipped.
	if res := runHook(s.ID, `{"conversationId":"c1","invocationNum":1}`); len(res.InjectSteps) != 0 {
		t.Fatalf("invocationNum=1 injected %+v", res)
	}

	// Start of turn 1 injects open file.
	res := runHook(s.ID, `{"conversationId":"c1","invocationNum":0}`)
	if len(res.InjectSteps) != 1 || res.InjectSteps[0].SystemMessage == nil ||
		res.InjectSteps[0].SystemMessage.SystemMessage != "Currently open in Neovim: /work/proj/main.go (line 42)." {
		t.Fatalf("turn 1: got %+v", res)
	}

	// Unchanged state on turn 2 is debounced.
	if res := runHook(s.ID, `{"conversationId":"c1","invocationNum":0}`); len(res.InjectSteps) != 0 {
		t.Fatalf("unchanged turn 2 injected %+v", res)
	}

	// A different conversation still receives the current editor context.
	res = runHook(s.ID, `{"conversationId":"c2","invocationNum":0}`)
	if len(res.InjectSteps) != 1 || res.InjectSteps[0].SystemMessage.SystemMessage != "Currently open in Neovim: /work/proj/main.go (line 42)." {
		t.Fatalf("conv c2: got %+v", res)
	}

	// Visual selection triggers a new injection.
	sendSel(`{"filePath":"/work/proj/main.go","text":"fmt.Println(x)","selection":{"start":{"line":41,"character":0},"end":{"line":42,"character":0},"isEmpty":false}}`)
	res = runHook(s.ID, `{"conversationId":"c1","invocationNum":0}`)
	wantSel := "Currently open in Neovim: /work/proj/main.go (line 42 selected):\nfmt.Println(x)"
	if len(res.InjectSteps) != 1 || res.InjectSteps[0].SystemMessage.SystemMessage != wantSel {
		t.Fatalf("selection turn: got %+v, want %q", res, wantSel)
	}

	// Closing the editor informs agy once, then stays quiet.
	ed.Close()
	time.Sleep(30 * time.Millisecond)
	res = runHook(s.ID, `{"conversationId":"c1","invocationNum":0}`)
	if len(res.InjectSteps) != 1 || res.InjectSteps[0].SystemMessage.SystemMessage != "No file is currently open in Neovim." {
		t.Fatalf("after editor close: got %+v", res)
	}
	if res := runHook(s.ID, `{"conversationId":"c1","invocationNum":0}`); len(res.InjectSteps) != 0 {
		t.Fatalf("second turn after editor close injected %+v", res)
	}
}
