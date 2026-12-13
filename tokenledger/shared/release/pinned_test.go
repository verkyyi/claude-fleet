package release

import (
	"strings"
	"testing"
)

// claude-fleet#2631: the names release.json pins, as fleet-node-update.py
// pinned-artifacts expands them.
func TestPinned(t *testing.T) {
	rj := []byte(`{"schema":1,"components":{"ccquota":{"artifact":"ccquota-{os}-{arch}"},` +
		`"claude":{"version":"2.1.295","artifact":"claude-{version}-{os}-{arch}"},` +
		`"supervisor":{"script":"bin/fleet-node-supervisor.py"}}}`)
	got, err := Pinned(rj, []string{"darwin-arm64", "linux-amd64"})
	if err != nil {
		t.Fatal(err)
	}
	want := "ccquota-darwin-arm64 ccquota-linux-amd64 claude-2.1.295-darwin-arm64 claude-2.1.295-linux-amd64"
	if strings.Join(got, " ") != want {
		t.Fatalf("Pinned = %v, want %s", got, want)
	}
	if _, err := Pinned([]byte("{"), DefaultPlatforms); err == nil {
		t.Error("bad JSON accepted")
	}
	if _, err := Pinned(rj, []string{"darwin"}); err == nil {
		t.Error("a platform with no arch accepted")
	}
	if _, err := Pinned([]byte(`{"components":{"x":{"artifact":"../{os}"}}}`), DefaultPlatforms); err == nil {
		t.Error("a climbing artifact name accepted")
	}
}

// claude-fleet#3017: a tool's helpers are pinned beside it, the same expansion.
func TestPinnedHelpers(t *testing.T) {
	rj := []byte(`{"components":{"codex":{"version":"0.154.0","artifact":"codex-{version}-{os}-{arch}",` +
		`"helpers":{"codex-code-mode-host":"codex-code-mode-host-{version}-{os}-{arch}"}}}}`)
	got, err := Pinned(rj, DefaultPlatforms)
	if err != nil {
		t.Fatal(err)
	}
	want := "codex-0.154.0-darwin-arm64 codex-code-mode-host-0.154.0-darwin-arm64"
	if strings.Join(got, " ") != want {
		t.Fatalf("Pinned = %v, want %s", got, want)
	}
	if _, err := Pinned([]byte(`{"components":{"codex":{"artifact":"c","helpers":{"h":"../{os}"}}}}`), DefaultPlatforms); err == nil {
		t.Error("a climbing helper artifact name accepted")
	}
}

// A Codex-only pod (FLEET_EXEC_REGION=cn-codex) fetches no claude: PinnedSkip
// drops a component's artifact and its helpers, and nothing else.
func TestPinnedSkip(t *testing.T) {
	rj := []byte(`{"components":{"ccquota":{"artifact":"ccquota-{os}-{arch}"},` +
		`"claude":{"version":"2.1.295","artifact":"claude-{version}-{os}-{arch}","helpers":{"claude-h":"claude-h-{version}-{os}-{arch}"}},` +
		`"codex":{"version":"0.154.0","artifact":"codex-{version}-{os}-{arch}"}}}`)
	got, err := PinnedSkip(rj, []string{"linux-amd64"}, []string{"claude", "nothing-such"})
	if err != nil {
		t.Fatal(err)
	}
	if want := "ccquota-linux-amd64 codex-0.154.0-linux-amd64"; strings.Join(got, " ") != want {
		t.Fatalf("PinnedSkip = %v, want %s", got, want)
	}
	all, _ := Pinned(rj, []string{"linux-amd64"})
	none, _ := PinnedSkip(rj, []string{"linux-amd64"}, nil)
	if strings.Join(all, " ") != strings.Join(none, " ") || len(all) != 4 {
		t.Fatalf("no skip must be Pinned: %v vs %v", all, none)
	}
}
