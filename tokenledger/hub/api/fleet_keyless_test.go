package api

import (
	"encoding/json"
	"testing"
)

// A keyless window (a no-repo session, claude-fleet#1749) keeps the identity
// worker_id it was reported under; a borrowed identity, or an identity id on a
// row that HAS a key, still loses it.
func TestConsistentWorkersKeylessIdentity(t *testing.T) {
	const fleet = "11111111-2222-4333-8444-555555555555"
	const other = "99999999-2222-4333-8444-555555555555"
	const ident = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
	raw, _ := json.Marshal([]map[string]any{
		{"worker_id": fleet + "/" + ident, "key": nil, "identity": ident, "name": "guide"},
		{"worker_id": fleet + "/" + ident, "key": nil, "identity": "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee", "name": "borrowed"},
		{"worker_id": other + "/" + ident, "key": nil, "identity": ident, "name": "other fleet"},
		{"worker_id": fleet + "/" + ident, "key": "issue-7", "identity": ident, "name": "keyed"},
		{"worker_id": fleet + "/issue-8", "key": "issue-8", "identity": ident, "name": "key form"},
	})
	var ws []map[string]any
	if err := json.Unmarshal(consistentWorkers(fleet, raw, ident, "off"), &ws); err != nil {
		t.Fatal(err)
	}
	want := map[string]any{"guide": fleet + "/" + ident, "borrowed": nil, "other fleet": nil,
		"keyed": nil, "key form": fleet + "/issue-8"}
	for _, w := range ws {
		if got := w["worker_id"]; got != want[w["name"].(string)] {
			t.Errorf("%s: worker_id %v, want %v", w["name"], got, want[w["name"].(string)])
		}
	}
}

func TestConsistentWorkersColdCodex(t *testing.T) {
	const fleet = "11111111-2222-4333-8444-555555555555"
	const id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
	const other = "99999999-2222-4333-8444-555555555555"
	const worker = fleet + "/" + id
	for _, tc := range []struct {
		name, selection string
		change          map[string]any
		want            bool
	}{
		{"selected", id, nil, true},
		{"disabled", "off", nil, false},
		{"other selection", other, nil, false},
		{"other fleet", id, map[string]any{"worker_id": other + "/" + id}, false},
		{"other identity", id, map[string]any{"worker_id": fleet + "/" + other}, false},
		{"missing worker", id, map[string]any{"worker_id": nil}, false},
		{"different key", id, map[string]any{"key": "o-r:scratch-8"}, false},
		{"different repository", id, map[string]any{"repo": "o/other"}, false},
		{"live", id, map[string]any{"state": "working"}, false},
		{"window", id, map[string]any{"window_id": "@5"}, false},
		{"warm", id, map[string]any{"cold": false}, false},
		{"other agent", id, map[string]any{"agent": "claude"}, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			row := map[string]any{"worker_id": worker, "identity": id, "key": "o-r:scratch-7",
				"state": "parked", "cold": true, "window_id": "", "agent": "codex",
				"scratch": true, "worktree": "/project/scratch-7", "repo": "o/r",
				nativeColdWorker: worker} // an incoming copy must always be discarded
			for k, v := range tc.change {
				row[k] = v
			}
			raw, _ := json.Marshal([]map[string]any{row})
			var out []map[string]any
			if err := json.Unmarshal(consistentWorkers(fleet, raw, tc.selection, "off"), &out); err != nil || len(out) != 1 {
				t.Fatalf("invalid snapshot: %v", err)
			}
			got, present := out[0][nativeColdWorker]
			if out[0]["worker_id"] != nil || present != tc.want || present && got != worker {
				t.Fatalf("unexpected cold worker: %+v", out[0])
			}
		})
	}
}
