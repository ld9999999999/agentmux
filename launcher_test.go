package main

import (
	"encoding/json"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// guiAgentHome makes a home whose agents.json has a "gui" agent.
func guiAgentHome(t *testing.T) {
	t.Helper()
	h := t.TempDir()
	t.Setenv("AGENTMUX_HOME", h)
	cfg := `{"desk": {"start": ["/bin/sh"], "gui": true}}`
	if err := os.WriteFile(filepath.Join(h, "agents.json"), []byte(cfg), 0o600); err != nil {
		t.Fatal(err)
	}
}

// startTestLauncher serves the launcher socket with spawn in place of
// starting a real holder.
func startTestLauncher(t *testing.T, spawn func(*Session) error) {
	t.Helper()
	if err := ensureSocketDir(); err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("unix", launcherSock())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close(); os.Remove(launcherSock()) })
	go serveLauncher(ln, spawn)
}

func TestGUIAgentStartsThroughTheLauncher(t *testing.T) {
	guiAgentHome(t)
	s, err := createSession("desk", t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	spawned := make(chan string, 1)
	startTestLauncher(t, func(got *Session) error {
		spawned <- got.ID
		newFakeHolder(t, got) // the holder's socket appears, as a real one would
		return nil
	})
	if err := ensureHolder(s); err != nil {
		t.Fatal(err)
	}
	select {
	case id := <-spawned:
		if id != s.ID {
			t.Fatalf("launcher started %s, want %s", id, s.ID)
		}
	case <-time.After(time.Second):
		t.Fatal("the launcher was not asked")
	}
}

func TestGUIAgentNeedsALauncher(t *testing.T) {
	guiAgentHome(t)
	s, err := createSession("desk", t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	err = ensureHolder(s)
	if err == nil || !strings.Contains(err.Error(), "agentmux launcher") {
		t.Fatalf("ensureHolder without a launcher: %v", err)
	}
}

func TestLauncherReportsSpawnFailure(t *testing.T) {
	guiAgentHome(t)
	s, err := createSession("desk", t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	startTestLauncher(t, func(*Session) error { return os.ErrPermission })
	err = ensureHolder(s)
	if err == nil || !strings.Contains(err.Error(), "permission denied") {
		t.Fatalf("ensureHolder: %v", err)
	}
}

func TestLauncherRefusesBadRequests(t *testing.T) {
	guiAgentHome(t)
	called := false
	startTestLauncher(t, func(*Session) error { called = true; return nil })
	ask := func(req string) launchReply {
		t.Helper()
		conn, err := net.Dial("unix", launcherSock())
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		if _, err := conn.Write([]byte(req + "\n")); err != nil {
			t.Fatal(err)
		}
		var r launchReply
		if err := json.NewDecoder(conn).Decode(&r); err != nil {
			t.Fatal(err)
		}
		return r
	}
	for _, req := range []string{
		`{"spawn": "../../etc"}`,
		`{"spawn": "deadbeef"}`, // well formed, but no such session
		`{"spawn": "DEADBEEF"}`,
		`not json`,
	} {
		if r := ask(req); r.OK || r.Error == "" {
			t.Errorf("%s: got %+v, want an error", req, r)
		}
	}
	if called {
		t.Fatal("a bad request reached spawn")
	}
}

// Each home has its own launcher socket.
func TestLauncherSockDependsOnHome(t *testing.T) {
	t.Setenv("AGENTMUX_HOME", "/a")
	a := launcherSock()
	t.Setenv("AGENTMUX_HOME", "/b")
	if a == launcherSock() {
		t.Fatal("two homes share a launcher socket")
	}
}
