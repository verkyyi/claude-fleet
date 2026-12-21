package credproxy

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

// An isolated upstream makes response IDs account scoped. A later HTTP
// request is not automatically an independent inference request.
func TestCodexContinuationDoesNotCrossAccount(t *testing.T) {
	var wrong atomic.Int64
	h := newHarness(t, true, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if strings.Contains(string(body), `"previous_response_id":"resp_old"`) && r.Header.Get("Authorization") != "Bearer tok-old" {
			wrong.Add(1)
			http.Error(w, "response belongs to another account", http.StatusConflict)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		io.WriteString(w, `{"id":"resp_old","output":[]}`)
	})
	pass := PassPrefix + "s"
	h.hub.set(func() { h.hub.bind[pass] = "old" })
	h.do(t, "/v1/proxy/codex/responses", pass, `{"input":"first"}`, nil)
	h.hub.set(func() { h.hub.bind[pass] = "new" })
	h.tick(time.Minute)
	h.do(t, "/v1/proxy/codex/responses", pass, `{"previous_response_id":"resp_old","input":"continue"}`, nil)
	if wrong.Load() != 0 {
		t.Fatal("account-bound continuation forwarded to another subscription")
	}
}

func TestCodexContinuationClassification(t *testing.T) {
	for _, tc := range []struct {
		name, body           string
		header               map[string]string
		independent, unknown bool
		refs                 int
	}{
		{"text", `{"input":"hello","store":false}`, nil, true, false, 0},
		{"full text", `{"input":[{"role":"assistant","content":[{"type":"output_text","text":"old"}]},{"role":"user","content":"new"}]}`, nil, true, false, 0},
		{"previous", `{"previous_response_id":"r","input":"new"}`, nil, false, false, 1},
		{"conversation", `{"conversation":{"id":"c"},"input":"new"}`, nil, false, false, 1},
		{"encrypted", `{"input":[{"type":"compaction","encrypted_content":"blob"}]}`, nil, false, false, 1},
		{"function", `{"input":[{"type":"function_call_output","call_id":"call","output":"result"}]}`, nil, false, false, 1},
		{"header", `{"input":"hello"}`, map[string]string{"X-Codex-Turn-State": "opaque"}, false, false, 1},
		{"metadata", `{"input":"hello","client_metadata":{"x-codex-turn-state":"opaque"}}`, nil, false, false, 1},
		{"duplicate", `{"previous_response_id":"r","previous_response_id":null}`, nil, false, true, 0},
		{"unknown", `{"unknown_state":"opaque"}`, nil, false, true, 0},
		{"file", `{"input":[{"role":"user","content":[{"type":"input_file","file_id":"file"}]}]}`, nil, false, true, 0},
		{"server tool", `{"input":"hello","tools":[{"type":"file_search","vector_store_ids":["v"]}]}`, nil, false, true, 0},
		{"compressed", `{"input":"hello"}`, map[string]string{"Content-Encoding": "zstd"}, false, true, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodPost, "/v1/proxy/codex/responses", nil)
			for k, v := range tc.header {
				req.Header.Set(k, v)
			}
			got := codexRoute(req, []byte(tc.body))
			if got.Independent != tc.independent || got.Unknown != tc.unknown || len(got.References) != tc.refs {
				t.Fatalf("%+v", got)
			}
			for _, ref := range got.References {
				if len(ref) != 64 {
					t.Fatalf("raw state in protocol: %q", ref)
				}
			}
		})
	}
}

// Sanitized native exec/resume shapes captured against a loopback fake token
// server; the same vectors are exercised by the Python local proxy.
func TestCodexNativeContextSharedVectors(t *testing.T) {
	raw, err := os.ReadFile("testdata/codex_native_context.json")
	if err != nil {
		t.Fatal(err)
	}
	var cases []struct {
		Name        string            `json:"name"`
		Method      string            `json:"method"`
		Path        string            `json:"path"`
		Headers     map[string]string `json:"headers"`
		Body        json.RawMessage   `json:"body"`
		Independent bool              `json:"independent"`
		Unknown     bool              `json:"unknown"`
		References  []struct {
			Kind  string `json:"kind"`
			Value string `json:"value"`
		} `json:"references"`
	}
	if err := json.Unmarshal(raw, &cases); err != nil {
		t.Fatal(err)
	}
	for _, tc := range cases {
		t.Run(tc.Name, func(t *testing.T) {
			r := httptest.NewRequest(tc.Method, tc.Path, nil)
			for k, v := range tc.Headers {
				r.Header.Set(k, v)
			}
			got := codexRoute(r, tc.Body)
			want := map[string]bool{}
			for _, ref := range tc.References {
				want[CodexReference(ref.Kind, ref.Value)] = true
			}
			if got.Independent != tc.Independent || got.Unknown != tc.Unknown || len(got.References) != len(want) {
				t.Fatalf("classification %+v, expected independent=%v unknown=%v refs=%d", got, tc.Independent, tc.Unknown, len(want))
			}
			for _, ref := range got.References {
				if !want[ref] {
					t.Fatalf("unexpected reference %q", ref)
				}
			}
		})
	}
}

// Optional receipt check against the unmodified request bodies captured by
// Capacity.test_native_cli_tool_loopback. No inference or network is involved.
func TestCodexNativeToolWire(t *testing.T) {
	path := os.Getenv("FLEET_CODEX_NATIVE_WIRE")
	if path == "" {
		t.Skip("explicit native fixture capture only")
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var requests []json.RawMessage
	if err := json.Unmarshal(raw, &requests); err != nil {
		t.Fatal(err)
	}
	if len(requests) != 3 {
		t.Fatalf("want first/tool-result/resume, got %d", len(requests))
	}
	// Provider envelopes emitted by the Python fixture; client-generated IDs
	// must not appear among the references, even on native resume.
	ids := [][]string{nil, {"rs_source", "ct_source", "call_source"},
		{"rs_source", "ct_source", "call_source", "rs_source_2", "msg_source_2"}}
	for i, body := range requests {
		got := codexRoute(httptest.NewRequest("POST", "/codex/responses", nil), body)
		want := map[string]bool{}
		for _, id := range ids[i] {
			want[CodexReference("id", id)] = true
		}
		if i > 0 {
			want[CodexReference("encrypted", "fixture-opaque")] = true
		}
		if i > 1 {
			want[CodexReference("encrypted", "fixture-opaque_2")] = true
		}
		if got.Unknown || got.Independent != (i == 0) || len(got.References) != len(want) {
			t.Fatalf("request %d: %+v, want %d references", i+1, got, len(want))
		}
		for _, ref := range got.References {
			if !want[ref] {
				t.Fatalf("request %d: unexpected reference %s", i+1, ref)
			}
		}
	}
}

func TestCodexContinuationCommitsBeforeDelivery(t *testing.T) {
	event := "event: response.completed\r\ndata: {\"response\":{\"id\":\"ref\"}}\r\n\r\n"
	for _, sse := range []bool{false, true} {
		raw, ctype := `{"id":"ref"}`, "application/json"
		if sse {
			raw, ctype = event, "text/event-stream"
		}
		calls := 0
		reader, err := codexResponseReader(strings.NewReader(raw), ctype, func(map[string]any) error { calls++; return errors.New("fixture unavailable") })
		var got []byte
		if err == nil {
			got, err = io.ReadAll(reader)
		}
		if err == nil || len(got) != 0 || calls != 1 {
			t.Fatalf("uncommitted state delivered: sse=%v bytes=%q calls=%d error=%v", sse, got, calls, err)
		}
		reader, err = codexResponseReader(strings.NewReader(raw), ctype, func(map[string]any) error { return nil })
		if err != nil {
			t.Fatal(err)
		}
		got, err = io.ReadAll(reader)
		if err != nil || string(got) != raw {
			t.Fatal("response bytes changed", err)
		}
	}
	// Earlier delivered events cannot be retracted; never deliver a later event
	// whose source could not be committed and never replay the earlier event.
	calls := 0
	reader, _ := codexResponseReader(strings.NewReader(event+event), "text/event-stream", func(map[string]any) error {
		calls++
		if calls == 2 {
			return errors.New("fixture unavailable")
		}
		return nil
	})
	raw, err := io.ReadAll(reader)
	if err == nil || string(raw) != event || calls != 2 {
		t.Fatalf("unsafe partial stream %q %v calls=%d", raw, err, calls)
	}
}

func TestCodexContinuationOutputSources(t *testing.T) {
	refs, err := codexOutputReferences(map[string]any{"response": map[string]any{"id": "r", "conversation": "c", "output": []any{
		map[string]any{"id": "item", "type": "compaction", "encrypted_content": "blob"},
		map[string]any{"call_id": "call", "type": "function_call"},
	}}})
	if err != nil || len(refs) != 5 {
		t.Fatalf("refs=%v err=%v", refs, err)
	}
	for _, ref := range refs {
		if len(ref) != 64 {
			t.Fatal("raw state in record")
		}
	}
}

// T1381: a Codex multi-agent v2 child resends its parent's sealed spawn
// message as an agent_message; the parent's collaboration call is where the
// provider first said it, so that is where it is recorded. Other tools'
// arguments stay unread.
func TestCodexContinuationRecordsCollaborationSealedMessage(t *testing.T) {
	item := func(namespace, args string) map[string]any {
		return map[string]any{"item": map[string]any{"type": "function_call", "namespace": namespace, "arguments": args}}
	}
	sealed := CodexReference("encrypted", "fixture-sealed-alpha")
	has := func(refs []string) bool {
		for _, ref := range refs {
			if ref == sealed {
				return true
			}
		}
		return false
	}
	refs, err := codexOutputReferences(item("collaboration", `{"task_name":"alpha","message":"fixture-sealed-alpha"}`))
	if err != nil || !has(refs) {
		t.Fatalf("collaboration sealed message not recorded: %v %v", refs, err)
	}
	for _, other := range []map[string]any{item("functions", `{"message":"fixture-sealed-alpha"}`), item("collaboration", `not json`)} {
		if refs, _ := codexOutputReferences(other); has(refs) {
			t.Fatalf("read arguments it must not: %v", other)
		}
	}
}

func TestCodexContinuationNeverFollowsRedirect(t *testing.T) {
	for _, status := range []int{http.StatusTemporaryRedirect, http.StatusSeeOther} {
		t.Run(http.StatusText(status), func(t *testing.T) {
			var calls atomic.Int64
			h := newHarness(t, true, func(w http.ResponseWriter, r *http.Request) {
				if calls.Add(1) == 1 {
					w.Header().Set("Location", "/replayed")
					w.WriteHeader(status)
					return
				}
				io.WriteString(w, `{"id":"unexpected-replay"}`)
			})
			pass := PassPrefix + "s"
			h.hub.set(func() { h.hub.bind[pass] = "old" })
			req := httptest.NewRequest(http.MethodPost, "/v1/proxy/codex/responses", strings.NewReader(`{"input":"once"}`))
			req.Header.Set("Authorization", "Bearer "+pass)
			w := httptest.NewRecorder()
			h.p.Handler().ServeHTTP(w, req)
			if calls.Load() != 1 || w.Code != http.StatusBadRequest || w.Header().Get("Location") != "" {
				t.Fatalf("redirect replayed: calls=%d status=%d", calls.Load(), w.Code)
			}
		})
	}
}

func TestCodexContinuationRequiresHubCapability(t *testing.T) {
	hub := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// An old hub ignores the new JSON fields and returns a normal lease.
		io.WriteString(w, `{"valid":true,"access_token":"fixture","account":"old"}`)
	}))
	defer hub.Close()
	router := &HubResolver{URL: hub.URL, Token: "fixture"}
	got, err := router.ResolveCodex(t.Context(), "fixture-pass", CodexRoute{Independent: true})
	if err != nil || got.Valid || got.Error != CodexContinuationUnavailable {
		t.Fatalf("legacy hub accepted: %+v %v", got, err)
	}
	if err := router.RecordCodexAffinity(t.Context(), "fixture-pass", Resolution{Owner: "pool", Account: "old", CredentialID: "fixture"}, []string{CodexReference("id", "ref")}); err == nil {
		t.Fatal("legacy hub falsely acknowledged source registration")
	}
}

// Through the relay a streamed Codex reply has arrived without a
// text/event-stream Content-Type (prod 2026-10-25): it must still be read as a
// stream and recorded, not parsed as one JSON document (affinity_response_invalid).
func TestCodexContinuationSniffsStreamWithoutContentType(t *testing.T) {
	stream := "event: response.created\ndata: {\"response\":{\"id\":\"resp_1\"}}\n\nevent: response.output_item.done\ndata: {\"item\":{\"id\":\"fc_1\",\"call_id\":\"call_1\",\"type\":\"function_call\"}}\n\n"
	for _, ctype := range []string{"", "application/octet-stream", "application/json", "text/plain; charset=utf-8"} {
		for _, body := range []string{stream, ": keepalive\n\n" + stream, "\n" + stream} {
			var seen int
			reader, err := codexResponseReader(strings.NewReader(body), ctype, func(map[string]any) error { seen++; return nil })
			if err != nil {
				t.Fatalf("ctype=%q: %v", ctype, err)
			}
			got, err := io.ReadAll(reader)
			if err != nil || string(got) != body || seen == 0 {
				t.Fatalf("ctype=%q: bytes changed or nothing recorded (seen=%d err=%v)", ctype, seen, err)
			}
		}
	}
	// A body that is neither SSE nor JSON still fails closed, and says what it was labelled.
	if _, err := codexResponseReader(strings.NewReader("<html>oops</html>"), "text/html", func(map[string]any) error { return nil }); err == nil || !strings.Contains(err.Error(), "text/html") {
		t.Fatalf("garbage must fail closed naming its content type, got %v", err)
	}
}

// TestResolveBodyMaxHoldsFullRoute: the resolve bound holds a full Codex route
// and a full record, with room for the pass and the rejection beside them.
func TestResolveBodyMaxHoldsFullRoute(t *testing.T) {
	refs := make([]string, MaxCodexReferences)
	for i := range refs {
		refs[i] = CodexReference("id", strings.Repeat("x", i%40)+string(rune('a'+i%26)))
	}
	pass := PassPrefix + strings.Repeat("p", 4096)
	for _, req := range []ResolveRequest{
		{Cred: pass, Provider: Codex, Codex: &CodexRoute{References: refs}},
		{Cred: pass, Provider: Codex, CodexRecord: &CodexAffinityRecord{AccountKey: refs[0], Owner: "gh:1", Account: "a", CredentialID: "c", References: refs}},
	} {
		b, _ := json.Marshal(req)
		if len(b)*2 > ResolveBodyMax {
			t.Fatalf("a full resolve is %d bytes; ResolveBodyMax %d leaves under 2x headroom", len(b), ResolveBodyMax)
		}
	}
}

// A route the classifier cannot read says where (field paths and type words),
// never a value, so the hub can alert on a new Codex shape (codex_shape_gap).
func TestCodexRouteGapsNamePathsOnly(t *testing.T) {
	body := []byte(`{"input":[
		{"type":"custom_tool_call_output","call_id":"c1","output":[{"type":"input_video","video_url":"data:video/mp4;base64,SECRETVALUE"}]},
		{"type":"message","role":"user","content":[{"type":"input_audio","audio_url":"https://example.invalid/SECRETVALUE.wav"}]},
		{"type":"message","role":"user","weird key ✓ SECRETVALUE":1,"content":"hi"},
		{"type":"brand_new_item","id":"x"}
	],"new_root_field":true}`)
	r := httptest.NewRequest(http.MethodPost, "/codex/responses", nil)
	got := codexRoute(r, body)
	if !got.Unknown || got.Independent {
		t.Fatalf("%+v", got)
	}
	joined := strings.Join(got.Gaps, " ")
	for _, want := range []string{"key:new_root_field", "content[].type:input_video", "content[].input_audio:not_data_url", "input[].type:brand_new_item", "input[].key:weird?key???SECRETVALUE"} {
		if !strings.Contains(joined, want) {
			t.Errorf("gap %q missing from %q", want, joined)
		}
	}
	if strings.Contains(joined, "base64") || strings.Contains(joined, "example.invalid") {
		t.Fatalf("a value leaked into gaps: %q", joined)
	}
	// readable requests carry no gaps
	ok := codexRoute(r, []byte(`{"input":[{"type":"message","role":"user","content":[{"type":"input_audio","audio_url":"data:audio/wav;base64,AAAA"}]}]}`))
	if ok.Unknown || len(ok.Gaps) != 0 {
		t.Fatalf("%+v", ok)
	}
	// bounded
	var many strings.Builder
	many.WriteString(`{`)
	for i := range 40 {
		fmt.Fprintf(&many, `"k%02d_%s":1,`, i, strings.Repeat("z", 200))
	}
	many.WriteString(`"input":"x"}`)
	if g := codexRoute(r, []byte(many.String())).Gaps; len(g) != MaxCodexGaps || len(g[0]) != MaxCodexGapLen {
		t.Fatalf("%d gaps, first %d bytes", len(g), len(g[0]))
	}
}
