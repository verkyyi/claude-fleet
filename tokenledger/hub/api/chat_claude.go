package api

import (
	"encoding/json"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// An explicit opt-in for people with a Codex-only home and another managed
// login. Only open is routed. The unified session APIs follow its worker ID.
const chatClaudePeopleKey = "fleet.chat.claude_people"

func init() {
	hubSettings[chatClaudePeopleKey] = hubSetting{
		help: "Comma-separated principal=hostname routes for automatic Claude placement and chat from Codex-only homes. Empty disables it.",
		check: func(_ *Server, value string) (string, string) {
			ids := strings.Split(value, ",")
			seen := map[string]bool{}
			for i, id := range ids {
				ids[i] = strings.TrimSpace(id)
				person, host, _ := strings.Cut(ids[i], "=")
				if seen[person] || !regionPrincipalRE.MatchString(person) || !nodeNameRE.MatchString(host) || host == "auto" {
					return "", chatClaudePeopleKey + " requires unique principal=hostname entries"
				}
				seen[person] = true
			}
			return strings.Join(ids, ","), ""
		},
	}
}

func claudeHost(settings map[string]string, person string) string {
	for _, route := range strings.Split(settings[chatClaudePeopleKey], ",") {
		if id, host, ok := strings.Cut(route, "="); ok && id == person {
			return host
		}
	}
	return ""
}

func (s *Server) chatClaudeAway(settings map[string]string, person, host string) bool {
	if person == "" || settings[ChatUnifiedKey] != "on" || claudeHost(settings, person) == "" || s.trialIdentity(settings, person) {
		return false
	}
	pod := s.podProvidersFor(settings, host)
	return pod[credgate.Codex] && !pod[credgate.Claude]
}

// Restrict placement to the caller's own managed logins, even for admins.
// A client device or an unrelated operator login is never a destination.
func (s *Server) chatClaudeTarget(person string) (store.EntryHome, bool) {
	_, _, logins, err := s.managedLoginsOf(person)
	if err != nil || len(logins) == 0 {
		return store.EntryHome{}, false
	}
	p := fleetPrincipal{Actor: person, Person: person, scope: func(host, login string) bool {
		return login != "" && logins[host] == login
	}}
	pl, err := s.pickNode(p, "", "auto", credgate.Claude, time.Now())
	if err == nil && pl.Machine != "" && logins[pl.Machine] != "" {
		return store.EntryHome{Person: person, Machine: pl.Machine, Login: logins[pl.Machine]}, true
	}
	return store.EntryHome{}, false
}

func asksClaude(body map[string]json.RawMessage) bool {
	var agent string
	if raw, ok := body["agent"]; ok && json.Unmarshal(raw, &agent) != nil {
		return false
	}
	return body != nil && (agent == "" || agent == credgate.Claude)
}
