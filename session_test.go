package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"
	"time"
)

// startSleep runs a process that has nothing to do with agentmux. It gets its
// own process group, because agentmux kills agents by group: a bug that kills
// this one must fail the test, not kill the test run.
func startSleep(t *testing.T) int {
	t.Helper()
	cmd := exec.Command("sleep", "60")
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait() })
	return cmd.Process.Pid
}

func TestReadPid(t *testing.T) {
	pid := startSleep(t)
	if _, _, err := procStart(pid); err != nil {
		t.Skip(err)
	}
	path := filepath.Join(t.TempDir(), "x.pid")
	if err := writePid(path, pid); err != nil {
		t.Fatal(err)
	}
	// The clock being set must not matter when the file has an id.
	old := time.Now().Add(-24 * time.Hour)
	if err := os.Chtimes(path, old, old); err != nil {
		t.Fatal(err)
	}
	if got := readPid(path); got != pid {
		t.Errorf("readPid of a running process = %d, want %d", got, pid)
	}

	for _, c := range []struct {
		name, text string
		age        time.Duration
		want       int
	}{
		{"reused pid", fmt.Sprintf("%d\nsome-other-process\n", pid), 0, 0},
		{"no id, written after the process started", fmt.Sprintf("%d\n", pid), 0, pid},
		{"no id, written before the process started", fmt.Sprintf("%d\n", pid), time.Hour, 0},
		{"empty", "", 0, 0},
		{"not a pid", "x\n", 0, 0},
	} {
		if err := os.WriteFile(path, []byte(c.text), 0o600); err != nil {
			t.Fatal(err)
		}
		at := time.Now().Add(-c.age)
		if err := os.Chtimes(path, at, at); err != nil {
			t.Fatal(err)
		}
		if got := readPid(path); got != c.want {
			t.Errorf("%s: readPid = %d, want %d", c.name, got, c.want)
		}
	}
}

// A pid file left by a crash, whose pid now belongs to another program, does
// not make the editor look open, and deleting the session leaves that
// program alone.
func TestReusedEditorPid(t *testing.T) {
	t.Setenv("AGENTMUX_HOME", t.TempDir())
	pid := startSleep(t)
	if _, _, err := procStart(pid); err != nil {
		t.Skip(err)
	}
	s, err := createSession("shell", t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	old := time.Now().Add(-time.Hour)
	for _, f := range []string{"nvim.pid", "nvim-gui.pid", "serve-gui.pid", "agent.pid"} {
		if err := os.WriteFile(s.Path(f), []byte(fmt.Sprintf("%d\n", pid)), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(s.Path(f), old, old); err != nil {
			t.Fatal(err)
		}
	}
	if ui := editorUI(s); ui != "" {
		t.Errorf("editorUI = %q, want it closed", ui)
	}
	// The plugin of an editor that starts now must not see the other as open.
	if _, err := editorCmd(s, "nvim", handoffPath(), uiGUI); err != nil {
		t.Fatal(err)
	}
	if fileExists(s.Path("nvim.pid")) {
		t.Error("editorCmd left the terminal editor's stale pid file")
	}
	takeOverGUI(s)
	if err := deleteSession(s, true); err != nil {
		t.Fatal(err)
	}
	// A killed child stays as a zombie, so ask whether it has exited.
	if got, err := syscall.Wait4(pid, nil, syscall.WNOHANG, nil); got != 0 || err != nil {
		t.Errorf("the unrelated process was killed (wait4: %d, %v)", got, err)
	}
}
