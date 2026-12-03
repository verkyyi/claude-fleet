package api

import (
	"sort"
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
)

// The model an agent connected over MCP may pick for a session it opens
// (session_new, schedule_create / schedule_update, worker_start). The allowlist
// is the hub setting fleet.mcp_models: `agent=m1,m2;agent=…` — an empty list
// for an agent means its model is not choosable (the machine's default runs).
// No model asked ⇒ nothing changes: the machine's default, byte for byte.
//
// A DeepSeek profile is never choosable here, even when listed: it needs the
// hub's region placement (task J7BN), which only the deepseek road does — the
// check refuses it at storing time as well as at asking time.

// MCPModelsKey is the allowlist's hub setting.
const MCPModelsKey = "fleet.mcp_models"

// mcpModelsDefault is the allowlist while nothing is stored.
const mcpModelsDefault = "claude=opus,sonnet,haiku;codex="

// mcpModelKnown is every model a node's launcher can run by name for an agent:
// Claude Code's aliases. The allowlist may narrow this, never widen it — the
// node's own pattern (server.mjs, dash-raw-session.sh) is the same three.
var mcpModelKnown = map[string]map[string]bool{
	credvault.Claude: {"opus": true, "sonnet": true, "haiku": true},
	credvault.Codex:  {},
}

func init() {
	hubSettings[MCPModelsKey] = hubSetting{def: mcpModelsDefault,
		help: "models an MCP agent may choose for the sessions it opens (session_new, schedules, worker_start): " +
			"agent=m1,m2;agent=… — claude takes opus, sonnet, haiku; an empty list = not choosable (the machine's default). " +
			"DeepSeek is never choosable here · 通过 MCP 开会话时可选的模型",
		check: func(_ *Server, v string) (string, string) {
			m, why := parseMCPModels(v)
			if why != "" {
				return "", MCPModelsKey + ": " + why
			}
			return formatMCPModels(m), ""
		}}
}

// parseMCPModels reads the allowlist: agent → its models, in order.
func parseMCPModels(v string) (map[string][]string, string) {
	out := map[string][]string{}
	v = strings.TrimSpace(v)
	if v == "" {
		return out, ""
	}
	for _, part := range strings.Split(v, ";") {
		part = strings.TrimSpace(part)
		if part == "" {
			continue
		}
		agent, list, ok := strings.Cut(part, "=")
		agent = strings.ToLower(strings.TrimSpace(agent))
		if !ok {
			return nil, "each part is agent=model,model (got " + part + ")"
		}
		known, isAgent := mcpModelKnown[agent]
		if !isAgent {
			return nil, "unknown agent " + agent + " (claude or codex)"
		}
		if _, dup := out[agent]; dup {
			return nil, "agent " + agent + " is listed twice"
		}
		models := []string{}
		seen := map[string]bool{}
		for _, m := range strings.Split(list, ",") {
			m = strings.ToLower(strings.TrimSpace(m))
			if m == "" || seen[m] {
				continue
			}
			if startModels[m] {
				return nil, m + " is never choosable over MCP (a DeepSeek session needs its region's placement)"
			}
			if !known[m] {
				return nil, "model " + m + " is not one " + agent + " can run by name (" + strings.Join(mcpKnownList(agent), ", ") + ")"
			}
			seen[m] = true
			models = append(models, m)
		}
		out[agent] = models
	}
	return out, ""
}

func mcpKnownList(agent string) []string {
	l := []string{}
	for m := range mcpModelKnown[agent] {
		l = append(l, m)
	}
	sort.Strings(l)
	if len(l) == 0 {
		return []string{"none"}
	}
	return l
}

// formatMCPModels is the stored form: agents in name order.
func formatMCPModels(m map[string][]string) string {
	agents := make([]string, 0, len(m))
	for a := range m {
		agents = append(agents, a)
	}
	sort.Strings(agents)
	parts := make([]string, 0, len(agents))
	for _, a := range agents {
		parts = append(parts, a+"="+strings.Join(m[a], ","))
	}
	return strings.Join(parts, ";")
}

// mcpModels is the allowlist in force.
func (s *Server) mcpModels() map[string][]string {
	m, why := parseMCPModels(s.setting(MCPModelsKey))
	if why != "" {
		m, _ = parseMCPModels(mcpModelsDefault)
	}
	return m
}

// checkMCPModel is a session's model in its stored form ("" = the machine's
// default), or why it is refused — an INVALID_ARGUMENT naming what is allowed.
// agent "" is claude (the default an MCP open takes).
func (s *Server) checkMCPModel(agent, model string) (string, *FleetFault) {
	m := strings.ToLower(strings.TrimSpace(model))
	if m == "" {
		return "", nil
	}
	if agent == "" {
		agent = credvault.Claude
	}
	if startModels[m] {
		return "", fault("INVALID_ARGUMENT", "model "+m+" cannot be chosen here: a DeepSeek session needs its region's placement")
	}
	allowed := s.mcpModels()[agent]
	for _, a := range allowed {
		if a == m {
			return m, nil
		}
	}
	if len(allowed) == 0 {
		return "", fault("INVALID_ARGUMENT", "model is not choosable for agent "+agent+": leave it out for the machine's default")
	}
	return "", fault("INVALID_ARGUMENT", "model for agent "+agent+" is one of "+strings.Join(allowed, ", ")+" (or leave it out for the machine's default)")
}

// mcpModelNotApplied is session_new's notice when a model was asked and the
// machine's answer does not say it applied one (a chat service from before
// this option ignores the field).
const mcpModelNotApplied = "model not applied: this machine's runtime is older; it ran on its default model"
