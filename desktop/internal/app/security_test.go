package app

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/dokar/desktop/internal/dokar"
)

func TestEnsureEmbeddedTerminalRejectsInvalidContainerID(t *testing.T) {
	dir := t.TempDir()
	fakeBin := filepath.Join(dir, "dokar")
	if err := os.WriteFile(fakeBin, []byte("#!/bin/sh\nexit 0\n"), 0o755); err != nil {
		t.Fatal(err)
	}

	a := New(dokar.EnvPaths{DokarHome: dir, Home: dir})
	defer a.Stop()
	a.client.SetBinary(fakeBin)

	badIDs := []string{
		"",
		"-u",
		"--workdir=/tmp",
		"  -flag",
		"abc\ndef",
		"abc\rdef",
		"abc\x00def",
	}
	for _, badID := range badIDs {
		a.ensureEmbeddedTerminal(dokar.ContainerRecord{
			ID:     badID,
			Name:   "test",
			Status: "running",
			PID:    os.Getpid(),
		})
		if a.termStarting {
			t.Fatalf("ensureEmbeddedTerminal(%q) must not start terminal", badID)
		}
		if a.term != nil {
			t.Fatalf("ensureEmbeddedTerminal(%q) unexpectedly created terminal", badID)
		}
		if a.termErr == "" || !strings.Contains(strings.ToLower(a.termErr), "container id") {
			t.Fatalf("ensureEmbeddedTerminal(%q) expected container ID validation error, got %q", badID, a.termErr)
		}
	}
}
