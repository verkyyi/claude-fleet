package main

import (
	"bytes"
	"net/http"
	"net/http/httptest"
	"os"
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

// TestCredgateMigrateBackGuards (review H3): --back writes a hub's database
// only with --yes and --hub-stopped, refuses while the hub answers, and two
// spellings of one database are refused as one.
func TestCredgateMigrateBackGuards(t *testing.T) {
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
	if err := credgateMigrateTo([]string{"--hub", hubPath, "--core", corePath}, &bytes.Buffer{}); err != nil {
		t.Fatal(err)
	}
	core, err := store.Open(corePath)
	if err != nil {
		t.Fatal(err)
	}
	defer core.Close()
	if err := core.PutCredential(store.PoolPrincipal, "claude", "remote", []byte("x"), "oauth", nil, time.Now()); err != nil {
		t.Fatal(err)
	}
	count := func() int {
		cs, err := hub.Credentials(store.PoolPrincipal)
		if err != nil {
			t.Fatal(err)
		}
		return len(cs)
	}
	var out bytes.Buffer
	if err := credgateMigrateTo([]string{"--back", "--hub", hubPath, "--core", corePath}, &out); err != nil || count() != 0 ||
		!strings.Contains(out.String(), "a dry run — add --yes --hub-stopped") {
		t.Fatalf("--back without --yes wrote (or failed): %v %d\n%s", err, count(), out.String())
	}
	if err := credgateMigrateTo([]string{"--back", "--yes", "--hub", hubPath, "--core", corePath}, &bytes.Buffer{}); err == nil ||
		!strings.Contains(err.Error(), "--hub-stopped") {
		t.Fatalf("--yes without --hub-stopped: %v", err)
	}
	live := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.Write([]byte(`{"status":"ok"}`)) }))
	defer live.Close()
	if err := credgateMigrateTo([]string{"--back", "--yes", "--hub-stopped", "--hub-url", live.URL, "--hub", hubPath, "--core", corePath},
		&bytes.Buffer{}); err == nil || !strings.Contains(err.Error(), "a hub answers") || count() != 0 {
		t.Fatalf("a live hub: %v", err)
	}
	link := filepath.Join(t.TempDir(), "same.db")
	if err := os.Symlink(hubPath, link); err != nil {
		t.Fatal(err)
	}
	if err := credgateMigrateTo([]string{"--hub", hubPath, "--core", link}, &bytes.Buffer{}); err == nil ||
		!strings.Contains(err.Error(), "same database") {
		t.Fatalf("one database by two names: %v", err)
	}
	if err := credgateMigrateTo([]string{"--hub-stopped", "--hub", hubPath, "--core", corePath}, &bytes.Buffer{}); err == nil {
		t.Fatal("--hub-stopped without --back")
	}
	// hub → core into a core that already holds sources: only with --yes
	if err := credgateMigrateTo([]string{"--hub", hubPath, "--core", corePath}, &bytes.Buffer{}); err == nil ||
		!strings.Contains(err.Error(), "already holds 1 source") {
		t.Fatalf("a core in use written without --yes: %v", err)
	}
	if err := credgateMigrateTo([]string{"--hub", hubPath, "--core", corePath, "--dry-run"}, &bytes.Buffer{}); err != nil {
		t.Fatalf("a dry run needs no --yes: %v", err)
	}
	// hub → core with the two swapped: the target holds a hub's rows
	if err := hub.EnrollKind("ep-1", "m1", "hash-1", "agent"); err != nil {
		t.Fatal(err)
	}
	if err := credgateMigrateTo([]string{"--hub", corePath, "--core", hubPath, "--yes"}, &bytes.Buffer{}); err == nil ||
		!strings.Contains(err.Error(), "hub's database") {
		t.Fatalf("swapped: %v", err)
	}
	if err := credgateMigrateTo([]string{"--back", "--yes", "--hub-stopped", "--source-live", "--hub", hubPath, "--core", corePath},
		&bytes.Buffer{}); err == nil || !strings.Contains(err.Error(), "--source-live") {
		t.Fatalf("--source-live with --back --yes: %v", err)
	}
	// /healthz: an ingress's 503 is no hub; no answer at all cannot tell
	front := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusServiceUnavailable) }))
	defer front.Close()
	if err := hubProbe(front.URL, false, &bytes.Buffer{}); err != nil {
		t.Fatalf("an ingress's 503 refused: %v", err)
	}
	gone := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	goneURL := gone.URL
	gone.Close()
	if err := credgateMigrateTo([]string{"--back", "--yes", "--hub-stopped", "--hub-url", goneURL, "--hub", hubPath, "--core", corePath},
		&bytes.Buffer{}); err == nil || !strings.Contains(err.Error(), "did not answer") || count() != 0 {
		t.Fatalf("no answer taken as stopped: %v", err)
	}
	if err := hubProbe(goneURL, true, &bytes.Buffer{}); err != nil {
		t.Fatalf("--hub-unsure-ok: %v", err)
	}
	out.Reset()
	if err := credgateMigrateTo([]string{"--back", "--yes", "--hub-stopped", "--hub", hubPath, "--core", corePath}, &out); err != nil || count() != 1 {
		t.Fatalf("--back --yes --hub-stopped: %v %d\n%s", err, count(), out.String())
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
