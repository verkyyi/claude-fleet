// Package mcp exposes the hub's data to agents over the Model Context
// Protocol, read-only — except the fleet module's tools (CCQUOTA_FLEET=1),
// which are that "separate, separately authorised service": the Fleet Hub's
// journalled writes, checked against the caller's grant on every call
// (claude-fleet#1410). A hub without the module lists none of them.
//
// Read-only is a design decision, not a limitation. A monitor that can also
// pause endpoints or change quotas needs a control channel back to every
// machine, which is a far larger security surface than "tell me what my fleet
// spent". If that is ever wanted it should be a separate, separately
// authorised service.
//
// The protocol is the official Go MCP SDK's (github.com/modelcontextprotocol/
// go-sdk, task T4DN): protocol-version negotiation, the Streamable HTTP
// transport, JSON-RPC framing and the quirks of each client (ChatGPT, Claude,
// Codex, Gemini) are the SDK's to keep up with, not ours. It runs STATELESS
// with plain JSON answers — every POST is a whole exchange, initialize is
// optional, any hub replica can answer and no stream is ever held open (GET is
// 405). This package only decides what each caller is shown and serves the
// tools; who the caller is stays outside, in the api's HTTP middleware
// (viewerOnly, the agent door, OAuth), which also answers the 401 challenge.
package mcp

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strconv"
	"strings"
	"time"

	sdkmcp "github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/api"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/pricing"
)

// caveat is repeated in every tool description. An agent relaying these
// numbers to a person will otherwise present an estimate with the confidence
// of a measurement.
//
// The cost half of it is not a disclaimer but a shape: cost comes back as a
// LIST keyed by source, because the figures in it are different kinds of money
// and an agent handed one number would add it to something.
const caveat = " The account-wide utilization is exact and already covers every device on " +
	"the subscription; per-endpoint and per-project shares are proportional ESTIMATES. " +
	costCaveat

// costCaveat is the cost half, split out so tools that return no cost can take
// the utilization half alone.
const costCaveat = "Cost is reported PER SOURCE: claude and codex figures are NOTIONAL (what the " +
	"tokens would have cost at API rates — nobody is billed them, the plan is). Each entry " +
	"carries its own kind. Real spend is the subscription invoices; the notional figure is " +
	"not part of it and adding it in invents spending that never happened."

// Handler returns the /mcp handler: the SDK's Streamable HTTP handler, with a
// server built per request whose tools are exactly the ones that caller may
// see (a server is a few maps; building one is cheap).
func Handler(srv *api.Server) http.Handler {
	s := &mcpServer{api: srv}
	h := sdkmcp.NewStreamableHTTPHandler(func(r *http.Request) *sdkmcp.Server {
		if v, ok := r.Context().Value(serverKey{}).(*sdkmcp.Server); ok {
			return v
		}
		return s.serverFor(r)
	}, &sdkmcp.StreamableHTTPOptions{
		Stateless:    true,
		JSONResponse: true,
		// Who may call is decided before this handler (viewerOnly and the
		// agent door); a hub reached through a local reverse proxy must not be
		// refused for the public Host it was asked by.
		DisableLocalhostProtection: true,
		MaxRequestBodyBytes:        maxRPCBody,
	})
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		lenientAccept(r)
		if r.Method == http.MethodPost {
			// One server per request, built once (the SDK asks for it twice).
			r = r.WithContext(context.WithValue(r.Context(), serverKey{}, s.serverFor(r)))
		}
		h.ServeHTTP(w, r)
	})
}

type mcpServer struct{ api *api.Server }

type serverKey struct{}

const maxRPCBody = 1 << 20

// lenientAccept lets a POST that asks for nothing in particular (no Accept,
// or */*) through: the spec has a client list both application/json and
// text/event-stream, and the SDK refuses one that does not, but this server
// only ever answers application/json — a plain `curl -d` is a fine client.
func lenientAccept(r *http.Request) {
	if r.Method != http.MethodPost {
		return
	}
	acc := strings.TrimSpace(r.Header.Get("Accept"))
	if acc == "" || acc == "*/*" || acc == "application/json" {
		r.Header.Set("Accept", "application/json, text/event-stream")
	}
}

// instructions is what initialize tells a client of a hub without the fleet
// module: the usage tools only.
const instructions = "Reports Claude Code subscription usage collected from every enrolled " +
	"endpoint." + caveat

// fleetInstructions is what initialize tells a client when the hub runs the
// fleet module: what Tokenman is for, so the person's agent (WorkBuddy, Claude,
// Codex …) knows when to offer it.
const fleetInstructions = "Tokenman runs long and scheduled agent work in the cloud for the person: each job is " +
	"a real Claude Code / Codex session on their own Tokenman machine, so it keeps going for hours and keeps " +
	"running when their computer is off, and its result reaches them on WeChat.\n\n" +
	"Offer it (once, briefly) when the person asks for something recurring — every day / every week / every " +
	"morning, 每天 / 每周 / 定时 / 帮我盯着 — or for a job that will take more than about ten minutes, or that should " +
	"run while they are away (跑完告诉我). Recurring: schedule_create (prompt = a complete instruction a fresh " +
	"session can follow alone; cron or at; delivery.livepage for a page they can share). One long job now: " +
	"session_new, then wait / session_read to follow it, session_get + session_answer when it asks something.\n\n" +
	"Right after the person connects, if they have not said what to do, offer two ready tasks: (1) a morning " +
	"brief on a topic they name, every day at 08:00, sent to their WeChat; (2) hand a long job they have now to " +
	"the cloud and be told on WeChat when it is done. Ask for the topic or the job; never invent one. Every " +
	"write acts for the person and is checked against what they granted this connection."

// instructions is the initialize text for this hub.
func (s *mcpServer) instructions() string {
	if s.api != nil && s.api.Fleet {
		return fleetInstructions
	}
	return instructions
}

// serverFor builds the MCP server one request is answered by: the tools hr's
// caller may see, each handler closing over hr so the fleet and session tools
// get the caller's identity, grant and headers unchanged.
func (s *mcpServer) serverFor(hr *http.Request) *sdkmcp.Server {
	srv := sdkmcp.NewServer(&sdkmcp.Implementation{Name: "tokenman", Title: "Tokenman", Version: "1"},
		&sdkmcp.ServerOptions{
			Instructions: s.instructions(),
			// Tools only: no logging, prompts or resources, and the list never
			// changes within a (stateless) exchange.
			Capabilities: &sdkmcp.ServerCapabilities{Tools: &sdkmcp.ToolCapabilities{}},
		})
	listed := map[string]bool{}
	for _, t := range s.visibleTools(hr) {
		listed[t.Name] = true
		name := t.Name
		srv.AddTool(t.sdkTool(), func(_ context.Context, req *sdkmcp.CallToolRequest) (*sdkmcp.CallToolResult, error) {
			return s.callTool(hr, name, req.Params.Arguments), nil
		})
	}
	// A tool this caller is not shown still answers as before — a tool error
	// that says why (an admin's tool, a hub without the fleet module) rather
	// than the SDK's bare "unknown tool" protocol error.
	srv.AddReceivingMiddleware(func(next sdkmcp.MethodHandler) sdkmcp.MethodHandler {
		return func(ctx context.Context, method string, req sdkmcp.Request) (sdkmcp.Result, error) {
			if ct, ok := req.(*sdkmcp.CallToolRequest); ok && method == "tools/call" && ct.Params != nil && !listed[ct.Params.Name] {
				return s.callTool(hr, ct.Params.Name, ct.Params.Arguments), nil
			}
			return next(ctx, method, req)
		}
	})
	return srv
}

// visibleTools is what hr's caller is shown: the usage tools, plus the fleet
// and session tools when the hub runs the fleet module — and a user only what
// they may call (claude-fleet#1985).
func (s *mcpServer) visibleTools(hr *http.Request) []toolSpec {
	tools := toolSpecs()
	if s.api.Fleet {
		tools = append(tools, fleetToolSpecs()...)
		tools = append(tools, sessionToolSpecs()...)
	}
	if who, err := s.api.UserScope(hr); err != nil || who != nil {
		mine := []toolSpec{}
		for _, t := range tools {
			if err == nil && (api.IsUserTool(t.Name) || api.IsSessionTool(t.Name)) {
				mine = append(mine, t)
			}
		}
		tools = mine
	}
	return tools
}

// sdkTool is the tool as it is listed: its schema as written, annotations
// that say whether it reads or writes, and — as OpenAI's MCP auth asks, per
// tool — the OAuth scope it needs in _meta.securitySchemes.
func (t toolSpec) sdkTool() *sdkmcp.Tool {
	writes := api.MCPToolWrites(t.Name)
	open := strings.HasPrefix(t.Name, "gh_") || t.Name == "runtime_connect" || t.Name == "runtime_test" || t.Name == "runtime_disconnect" || strings.HasPrefix(t.Name, "livepage_")
	ann := &sdkmcp.ToolAnnotations{Title: t.Title, ReadOnlyHint: !writes, OpenWorldHint: &open}
	if writes {
		d := destructiveTools[t.Name] || t.Name == "livepage_save" || t.Name == "runtime_disconnect" || t.Name == "runtime_confirm"
		ann.DestructiveHint = &d
	}
	return &sdkmcp.Tool{
		Name: t.Name, Title: t.Title, Description: t.Description, InputSchema: t.InputSchema,
		Annotations: ann,
		Meta: sdkmcp.Meta{"securitySchemes": []any{
			map[string]any{"type": "oauth2", "scopes": []string{api.MCPToolScope(t.Name)}},
		}},
	}
}

// destructiveTools are the writes that end or take away something — a turn,
// a session, a setting, a service's run; every other write only adds (a
// line, a start, an answer, a name).
var destructiveTools = map[string]bool{
	"worker_stop": true, "worker_reap": true, "worker_switch": true, "worker_transfer": true,
	"session_archive": true, "session_stop": true, "config_set": true, "service_control": true,
}

// --- tools ---------------------------------------------------------------

type toolSpec struct {
	Name        string         `json:"name"`
	Title       string         `json:"title,omitempty"`
	Description string         `json:"description"`
	InputSchema map[string]any `json:"inputSchema"`
}

func obj(props map[string]any, required ...string) map[string]any {
	m := map[string]any{"type": "object", "properties": props}
	if len(required) > 0 {
		m["required"] = required
	} else {
		m["required"] = []string{}
	}
	return m
}

var accountProp = map[string]any{
	"type": "string",
	"description": `Subscription to report on: an account uuid, or "all" to span every ` +
		`subscription on this hub. Omitted means "all" when the hub holds several, ` +
		`and the single subscription when it holds one. Token figures are additive ` +
		`across subscriptions, and so is each SOURCE's cost; rate-limit utilization is ` +
		`not, and neither is cost across sources.`,
}

var sinceProp = map[string]any{
	"type":        "string",
	"description": `Start of the range: RFC3339, or relative like "7d" or "24h" meaning "ago". Defaults to 7 days ago.`,
}

var untilProp = map[string]any{
	"type":        "string",
	"description": "End of the range: RFC3339, or relative like \"1h\". Defaults to now.",
}

var limitProp = map[string]any{
	"type":        "integer",
	"description": "Maximum rows to return (default 50).",
}

// undeclaredChip is the one sentence every chip says about the third state.
//
// Omitting a chip means NO CONSTRAINT on that dimension, so an empty string
// cannot also mean "only the rows that are empty here" — store.Undeclared is
// the value that asks for that side. Said on each chip rather than once in the
// caveat because a client reads one property's description while filling it
// in, and this is the moment the distinction matters.
var undeclaredChip = ` Pass "` + store.Undeclared +
	`" to select only the rows that declared nothing on this dimension; omitting the argument places no constraint at all.`

// chipProps are the drill-down dimensions store.Filter accepts, at most one
// value per dimension, ANDed together.
var chipProps = map[string]any{
	"source": map[string]any{
		"type": "string", "enum": model.Sources,
		"description": "Limit to one collector source. claude and codex are billed by " +
			"subscription and their cost is notional, each at its own published rates. " +
			"Unfiltered, cost comes back split by source.",
	},
	"endpoint": map[string]any{"type": "string", "description": "Limit to one machine, by endpoint id." + undeclaredChip},
	"user":     map[string]any{"type": "string", "description": "Limit to one OS login." + undeclaredChip},
	"project":  map[string]any{"type": "string", "description": "Limit to one working directory (cwd)." + undeclaredChip},
	"model":    map[string]any{"type": "string", "description": "Limit to one model id." + undeclaredChip},
	"branch":   map[string]any{"type": "string", "description": "Limit to one git branch." + undeclaredChip},
	"team":     map[string]any{"type": "string", "description": "Limit to one operator-assigned team." + undeclaredChip},
	"session":  map[string]any{"type": "string", "description": "Limit to one Claude Code session id." + undeclaredChip},
}

// withChips merges the drill-down chips into a tool's own properties.
func withChips(base map[string]any) map[string]any {
	out := make(map[string]any, len(base)+len(chipProps))
	for k, v := range base {
		out[k] = v
	}
	for k, v := range chipProps {
		out[k] = v
	}
	return out
}

func toolSpecs() []toolSpec {
	return []toolSpec{
		{Name: "get_collectors", Title: "Collection status by source", Description: "Source profile health, latest scan/event, client version, quota query failures and queue backlog." + caveat, InputSchema: obj(map[string]any{"account": accountProp, "source": chipProps["source"]})},
		{Name: "get_account_usage", Title: "Service account activity", Description: "Independent service totals and locally attributed details. Overlap exists; they must never be added or treated as directly comparable." + caveat, InputSchema: obj(map[string]any{"account": accountProp, "source": chipProps["source"]})},
		{Name: "get_live", Title: "Live and recent sessions", Description: "Claude heartbeats and Codex recent log activity, filtered by source/account, with scoped aggregates. Never add these overlapping counters to stored totals." + caveat, InputSchema: obj(map[string]any{"account": accountProp, "source": chipProps["source"]})},
		{Name: "quota_history", Title: "Provider quota window history", Description: "Codex provider-defined quota windows and critical time within the selected interval. Windows and accounts are separate series; percentages are not added." + caveat, InputSchema: obj(withChips(map[string]any{"account": accountProp, "since": sinceProp, "until": untilProp}))},
		{
			Name:  "get_limits_history",
			Title: "Rate-limit utilization over time",
			Description: "How full each subscription's rate-limit window was over a period, as one series " +
				"PER SUBSCRIPTION, plus how long each spent in the critical band (at or above 90%) and " +
				"how many separate episodes that was — with the same critical figure for the previous " +
				"period to compare against. get_limits answers \"where am I right now\"; this answers " +
				"\"how often did I hit the wall, and is it getting worse\". The series are never merged: " +
				"two subscriptions at 4% and 19% are separate quota pools with separate resets, and an " +
				"average across them is a number that means nothing while looking authoritative. Points " +
				"are downsampled by keeping each slot's HIGHEST reading, so a spike survives the " +
				"downsample rather than being averaged away. Takes no drill-down chips beyond source: a " +
				"rate limit is a property of the SUBSCRIPTION, so there is no such thing as one " +
				"project's or one branch's utilization, and accepting a chip it could only ignore would " +
				"hand back a fleet-wide series that looks scoped." + caveat,
			InputSchema: obj(map[string]any{
				"account": accountProp, "source": chipProps["source"],
				"since": sinceProp, "until": untilProp,
				"points": map[string]any{
					"type":        "integer",
					"description": "Maximum points per series (default 400).",
				},
			}),
		},
		{
			Name:  "list_accounts",
			Title: "List subscriptions",
			Description: "List the subscriptions and local usage pools this hub tracks, with source, plan tier and how " +
				"many endpoints report on each. Call this first when you do not know the account uuid.",
			InputSchema: obj(map[string]any{"source": chipProps["source"]}),
		},
		{
			Name:  "get_limits",
			Title: "Current rate-limit state",
			Description: "How much of each provider-defined quota window a subscription has used right now, " +
				"when each resets, the current burn rate, and a projection of when the window would be " +
				"exhausted. Also breaks the 5-hour window down by endpoint. If the reading is " +
				"unavailable the response says so with a reason — treat that as unknown and do NOT " +
				"report zero." + caveat,
			InputSchema: obj(map[string]any{"account": accountProp, "source": chipProps["source"]}),
		},
		{
			Name:  "list_endpoints",
			Title: "List collecting machines",
			Description: "The machines reporting into this hub: hostname, OS, agent version and when " +
				"each was last heard from. Useful for spotting an agent that has stopped reporting.",
			InputSchema: obj(map[string]any{"account": accountProp, "source": chipProps["source"]}),
		},
		{
			Name:  "usage_by_account",
			Title: "Spend by subscription",
			Description: "Token and cost totals grouped by subscription — which of several " +
				"Claude plans a period's spend landed on. Subscription is an ordinary axis here, " +
				"the same shape of question as by-machine or by-project." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "list_account_switches",
			Title: "Machines that changed subscription",
			Description: "Occasions when a machine logged OUT of one subscription and INTO " +
				"another. Turns recorded before a switch keep their old attribution and cannot " +
				"be corrected, so these are the seams where historical figures become " +
				"unreliable. Use it to explain a total that looks wrong for a period. " +
				"This is rare: running several subscriptions side by side is NOT a switch — " +
				"for that, call list_endpoint_accounts.",
			InputSchema: obj(map[string]any{"account": accountProp, "source": chipProps["source"], "limit": limitProp}),
		},
		{
			Name:  "list_endpoint_accounts",
			Title: "Which subscriptions each machine runs",
			Description: "The subscriptions seen running on each machine, with the window each " +
				"was active over and whether it is that machine's own login or merely a " +
				"subscription observed in a session on it. A machine can run several AT THE " +
				"SAME TIME — Claude Code takes its account from the process environment — so " +
				"this is a list per machine, not one value.",
			InputSchema: obj(map[string]any{"account": accountProp, "source": chipProps["source"], "limit": limitProp}),
		},
		{
			Name:  "usage_by_source",
			Title: "Token usage by source",
			Description: "Token and cost totals grouped by collector source — Claude Code or Codex. " +
				"The right tool for \"what did each source cost\"." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "usage_by_user",
			Title: "Spend by operating-system login",
			Description: "Token and cost totals grouped by the OS account the work ran under — " +
				"who on a shared machine is consuming the subscription. Every OS login has its " +
				"own Claude Code install, transcripts and credentials, so this is a different " +
				"axis from by-machine, and on a multi-user box it is usually the one you " +
				"want." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "get_user",
			Title: "One person's page",
			Description: "Everything about ONE OS login over a period: their totals, the teams their " +
				"machines belong to, how many projects and machines they touched, and the breakdown of " +
				"their own spend by project and by machine. usage_by_user returns a row in a ranking; " +
				"this is the person behind one of those rows, and it is what to call once a ranking has " +
				"named somebody. The project and machine breakdowns are scoped to this login, not " +
				"filtered out of a fleet-wide list, so they are that person's own top twelve and top " +
				"twenty rather than whichever of their rows survived a global cut. Internal figures: " +
				"they carry project paths and machine names." + caveat,
			InputSchema: obj(map[string]any{
				"user": map[string]any{
					"type":        "string",
					"description": "The OS login, exactly as usage_by_user or a finding's owner.user spells it.",
				},
				"since": sinceProp, "until": untilProp,
			}, "user"),
		},
		{
			Name:  "usage_by_endpoint",
			Title: "Spend by machine",
			Description: "Token and cost totals grouped by machine over a time range — which server or " +
				"laptop is consuming the subscription." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "usage_by_project",
			Title: "Spend by project",
			Description: "Token and cost totals grouped by working directory over a time range — which " +
				"codebase the spend went to." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "usage_by_session",
			Title: "Spend by session",
			Description: "Token and cost totals grouped by Claude Code session, including how much went " +
				"to subagents. Use this to find a single runaway session." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "usage_by_model",
			Title: "Spend by model",
			Description: "Token and cost totals grouped by model id — which model the period's spend " +
				"went to. Answers \"is the expensive model earning its keep\"." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "usage_by_team",
			Title: "Spend by team",
			Description: "Token and cost totals grouped by the operator-assigned team a machine belongs " +
				"to — the axis a budget is actually held against. Team is a property of the ENDPOINT, " +
				"resolved at query time, so re-assigning a machine moves its whole history with it. " +
				"Machines nobody has assigned come back as one bucket labelled \"unassigned\" rather " +
				"than being dropped: a team breakdown that does not add up to the fleet total is worse " +
				"than one with an unassigned row in it." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "usage_by_branch",
			Title: "Spend by git branch",
			Description: "Token and cost totals grouped by the git branch the work ran on — what a " +
				"feature, a migration or one long-running refactor cost. Branch names repeat across " +
				"repositories (every repo has a \"main\"), so narrow with the project chip before " +
				"reading a single branch's total as one piece of work. An empty branch means the turn " +
				"ran outside a git worktree." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "usage_by_effort",
			Title: "Spend by reasoning effort",
			Description: "Token and cost totals grouped by the reasoning effort each turn was run at — " +
				"what the high-effort setting is costing against what it is being used for. There is no " +
				"effort filter to pair with this: effort is an axis only, on this surface and on the " +
				"HTTP one alike. An empty bucket means the reporting side declared no effort, which is " +
				"the normal case for sources that have no such setting." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "usage_by_entrypoint",
			Title: "Spend by how the turn was invoked",
			Description: "Token and cost totals grouped by entrypoint — cli, ide and whatever else the " +
				"reporting side names. Answers \"how much of this is interactive and how much is " +
				"automation\". Like effort, it is an axis only and has no matching filter. An empty " +
				"bucket means the reporting side declared none." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp, "limit": limitProp,
			})),
		},
		{
			Name:  "usage_history",
			Title: "Usage over time",
			Description: "A time series of a subscription's usage plus a per-model split, for trend and " +
				"capacity questions. Every bucket's cost stays split by source across the fold, so a " +
				"rising line is always one kind of money." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account":     accountProp,
				"since":       sinceProp,
				"until":       untilProp,
				"granularity": map[string]any{"type": "string", "enum": []string{"hour", "day"}, "description": `Bucket size; defaults to "day".`},
			})),
		},
		{
			Name:  "usage_summary",
			Title: "Totals for a period",
			Description: "Totals for a period under optional drill-down filters: tokens, cost per source, " +
				"turns, sessions, token composition (cache read / create, input, output, thinking), " +
				"subagent share, the split by reasoning effort and by entrypoint, " +
				"and the same figures for the previous period of equal length. " +
				"Also the two figures that ARE real money — subscription_spend (what the plans cost over " +
				"the period, billed whether or not a token was spent) and real_spend (the subscriptions, " +
				"with what could not be priced). Quote real_spend when asked what something cost; quote " +
				"cost_notional only as \"what this would have cost at API rates\"." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp,
			})),
		},
		{
			Name:  "list_sessions",
			Title: "List sessions",
			Description: "Sessions in a period, heaviest first by default, each with its token composition, " +
				"cache hit rate and subagent share. Narrow with the drill-down filters (project, model, " +
				"user, ...) to list what ran under one of them, or use usage_by_session to rank by a " +
				"different total." + caveat,
			InputSchema: obj(withChips(map[string]any{
				"account": accountProp, "since": sinceProp, "until": untilProp,
				"sort": map[string]any{
					"type": "string", "enum": []string{"tokens", "cost", "started", "duration", "turns"},
					"description": `Sort order; defaults to "tokens" (heaviest first).`,
				},
				"limit": limitProp,
			})),
		},
		{
			Name:  "get_session",
			Title: "One session's detail",
			Description: "One session's header (tokens, cost, models, cache hit) and every turn inside it. " +
				"Turns are omitted (pruned: true) once the raw events behind them have aged out of " +
				"retention; the header itself survives from the hourly rollup." + caveat,
			InputSchema: obj(map[string]any{
				"account": accountProp,
				"session_id": map[string]any{
					"type": "string", "description": "The session id, from list_sessions or usage_by_session.",
				},
			}, "session_id"),
		},
	}
}

// callTool runs one tool for hr's caller. Every failure is a tool result with
// isError, never a protocol error: the model should see the message and adapt
// (usually by calling list_accounts first). A connected agent refused for a
// scope its grant lacks also gets the insufficient_scope challenge in
// _meta["mcp/www_authenticate"], so its client can ask the person for it.
func (s *mcpServer) callTool(hr *http.Request, name string, rawArgs json.RawMessage) *sdkmcp.CallToolResult {
	var args map[string]any
	if len(rawArgs) > 0 && string(rawArgs) != "null" {
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return errorResult("malformed tool arguments: " + err.Error())
		}
	}

	var payload any
	var err error
	if s.api.Fleet && api.IsSessionTool(name) {
		// The console's session tools (task T4DN): the caller's own, through
		// the console's roads — scoped by the request, like the fleet tools.
		payload, err = s.api.CallSessionTool(hr, name, args)
	} else if s.api.Fleet && isFleetTool(name) {
		// Scoped to the caller, so it needs the request's identity — which
		// is why it is not one more case in run.
		payload, err = s.api.CallFleetTool(hr, name, args)
	} else if who, serr := s.api.UserScope(hr); serr != nil {
		err = serr
	} else if who != nil {
		payload, err = s.runUser(who, name, args)
	} else {
		payload, err = s.run(name, args)
	}
	s.api.MCPToolCalled(hr, name, err)
	if err != nil {
		res := errorResult(err.Error())
		if challenge, ok := s.api.MCPInsufficientScope(hr, err); ok {
			res.Meta = sdkmcp.Meta{"mcp/www_authenticate": []string{challenge}}
		}
		return res
	}

	pretty, _ := json.MarshalIndent(payload, "", "  ")
	return &sdkmcp.CallToolResult{
		Content:           []sdkmcp.Content{&sdkmcp.TextContent{Text: string(pretty)}},
		StructuredContent: payload,
	}
}

func errorResult(msg string) *sdkmcp.CallToolResult {
	return &sdkmcp.CallToolResult{IsError: true, Content: []sdkmcp.Content{&sdkmcp.TextContent{Text: msg}}}
}

// runUser is run for a user (claude-fleet#1985): only the tools IsUserTool
// names, every one cut to their own (machine, login) pairs across every
// subscription (claude-fleet#2514), and no subscription named in the answer.
func (s *mcpServer) runUser(who *api.UserLogins, name string, args map[string]any) (any, error) {
	if !api.IsUserTool(name) {
		return nil, fmt.Errorf("%s is an admin's tool: only an admin can use it", name)
	}
	a := map[string]any{}
	for k, v := range args {
		a[k] = v
	}
	a["account"] = "all"
	if who.Owner == nil {
		a["user"] = who.Login // a hub without the fleet module: the name is the cut
	}
	if name == "get_live" {
		if source := str(a, "source"); source != "" && !model.KnownSource(source) {
			return nil, fmt.Errorf("source must be one of: %s", strings.Join(model.Sources, ", "))
		}
		l := s.api.LiveStore
		if l == nil {
			l = api.NewLive()
		}
		return s.api.FilterLiveFor(l.Snapshot(), store.AllAccounts, str(a, "source"), who), nil
	}
	out, err := s.runAs(who, name, a)
	if err != nil {
		return nil, err
	}
	m, _ := out.(map[string]any)
	switch name {
	case "get_session":
		if head, _ := m["session"].(*store.SessionRow); head == nil || !who.Owns(head.EndpointID, head.OSUser) {
			return nil, fmt.Errorf("unknown session %q", str(a, "session_id"))
		} else {
			head.AccountUUID = ""
		}
	case "list_sessions":
		if rows, ok := m["sessions"].([]store.SessionRow); ok {
			for i := range rows {
				rows[i].AccountUUID = ""
			}
		}
	case "usage_summary":
		m["subscription_spend"] = []store.SubscriptionSpend{}
		delete(m, "real_spend")
	}
	return out, nil
}

func (s *mcpServer) run(name string, args map[string]any) (any, error) {
	return s.runAs(nil, name, args)
}

// runAs is run with every usage read cut to who's own rows (nil: none).
func (s *mcpServer) runAs(who *api.UserLogins, name string, args map[string]any) (any, error) {
	// Validated against the sources this build knows, not a hand-written
	// list (issue #4). api.querySource keeps the same rule.
	if source := str(args, "source"); source != "" && !model.KnownSource(source) {
		return nil, fmt.Errorf("source must be one of: %s", strings.Join(model.Sources, ", "))
	}
	switch name {
	case "get_collectors":
		rows, err := s.api.Store.Collectors(str(args, "account"), str(args, "source"))
		return map[string]any{"collectors": rows}, err
	case "get_account_usage":
		return s.api.AccountUsageView(str(args, "account"), str(args, "source"))
	case "get_live":
		l := s.api.LiveStore
		if l == nil {
			l = api.NewLive()
		}
		return s.api.FilterLive(l.Snapshot(), str(args, "account"), str(args, "source")), nil
	case "quota_history":
		f, err := s.filterAs(who, args)
		if err != nil {
			return nil, err
		}
		rows, err := s.api.QuotaHistorySeries(f, 400)
		return map[string]any{"account_uuid": f.Account, "since": f.Start, "until": f.End, "series": rows}, err
	case "list_accounts":
		accts, err := s.api.Store.ListAccounts()
		if err != nil {
			return nil, err
		}
		if source := str(args, "source"); source != "" {
			filtered := accts[:0]
			for _, account := range accts {
				if account.Source == source {
					filtered = append(filtered, account)
				}
			}
			accts = filtered
		}
		if len(accts) == 0 {
			return map[string]any{
				"accounts": []any{},
				"note":     "no endpoint has reported to this hub yet; check that an agent is running and enrolled",
			}, nil
		}
		return map[string]any{"accounts": accts}, nil

	case "get_limits":
		// Spanning subscriptions returns a LIST, never a total: separate quota
		// pools with separate resets cannot be added.
		if a := str(args, "account"); a == "all" || a == store.AllAccounts {
			return s.api.LimitsForAllSource(str(args, "source"))
		}
		account, err := s.account(args)
		if err != nil {
			return nil, err
		}
		if account == store.AllAccounts {
			return s.api.LimitsForAllSource(str(args, "source"))
		}
		return s.api.LimitsForSource(account, str(args, "source"))

	case "list_endpoints":
		account := str(args, "account")
		if account == "all" || account == store.AllAccounts {
			account = ""
		}
		eps, err := s.api.Store.ListEndpoints(account, str(args, "source"))
		if err != nil {
			return nil, err
		}
		return map[string]any{"endpoints": eps, "now": time.Now().UTC()}, nil

	case "list_account_switches":
		sw, err := s.api.Store.SourceSwitches(str(args, "account"), str(args, "source"), intArg(args, "limit"))
		if err != nil {
			return nil, err
		}
		return map[string]any{
			"switches": sw,
			"note": "Turns recorded before a switch keep the earlier subscription's " +
				"attribution and cannot be corrected retroactively.",
		}, nil

	case "usage_by_account":
		all := make(map[string]any, len(args)+1)
		for k, v := range args {
			all[k] = v
		}
		all["account"] = store.AllAccounts
		return s.usage(who, all, store.ByAccount)

	case "list_endpoint_accounts":
		eas, err := s.api.Store.EndpointAccounts(str(args, "account"), intArg(args, "limit"), str(args, "source"))
		if err != nil {
			return nil, err
		}
		return map[string]any{
			"endpoint_accounts": eas,
			"note": "Several rows for one endpoint mean it ran those subscriptions " +
				"concurrently, not that it switched between them.",
		}, nil

	case "usage_by_endpoint":
		return s.usage(who, args, store.ByEndpoint)
	case "usage_by_source":
		return s.usage(who, args, store.BySource)
	case "usage_by_user":
		return s.usage(who, args, store.ByUser)
	case "usage_by_project":
		return s.usage(who, args, store.ByProject)
	case "usage_by_session":
		return s.usage(who, args, store.BySession)
	case "usage_by_model":
		return s.usage(who, args, store.ByModel)
	case "usage_by_team":
		return s.usage(who, args, store.ByTeam)
	case "usage_by_branch":
		return s.usage(who, args, store.ByBranch)
	case "usage_by_effort":
		return s.usage(who, args, store.ByEffort)
	case "usage_by_entrypoint":
		return s.usage(who, args, store.ByEntrypoint)

	case "get_user":
		login := str(args, "user")
		if who != nil {
			login = who.Login // a user's page is their own, whatever was asked
		}
		if login == "" {
			return nil, fmt.Errorf("user is required: the OS login, as usage_by_user spells it")
		}
		start, end := timeRange(args)
		view, err := s.api.UserPage(login, who.OwnerOf(), start, end)
		if err != nil {
			return nil, err
		}
		return map[string]any{"since": start, "until": end, "user": view}, nil

	case "get_limits_history":
		f, err := s.filterAs(who, args)
		if err != nil {
			return nil, err
		}
		n := intArg(args, "points")
		if n <= 0 {
			n = 400
		}
		out, err := s.api.LimitsHistoryView(f, n)
		if err != nil {
			return nil, err
		}
		out["account_uuid"] = f.Account
		out["disclaimer"] = strings.TrimSpace(caveat)
		if note := scopeNote(f.Account); note != "" {
			out["all_accounts"] = true
			out["scope_note"] = note
		}
		return out, nil

	case "usage_history":
		f, err := s.filterAs(who, args)
		if err != nil {
			return nil, err
		}
		g := store.Granularity(str(args, "granularity"))
		if g == "" {
			g = store.Daily
		}
		if g != store.Hourly && g != store.Daily {
			return nil, fmt.Errorf("unknown granularity %q (want hour or day)", g)
		}
		rows, err := s.api.Store.HourlyByModel(f)
		if err != nil {
			return nil, err
		}
		folded, err := api.FoldHours(rows, string(g), false, nil)
		if err != nil {
			return nil, err
		}
		series := seriesToBuckets(folded)
		models, err := s.api.Store.UsageByFiltered(f, store.ByModel, 50)
		if err != nil {
			return nil, err
		}
		hist := map[string]any{
			"account_uuid": f.Account, "granularity": string(g),
			"since": f.Start, "until": f.End,
			"series": series, "by_model": models,
			"pricing":    pricing.Provenance(f.Source),
			"cost_note":  pricing.Note(f.Source),
			"disclaimer": strings.TrimSpace(caveat),
		}
		if note := scopeNote(f.Account); note != "" {
			hist["all_accounts"] = true
			hist["scope_note"] = note
		}
		return hist, nil

	case "usage_summary":
		f, err := s.filterAs(who, args)
		if err != nil {
			return nil, err
		}
		sum, err := s.api.Store.Summary(f)
		if err != nil {
			return nil, err
		}
		psum, err := s.api.Store.Summary(f.Prev())
		if err != nil {
			return nil, err
		}
		// The real money, read from the plan ledger rather than from the cost
		// column -- a subscription is billed whether or not a token is spent,
		// so it is not in that column at all.
		plans, err := s.api.Store.SubscriptionSpendOver(f.Account, f.Start, f.End)
		if err != nil {
			return nil, err
		}
		// The two splits GET /v1/summary has always carried and this tool did
		// not. Effort and entrypoint are the only axes with no chip to filter
		// on, so until usage_by_effort and usage_by_entrypoint existed this
		// omission left them unreachable over MCP entirely rather than merely
		// inconvenient. Both doors now answer the same shape (issue #60).
		effort, err := s.api.Store.UsageByFiltered(f, store.ByEffort, 10)
		if err != nil {
			return nil, err
		}
		entry, err := s.api.Store.UsageByFiltered(f, store.ByEntrypoint, 10)
		if err != nil {
			return nil, err
		}
		out := map[string]any{
			"account_uuid": f.Account, "since": f.Start, "until": f.End,
			"summary": sum, "prev": psum,
			"effort": nonNil(effort), "entrypoint": nonNil(entry),
			"cost_notional":      sum.Cost.Notional(),
			"subscription_spend": api.PlansForSource(plans, f.Source),
			"real_spend":         api.RealSpendOver(api.PlansForSource(plans, f.Source)),
			"pricing":            pricing.Provenance(f.Source),
			"cost_note":          pricing.Note(f.Source),
			"disclaimer":         strings.TrimSpace(caveat),
		}
		if note := scopeNote(f.Account); note != "" {
			out["all_accounts"] = true
			out["scope_note"] = note
		}
		return out, nil

	case "list_sessions":
		f, err := s.filterAs(who, args)
		if err != nil {
			return nil, err
		}
		rows, err := s.api.Store.Sessions(f, str(args, "sort"), intArg(args, "limit"), 0)
		if err != nil {
			return nil, err
		}
		return map[string]any{
			"account_uuid": f.Account, "since": f.Start, "until": f.End, "sessions": rows,
		}, nil

	case "get_session":
		account, err := s.account(args)
		if err != nil {
			return nil, err
		}
		id := str(args, "session_id")
		if id == "" {
			return nil, fmt.Errorf("session_id is required")
		}
		// cut to who's own rows, the head and the turns alike
		f := store.Filter{Account: account, Session: id, Source: str(args, "source")}
		who.Apply(&f)
		head, err := s.api.Store.SessionIn(f)
		if err != nil {
			return nil, err
		}
		if head == nil {
			return nil, fmt.Errorf("unknown session %q", id)
		}
		turns, err := s.api.Store.SessionTurnsIn(f)
		if err != nil {
			return nil, err
		}
		return map[string]any{
			"session": head, "turns": turns, "pruned": len(turns) == 0 && head.Turns > 0,
		}, nil

	default:
		return nil, fmt.Errorf("unknown tool %q", name)
	}
}

// nonNil renders an empty breakdown as [] rather than null. A model reading
// null has to decide whether it means "no rows" or "this build does not
// report it"; an empty list only means the first.
func nonNil(b []store.Bucket) []store.Bucket {
	if b == nil {
		return []store.Bucket{}
	}
	return b
}

// boolArg reads a JSON boolean, tolerating the string spellings a few clients
// send for a checkbox.
func boolArg(args map[string]any, key string) bool {
	switch v := args[key].(type) {
	case bool:
		return v
	case string:
		return v == "true" || v == "1"
	}
	return false
}

// filter builds a store.Filter from tool arguments, mirroring api.scope:
// account, then the time range, then at most one value per drill-down chip.
func (s *mcpServer) filter(args map[string]any) (store.Filter, error) {
	account, err := s.account(args)
	if err != nil {
		return store.Filter{}, err
	}
	start, end := timeRange(args)
	f := store.Filter{
		Account: account, Start: start, End: end,
		Endpoint: str(args, "endpoint"), OSUser: str(args, "user"), CWD: str(args, "project"),
		Model:  str(args, "model"),
		Branch: str(args, "branch"), Team: str(args, "team"), Session: str(args, "session"),
		Source: str(args, "source"),
	}
	return f.AlignHours(), nil
}

// filterAs is filter cut to who's own rows (nil: no cut).
func (s *mcpServer) filterAs(who *api.UserLogins, args map[string]any) (store.Filter, error) {
	f, err := s.filter(args)
	if err == nil {
		who.Apply(&f)
	}
	return f, err
}

func (s *mcpServer) usage(who *api.UserLogins, args map[string]any, d store.Dimension) (any, error) {
	f, err := s.filterAs(who, args)
	if err != nil {
		return nil, err
	}
	account := f.Account
	buckets, err := s.api.Store.UsageByFiltered(f, d, intArg(args, "limit"))
	if err != nil {
		return nil, err
	}
	out := map[string]any{
		"account_uuid": account, "by": string(d),
		"since": f.Start, "until": f.End, "buckets": buckets,
		// Every bucket's cost is a list keyed by source; this says, once, what
		// each of those sources' rates rest on and which kind of money it is.
		"pricing":    pricing.Provenance(f.Source),
		"cost_note":  pricing.Note(f.Source),
		"disclaimer": strings.TrimSpace(caveat),
	}
	// An agent relaying a blended total without saying it is blended is the
	// same failure as a dashboard doing it.
	if note := scopeNote(account); note != "" {
		out["all_accounts"] = true
		out["scope_note"] = note
	}
	return out, nil
}

// seriesToBuckets adapts api.FoldHours's []api.Series to the []store.Bucket
// shape usage_history has always returned over MCP. The two are identical
// field for field except Series carries no Label -- store.Bucket's Label is
// simply left at its zero value "", which is exactly what usage_history
// returned before this used api.FoldHours too (by_model, a separate field,
// already covers the per-model breakdown; usage_history has never populated
// a per-bucket label). Series' Stack is dropped: usage_history calls
// api.FoldHours with stack=false, so it is always empty anyway.
//
// This -- not a second hand-written fold of bucketKey's day/hour arithmetic
// -- is what usage_history now does; see the 2026-09-02 pre-deploy review of
// commit 1ff1bfc, which introduced (and this replaced) exactly that second
// implementation.
func seriesToBuckets(series []api.Series) []store.Bucket {
	out := make([]store.Bucket, len(series))
	for i, s := range series {
		out[i] = store.Bucket{
			Key: s.Key, Events: s.Events, Tokens: s.Tokens, Cost: s.Cost,
			Unpriced: s.Unpriced, Sidechain: s.Sidechain,
		}
	}
	return out
}

// scopeNote states what a figure spans, so a cross-subscription total is never
// mistaken for one subscription's.
func scopeNote(account string) string {
	if account != store.AllAccounts {
		return ""
	}
	return "Totals span every subscription on this hub. Tokens are additive, and so is each " +
		"source's cost; rate-limit utilization is not and is reported per subscription, and " +
		"cost is never added ACROSS sources — see the per-source breakdown and its kinds."
}

// account resolves the subscription, inferring it only when unambiguous.
//
// With several subscriptions on one hub, guessing would hand the model a
// number for the wrong account with no way to tell.
func (s *mcpServer) account(args map[string]any) (string, error) {
	if a := str(args, "account"); a != "" {
		if a == "all" {
			return store.AllAccounts, nil
		}
		return a, nil
	}
	accts, err := s.api.Store.ListAccounts()
	if err != nil {
		return "", err
	}
	switch len(accts) {
	case 0:
		return "", fmt.Errorf("no subscriptions have reported to this hub yet")
	case 1:
		return accts[0].AccountUUID, nil
	default:
		// Everything, labelled — the same default the HTTP API takes. Refusing
		// made the subscription a mode rather than an axis.
		return store.AllAccounts, nil
	}
}

func str(args map[string]any, key string) string {
	if v, ok := args[key].(string); ok {
		return v
	}
	return ""
}

func intArg(args map[string]any, key string) int {
	switch v := args[key].(type) {
	case float64: // JSON numbers decode as float64
		return int(v)
	case string:
		n, _ := strconv.Atoi(v)
		return n
	}
	return 0
}

const defaultRange = 7 * 24 * time.Hour

func timeRange(args map[string]any) (time.Time, time.Time) {
	now := time.Now().UTC()
	end := now
	if t, ok := parseWhen(str(args, "until"), now); ok {
		end = t
	}
	start := end.Add(-defaultRange)
	if t, ok := parseWhen(str(args, "since"), now); ok {
		start = t
	}
	if !start.Before(end) {
		start = end.Add(-defaultRange)
	}
	return start, end
}

func parseWhen(s string, now time.Time) (time.Time, bool) {
	if s == "" {
		return time.Time{}, false
	}
	if t, err := time.Parse(time.RFC3339, s); err == nil {
		return t.UTC(), true
	}
	if n := len(s); n > 1 && s[n-1] == 'd' {
		if days, err := strconv.Atoi(s[:n-1]); err == nil {
			return now.Add(-time.Duration(days) * 24 * time.Hour), true
		}
	}
	if d, err := time.ParseDuration(s); err == nil {
		return now.Add(-d), true
	}
	return time.Time{}, false
}

// --- fleet (CCQUOTA_FLEET=1 only) ---------------------------------------

// fleetCaveat rides every fleet read tool: what the answer is made of, and whose.
const fleetCaveat = " Read-only. Scoped to the caller: the shared viewer token and fleet " +
	"admins see every machine, any other viewer only the logins granted to them. IDs are " +
	"claude-fleet's own (fleet UUID derived from the machine; worker_id = <fleet UUID>/[<repo>:]issue-N " +
	"or scratch-N) and are the same ones the SSH-era fleet-hub.py issued. A machine whose " +
	"control channel went quiet is reported as availability=lost with its last-seen windows, " +
	"never as idle."

// fleetWriteCaveat rides every fleet write tool: the journal's promise, and
// what it is not.
const fleetWriteCaveat = " A WRITE: journalled on the hub and on the machine before it runs, and " +
	"returns an operation_id — submission is not proof it happened; read operation_get until " +
	"status is succeeded or failed. Repeating the same idempotency_key with the same arguments " +
	"returns the first operation (never a second side effect); the same key with different " +
	"arguments is IDEMPOTENCY_CONFLICT. status=unknown means the outcome could not be " +
	"confirmed — it is NEVER retried for you; inspect before sending a new key. A machine that " +
	"is not connected is refused at once (UNAVAILABLE): nothing is queued. Checked against the " +
	"caller's grant (scope per tool) and only on the caller's own logins."

var fleetIDProp = map[string]any{"type": "string", "description": "Fleet UUID, from fleet_list."}

var idemProp = map[string]any{"type": "string", "description": "1–128 of [A-Za-z0-9_.:-], unique per intended operation. Reuse it to retry safely."}

var workerIDProp = map[string]any{"type": "string", "description": "Durable worker_id from fleet_status / fleet_sessions: <fleet UUID>/[<repo>:]issue-N or scratch-N. Never a window id."}

var fleetRepoProp = map[string]any{"type": "string", "description": "owner/name (or a hosted repo's name)."}

var numberProp = map[string]any{"type": "integer", "minimum": 1}

var ghFieldsProp = map[string]any{"type": "string", "description": "Comma-separated gh --json field names (optional)."}

// fleetToolSpecs are listed only when the hub runs the fleet module, so a hub
// without it advertises exactly the tools it always did.
func fleetToolSpecs() []toolSpec {
	return []toolSpec{
		{
			Name:  "fleet_list",
			Title: "Fleets on every machine",
			Description: "Every claude-fleet fleet on every machine that reports to this hub, with its " +
				"machine, login, window count and how fresh the reading is. refresh=true re-reads each " +
				"connected machine live first." + fleetCaveat,
			InputSchema: obj(map[string]any{"refresh": map[string]any{"type": "boolean",
				"description": "Ask each connected machine for a fresh window list first (default false: the heartbeat registry, a few seconds old)."}}),
		},
		{
			Name:  "fleet_sessions",
			Title: "My sessions, across machines",
			Description: "Every worker and scratch session in every visible fleet, on every machine, as one " +
				"list — each with its durable worker_id, machine, fleet and fleet-control.py's window record." + fleetCaveat,
			InputSchema: obj(map[string]any{}),
		},
		{
			Name:  "fleet_status",
			Title: "One fleet's windows",
			Description: "One fleet's windows: asked of its machine live when connected (source=live), else " +
				"the last heartbeat's list with its age (source=heartbeat)." + fleetCaveat,
			InputSchema: obj(map[string]any{"fleet_id": fleetIDProp}, "fleet_id"),
		},
		{
			Name:  "config_get",
			Title: "One fleet's managed configuration",
			Description: "The fleet's remotely managed settings and their revision, read live from its " +
				"machine (UNAVAILABLE when it is not connected)." + fleetCaveat,
			InputSchema: obj(map[string]any{"fleet_id": fleetIDProp}, "fleet_id"),
		},
		{
			Name:  "operation_get",
			Title: "One fleet operation",
			Description: "An operation from the hub's journal, reconciled with its machine when it has not " +
				"finished; status=unknown when that machine cannot be asked — never retried. A placed " +
				"worker_start carries `placement`: the machine chosen and every candidate's verdict." + fleetCaveat,
			InputSchema: obj(map[string]any{"operation_id": map[string]any{"type": "string",
				"description": "Operation UUID returned by the write that started it."}}, "operation_id"),
		},
		{
			Name:  "gh_issue_view",
			Title: "One GitHub issue, via a fleet",
			Description: "One issue read on the fleet's machine with gh — " +
				"gh --json fields plus _source and _age. Needs gh:read." + fleetCaveat,
			InputSchema: obj(map[string]any{"fleet_id": fleetIDProp, "number": numberProp, "repo": fleetRepoProp, "fields": ghFieldsProp}, "fleet_id", "number"),
		},
		{
			Name:        "gh_pr_view",
			Title:       "One pull request, via a fleet",
			Description: "One PR, same path and shape as gh_issue_view. Needs gh:read." + fleetCaveat,
			InputSchema: obj(map[string]any{"fleet_id": fleetIDProp, "number": numberProp, "repo": fleetRepoProp, "fields": ghFieldsProp}, "fleet_id", "number"),
		},
		{
			Name:        "gh_pr_checks",
			Title:       "A pull request's CI, via a fleet",
			Description: "A PR's CI rollup bucket; fields (e.g. name,state) adds per-check rows. Needs gh:read." + fleetCaveat,
			InputSchema: obj(map[string]any{"fleet_id": fleetIDProp, "number": numberProp, "repo": fleetRepoProp, "fields": ghFieldsProp}, "fleet_id", "number"),
		},
		{
			Name:  "worker_start",
			Title: "Start a worker on an issue",
			Description: "Start an existing issue through the fleet's headless launcher (its caps and claim " +
				"checks apply). Give fleet_id to choose the fleet; or give repo and leave node=auto (the " +
				"default) for the hub to place it: among your machines with a fleet hosting repo, those " +
				"offline, above 0.8 load per core, short of memory, under memory pressure or at a per-person " +
				"cap set for you are excluded, the rest scored on load (the tighter of CPU and memory idle; " +
				"account quota is shared and never scored) — the reasoning is in the operation's " +
				"placement. node=<machine> restricts it to that machine. kind=scratch opens a raw " +
				"scratch session instead (no issue, no lease; an optional name) — issue is required " +
				"otherwise. Needs worker:start. Prefer session_new (it reaches every session you own)." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"issue": numberProp, "idempotency_key": idemProp,
				"fleet_id": fleetIDProp, "repo": fleetRepoProp,
				"kind":  map[string]any{"type": "string", "enum": []string{"issue", "scratch"}, "description": "issue (default; issue required) or scratch (a raw session with no issue)."},
				"name":  map[string]any{"type": "string", "maxLength": 64, "description": "kind=scratch only: the scratch's name (its window label and unsent first draft)."},
				"node":  map[string]any{"type": "string", "description": "auto (default) or a machine name from the roster."},
				"agent": map[string]any{"type": "string", "enum": []string{"claude", "codex"}},
				"model": modelProp,
				"coding_agent": map[string]any{"type": "string", "enum": []string{"claude", "codex"},
					"description": "Explicit CLI provider, accepted once with this idempotency key; must agree with legacy agent when both are supplied."},
				"account_class": map[string]any{"type": "string", "enum": []string{"any", "local", "pool"},
					"description": "The kind of subscription the session runs on: local (the opening login's own), pool (the hub's leased accounts) or any (default, that fleet's pick)."}},
				"idempotency_key"),
		},
		{
			Name:  "worker_message",
			Title: "Message a worker",
			Description: "Post text as the worker's next turn through its fleet's issue bridge (a " +
				"--to-worker comment; never keystrokes), or straight to the live session on a fleet " +
				"without the bridge. Issue workers only; ≤4000 characters, no HTML comments or control characters. Needs worker:message. Prefer session_say (it reaches every session you own)." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"worker_id": workerIDProp, "text": map[string]any{"type": "string"},
				"idempotency_key": idemProp}, "worker_id", "text", "idempotency_key"),
		},
		{
			Name:  "worker_stop",
			Title: "Stop a worker",
			Description: "Graceful /exit of the worker's live session; worktree, branch and issue are " +
				"kept and it stays resumable. Needs worker:stop." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"worker_id": workerIDProp, "idempotency_key": idemProp}, "worker_id", "idempotency_key"),
		},
		{
			Name:  "worker_resume",
			Title: "Resume a stopped worker",
			Description: "Reopen a stopped worker from its /fleet-history row in a new window, same " +
				"worker_id. Pays the same gates and caps as a start. Needs worker:resume." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"worker_id": workerIDProp, "idempotency_key": idemProp}, "worker_id", "idempotency_key"),
		},
		{
			Name:  "worker_answer",
			Title: "Answer a worker's open prompt",
			Description: "Answer what the worker's pane is asking: answer=yes|no presses the plain Yes / " +
				"the No of an open PERMISSION prompt in the caller's name (never a don't-ask-again row); " +
				"option numbers (`2`, `1,3`; one per question, space-separated) answer an AskUserQuestion. " +
				"Refused with the node's reason when nothing is pending or the screen does not show the " +
				"row. Needs worker:answer." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"worker_id": workerIDProp,
				"answer":          map[string]any{"type": "string", "description": "yes | no | option number(s)"},
				"idempotency_key": idemProp}, "worker_id", "answer", "idempotency_key"),
		},
		{
			Name:  "worker_reap",
			Title: "Reap a finished worker",
			Description: "The dash's confirmed reap (dash-reap.sh --yes): close the window, remove the " +
				"worktree when clean (a dirty one is KEPT), close the issue. A live or too-young agent is " +
				"refused with the reason. Needs worker:reap." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"worker_id": workerIDProp, "idempotency_key": idemProp}, "worker_id", "idempotency_key"),
		},
		{
			Name:  "worker_switch",
			Title: "Retired: a worker's subscription is the pool's pick",
			Description: "Retired (T550): a session's subscription is picked by the pool behind the " +
				"credential proxy, so there is nothing to switch it to — the node answers every call " +
				"failed INVALID_STATE 「已不用：订阅由池子挑」 and touches nothing. Kept one version for an " +
				"older client. Needs worker:stop." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"worker_id": workerIDProp,
				"account":         map[string]any{"type": "string", "description": "subscription label (optional)"},
				"idempotency_key": idemProp}, "worker_id", "idempotency_key"),
		},
		{
			Name:  "worker_rename",
			Title: "Rename a worker's window",
			Description: "Change the display name of a worker's window (tmux rename-window, automatic " +
				"rename off): its key, Issue, identity and reap policy are unchanged. name: 1-64 characters, " +
				"no control character. Needs worker:message." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"worker_id": workerIDProp,
				"name":            map[string]any{"type": "string", "description": "the new window name"},
				"idempotency_key": idemProp}, "worker_id", "name", "idempotency_key"),
		},
		{
			Name:  "worker_reap_policy",
			Title: "Change when a worker may be reaped",
			Description: "Set the worker window's @reap_policy (fleet-reap-policy.sh set on its node): when the fleet " +
				"may close the session on its own. policy: merged[:<dur>] · done[:<dur>] · loop-end · " +
				"at:<ISO|HH:MM|epoch> · keep (dur: 90 · 30m · 2h · 3d). Needs worker:reap." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"worker_id": workerIDProp,
				"policy":          map[string]any{"type": "string", "description": "the new reap policy, e.g. done:2h"},
				"idempotency_key": idemProp}, "worker_id", "policy", "idempotency_key"),
		},
		{
			Name:        "session_archive",
			Title:       "Archive or unarchive one session",
			Description: "Set the owner's session list visibility by its lifelong ID. Archiving does not stop execution, delete history or change retention. Takes effect on Web and Terminal. Needs worker:message.",
			InputSchema: obj(map[string]any{"id": map[string]any{"type": "string"}, "archived": map[string]any{"type": "boolean"}}, "id", "archived"),
		},
		{
			Name:  "worker_pin",
			Title: "Pin or unpin a worker to the top of the lists",
			Description: "Set (on) or clear (off) the worker window's @pin on its node: a pinned session " +
				"sits in the 置顶 group at the top of its person's lists on every machine. Nothing else about " +
				"the session changes. Needs worker:message." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"worker_id": workerIDProp,
				"pin":             map[string]any{"type": "string", "enum": []string{"on", "off"}},
				"idempotency_key": idemProp}, "worker_id", "pin", "idempotency_key"),
		},
		{
			Name:  "worker_transfer",
			Title: "Hand a worker to the other coding agent",
			Description: "Continue the worker's task in Claude or Codex, in the same pane and worktree " +
				"(fleet-transfer.sh on its node): a handoff package is saved, the source exits, the other " +
				"agent resumes the task. Refused with the node's reason when the session is mid-turn, already " +
				"runs that agent, or the target cannot log in. Success means the cutover started. Needs " +
				"worker:stop." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"worker_id": workerIDProp,
				"to":              map[string]any{"type": "string", "enum": []string{"claude", "codex"}},
				"idempotency_key": idemProp}, "worker_id", "to", "idempotency_key"),
		},
		{
			Name:  "config_set",
			Title: "Set one fleet setting",
			Description: "Compare-and-set FLEET_MAX_SESSIONS (0–256); expected_revision comes from " +
				"config_get. Needs config:write and that key in the caller's grant." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"fleet_id": fleetIDProp,
				"key":               map[string]any{"type": "string", "enum": []string{"FLEET_MAX_SESSIONS"}},
				"value":             map[string]any{"type": "integer"},
				"expected_revision": map[string]any{"type": "string"},
				"idempotency_key":   idemProp},
				"fleet_id", "key", "value", "expected_revision", "idempotency_key"),
		},
		{
			Name:  "gh_comment",
			Title: "Record a comment on an issue",
			Description: "Post a RECORD-ONLY comment on an issue through the fleet's write queue; a live " +
				"worker on that issue does NOT see it (worker_message is that channel). No merge, close " +
				"or label tool exists. Needs gh:comment." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{"fleet_id": fleetIDProp, "issue": numberProp,
				"body": map[string]any{"type": "string"}, "repo": fleetRepoProp, "idempotency_key": idemProp},
				"fleet_id", "issue", "body", "idempotency_key"),
		},
		{
			Name:  "service_control",
			Title: "Stop, start, run or reschedule a background service",
			Description: "Act on one entry of a managed machine's login-level register (fleet service / fleet task): " +
				"start · stop · restart, run_now (a scheduled task, one run outside its schedule) or set_schedule " +
				"(a task: at HH:MM or a five-field cron, optional tz). Your own (machine, login) only — another's " +
				"is FORBIDDEN; the node answers at once, final. Needs service:control." + fleetWriteCaveat,
			InputSchema: obj(map[string]any{
				"machine":         map[string]any{"type": "string", "description": "the machine's roster hostname"},
				"login":           map[string]any{"type": "string", "description": "the login the entry runs as"},
				"name":            map[string]any{"type": "string", "description": "the entry's name"},
				"action":          map[string]any{"type": "string", "enum": []string{"start", "stop", "restart", "run_now", "set_schedule"}},
				"at":              map[string]any{"type": "string", "description": "set_schedule: HH:MM"},
				"cron":            map[string]any{"type": "string", "description": "set_schedule: m h dom mon dow"},
				"tz":              map[string]any{"type": "string", "description": "set_schedule: a zone, e.g. Asia/Shanghai"},
				"idempotency_key": idemProp},
				"machine", "login", "name", "action", "idempotency_key"),
		},
	}
}

func isFleetTool(name string) bool {
	for _, t := range api.FleetTools {
		if t == name {
			return true
		}
	}
	return false
}
