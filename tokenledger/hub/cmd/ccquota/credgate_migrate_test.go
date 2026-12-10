package main

import (
	"bytes"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestCredgateMigrateCLI: the command's two ends, its refusals and its exit:
// a dry run writes nothing, a move then a second run is clean, a conflict
// fails the command with the report on stdout, --back runs the other way.
func TestCredgateMigrateCLI(t *testing.T) {
	dir := t.TempDir()
	hubPath, corePath := filepath.Join(dir, "hub.db"), filepath.Join(dir, "core.db")
	hub, err := store.Open(hubPath)
	if err != nil {
		t.Fatal(err)
	}
	defer hub.Close()
	if err := hub.EnsureNodes(); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	if err := hub.PutCredential(store.PoolPrincipal, "claude", "a1", []byte("sealed"), "oauth", nil, now); err != nil {
		t.Fatal(err)
	}

	for _, bad := range [][]string{
		{"--core", corePath},
		{"--hub", hubPath},
		{"--hub", hubPath, "--core", hubPath},
		{"--hub", "env:CREDGATE_MIGRATE_TEST_UNSET", "--core", corePath},
		{"--hub", hubPath, "--core", corePath, "--sample", "0"},
		{"--hub", hubPath, "--core", corePath, "extra"},
	} {
		if err := credgateMigrateTo(bad, &bytes.Buffer{}); err == nil {
			t.Fatalf("accepted %q", bad)
		}
	}

	var out bytes.Buffer
	t.Setenv("CREDGATE_MIGRATE_TEST_HUB", hubPath)
	if err := credgateMigrateTo([]string{"--hub", "env:CREDGATE_MIGRATE_TEST_HUB", "--core", corePath, "--dry-run"}, &out); err != nil {
		t.Fatalf("%v\n%s", err, out.String())
	}
	if !strings.Contains(out.String(), "(dry run): hub → core") || !strings.Contains(out.String(), "fleet_credentials                source 1 · target 0 · insert 1") {
		t.Fatalf("dry run report:\n%s", out.String())
	}
	out.Reset()
	if err := credgateMigrateTo([]string{"--hub", hubPath, "--core", corePath}, &out); err != nil {
		t.Fatalf("%v\n%s", err, out.String())
	}
	if !strings.Contains(out.String(), "check: target rows 1 · still to move 0 · sample 1/1 — ok") {
		t.Fatalf("no check:\n%s", out.String())
	}

	core, err := store.Open(corePath)
	if err != nil {
		t.Fatal(err)
	}
	defer core.Close()
	// both sides change the source once: same version, different content
	if err := hub.PutCredential(store.PoolPrincipal, "claude", "a1", []byte("hub"), "oauth", nil, now.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	if err := core.PutCredential(store.PoolPrincipal, "claude", "a1", []byte("core"), "oauth", nil, now.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	out.Reset()
	err = credgateMigrateTo([]string{"--hub", hubPath, "--core", corePath, "--back"}, &out)
	if err == nil || !strings.Contains(err.Error(), "fleet_credentials") {
		t.Fatalf("a conflict passed: %v", err)
	}
	if !strings.Contains(out.String(), "core → hub") || !strings.Contains(out.String(), "conflict pool/claude/a1") {
		t.Fatalf("conflict report:\n%s", out.String())
	}
}

func TestMoveEndName(t *testing.T) {
	for in, want := range map[string]string{
		"/var/lib/hub.db": "/var/lib/hub.db",
		"postgres://u:secret@db.internal:5432/core?sslmode=require": "postgres://…@db.internal:5432/core",
	} {
		if got := moveEndName(in); got != want {
			t.Fatalf("%q → %q, want %q", in, got, want)
		}
	}
}
