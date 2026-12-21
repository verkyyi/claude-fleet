package api

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

// fleet.chat.spread_people: a listed person's new Claude session starts on the
// least busy of their own managed logins; Codex and unlisted people stay home.
func TestChatSpreadPeople(t *testing.T) {
	h, _, _, fleet := regionChatRig(t) // alice: home mac-d/frank, also frank on mac-c
	for _, bad := range []string{pAlice + "," + pAlice, "not an id!", pAlice + ",,"} {
		if _, why := hubSettings[chatSpreadPeopleKey].check(h.srv, bad); why == "" {
			t.Fatalf("accepted %q", bad)
		}
	}
	if v, why := hubSettings[chatSpreadPeopleKey].check(h.srv, " "+pAlice+" , "+pBob); why != "" || v != pAlice+","+pBob {
		t.Fatalf("normalised %q, %q", v, why)
	}
	if settings := setRegion(t, h, chatSpreadPeopleKey, pAlice); h.srv.chatSpread(settings, pAlice) {
		t.Fatal("spread without unified chat: the old relay sends every turn to the home")
	}
	h.srv.ChatRelayKeepSecs = 60
	h.srv.ChatPerMinute = -1
	const fid = "5d0b1b0e-7f43-4f3e-9a51-6c1f6c2b8e11"
	for _, host := range []string{"mac-c", "mac-d"} {
		machine := host
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"state": "sent", "fid": fid, "agent": body["agent"], "machine": machine})
		}))
		defer srv.Close()
		tr := h.srv.chatPool.transport(pAlice+"\x00"+machine+"\x00frank", time.Minute, func(ctx context.Context) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", srv.Listener.Addr().String())
		})
		defer tr.CloseIdleConnections()
	}
	// Unlisted: the home, as before.
	setRegion(t, h, ChatUnifiedKey, "on", chatSpreadPeopleKey, pBob, machineAllowKey(pAlice), `["mac-c","mac-d"]`)
	if resp, out := regionOpen(t, h, pAlice, `{"agent":"claude","text":"hello"}`); resp.StatusCode != 200 || out["machine"] != "mac-d" {
		t.Fatalf("unlisted moved: %d %v", resp.StatusCode, out)
	}
	// Listed, with mac-c the only placeable login: the Claude open goes there.
	settings := setRegion(t, h, ChatUnifiedKey, "on", chatSpreadPeopleKey, pAlice, machineAllowKey(pAlice), `["mac-c"]`)
	if !h.srv.chatSpread(settings, pAlice) || h.srv.chatSpread(settings, pBob) {
		t.Fatal("spread escaped the listed people")
	}
	if resp, out := regionOpen(t, h, pAlice, `{"agent":"claude","text":"hello"}`); resp.StatusCode != 200 || out["machine"] != "mac-c" || out["worker"] != fleet+"/"+fid {
		t.Fatalf("claude open not spread: %d %v", resp.StatusCode, out)
	}
	if resp, out := regionOpen(t, h, pAlice, `{"text":"hello"}`); resp.StatusCode != 200 || out["machine"] != "mac-c" {
		t.Fatalf("default agent (claude) not spread: %d %v", resp.StatusCode, out)
	}
	if _, out := regionOpen(t, h, pAlice, `{"agent":"codex","text":"hello"}`); out["machine"] != "mac-d" {
		t.Fatalf("codex moved: %v", out)
	}
	reply, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "session_new", map[string]any{"idempotency_key": randomTag(), "items": []any{map[string]any{"text": "hello", "agent": "claude"}}})
	if err != nil {
		t.Fatal(err)
	}
	if item := reply.(map[string]any)["sessions"].([]map[string]any)[0]; item["id"] != fleet+"/"+fid || item["state"] != "opened" {
		t.Fatalf("session_new: %v", item)
	}
	// Nothing placeable: the home, never a refusal.
	setRegion(t, h, ChatUnifiedKey, "on", chatSpreadPeopleKey, pAlice, machineAllowKey(pAlice), `["nowhere"]`)
	if resp, out := regionOpen(t, h, pAlice, `{"agent":"claude","text":"hello"}`); resp.StatusCode != 200 || out["machine"] != "mac-d" {
		t.Fatalf("no placeable login did not fall back home: %d %v", resp.StatusCode, out)
	}
}
