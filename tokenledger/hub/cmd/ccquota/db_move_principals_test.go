package main

import (
	"bytes"
	"context"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// TestDBMovePrincipalsCLI: a dry run unless --yes, the refusals of the command
// line, and a move whose second run finds nothing (the cases themselves are
// store's TestHubMove*).
func TestDBMovePrincipalsCLI(t *testing.T) {
	dir := t.TempDir()
	srcPath, dstPath := filepath.Join(dir, "a.db"), filepath.Join(dir, "b.db")
	now := time.Now()
	for _, p := range []string{srcPath, dstPath} {
		st, err := store.Open(p)
		if err != nil {
			t.Fatal(err)
		}
		if err := st.EnsureNodes(); err != nil {
			t.Fatal(err)
		}
		// the tool creates no people: the person is a hub user on both hubs
		if err := st.UpsertHubUser(store.HubUser{PrincipalID: "gh:1", Login: "alice", Role: "user"}); err != nil {
			t.Fatal(err)
		}
		if p == srcPath {
			for _, tok := range []string{"x1", "x2"} {
				if _, err := st.CreateFleetTask(store.FleetTask{Owner: "gh:1", Title: "t " + tok}, tok, now); err != nil {
					t.Fatal(err)
				}
			}
		}
		st.Close()
	}
	ctx := context.Background()
	for _, bad := range [][]string{
		{"--from", srcPath, "--to", dstPath},
		{"--from", srcPath, "--to", dstPath, "--principal", "gh:1"},                                     // no --machines
		{"--from", srcPath, "--to", dstPath, "--principal", "operator", "--machines", "mac-a", "--yes"}, // not a person
		{"--from", srcPath, "--to", srcPath, "--principal", "gh:1"},
		{"--from", srcPath, "--principal", "gh:1"},
		{"--from", srcPath, "--to", dstPath, "--principal", "gh:1", "--machines", "mac-a", "--usage-since", "yesterday"},
		{"--from", srcPath, "--to", dstPath, "--principal", "gh:1", "--machines", "mac-a", "--map-endpoint", "a"},
		{"--from", srcPath, "--to", dstPath, "--principal", "gh:1", "--machines", "mac-a", "--schedule-limits", `{"gh:1":{"tasks":0}}`},
		{"--from", srcPath, "--to", dstPath, "--principal", "gh:1", "--machines", "mac-a", "extra"},
	} {
		if err := dbMovePrincipals(ctx, bad, &bytes.Buffer{}); err == nil {
			t.Fatalf("accepted %q", bad)
		}
	}
	count := func() int {
		st, err := store.Open(dstPath)
		if err != nil {
			t.Fatal(err)
		}
		defer st.Close()
		ts, err := st.FleetTasksFor("gh:1", 100)
		if err != nil {
			t.Fatal(err)
		}
		return len(ts)
	}
	var out bytes.Buffer
	if err := dbMovePrincipals(ctx, []string{"--from", srcPath, "--to", dstPath, "--principal", "gh:1", "--machines", "mac-a"}, &out); err != nil {
		t.Fatalf("%v\n%s", err, out.String())
	}
	if !strings.Contains(out.String(), "dry run — add --yes") || count() != 0 {
		t.Fatalf("a run without --yes wrote:\n%s", out.String())
	}
	out.Reset()
	if err := runDBTo([]string{"move-principals", "--from", srcPath, "--to", dstPath, "--principal", "gh:1", "--machines", "mac-a", "--yes"}, &out); err != nil {
		t.Fatalf("%v\n%s", err, out.String())
	}
	if count() != 2 || !strings.Contains(out.String(), "check: a second plan finds 0 write(s) — ok") {
		t.Fatalf("move:\n%s", out.String())
	}
}
