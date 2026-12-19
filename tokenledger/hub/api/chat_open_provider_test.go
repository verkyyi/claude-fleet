package api

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"reflect"
	"testing"
	"time"
)

// Exercise the authenticated HTTP open and its actual relay request. Only the
// relay's dial is replaced. Simulate an older home for the connector request.
func TestChatOpenPodProvider(t *testing.T) {
	for _, tc := range []struct {
		name, machine, setting, body, want string
		status                             int
		notice                             bool
		agents                             []string
	}{
		{"explicit", "u-testpod", "", `{"agent":"claude","text":"hello","images":[{"ref":"image"}]}`, "codex", 200, true, []string{"codex"}},
		{"omitted", "u-testpod", "", `{"text":"hello"}`, "codex", 200, true, []string{"codex"}},
		{"empty", "u-testpod", "", `{"agent":"","text":"hello"}`, "codex", 200, true, []string{"codex"}},
		{"empty-body", "u-testpod", "", ``, "codex", 200, true, []string{"codex"}},
		{"empty-object", "u-testpod", "", `{}`, "codex", 200, true, []string{"codex"}},
		{"array-body", "u-testpod", "", `[]`, "", 400, false, []string{"codex"}},
		{"null-body", "u-testpod", "", `null`, "", 400, false, []string{"codex"}},
		{"malformed-body", "u-testpod", "", `{`, "", 400, false, []string{"codex"}},
		{"codex", "u-testpod", "", `{"agent":"codex","text":"hello"}`, "codex", 200, false, []string{"codex"}},
		{"ordinary", "home-box", "", `{"agent":"claude","text":"hello"}`, "claude", 200, false, []string{"claude", "codex"}},
		{"wildcard", "u-testpod", "*", `{"agent":"claude","text":"hello"}`, "claude", 200, false, []string{"claude", "codex"}},
		{"claude-enabled", "u-testpod", "claude,codex", `{"agent":"claude","text":"hello"}`, "claude", 200, false, []string{"claude", "codex"}},
		{"no-codex-fallback", "u-testpod", "deepseek", `{"agent":"claude","text":"hello"}`, "", 409, false, []string{}},
		{"invalid-agent", "u-testpod", "", `{"agent":"typo","text":"hello"}`, "", 400, false, []string{"codex"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h := newFleetHarness(t)
			enablePeople(t, h, pAlice)
			setChatHome(t, h, pAlice, tc.machine, "alice")
			if tc.setting != "" {
				setRegion(t, h, CredPodProvidersKey, tc.setting)
			}
			h.srv.ChatRelayKeepSecs = 60
			h.srv.ChatPerMinute = -1
			got := make(chan map[string]any, 1)
			service := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				var body map[string]any
				_ = json.NewDecoder(r.Body).Decode(&body)
				got <- body
				w.Header().Set("Content-Type", "application/json")
				reply := map[string]any{"fid": "test-fid", "state": "sent"}
				if body["text"] != "connector" {
					reply["agent"] = body["agent"]
				}
				_ = json.NewEncoder(w).Encode(reply)
			}))
			defer service.Close()
			tr := h.srv.chatPool.transport(pAlice+"\x00"+tc.machine+"\x00alice", time.Minute, func(ctx context.Context) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "tcp", service.Listener.Addr().String())
			})
			defer tr.CloseIdleConnections()
			resp, out := regionOpen(t, h, pAlice, tc.body)
			if resp.StatusCode != tc.status {
				t.Fatalf("open: %d %v; want %d", resp.StatusCode, out, tc.status)
			}
			if tc.status == 200 {
				body := <-got
				if body["agent"] != tc.want {
					t.Fatalf("relayed %v; want %s and original text", body, tc.want)
				}
				var original map[string]any
				_ = json.Unmarshal([]byte(tc.body), &original)
				if !reflect.DeepEqual(body["images"], original["images"]) || body["text"] != original["text"] {
					t.Fatalf("images changed: %v", body)
				}
				if tc.notice && out["notice"] != "这台托管机器只能用 Codex，已用 Codex 打开" {
					t.Fatalf("missing fallback receipt: %v", out)
				}
				if !tc.notice && out["notice"] != nil {
					t.Fatalf("unexpected fallback receipt: %v", out)
				}
				if out["agent"] != tc.want {
					t.Fatalf("wrong receipt agent: %v", out)
				}
				if requested, ok := original["agent"].(string); ok && requested != "" {
					// The connector must agree with the web receipt, even on replay.
					args := map[string]any{
						"idempotency_key": randomTag(),
						"items":           []any{map[string]any{"agent": requested, "text": "connector"}},
					}
					for _, replay := range []bool{false, true} {
						reply, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "session_new", args)
						if err != nil {
							t.Fatal(err)
						}
						item := reply.(map[string]any)["sessions"].([]map[string]any)[0]
						if item["state"] != "opened" || item["agent"] != tc.want || item["notice"] != out["notice"] || (item["replayed"] == true) != replay {
							t.Fatalf("connector receipt (replay=%v): %v, web: %v", replay, item, out)
						}
						select {
						case sent := <-got:
							if replay || sent["agent"] != tc.want {
								t.Fatalf("unexpected relay (replay=%v): %v", replay, sent)
							}
						default:
							if !replay {
								t.Fatal("missing initial relay")
							}
						}
					}
				}
			} else {
				select {
				case body := <-got:
					t.Fatalf("refused request relayed: %v", body)
				default:
				}
			}
			homeResp := chatDo(t, h, "GET", "/v1/chat/home", personCookie(pAlice, "alice"), nil, "")
			raw, _ := io.ReadAll(homeResp.Body)
			var home struct {
				Agents []string `json:"agents"`
			}
			if json.Unmarshal(raw, &home) != nil || !reflect.DeepEqual(home.Agents, tc.agents) {
				t.Fatalf("home agents: %s; want %v", raw, tc.agents)
			}
		})
	}
}

func TestChatClaudeAway(t *testing.T) {
	h, _, _, fleet := regionChatRig(t)
	setChatHome(t, h, pAlice, "u-testpod", "frank")
	setRegion(t, h, ChatUnifiedKey, "on", chatClaudePeopleKey, pAlice+"=missing-host")
	if _, ok := h.srv.chatClaudeTarget(pAlice); ok {
		t.Fatal("unavailable pin fell back to another machine")
	}
	for _, bad := range []string{pAlice, pAlice + "=auto", pAlice + "=a," + pAlice + "=b"} {
		if _, why := hubSettings[chatClaudePeopleKey].check(h.srv, bad); why == "" {
			t.Fatalf("accepted %q", bad)
		}
	}
	settings := setRegion(t, h, ChatUnifiedKey, "on", chatClaudePeopleKey, pAlice+"=mac-c")
	if h.srv.chatClaudeAway(settings, pBob, "u-testpod") || h.srv.chatClaudeAway(settings, pAlice, "mac-c") {
		t.Fatal("route escaped the selected people or changed a Claude-capable home")
	}
	h.srv.ChatRelayKeepSecs = 60
	h.srv.ChatPerMinute = -1
	const fid = "5d0b1b0e-7f43-4f3e-9a51-6c1f6c2b8e11"
	for _, host := range []string{"mac-c", "u-testpod"} {
		machine := host
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"state": "sent", "fid": fid, "agent": body["agent"], "machine": machine, "model": body["model"]})
		}))
		defer srv.Close()
		tr := h.srv.chatPool.transport(pAlice+"\x00"+machine+"\x00frank", time.Minute, func(ctx context.Context) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", srv.Listener.Addr().String())
		})
		defer tr.CloseIdleConnections()
	}
	getAgents := func() []string {
		t.Helper()
		r := chatDo(t, h, "GET", "/v1/chat/home", personCookie(pAlice, "alice"), nil, "")
		defer r.Body.Close()
		var home ChatHome
		if err := json.NewDecoder(r.Body).Decode(&home); err != nil || home.Machine != "u-testpod" {
			t.Fatalf("home moved: %+v %v", home, err)
		}
		if home.ClaudeAway != hasString(home.Agents, "claude") {
			t.Fatalf("unexpected alternate route: %+v", home)
		}
		return home.Agents
	}
	if !hasString(getAgents(), "claude") {
		t.Fatal("Claude not offered")
	}
	resp, out := regionOpen(t, h, pAlice, `{"agent":"claude","model":"sonnet","text":"hello"}`)
	if resp.StatusCode != 200 || out["worker"] != fleet+"/"+fid || out["machine"] != "mac-c" || out["model"] != "sonnet" || out["agent"] != "claude" {
		t.Fatalf("open: %v", out)
	}
	_, out = regionOpen(t, h, pAlice, `{"agent":"codex","text":"hello"}`)
	if out["machine"] != "u-testpod" || out["agent"] != "codex" {
		t.Fatalf("codex moved: %v", out)
	}
	reply, err := h.srv.CallSessionTool(agentReq(pAlice, "worker:start"), "session_new", map[string]any{"idempotency_key": randomTag(), "items": []any{map[string]any{"text": "hello", "agent": "claude"}}})
	if err != nil {
		t.Fatal(err)
	}
	item := reply.(map[string]any)["sessions"].([]map[string]any)[0]
	if item["id"] != fleet+"/"+fid || item["agent"] != "claude" {
		t.Fatalf("connector: %v", item)
	}
	setRegion(t, h, machineAllowKey(pAlice), `["u-testpod"]`)
	if hasString(getAgents(), "claude") {
		t.Fatal("offered a disabled host")
	}
	if resp, out = regionOpen(t, h, pAlice, `{"agent":"claude"}`); resp.StatusCode != 503 || out["code"] != "no_claude_machine" {
		t.Fatalf("unexpected fallback: %v", out)
	}
}
