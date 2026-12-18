package api

import (
	"errors"
	"strings"
)

// Operator-owned OAuth clients. An account only stores the public client
// ID and the delegated user grant. Never copy the application secret into
// member storage or use it with a URL supplied by a member or by discovery.
type RuntimeApp struct {
	ID     string
	Secret string `json:"-"`
}

type runtimeProvider struct {
	App, Issuer, Authorize, Token, Scope string
}

func runtimeProviderFor(id string) (runtimeProvider, bool) {
	if id == "slack" {
		return runtimeProvider{"slack", "https://mcp.slack.com", "https://slack.com/oauth/v2_user/authorize", "https://slack.com/api/oauth.v2.user.access", "channels:read channels:history search:read.public"}, true
	}
	const g = "https://www.googleapis.com/auth/"
	scope := map[string]string{
		"gmail":           g + "gmail.readonly",
		"google-drive":    g + "drive.readonly",
		"google-docs":     g + "documents.readonly",
		"google-sheets":   g + "spreadsheets.readonly",
		"google-slides":   g + "presentations.readonly",
		"google-calendar": g + "calendar.calendarlist.readonly " + g + "calendar.events.readonly",
		"google-chat":     g + "chat.spaces.readonly " + g + "chat.messages.readonly",
		"google-tasks":    g + "tasks.readonly",
		"google-people":   g + "contacts.readonly",
	}[id]
	if scope == "" {
		return runtimeProvider{}, false
	}
	return runtimeProvider{"google", "https://accounts.google.com", "https://accounts.google.com/o/oauth2/v2/auth", "https://oauth2.googleapis.com/token", scope}, true
}

func (s *Server) runtimeClientReady(c runtimeConnection) bool {
	provider, required := runtimeProviderFor(c.Preset)
	if !required {
		return true
	}
	client := s.RuntimeApps[provider.App]
	return client.ID != "" && client.Secret != "" && (c.OAuth == nil || c.OAuth.Client == client.ID)
}

// Users must be able to tell a preset that requires administrator setup
// from an available provider. Never advertise admin secrets or client IDs.
func (s *Server) runtimePresetViews() []runtimePreset {
	out := append([]runtimePreset(nil), runtimePresets...)
	for i, p := range out {
		out[i].Tier = runtimeTier(p.ID)
		if _, ok := runtimeProviderFor(p.ID); ok {
			out[i].Registered = true
			out[i].SetupRequired = !s.runtimeClientReady(runtimeConnection{Preset: p.ID})
		}
	}
	return out
}

func (s *Server) runtimeClientSecret(c *runtimeConnection) (string, error) {
	p, ok := runtimeProviderFor(c.Preset)
	if !ok {
		return c.OAuth.ClientSecret, nil
	}
	if c.OAuth.Token != p.Token || c.OAuth.Issuer != p.Issuer || c.Auth != "oauth" || c.OAuth.Method != "client_secret_post" || !s.runtimeClientReady(*c) {
		return "", errors.New("preset requires a registered OAuth application")
	}
	return s.RuntimeApps[p.App].Secret, nil
}

// Exclude extra scopes from re-used provider consents. Refresh replies
// sometimes omit scope when unchanged.
func runtimeScopeOK(preset, granted string) bool {
	p, required := runtimeProviderFor(preset)
	if !required || granted == "" {
		return true
	}
	allowed := map[string]bool{}
	for _, scope := range strings.Fields(p.Scope) {
		allowed[scope] = true
	}
	for _, scope := range strings.Fields(strings.ReplaceAll(granted, ",", " ")) {
		if !allowed[scope] {
			return false
		}
	}
	return true
}
