package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestReadConfigUsesAgentmuxHome(t *testing.T) {
	dir := t.TempDir()
	t.Setenv("AGENTMUX_HOME", dir)

	if cfg := readConfig(); len(cfg) != 0 {
		t.Fatalf("expected empty config when file missing, got %v", cfg)
	}

	confPath := filepath.Join(dir, "agentmux.conf")
	if err := os.WriteFile(confPath, []byte("agent = codex\n"), 0o644); err != nil {
		t.Fatalf("write config: %v", err)
	}

	cfg := readConfig()
	if cfg["agent"] != "codex" {
		t.Fatalf("expected agent=codex, got %q", cfg["agent"])
	}
}
