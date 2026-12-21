package api

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"math"
	"net/http"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/fleetid"
)

// The write half of the Fleet Hub, in the hub (claude-fleet#1410).
//
// The tools are bin/fleet_hub.py's — worker_start, worker_message,
// worker_stop, worker_resume, config_set, gh_comment, plus the gh_* reads —
// with its semantics kept to the letter (docs/FLEET-HUB.md, "Writes,
// concurrency and disconnected machines"):
//
//   - The hub journals a write BEFORE it sends it, keyed (actor,
//     idempotency_key): a repeat with the same request returns the first
//     record, a changed one is refused, and no second copy ever reaches a node.
//   - The node journals it AGAIN under the same operation id (fleet-control.py
//     submit) before its detached executor runs, so the outcome survives the
//     channel, the agent and the hub.
//   - Anything the hub cannot confirm is unknown, and unknown is never
//     replayed. A node that is not connected is refused up front — there is
//     no write queue — so "offline" fails fast instead of firing later.
//
// What is new is where a start lands. worker_start may name no fleet at all:
// node=auto (the default) asks PickNode for the best of the caller's machines
// — load per core, free memory and memory pressure, any per-person cap set,
// then the tighter of CPU and memory idle; never account quota, which every
// machine shares (claude-fleet#1994) — and the reasoning is journalled beside
// the operation.
//
// Transport is the control channel (control.TypeWrite → the agent → the
// login's own fleet-control.py rpc), never SSH: the hub cannot reach a node.

// Scopes, one per action, as the Python grant model has them. A lifecycle
// tool is never reachable through worker:start.
var fleetScopeOf = map[string]string{
	"worker_start":   "worker:start",
	"worker_message": "worker:message",
	"worker_stop":    "worker:stop",
	"worker_resume":  "worker:resume",
	// What a sidebar on another machine does to a row here (claude-fleet#1487,
	// EPIC #1479 C8): answer the pane's open prompt, reap the row.
	"worker_answer": "worker:answer",
	"worker_reap":   "worker:reap",
	// The sidebar's 「换到可用订阅」 (claude-fleet#2102): close the session and
	// resume the same conversation on another subscription — a stop's authority,
	// so no grant needs a new scope.
	"worker_switch": "worker:stop",
	// The sidebar's 「改名…」 (claude-fleet#2358): the window's display name
	// only — a message's authority.
	"worker_rename": "worker:message",
	// The sidebar's 「改回收方式…」 (claude-fleet#2368): when the fleet may close
	// the session on its own — a reap's authority (`done:1m` is a reap soon).
	"worker_reap_policy": "worker:reap",
	// 置顶 / 取消置顶 on another machine's row (claude-fleet#3517): the list's
	// order only — a rename's authority.
	"worker_pin": "worker:message", "session_archive": "worker:message",
	// 换 Codex / 换 Claude on another machine's row (claude-fleet#4184): close
	// the session and continue the same task in the other agent, in the same
	// pane — a switch's authority, a stop's.
	"worker_transfer": "worker:stop",
	// A session moved in through the hub (claude-fleet#1426) opens a worker
	// like a start does.
	"worker_move_in": "worker:start",
	"config_set":     "config:write",
	// A person's own background services and scheduled tasks on a managed
	// machine (claude-fleet#2527, EPIC #2524 C3): stop / start / restart /
	// run now / a new schedule — on their own (machine, login) only.
	"service_control": "service:control",
	"gh_comment":      "gh:comment",
	"gh_issue_view":   "gh:read",
	"gh_pr_view":      "gh:read",
	"gh_pr_checks":    "gh:read",
}

// FleetScopes is every scope a grant may hold.
var FleetScopes = []string{"fleet:read", "worker:start", "worker:message", "worker:stop",
	"worker:resume", "worker:answer", "worker:reap", "config:write", "gh:read", "gh:comment", "service:control", "runtime:use", "runtime:manage"}

// DefaultPersonScopes is what a person signed in with GitHub may do on
// their OWN logins when the hub sets nothing (CCQUOTA_FLEET_PERSON_SCOPES):
// run their workers and read/comment on GitHub. config:write is the
// operator's — a fleet's caps are not a colleague's to move.
var DefaultPersonScopes = []string{"fleet:read", "worker:start", "worker:message", "worker:stop",
	"worker:resume", "worker:answer", "worker:reap", "gh:read", "gh:comment", "service:control", "runtime:use", "runtime:manage"}

// fleetConfigKeys is the remotely writable configuration, as fleet-control.py
// allows it: key → inclusive integer range. FLEET_AUTOFILL and
// FLEET_AUTOFILL_MAX_PER_TICK left with the autofill dispatcher (claude-fleet#3120).
var fleetConfigKeys = map[string][2]int{
	"FLEET_MAX_SESSIONS": {0, 256},
}

// fleetWriteTools are the journalled tools; fleetGHReads the synchronous
// GitHub reads.
var (
	fleetWriteTools = map[string]bool{"session_archive": true, "worker_start": true, "worker_message": true, "worker_stop": true,
		"worker_resume": true, "worker_answer": true, "worker_reap": true, "worker_switch": true, "worker_rename": true,
		"worker_reap_policy": true, "worker_pin": true, "worker_transfer": true, "config_set": true, "gh_comment": true,
		"service_control": true}
	fleetGHReads = map[string]bool{"gh_issue_view": true, "gh_pr_view": true, "gh_pr_checks": true}
)

var (
	idemRE     = regexp.MustCompile(`^[A-Za-z0-9_.:-]{1,128}$`)
	taskRefRE  = regexp.MustCompile(`^T[1-9][0-9]{0,17}$`)
	repoRE     = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,99}(/[A-Za-z0-9_.-]{1,100})?$`)
	ghFieldRE  = regexp.MustCompile(`^[A-Za-z]{1,40}$`)
	nodeNameRE = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$`)
	revisionRE = regexp.MustCompile(`^[a-f0-9]{64}$`)
	// answerRE is fleet_hub_common.ANSWER_RE: yes / no for a permission prompt,
	// else an AskUserQuestion's option numbers — one pick per question, `1,3`
	// toggling several in a multiSelect. Each word becomes an argv word of a
	// script that types into a pane, so nothing else passes.
	// accountRE is fleet_hub_common.ACCOUNT_RE: worker_switch's optional
	// subscription label, one argv word on the node.
	accountRE = regexp.MustCompile(`^[A-Za-z0-9._@-]{1,64}$`)
	// nameRE is fleet_hub_common.NAME_RE: worker_rename's window name, 1-64
	// characters, no control character (a tab or newline would split the
	// node's inventory columns).
	nameRE   = regexp.MustCompile(`^[^\x00-\x1f\x7f]{1,64}$`)
	answerRE = regexp.MustCompile(`^(?:yes|no|[1-9][0-9]{0,2}(?:,[1-9][0-9]{0,2}){0,15}(?: [1-9][0-9]{0,2}(?:,[1-9][0-9]{0,2}){0,15}){0,7})$`)
)

// maxFleetText is the longest worker_message text / gh_comment body.
const maxFleetText = 4000

// fleetWriteWait bounds how long the hub waits for a node to say it took a
// write. Its controller only journals and forks, so this is generous; past it
// the operation is unknown, never re-sent.
var fleetWriteWait = 25 * time.Second

// ghReadTimeout bounds a gh_* read: the node may fall through its local copy
// to gh and then REST.
const ghReadTimeout = 35 * time.Second

// --- grants ----------------------------------------------------------------

// scopeWords is the consent page's word for each scope, as the person saw it.
var scopeWords = map[string][2]string{
	"worker:start":   {"新建会话和定时任务", "start sessions and schedules"},
	"worker:message": {"给会话发消息", "message your sessions"},
	"worker:stop":    {"停止和恢复会话", "stop and resume sessions"},
	"worker:resume":  {"停止和恢复会话", "stop and resume sessions"},
	"worker:answer":  {"替你回答权限提问", "answer permission prompts"},
	"runtime:use":    {"使用云端 Agent 和已授权工具", "use saved cloud agents and their approved tools"},
	"runtime:manage": {"配置云端 Agent 和 MCP 连接", "manage cloud agents and MCP connections"},
}

// grantMissingScopeMessage is what an agent whose connection lacks scope is
// told — words it can pass to the person as they are: what is missing, and
// how to get it (connect again and leave the box ticked). The scope name stays
// in it for the agent.
func grantMissingScopeMessage(scope string) string {
	w, ok := scopeWords[scope]
	if !ok {
		w = [2]string{scope, scope}
	}
	return "This connected agent was not given " + scope + " (" + w[1] + "). " +
		"Tell the person: in their AI app (e.g. WorkBuddy → 连接器 → Tokenman), disconnect Tokenman and connect it again, " +
		"and on the Tokenman authorization page keep 「" + w[0] + "」 ticked before pressing 允许. " +
		"告诉用户：Tokenman 的授权里没有「" + w[0] + "」权限，所以这一步做不了。请在 WorkBuddy 的连接器里断开 Tokenman 再重新连接，" +
		"在 Tokenman 授权页保持勾选「" + w[0] + "」后点「允许」，然后再试一次。"
}

// authorize checks one scope (and, for config:write, the key) against the
// caller's grant. The operator's doors hold every scope and key, as a
// break-glass grant does; a person holds PersonScopes, on their own logins
// only — the login half is enforced by fleetScope, never here.
func (s *Server) authorize(p fleetPrincipal, scope, configKey string) error {
	if p.Person == "" {
		return nil
	}
	scopes := s.FleetPersonScopes
	if scopes == nil {
		scopes = DefaultPersonScopes
	}
	if !hasString(scopes, scope) {
		return fault("FORBIDDEN", "Operation is outside this caller's Fleet grant ("+scope+")")
	}
	if p.Grant != nil && !hasString(p.Grant, scope) {
		f := fault("FORBIDDEN", grantMissingScopeMessage(scope))
		f.Scope = scope
		return f
	}
	if configKey != "" && !hasString(s.FleetPersonConfigKeys, configKey) {
		return fault("FORBIDDEN", "Configuration key is outside this caller's grant")
	}
	return nil
}

func hasString(list []string, v string) bool {
	for _, x := range list {
		if x == v {
			return true
		}
	}
	return false
}

// --- argument checks (fleet_hub_common.validate_write, in Go) --------------

// checkFields refuses a missing required or an unknown argument.
func checkFields(args map[string]any, required []string, optional ...string) error {
	allowed := map[string]bool{}
	for _, k := range required {
		if _, ok := args[k]; !ok {
			return fault("INVALID_ARGUMENT", "Missing or unsupported request fields")
		}
		allowed[k] = true
	}
	for _, k := range optional {
		allowed[k] = true
	}
	for k := range args {
		if !allowed[k] {
			return fault("INVALID_ARGUMENT", "Missing or unsupported request fields")
		}
	}
	return nil
}

// argInt reads a positive integer argument. JSON gives float64; an integral
// one is accepted (and a numeric string from an HTTP query), nothing else.
func argInt(v any, what string, lo, hi int) (int, error) {
	bad := fault("INVALID_ARGUMENT", fmt.Sprintf("%s must be an integer in %d–%d", what, lo, hi))
	var f float64
	switch x := v.(type) {
	case float64:
		f = x
	case int:
		f = float64(x)
	case json.Number:
		n, err := x.Float64()
		if err != nil {
			return 0, bad
		}
		f = n
	default:
		return 0, bad
	}
	if f != math.Trunc(f) || f < float64(lo) || f > float64(hi) {
		return 0, bad
	}
	return int(f), nil
}

func argString(args map[string]any, k string) (string, error) {
	v, ok := args[k]
	if !ok {
		return "", nil
	}
	s, ok := v.(string)
	if !ok {
		return "", fault("INVALID_ARGUMENT", k+" must be a string")
	}
	return s, nil
}

func checkRepo(args map[string]any) (string, error) {
	repo, err := argString(args, "repo")
	if err != nil || (repo != "" && !repoRE.MatchString(repo)) {
		return "", fault("INVALID_ARGUMENT", "repo must be owner/name or a hosted repo's name")
	}
	return repo, nil
}

// maxScratchName bounds a scratch's name (claude-fleet#1541): the opener clips
// it to 24 display columns anyway; the hub only keeps it a label.
const maxScratchName = 64

// checkScratchName reads a scratch start's optional name: absent or blank is
// no name; otherwise 1–64 characters with no control characters and no `#`
// (tmux's format character — dash-raw-session.sh strips it, the hub refuses
// it so the name that opens is the name that was asked for).
func checkScratchName(v any) (string, error) {
	if v == nil {
		return "", nil
	}
	t, ok := v.(string)
	if !ok {
		return "", fault("INVALID_ARGUMENT", "name must be a string")
	}
	t = strings.TrimSpace(t)
	if t == "" {
		return "", nil
	}
	if len([]rune(t)) > maxScratchName {
		return "", fault("INVALID_ARGUMENT", fmt.Sprintf("name must be at most %d characters", maxScratchName))
	}
	for _, c := range t {
		if c < 32 || c == 127 || c == '#' {
			return "", fault("INVALID_ARGUMENT", "name must not contain control characters or #")
		}
	}
	return t, nil
}

// maxIssueTitle is GitHub's own bound on an issue title.
const maxIssueTitle = 256

// checkIssueTitle reads a new-issue start's title (claude-fleet#1953): one
// line, 1–256 characters, nothing that could forge a <!-- fleet:… --> marker
// or drive a pane — check_issue_title on the node, letter for letter.
func checkIssueTitle(v any) (string, error) {
	t, ok := v.(string)
	if !ok || strings.TrimSpace(t) == "" || len([]rune(t)) > maxIssueTitle {
		return "", fault("INVALID_ARGUMENT", fmt.Sprintf("title must be one line of 1-%d characters", maxIssueTitle))
	}
	if strings.Contains(t, "<!--") {
		return "", fault("INVALID_ARGUMENT", "title must not contain HTML comments or control characters")
	}
	for _, c := range t {
		if c < 32 || c == 127 {
			return "", fault("INVALID_ARGUMENT", "title must not contain HTML comments or control characters")
		}
	}
	return strings.TrimSpace(t), nil
}

// batchMarkRE is the one comment a text may carry (T815): a whole line
// holding a batch's own marker — <!-- fleet:epic k=v … --> on an EPIC's
// charter, <!-- fleet:prev <ID> --> on a redo — read by fleet-epic-tick.py.
// No other fleet: name (no-relay, from, only, carried, handoff …) passes, so
// the bridge's rails stay unforgeable. check_text's BATCH_MARK, letter for letter.
var batchMarkRE = regexp.MustCompile(`(?m)^[ \t]*<!--[ \t]*fleet:(?:epic|prev)(?:[ \t]+[^\s<>]+)*[ \t]*-->[ \t]*$`)

// checkText is check_text: 1–4000 characters, not blank, and nothing that
// could forge the bridge's <!-- fleet:… --> markers or drive a pane.
func checkText(v any, what string) (string, error) {
	t, ok := v.(string)
	if !ok || strings.TrimSpace(t) == "" || len([]rune(t)) > maxFleetText {
		return "", fault("INVALID_ARGUMENT", fmt.Sprintf("%s must be 1-%d characters", what, maxFleetText))
	}
	if strings.Contains(batchMarkRE.ReplaceAllString(t, ""), "<!--") {
		return "", fault("INVALID_ARGUMENT", what+" must not contain HTML comments or control characters")
	}
	for _, c := range t {
		if c < 32 && c != '\n' && c != '\t' {
			return "", fault("INVALID_ARGUMENT", what+" must not contain HTML comments or control characters")
		}
	}
	return t, nil
}

// repoNamed is fleet_repo_for_slug's match rule: owner/name, its slug, or
// the bare name.
func repoNamed(repo, want string) bool {
	if repo == "" {
		return false
	}
	name := repo
	if i := strings.Index(repo, "/"); i >= 0 {
		name = repo[i+1:]
	}
	return want == repo || want == fleetid.RepoSlug(repo) || want == name
}

// hostsRepo is repoNamed over every repo a fleet hosts (claude-fleet#1512):
// its own and each repos/ overlay (#788), so a fleet whose first repo is
// another one is still a candidate for this one's issues.
func hostsRepo(r store.FleetRow, want string) bool {
	for _, repo := range r.HostedRepos() {
		if repoNamed(repo, want) {
			return true
		}
	}
	return false
}

// targetKey is the key a session gets in the fleet it is placed or moved
// into. A key carries its repo's slug only in a fleet hosting several
// (fleetid.WorkerKey), so the source's spelling is re-made for the target:
// bare in a one-repo fleet, <slug>:… in a multi-repo one. A target from an
// agent that did not report its repos keeps the source's key, as before.
func targetKey(key string, target store.FleetRow, repo string) string {
	if len(target.Repos) == 0 {
		return key
	}
	bare := key
	if i := strings.LastIndex(key, ":"); i >= 0 {
		bare = key[i+1:]
	}
	if len(target.Repos) < 2 {
		return bare
	}
	return fleetid.RepoSlug(repo) + ":" + bare
}

// writeRequest is one validated write: what the node is sent, and what the
// journal compares a retry against.
type writeRequest struct {
	controlVersion int
	action         string
	// fleetID is the target fleet, "" for a worker_start the hub places.
	fleetID string
	// node is worker_start's machine choice: "auto" or a roster hostname.
	node string
	// repo is worker_start's repo (placement needs it).
	repo string
	// params is exactly what fleet-control.py's validate_write accepts.
	params map[string]any
	// configKey is config_set's key, for the key grant.
	configKey string
	// svc is service_control's entry (machine, login, name): its target is
	// that login's lane, not a fleet (claude-fleet#2527).
	svc *serviceRef
	// canonical is the caller's whole request, for idempotency.
	canonical string
}

// agentFileRE is an agent file's name (claude-fleet#3122), as the spawn
// tool's `agent` spells it.
var agentFileRE = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$`)

// parseWrite validates one write tool's arguments and builds its request.
func parseWrite(tool string, args map[string]any) (writeRequest, string, error) {
	idem, _ := args["idempotency_key"].(string)
	if !idemRE.MatchString(idem) {
		return writeRequest{}, "", fault("INVALID_ARGUMENT", "idempotency_key must be 1–128 letters, digits or ._:-")
	}
	w := writeRequest{action: tool, params: map[string]any{}}
	var err error
	switch tool {
	case "worker_start":
		if err = checkFields(args, []string{"idempotency_key"}, "issue", "kind", "name", "title", "body", "draft", "fleet_id", "agent", "repo", "no_repo", "node", "origin_wid", "account_class", "reap", "attachments", "test", "task", "coding_agent", "dispatch", "ticket_ref", "as", "control_version", "model"); err != nil {
			break
		}
		if v, present := args["control_version"]; present {
			b, _ := json.Marshal(v)
			if string(b) != "1" {
				return w, idem, fault("INVALID_ARGUMENT", "control_version must be 1")
			}
			w.controlVersion = 1
		}
		// as (claude-fleet T672): the agent file the session starts as — the
		// opening node finds it by name (dash-*-session.sh --as).
		if v, ok := args["as"]; ok {
			if a, isStr := v.(string); !isStr || !agentFileRE.MatchString(a) {
				err = fault("INVALID_ARGUMENT", "as must be an agent file's name")
				break
			} else {
				w.params["as"] = a
			}
		}
		// kind (claude-fleet#1541): "issue" (the default — a worker on an
		// issue, `issue` required) or "scratch" (a raw scratch session: no
		// issue, an optional name; it is dash-raw-session.sh that opens it) or
		// "new" (claude-fleet#1953: the client's writing area — a title and an
		// optional body; the node files the issue, then opens its worker).
		var kind string
		if kind, err = argString(args, "kind"); err != nil {
			break
		}
		if value, ok := args["draft"]; ok {
			if kind != "scratch" || args["body"] != nil || args["task"] != nil || args["attachments"] != nil {
				err = fault("INVALID_ARGUMENT", "draft belongs to a plain scratch without body, task or attachments")
				break
			}
			var draft string
			if draft, err = checkText(value, "draft"); err != nil {
				break
			}
			w.params["draft"] = draft
		}
		switch kind {
		case "", "issue":
			if _, ok := args["issue"]; !ok {
				err = fault("INVALID_ARGUMENT", "Missing or unsupported request fields")
			} else if _, ok := args["name"]; ok {
				err = fault("INVALID_ARGUMENT", "name belongs to a scratch start (kind=scratch)")
			}
		case "scratch":
			if _, ok := args["issue"]; ok {
				err = fault("INVALID_ARGUMENT", "a scratch start has no issue")
			}
		case "new":
			if _, ok := args["issue"]; ok {
				err = fault("INVALID_ARGUMENT", "a new-issue start has no issue: the node files it")
			} else if _, ok := args["name"]; ok {
				err = fault("INVALID_ARGUMENT", "name belongs to a scratch start (kind=scratch)")
			}
		default:
			err = fault("INVALID_ARGUMENT", "kind must be issue, scratch or new")
		}
		if err == nil && kind != "new" {
			if _, ok := args["title"]; ok {
				err = fault("INVALID_ARGUMENT", "title belongs to a new-issue start (kind=new)")
			} else if _, ok := args["body"]; ok && kind != "scratch" {
				err = fault("INVALID_ARGUMENT", "body belongs to a new-issue or scratch start (kind=new / scratch)")
			}
		}
		// no_repo (claude-fleet#1956): a scratch that belongs to no repo — the
		// node opens it in $HOME, stamped @norepo (dash-raw-session.sh
		// --no-repo). Only a scratch, only `true`, never beside a repo.
		noRepo := false
		if v, ok := args["no_repo"]; err == nil && ok {
			if b, isBool := v.(bool); !isBool || !b {
				err = fault("INVALID_ARGUMENT", "no_repo must be true when given")
			} else if kind != "scratch" {
				err = fault("INVALID_ARGUMENT", "no_repo belongs to a scratch start (kind=scratch)")
			} else if r, _ := args["repo"].(string); r != "" {
				err = fault("INVALID_ARGUMENT", "no_repo names no repo")
			} else {
				noRepo = true
			}
		}
		if err != nil {
			break
		}
		if kind == "new" {
			w.params["kind"] = "new"
			var title, body string
			if title, err = checkIssueTitle(args["title"]); err != nil {
				break
			}
			w.params["title"] = title
			if b, ok := args["body"]; ok && b != "" {
				if body, err = checkText(b, "body"); err != nil {
					break
				}
				w.params["body"] = body
			}
		} else if kind == "scratch" {
			w.params["kind"] = "scratch"
			var name string
			if name, err = checkScratchName(args["name"]); err != nil {
				break
			}
			if name != "" {
				w.params["name"] = name
			}
			// body (claude-fleet#1956): the writing area's text — the
			// scratch starts working on it (dash-raw-session.sh --prompt).
			if b, ok := args["body"]; ok && b != "" {
				var body string
				if body, err = checkText(b, "body"); err != nil {
					break
				}
				w.params["body"] = body
			}
			if noRepo {
				w.params["no_repo"] = true
			}
			// test (claude-fleet#2505): a scratch the TEST identity's client
			// placed — the node stamps @test_identity, names it test-…, and
			// the person's list hides it. Only a scratch, only `true`.
			if v, ok := args["test"]; ok {
				if b, isBool := v.(bool); !isBool || !b {
					err = fault("INVALID_ARGUMENT", "test must be true when given")
					break
				}
				w.params["test"] = true
			}
		} else {
			if _, ok := args["test"]; ok {
				err = fault("INVALID_ARGUMENT", "test belongs to a scratch start (kind=scratch)")
				break
			}
			var issue int
			if issue, err = argInt(args["issue"], "issue", 1, math.MaxInt32); err != nil {
				break
			}
			w.params["issue"] = issue
		}
		agent, aerr := argString(args, "agent")
		coding, cerr := argString(args, "coding_agent")
		if aerr != nil || cerr != nil {
			err = fault("INVALID_ARGUMENT", "coding_agent and agent must be strings")
			break
		}
		d, derr := resolveDispatch(coding, agent, args["dispatch"], idem)
		if derr != nil {
			err = derr
			break
		}
		if d != nil {
			w.params["dispatch"] = d
			agent = d.ResolvedAgent
		}
		if agent != "" {
			w.params["agent"] = agent
		}
		// model (task J7BN): a DeepSeek model the node launches Claude Code
		// with (params.model); its provider is deepseek (providerFor).
		if v, ok := args["model"]; ok {
			ms, isStr := v.(string)
			if !isStr {
				err = fault("INVALID_ARGUMENT", "model must be a string")
				break
			}
			m, why := checkStartModel(ms, agent)
			if why != "" && !startModels[strings.ToLower(strings.TrimSpace(ms))] {
				// a Claude model (opus · sonnet · haiku) the node launches by
				// name; the hub's fleet.mcp_models allowlist is held by the
				// caller (submitWrite), which has the settings
				cm := strings.ToLower(strings.TrimSpace(ms))
				a := agent
				if a == "" {
					a = credgate.Claude
				}
				if !mcpModelKnown[a][cm] {
					err = fault("INVALID_ARGUMENT", "model for agent "+a+" is one of "+strings.Join(mcpKnownList(a), ", ")+", deepseek or deepseek-pro, or absent for the machine's default")
					break
				}
				m, why = cm, ""
			}
			if why != "" {
				err = fault("INVALID_ARGUMENT", why)
				break
			}
			if m != "" {
				w.params["model"] = m
				if agent == "" {
					w.params["agent"] = credgate.Claude // a DeepSeek model is a Claude Code session
				}
			}
		}

		if w.repo, err = checkRepo(args); err != nil {
			break
		}
		if w.repo != "" {
			w.params["repo"] = w.repo
		}
		if ref, ok := args["ticket_ref"]; ok {
			v, yes := ref.(string)
			if !yes || d == nil || !ticketRefMatches(v, w.repo, fmt.Sprint(w.params["issue"])) {
				err = fault("INVALID_ARGUMENT", "ticket_ref must explicitly match the accepted repo and issue")
				break
			}
			w.params["ticket_ref"] = v
		}
		if w.fleetID, err = argString(args, "fleet_id"); err != nil {
			break
		}
		if w.node, err = argString(args, "node"); err != nil {
			break
		}
		// Compat-1v: accept the retired origin_wid spelling, but do not
		// bind or forward it. Authentication comes from the principal.
		if _, err = argString(args, "origin_wid"); err != nil {
			break
		}
		// account_class (claude-fleet#1540): the kind of subscription the
		// session runs on — local / pool bind the node's pick, any / absent
		// leave it. One of three words, never free text.
		var acls string
		if acls, err = argString(args, "account_class"); err != nil {
			break
		}
		if !accountClassOK(acls) {
			err = fault("INVALID_ARGUMENT", "account_class must be local, pool or any")
			break
		}
		if accountClassBinds(acls) {
			w.params["account_class"] = acls
		}
		// reap (claude-fleet#1902): when the fleet may close the session on
		// its own — the node's dash-*-session.sh --reap canonicalizes it; here
		// it is held to the grammar's shape so it is one argv word, never text.
		var reap string
		if reap, err = argString(args, "reap"); err != nil {
			break
		}
		if !reapPolicyOK(reap) {
			err = fault("INVALID_ARGUMENT", "reap must be merged[:<dur>], done[:<dur>], loop-end, at:<time> or keep")
			break
		}
		if reap != "" {
			w.params["reap"] = reap
		}
		// attachments (claude-fleet#2393): the writing area's files, kept by
		// the hub for the node to download — a new or scratch start only.
		if v, ok := args["attachments"]; ok {
			if kind != "new" && kind != "scratch" {
				err = fault("INVALID_ARGUMENT", "attachments belong to a new or scratch start")
				break
			}
			var list []any
			if list, err = checkAttachList(v); err != nil {
				break
			}
			w.params["attachments"] = list
		}
		// task (claude-fleet#3325): the hub's task record this start belongs
		// to — T<n>, a new or scratch start only; the node stamps @task and a
		// no-repo one files no desk ticket.
		if v, ok := args["task"]; ok {
			ref, isStr := v.(string)
			if !isStr || !taskRefRE.MatchString(ref) {
				err = fault("INVALID_ARGUMENT", "task is a task record's number (T<n>)")
				break
			}
			if kind != "new" && kind != "scratch" && w.params["dispatch"] == nil {
				err = fault("INVALID_ARGUMENT", "task belongs to a new or scratch start")
				break
			}
			w.params["task"] = ref
		}
		if w.node == "" {
			w.node = "auto"
		}
		if w.node != "auto" && !nodeNameRE.MatchString(w.node) {
			err = fault("INVALID_ARGUMENT", "node must be auto or a machine name from the roster")
			break
		}
		if w.fleetID == "" && w.repo == "" && !noRepo {
			// A placed start must say which repo: the machine is chosen
			// among fleets that host it (a no-repo scratch: among all).
			err = fault("INVALID_ARGUMENT", "Name the repo (owner/name) when no fleet_id is given")
		}
	case "worker_move_in":
		w.fleetID, w.params, err = parseMoveIn(args)
		w.repo, _ = w.params["repo"].(string)
	case "gh_comment":
		if err = checkFields(args, []string{"fleet_id", "issue", "body", "idempotency_key"}, "repo"); err != nil {
			break
		}
		var issue int
		if issue, err = argInt(args["issue"], "issue", 1, math.MaxInt32); err != nil {
			break
		}
		w.params["issue"] = issue
		var body string
		if body, err = checkText(args["body"], "body"); err != nil {
			break
		}
		w.params["body"] = body
		if w.repo, err = checkRepo(args); err != nil {
			break
		}
		if w.repo != "" {
			w.params["repo"] = w.repo
		}
		w.fleetID, _ = args["fleet_id"].(string)
	case "worker_message", "worker_stop", "worker_resume", "worker_answer", "worker_reap", "worker_switch", "worker_rename",
		"worker_reap_policy", "worker_pin", "worker_transfer":
		opt := []string{}
		req := []string{"worker_id", "idempotency_key"}
		if tool == "worker_message" {
			opt = append(opt, "text")
		}
		if tool == "worker_switch" {
			opt = append(opt, "account")
		}
		if tool == "worker_answer" {
			req = append(req, "answer")
		}
		if tool == "worker_rename" {
			req = append(req, "name")
		}
		if tool == "worker_reap_policy" {
			req = append(req, "policy")
		}
		if tool == "worker_pin" {
			req = append(req, "pin")
		}
		if tool == "worker_transfer" {
			req = append(req, "to")
		}
		if err = checkFields(args, req, opt...); err != nil {
			break
		}
		wid, _ := args["worker_id"].(string)
		fid, _, perr := fleetid.ParseWorkerID(wid)
		if perr != nil {
			err = fault("INVALID_ARGUMENT", fleetid.ErrBadWorkerID.Error())
			break
		}
		w.fleetID = fid
		w.params["worker_id"] = wid
		if tool == "worker_message" {
			var text string
			if text, err = checkText(args["text"], "text"); err != nil {
				break
			}
			w.params["text"] = text
		}
		if tool == "worker_answer" {
			answer, _ := args["answer"].(string)
			if !answerRE.MatchString(answer) {
				err = fault("INVALID_ARGUMENT", "answer must be yes, no, or option numbers (`2`, `1,3`, one per question)")
				break
			}
			w.params["answer"] = answer
		}
		if acct, ok := args["account"]; ok && tool == "worker_switch" {
			a, _ := acct.(string)
			if !accountRE.MatchString(a) {
				err = fault("INVALID_ARGUMENT", "account must be a subscription label")
				break
			}
			w.params["account"] = a
		}
		if tool == "worker_rename" {
			n, _ := args["name"].(string)
			if !nameRE.MatchString(n) || strings.TrimSpace(n) == "" {
				err = fault("INVALID_ARGUMENT", "name must be 1-64 characters with no control character")
				break
			}
			w.params["name"] = n
		}
		if tool == "worker_reap_policy" {
			p, _ := args["policy"].(string)
			if !validReapPolicy(p) {
				err = fault("INVALID_ARGUMENT", "policy must be merged[:<dur>] · done[:<dur>] · loop-end · at:<ISO|HH:MM|epoch> · keep")
				break
			}
			w.params["policy"] = p
		}
		if tool == "worker_pin" {
			// set, never toggle: a retried write lands the same way
			p, _ := args["pin"].(string)
			if p != "on" && p != "off" {
				err = fault("INVALID_ARGUMENT", "pin must be on or off")
				break
			}
			w.params["pin"] = p
		}
		if tool == "worker_transfer" {
			// the agent it continues in; the node refuses the one it already runs
			to, _ := args["to"].(string)
			if to != "claude" && to != "codex" {
				err = fault("INVALID_ARGUMENT", "to must be claude or codex")
				break
			}
			w.params["to"] = to
		}
	case "service_control":
		w.svc, err = parseServiceControl(args, w.params)
		if err == nil {
			w.node = w.svc.machine // in the canonical request: a retry names the same machine
		}
	case "config_set":
		if err = checkFields(args, []string{"fleet_id", "key", "value", "expected_revision", "idempotency_key"}); err != nil {
			break
		}
		key, _ := args["key"].(string)
		rng, ok := fleetConfigKeys[key]
		if !ok {
			err = fault("FORBIDDEN", "Configuration key is not remotely writable")
			break
		}
		var value int
		if value, err = argInt(args["value"], "value", rng[0], rng[1]); err != nil {
			err = fault("INVALID_ARGUMENT", "Configuration value is outside its permitted range")
			break
		}
		rev, _ := args["expected_revision"].(string)
		if !revisionRE.MatchString(rev) {
			err = fault("INVALID_ARGUMENT", "expected_revision must come from config_get")
			break
		}
		w.params["key"], w.params["value"], w.params["expected_revision"] = key, value, rev
		w.configKey = key
		w.fleetID, _ = args["fleet_id"].(string)
	default:
		err = fault("INVALID_ARGUMENT", "Unsupported operation")
	}
	if err != nil {
		return writeRequest{}, "", err
	}
	if w.fleetID != "" && !fleetid.IsUUID(w.fleetID) {
		return writeRequest{}, "", fault("INVALID_ARGUMENT", "fleet_id must be a canonical UUID")
	}
	// The whole request, minus the key itself: a retry must ask for the
	// same thing to get the same operation back.
	w.canonicalize()
	return w, idem, nil
}

// --- the journal -------------------------------------------------------

// SubmitWrite is one journalled write: check the grant and the arguments,
// return the existing operation for a repeated key, resolve (or place) the
// target, refuse a node that cannot take it, journal, send, and record what
// the node said. The returned map is operation_get's shape.
func (s *Server) SubmitWrite(ctx context.Context, p fleetPrincipal, tool string, args map[string]any) (map[string]any, error) {
	return s.submitWrite(ctx, p, tool, args, nil)
}

// submitWrite is SubmitWrite with a placement already made (a node's own
// /v1/node/place, claude-fleet#1425): the start goes to args' fleet_id and the
// journal keeps placed as the operation's placement.
func (s *Server) submitWrite(ctx context.Context, p fleetPrincipal, tool string, args map[string]any, placed *Placement) (out map[string]any, resultErr error) {
	if tool == "worker_start" && (args["coding_agent"] == nil || args["coding_agent"] == "") &&
		(args["agent"] == nil || args["agent"] == "") && args["dispatch"] == nil {
		d, err := s.resolveStartDispatch("", "", nil, asString(args["idempotency_key"]))
		if err != nil {
			return nil, err
		}
		if d != nil {
			copyArgs := make(map[string]any, len(args)+1)
			for k, v := range args {
				copyArgs[k] = v
			}
			copyArgs["dispatch"] = d
			args = copyArgs
		}
	}
	w, idem, err := parseWrite(tool, args)
	if err != nil {
		return nil, err
	}
	// A Claude model asked over MCP is held to the hub's allowlist
	// (fleet.mcp_models); a DeepSeek one keeps its own road (J7BN).
	if m, _ := w.params["model"].(string); tool == "worker_start" && m != "" && !startModels[m] {
		agent, _ := w.params["agent"].(string)
		if _, f := s.checkMCPModel(agent, m); f != nil {
			return nil, f
		}
	}
	if err := s.authorize(p, fleetScopeOf[tool], w.configKey); err != nil {
		return nil, err
	}
	// Replaying an existing operation never authorizes another launch, even
	// when its task has since been cancelled.
	if o, err := s.Store.FleetOperationByIdem(p.Actor, idem); err == nil {
		if tool == "worker_start" {
			return replayDispatch(o, w)
		}
		return replayed(o, w)
	} else if !errors.Is(err, sql.ErrNoRows) {
		return nil, err
	}
	if tool == "worker_start" {
		if err := s.acceptDispatch(p, &w); err != nil {
			return nil, err
		}
	}
	if tool == "worker_start" {
		defer func() {
			d, _ := w.params["dispatch"].(*dispatchChoice)
			if resultErr != nil && d != nil && d.Task != "" {
				_, _ = s.Store.RecordTaskStartFailure(store.ParseTaskRef(d.Task), p.taskOwner(), d.Generation,
					errorObject(resultErr)["message"], time.Now())
			}
		}()
	}
	if o, err := s.Store.FleetOperationByIdem(p.Actor, idem); err == nil {
		return replayed(o, w)
	} else if !errors.Is(err, sql.ErrNoRows) {
		return nil, err
	}

	if tool == "worker_start" {
		// The mainland region's trial gate (task J7BN): every road that opens
		// a session comes through here.
		if err := s.regionStartGate(startPrincipal(p), w.provider()); err != nil {
			return nil, err
		}
	}
	var target store.FleetRow
	var placement *Placement
	switch {
	case w.svc != nil:
		if target, err = s.serviceTarget(p, *w.svc); err != nil {
			return nil, err
		}
	case w.fleetID != "":
		if target, err = s.visibleFleet(p, w.fleetID); err != nil {
			return nil, err
		}
		if !target.Present {
			return nil, fault("NOT_FOUND", "Fleet is no longer configured on its machine")
		}
		if tool == "worker_start" && w.node != "auto" && !sameMachine(target.Hostname, w.node) {
			return nil, fault("INVALID_ARGUMENT", "fleet_id is on "+target.Hostname+", not "+w.node)
		}
		if placed != nil && placed.FleetID == target.FleetID {
			placement = placed
		}
		if tool == "worker_start" && placement == nil {
			// A start named straight at a personal machine's fleet
			// (claude-fleet#1721) is held to placement's rule: only from it.
			now := time.Now()
			hb, _, _ := s.nodeStatusOf(target.EndpointID, now)
			if s.personalOf(target.EndpointID, hb) && !s.isMachine(target.Hostname, s.askedFrom(p, now)) {
				return nil, fault("NO_ELIGIBLE_NODE", target.Hostname+": "+excludedPersonal+" — open it from that computer's own client")
			}
			if s.endpointRole(target.EndpointID) == store.NodeRoleClient {
				return nil, fault("NO_ELIGIBLE_NODE", target.Hostname+"/"+target.OSUser+": "+excludedClient)
			}
			// One login takes new sessions there (claude-fleet#2430): a start
			// named at another login's fleet is held to placement's rule.
			if settings, err := s.Store.FleetSettings(); err == nil {
				if why := otherLoginExcluded(target.Hostname, target.OSUser, settings); why != "" {
					return nil, fault("NO_ELIGIBLE_NODE", target.Hostname+"/"+target.OSUser+": "+why)
				}
				// The person's machine allowlist (claude-fleet#3824), as placement.
				if why := s.denyEndpoint(machineAllowOf(settings, p.Person), target.EndpointID, target.Hostname); why != "" {
					return nil, fault("NO_ELIGIBLE_NODE", target.Hostname+": "+MachineDisabledWord+"："+why)
				}
				// Compute, as placement (claude-fleet#4707): the same rule
				// for the same (machine, provider), never a second copy.
				if cv := s.computeFor(target.EndpointID, target.Hostname, hb, settings, w.provider(), now); cv.Off {
					return nil, fault("NO_ELIGIBLE_NODE", target.Hostname+": "+cv.Reason())
				}
			}
		}
	default:
		pl, err := s.pickNode(p, w.repo, w.node, w.provider(), time.Now())
		if err != nil {
			return nil, err
		}
		placement = &pl
		if target, err = s.Store.Fleet(pl.FleetID); err != nil {
			return nil, err
		}
	}

	// Refuse what cannot be sent BEFORE journalling: there is no queue, and
	// a refused call leaves the key free for a retry once the node is back.
	if err := s.writableAnywhere(ctx, target.EndpointID); err != nil {
		return nil, err
	}
	if tool == "worker_start" || tool == "worker_resume" {
		// The per-person cap holds for a named fleet too; a placed start
		// was already checked against it by pickNode.
		if placement == nil {
			if err := s.checkNodeCap(target, time.Now()); err != nil {
				return nil, err
			}
		}
		if err := s.checkMemberSessions(target, time.Now()); err != nil {
			return nil, err
		}
		// A person's sessions working at once (claude-fleet#5795): over it the
		// start waits in their line; the same key asked again keeps its place.
		if err := s.workGateLogin(target.Hostname, target.OSUser, workLineRef("op", p.Actor, idem), tool,
			strings.TrimSpace(w.repo+" "+target.Hostname), time.Now()); err != nil {
			return nil, err
		}
	}

	if tool == "worker_start" {
		a, e := s.Store.OwnerAuthority(p.taskOwner())
		if e != nil {
			return nil, e
		}
		if a.Mode == "hub" && !s.canRepoAuthority(ctx, target.EndpointID) {
			return nil, fault("UNAVAILABLE", "selected node cannot enforce task authority; nothing was sent")
		}
	}
	if w.controlVersion == 1 && !s.canTaskExecution(ctx, target.EndpointID) {
		return nil, fault("UNAVAILABLE", "selected node cannot enforce task execution control; nothing was sent")
	}
	now := time.Now()
	op := store.FleetOperation{ID: newOperationID(), FleetID: target.FleetID, Action: tool,
		Request: w.canonical, Actor: p.Actor, Idem: idem, Status: "pending", Created: now, Updated: now,
		TaskOwner: p.taskOwner()}
	if p.Worker != nil {
		op.WorkerID = p.Worker.WorkerID // the session the node asked for (claude-fleet#1810)
	}
	if placement != nil {
		b, _ := json.Marshal(placement)
		op.Placement = string(b)
	}
	if err := s.journalTaskExecution(op, w, target.EndpointID); err != nil {
		if errors.Is(err, store.ErrTaskFence) || errors.Is(err, store.ErrTaskInvalid) || errors.Is(err, store.ErrTaskConflict) {
			return nil, fault("INVALID_STATE", "task start authorization is no longer valid; nothing was sent")
		}
		if errors.Is(err, store.ErrIdemTaken) {
			// A concurrent call with the same key journalled first: it
			// is the one that runs.
			o, rerr := s.Store.FleetOperationByIdem(p.Actor, idem)
			if rerr != nil {
				return nil, rerr
			}
			return replayed(o, w)
		}
		return nil, err
	}

	envelope := map[string]any{"operation_id": op.ID, "fleet_id": target.FleetID, "action": tool,
		"params": w.params, "actor": p.Actor}
	if w.controlVersion == 1 {
		snapshot, err := s.Store.TaskExecutionSnapshot(store.ParseTaskRef(asString(w.params["task"])), p.taskOwner())
		if err != nil {
			return nil, err
		}
		envelope["control_version"], envelope["task_execution"] = 1, snapshot
	}
	var noted uint64
	if opensSession(tool) {
		// Counted before the node's beat shows it (claude-fleet#2077), so a
		// burst's next pick sees this one in flight — noted before the send,
		// which may wait seconds for the node's acknowledgement.
		hb, _, _ := s.nodeStatusOf(target.EndpointID, now)
		noted = s.recent.note(target.EndpointID, hb.SessionsCount(), now)
	}
	status, result := s.sendWrite(ctx, target, op, envelope)
	status = settleRefusedStart(op.Action, status, result)
	if noted != 0 && status == "failed" {
		s.recent.forget(target.EndpointID, noted) // refused before anything opened
	}
	if err := s.Store.UpdateFleetOperation(op.ID, status, result, time.Now()); err != nil {
		log.Printf("fleet operation %s: record %s: %v", op.ID, status, err)
	}
	stored, err := s.Store.FleetOperation(op.ID)
	if err != nil {
		return nil, err
	}
	s.progressOp(stored) // the asking parent's stream (claude-fleet#1648)
	return operationView(stored), nil
}

// opensSession reports whether a write puts one more session on its target —
// a start, a resume from history, a move's arrival (claude-fleet#2077).
func opensSession(tool string) bool {
	return tool == "worker_start" || tool == "worker_resume" || tool == "worker_move_in"
}

// replayed answers a repeated idempotency key: the first operation, if the
// request is the same; a refusal if the key now asks for something else.
func replayed(o store.FleetOperation, w writeRequest) (map[string]any, error) {
	original, current := o.Request, w.canonical
	if o.Action == "worker_start" && w.action == "worker_start" {
		original = store.NormalizeTaskDispatchRequest(original)
		current = store.NormalizeTaskDispatchRequest(current)
	}
	if original != current {
		return nil, fault("IDEMPOTENCY_CONFLICT", "Key was used for a different operation")
	}
	return operationView(o), nil
}

// writableConn is the open, compatible, write-capable channel to a node.
func (s *Server) writableConn(endpointID string) (*nodeConn, error) {
	c := s.nodes.get(endpointID)
	if c == nil {
		return nil, fault("UNAVAILABLE", "the fleet's machine is not connected; nothing was sent (writes are never queued)")
	}
	if !control.Compatible(int(c.proto.Load())) {
		return nil, fault(control.CodeProtoMismatch, control.ErrIncompatible.Error())
	}
	if !c.canWrite {
		return nil, fault("UNAVAILABLE", "this node's agent predates writes; upgrade ccquota there")
	}
	return c, nil
}

// writableAnywhere is writableConn's verdict across replicas
// (claude-fleet#2124): nil when this replica holds a writable link, or another
// one holds a link whose hello offered writes — that replica's own
// writableConn then refuses what it cannot send.
func (s *Server) writableAnywhere(ctx context.Context, endpointID string) error {
	_, err := s.writableConn(endpointID)
	if err == nil {
		return nil
	}
	if peer, ok := s.peerOf(ctx, endpointID); ok && peer.HasCap(control.CapWrite) {
		return nil
	}
	return err
}

// sendWrite sends one journalled operation and returns the status and result
// to record. It never returns succeeded: the node's answer is that it TOOK the
// operation (accepted/running), or an executor's outcome if it was quick.
func (s *Server) sendWrite(ctx context.Context, target store.FleetRow, op store.FleetOperation, envelope map[string]any) (string, string) {
	errResult := func(code, msg string) string {
		b, _ := json.Marshal(map[string]any{"error": map[string]string{"code": code, "message": msg}})
		return string(b)
	}
	params, _ := json.Marshal(envelope)
	msg, err := control.New(control.TypeWrite, control.Request{Method: "submit", Params: params})
	if err != nil {
		return "failed", errResult("INTERNAL", err.Error())
	}
	// The connection checked a moment ago may have been replaced or dropped
	// since; the one in the map now is the one to use, or nothing was sent.
	c, err := s.writableConn(target.EndpointID)
	if err != nil {
		if peer, ok := s.peerOf(ctx, target.EndpointID); ok {
			if continuationRequest(op.Request) && !peer.HasCap(control.CapTaskContinuation) {
				return "failed", errResult("UNAVAILABLE", "replacement node cannot enforce task continuation")
			}
			if controlledExecutionRequest(op.Request) && !peer.HasCap(control.CapTaskExecution) {
				return "failed", errResult("UNAVAILABLE", "replacement node cannot enforce task execution control")
			}
			return s.forwardWrite(ctx, peer, target, op, envelope)
		}
		e := errorObject(err)
		return "failed", errResult(e["code"], "before the write was sent: "+e["message"])
	}
	if continuationRequest(op.Request) && !c.canTaskContinuation {
		return "failed", errResult("UNAVAILABLE", "replacement node cannot enforce task continuation")
	}
	if controlledExecutionRequest(op.Request) && !c.canTaskExecution {
		return "failed", errResult("UNAVAILABLE", "replacement node cannot enforce task execution control")
	}
	ch := c.pending.add(msg.OpID)
	defer c.pending.remove(msg.OpID)
	// Not the caller's context: a client that hangs up must not turn a
	// write the node is about to acknowledge into an unknown one.
	wait := fleetWriteWait
	if op.Action == "worker_move_in" {
		// The target's agent downloads the transcript before it answers.
		wait = moveWriteWait
	}
	wctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), wait)
	defer cancel()
	if err := c.wire.write(wctx, msg); err != nil {
		// A frame may have left before the error: unknown, not failed.
		return "unknown", errResult(control.CodeUnknownOutcome, "control channel write failed: "+err.Error())
	}
	select {
	case <-wctx.Done():
		return "unknown", errResult("TIMEOUT", "the node did not acknowledge the write in time; read operation_get before retrying")
	case reply := <-ch:
		if reply.Type == control.TypeError {
			e := reply.Error
			if e == nil {
				e = &control.Error{Code: "REMOTE_ERROR", Message: "the node refused the write"}
			}
			switch e.Code {
			case control.CodeUnknownOutcome, "TIMEOUT", "INTERNAL":
				return "unknown", errResult(e.Code, e.Message)
			}
			// A refusal before the node's controller journalled it: definite.
			return "failed", errResult(e.Code, e.Message)
		}
		var r control.Result
		if json.Unmarshal(reply.Payload, &r) != nil {
			return "unknown", errResult("PROTOCOL_ERROR", "malformed result from the node")
		}
		if r.MachineID != "" && r.MachineID != target.MachineID {
			return "unknown", errResult("IDENTITY_MISMATCH", "the node now answers as a different machine")
		}
		var remote struct {
			OperationID string          `json:"operation_id"`
			FleetID     string          `json:"fleet_id"`
			Action      string          `json:"action"`
			Status      string          `json:"status"`
			Result      json.RawMessage `json:"result"`
		}
		if json.Unmarshal(r.Result, &remote) != nil || remote.OperationID != op.ID ||
			remote.FleetID != op.FleetID || remote.Action != op.Action {
			return "unknown", errResult("PROTOCOL_ERROR", "remote operation identity does not match")
		}
		switch remote.Status {
		case "accepted", "running", "succeeded", "failed", "unknown":
		default:
			return "unknown", errResult("PROTOCOL_ERROR", "remote operation status is not one this hub knows")
		}
		res := string(remote.Result)
		if res == "null" {
			res = ""
		}
		return remote.Status, res
	}
}

// settleRefusedStart: a worker_start the node filed `unknown` although its
// spawner REFUSED it — the error's message carries the spawner's own
// `dash-issue-session:` / `dash-raw-session:` refuse() line and its nonzero
// exit — is failed (claude-fleet#4864). Every such exit takes down what it
// opened before it refuses; an older node filed the reasons it had no code
// for (exit 1) as maybe-opened, and that `unknown` held a repo's authority
// switch forever. A crash (no refuse line), a TIMEOUT or a lost receipt stays
// unknown.
func settleRefusedStart(action, status, result string) string {
	if action != "worker_start" || status != "unknown" {
		return status
	}
	var r struct {
		Error struct {
			Exit    *int   `json:"exit"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if json.Unmarshal([]byte(result), &r) != nil || r.Error.Exit == nil || *r.Error.Exit == 0 {
		return status
	}
	line, ok := strings.CutPrefix(r.Error.Message, "Fleet refused to start the worker: ")
	if ok && (strings.HasPrefix(line, "dash-issue-session:") || strings.HasPrefix(line, "dash-raw-session:")) {
		return "failed"
	}
	return status
}

// newOperationID mints a canonical (v4) UUID — fleet-control.py's identifier
// check accepts nothing else.
func newOperationID() string {
	b := control.NewOpID() // 32 random hex digits
	v := []byte(b)
	v[12] = '4'
	v[16] = "89ab"[strings.IndexByte("0123456789abcdef", v[16])%4]
	return string(v[0:8]) + "-" + string(v[8:12]) + "-" + string(v[12:16]) + "-" + string(v[16:20]) + "-" + string(v[20:32])
}

// --- the GitHub reads --------------------------------------------------

// GHRead is gh_issue_view / gh_pr_view / gh_pr_checks: one issue, PR or PR's
// checks through the fleet's node (one gh read there). Live only — there is no heartbeat copy to fall back on.
func (s *Server) GHRead(ctx context.Context, p fleetPrincipal, tool string, args map[string]any) (json.RawMessage, error) {
	if err := checkFields(args, []string{"fleet_id", "number"}, "repo", "fields"); err != nil {
		return nil, err
	}
	n, err := argInt(args["number"], "number", 1, math.MaxInt32)
	if err != nil {
		return nil, err
	}
	params := map[string]any{"fleet_id": args["fleet_id"], "number": n}
	repo, err := checkRepo(args)
	if err != nil {
		return nil, err
	}
	if repo != "" {
		params["repo"] = repo
	}
	fields, err := argString(args, "fields")
	if err != nil || (fields != "" && !validGHFields(fields)) {
		return nil, fault("INVALID_ARGUMENT", "fields must be comma-separated gh --json field names")
	}
	if fields != "" {
		params["fields"] = fields
	}
	if err := s.authorize(p, "gh:read", ""); err != nil {
		return nil, err
	}
	fid, _ := args["fleet_id"].(string)
	r, err := s.visibleFleet(p, fid)
	if err != nil {
		return nil, err
	}
	res, machine, err := s.NodeRead(ctx, r.EndpointID, tool, params)
	if err != nil {
		if errors.Is(err, ErrNodeOffline) {
			return nil, fault("UNAVAILABLE", "the fleet's machine is not connected")
		}
		return nil, err
	}
	if machine != "" && machine != r.MachineID {
		return nil, fault("IDENTITY_MISMATCH", "the node now answers as a different machine")
	}
	return res, nil
}

// validGHFields is GH_FIELDS_RE: 1–30 comma-separated names of 1–40 letters
// (spelled out, since RE2 refuses that nested repeat).
func validGHFields(s string) bool {
	parts := strings.Split(s, ",")
	if len(parts) > 30 {
		return false
	}
	for _, p := range parts {
		if !ghFieldRE.MatchString(p) {
			return false
		}
	}
	return true
}

// --- placement ---------------------------------------------------------

// Placement thresholds (EPIC #1407 C3, claude-fleet#1994): a machine above
// maxLoadPerCore, below its free-memory floor (minFreeMem or minFreeMemFrac
// of its total, whichever is larger) or at memory pressure memPressureWarn
// is never chosen. Variables so tests can move them.
//
// The floor: a worker's claude is ~300-400 MB, with node / MCP children a new
// session wants ~1 GB, and the system keeps one session's worth on top.
var (
	maxLoadPerCore          = 0.8
	maxCPUBusy              = 0.8
	minFreeMem      float64 = 2 << 30
	minFreeMemFrac          = 0.10
	memPressureWarn         = 2

	// podMinFreeMem is a person's pod's absolute floor (claude-fleet#5789): its
	// memory is its fleet container's limit, which no OS shares, and a 3 GiB
	// pod under the machine's 2 GiB floor took one session at most.
	podMinFreeMem float64 = 512 << 20
)

// CCQUOTA_FLEET_MAX_LOAD_PER_CORE moves the load ceiling for a whole hub
// (claude-fleet#2267: a test hub whose fake node reports a shared CI runner's
// own load — the run under test pushes it past 0.8). Unset, or not
// a positive number: 0.8, as before.
//
// CCQUOTA_FLEET_MAX_CPU_BUSY is the hub's CPU-busy ceiling (claude-fleet#2882,
// a share, default 0.8): the gate for a machine whose beat carries cpu_busy,
// unless the beat names its own (max_cpu_busy, from machine.env). Load per
// core gates only a machine whose agent does not read CPU busy yet.
func init() {
	maxLoadPerCore = loadCeiling(os.Getenv("CCQUOTA_FLEET_MAX_LOAD_PER_CORE"), maxLoadPerCore)
	if v := loadCeiling(os.Getenv("CCQUOTA_FLEET_MAX_CPU_BUSY"), 0); v > 0 && v <= 1 {
		maxCPUBusy = v
	}
}

// cpuCeiling is the CPU-busy ceiling for a machine: its own when its beat
// names a share in (0,1], else the hub's.
func cpuCeiling(own float64) float64 {
	if own > 0 && own <= 1 {
		return own
	}
	return maxCPUBusy
}

// cpuVerdict judges a machine's CPU for a new session (claude-fleet#2882).
// With a CPU-busy reading it is busy against cpuCeiling(own), the load only
// shown beside it; without one it is load per core against maxLoadPerCore,
// byte for byte the old rule. excluded is "" when there is room; eq is the
// reading on the load-per-core scale the score reads (busy / ceiling ×
// maxLoadPerCore), nil when there is neither.
func cpuVerdict(busy *float64, own float64, loadPerCore *float64) (excluded string, eq *float64) {
	if busy != nil {
		ceil := cpuCeiling(own)
		e := *busy / ceil * maxLoadPerCore
		if *busy > ceil {
			excluded = fmt.Sprintf("CPU busy %.0f%% > %.0f%%", *busy*100, ceil*100)
			if loadPerCore != nil {
				excluded += fmt.Sprintf(" (load %.2f/core)", *loadPerCore)
			}
		}
		return excluded, &e
	}
	if loadPerCore != nil && *loadPerCore > maxLoadPerCore {
		excluded = fmt.Sprintf("load %.2f/core > %.1f", *loadPerCore, maxLoadPerCore)
	}
	return excluded, loadPerCore
}

func loadCeiling(v string, def float64) float64 {
	if f, err := strconv.ParseFloat(strings.TrimSpace(v), 64); err == nil && f > 0 && !math.IsInf(f, 0) {
		return f
	}
	return def
}

// memFloor is the free memory a machine of total bytes must keep to take a
// new session: max(minFreeMem, minFreeMemFrac × total).
func memFloor(total uint64) float64 {
	return math.Max(minFreeMem, minFreeMemFrac*float64(total))
}

// podMemFloor is memFloor for a person's pod: podMinFreeMem, not minFreeMem.
func podMemFloor(total uint64) float64 {
	return math.Max(podMinFreeMem, minFreeMemFrac*float64(total))
}

// isUserPod says hostname is a person's pod the hub made (u-<nonce>).
func isUserPod(hostname string) bool {
	return clusterReadingPodRE.MatchString(strings.ToLower(firstLabel(hostname)))
}

// podMem is a person's pod's memory against its own container limit
// (claude-fleet#5789). An agent that reads its cgroup already reports that
// (total under the node's); an older one reports the k3s node's /proc/meminfo
// — «11.5/15 GiB free» for a pod limited to 3 GiB — and then the pod's last
// cluster reading (fleet-ops: the container's limit and its free share) caps
// it. Not a pod, no reading, or a reading no smaller ⇒ the beat's own figures.
func (s *Server) podMem(hostname string, total, free uint64) (uint64, uint64) {
	if !isUserPod(hostname) || s.Store == nil {
		return total, free
	}
	row, err := s.Store.ClusterReadingOf(firstLabel(strings.ToLower(hostname)))
	if err != nil || row == nil {
		return total, free
	}
	var mr control.MachineReading
	if json.Unmarshal([]byte(row.Body), &mr) != nil || !mr.Valid() {
		return total, free
	}
	mb, err := strconv.ParseUint(strings.TrimSpace(mr.MemTotalMB), 10, 64)
	if err != nil || mb == 0 {
		return total, free
	}
	lim := mb << 20
	if total > 0 && lim >= total {
		return total, free
	}
	f := strings.Fields(mr.MemProbe)
	pct := uint64(0)
	if len(f) >= 2 {
		if p, err := strconv.ParseUint(f[1], 10, 64); err == nil && p <= 100 {
			pct = p
		}
	}
	pf := lim * pct / 100
	if free > 0 && free < pf {
		pf = free
	}
	return lim, pf
}

// NodeCapPrefix names the per-person, per-machine session cap setting.
const NodeCapPrefix = "fleet.node_cap."

// Candidate is one machine pickNode considered, and its verdict.
type Candidate struct {
	Machine    string `json:"machine"`
	OSUser     string `json:"os_user"`
	EndpointID string `json:"endpoint_id"`
	FleetID    string `json:"fleet_id"`
	FleetName  string `json:"fleet_name"`
	// LoadPerCore is load1 / ncpu; nil when the node did not say.
	LoadPerCore *float64 `json:"load_per_core"`
	// CPUBusy is the machine's CPU busy over the last minute (0..1) and
	// CPUBusyMax the ceiling it was judged against (claude-fleet#2882);
	// both absent from an agent that does not read it — load then gates.
	CPUBusy       *float64 `json:"cpu_busy,omitempty"`
	CPUBusyMax    float64  `json:"cpu_busy_max,omitempty"`
	MemFreeBytes  uint64   `json:"mem_free_bytes"`
	MemTotalBytes uint64   `json:"mem_total_bytes,omitempty"`
	// MemPressure is the node's memory-pressure level (darwin: 1 normal,
	// 2 warn, 4 critical); absent when it did not say.
	MemPressure int `json:"mem_pressure,omitempty"`
	// Sessions is this login's sessions on the machine — nil when a fleet of
	// the login could not be read (claude-fleet#1465), SessionsUnknown then
	// says which and why; Cap the per-person cap there (nil: none).
	Sessions        *int   `json:"sessions"`
	SessionsUnknown string `json:"sessions_unknown,omitempty"`
	Cap             *int   `json:"cap"`
	// MaxSessions is the login's OWN cap (claude-fleet#1587, its
	// FLEET_GLOBAL_MAX_SESSIONS) and CapSessions the count its gate reads;
	// absent from a node that does not say. Full there = never a candidate.
	MaxSessions int  `json:"max_sessions,omitempty"`
	CapSessions *int `json:"cap_sessions,omitempty"`
	// Admit is the login's own admission verdict (claude-fleet#1836: its
	// fleet_machine_admit — false = holding new sessions, AdmitWhy why) and
	// Room how many more fit in its memory; absent from a node that does not
	// say. admit false or room < 1 = never a candidate, as full is.
	Admit    *bool  `json:"admit,omitempty"`
	AdmitWhy string `json:"admit_why,omitempty"`
	Room     *int   `json:"room,omitempty"`
	// Recent is how many starts the hub sent this login in the last
	// recentWindow that its heartbeat may not show yet (claude-fleet#2077):
	// scored as if already running, and taken off Room. Absent when none.
	Recent int `json:"recent,omitempty"`
	// QuotaUsedPct is the busier of the 5-hour and 7-day windows of the
	// account this login's Claude Code runs on; nil when unknown. Shown, never
	// scored (claude-fleet#1994): every machine spends the same shared quota.
	QuotaUsedPct *float64 `json:"quota_used_pct"`
	Eligible     bool     `json:"eligible"`
	Excluded     string   `json:"excluded,omitempty"`
	Score        float64  `json:"score"`
	// Ready is the node's own word on whether it can take a NEW session
	// (claude-fleet#1475: gh logged in, a usable credential, the checkouts
	// present); nil from an agent that does not say. An `auto` placement
	// never picks a node that says false — only a name asks for it.
	Ready    *bool  `json:"ready,omitempty"`
	NotReady string `json:"not_ready,omitempty"`

	// RepoNotReady names what a start ON a repo lacks there while Ready is
	// true (claude-fleet#3424: gh on a login hosting only the seed repo).
	RepoNotReady string `json:"repo_not_ready,omitempty"`
	// Personal is a person's own computer (claude-fleet#1721): a candidate
	// only for a start asked from it.
	Personal bool `json:"personal,omitempty"`
}

// Placement is pickNode's answer, journalled with the operation.
type Placement struct {
	Requested  string      `json:"requested"` // auto | a machine name
	Repo       string      `json:"repo"`
	Machine    string      `json:"machine"`
	FleetID    string      `json:"fleet_id"`
	Reason     string      `json:"reason"`
	Candidates []Candidate `json:"candidates"`
	At         time.Time   `json:"at"`
}

// PickNode is pick_node(user, repo) — the placement EPIC B's dispatcher
// calls (claude-fleet#1410): among the machines where person has an active
// login with a fleet hosting repo, drop the offline ones, those above 0.8
// load per core, below max(2 GiB, 10% of total) free memory, under memory
// pressure, or at a cap set for the person there; score the rest by load
// alone — min(cpu idle, memory idle), whichever resource is tighter
// (claude-fleet#1994: account quota is shared by every machine, so it never
// decides where), with the starts just sent there and not yet in its beat
// counted as running (claude-fleet#2077); return the best, with every
// candidate's verdict. person "" is the operator.
func (s *Server) PickNode(person, repo string) (Placement, error) {
	scope, err := s.scopeFor(person)
	if err != nil {
		return Placement{}, err
	}
	return s.pickNode(fleetPrincipal{Actor: person, Person: person, scope: scope}, repo, "auto", "", time.Now())
}

// scopeFor is FleetScope for a person named directly, not through a request.
func (s *Server) scopeFor(person string) (func(hostname, osUser string) bool, error) {
	if person == "" {
		return nil, nil
	}
	r, _ := http.NewRequest(http.MethodGet, "/", nil)
	return s.fleetScope(r.WithContext(context.WithValue(r.Context(), principalKey{}, person)))
}

// sameMachine matches a roster hostname against a name a caller gave: the
// whole name, or its first label ("mac-a" for "mac-a.local"), case-insensitively.
func sameMachine(hostname, name string) bool {
	h, n := strings.ToLower(hostname), strings.ToLower(name)
	if h == n {
		return true
	}
	if i := strings.IndexByte(h, '.'); i > 0 && h[:i] == n {
		return true
	}
	return false
}

// nodeCap is the per-person session cap on hostname, from the hub's settings;
// ok false when there is none — no machine has a default (claude-fleet#1994:
// load decides).
func (s *Server) nodeCap(hostname string, settings map[string]string) (int, bool) {
	for k, v := range settings {
		if strings.HasPrefix(k, NodeCapPrefix) && sameMachine(hostname, k[len(NodeCapPrefix):]) {
			if n, err := strconv.Atoi(v); err == nil {
				return n, true
			}
		}
	}
	return 0, false
}

// nodeStatusOf reads one endpoint's newest heartbeat from the roster.
func (s *Server) nodeStatusOf(endpointID string, now time.Time) (control.Heartbeat, string, bool) {
	rows, err := s.Store.Nodes()
	if err != nil {
		return control.Heartbeat{}, "", false
	}
	for _, n := range rows {
		if n.EndpointID == endpointID {
			var hb control.Heartbeat
			_ = json.Unmarshal([]byte(n.StatusJSON), &hb)
			return hb, NodeStatus(n.LastHeartbeat, n.HeartbeatMS, now), true
		}
	}
	return control.Heartbeat{}, "lost", false
}

// checkNodeCap refuses a start or resume that would take a person past their
// cap on the fleet's machine.
func (s *Server) checkNodeCap(r store.FleetRow, now time.Time) error {
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return err
	}
	limit, ok := s.nodeCap(r.Hostname, settings)
	if !ok {
		return nil
	}
	hb, _, _ := s.nodeStatusOf(r.EndpointID, now)
	if u := hb.UnreadableFleets(); len(u) > 0 {
		// An unread fleet may hold the whole cap (claude-fleet#1465).
		return fault("AT_CAPACITY", fmt.Sprintf("%s@%s's session count is unknown (%s); the per-person cap there is %d",
			r.OSUser, r.Hostname, strings.Join(u, "; "), limit))
	}
	if hb.Sessions >= limit {
		return fault("AT_CAPACITY", fmt.Sprintf("%s@%s already runs %d sessions; the per-person cap there is %d",
			r.OSUser, r.Hostname, hb.Sessions, limit))
	}
	return nil
}

// loginAccounts maps endpoint → the account its own Claude Code login uses,
// the most recently seen one.
func (s *Server) loginAccounts() map[string]string {
	out := map[string]string{}
	rows, err := s.Store.EndpointAccounts(store.AllAccounts, 2000)
	if err != nil {
		return out
	}
	for _, r := range rows { // newest first
		if r.Origin != "login" {
			continue
		}
		if _, seen := out[r.EndpointID]; !seen {
			out[r.EndpointID] = r.AccountUUID
		}
	}
	return out
}

func (s *Server) pickNode(p fleetPrincipal, repo, node, provider string, now time.Time) (Placement, error) {
	return s.pickNodeAfter(p, repo, node, provider, now, nil, "")
}

// pickNodeAfter is pickNode for the next try of one send (claude-fleet#1610):
// declined maps each fleet that already said no to its reason — out of the
// running, its reason the candidate's — and last is a fleet ranked after every
// other eligible one (the asking machine: 本机最后). With every eligible
// machine declined the fault is ALL_DECLINED, each machine's reason in it.
func (s *Server) pickNodeAfter(p fleetPrincipal, repo, node, provider string, now time.Time, declined map[string]string, last string) (Placement, error) {
	pl := Placement{Requested: node, Repo: repo, Candidates: []Candidate{}, At: now.UTC()}
	_, rows, err := s.visibleFleets(p, now)
	if err != nil {
		return pl, err
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return pl, err
	}
	accounts := s.loginAccounts()
	from := s.askedFrom(p, now)                  // claude-fleet#1721: who may land on a personal machine
	mallow := machineAllowOf(settings, p.Person) // claude-fleet#3824: the person's machine allowlist
	// Keep automatic Claude starts (including retries) on the configured host.
	// A named-node request would bypass the readiness check below.
	pinned := ""
	if node == "auto" && provider == credgate.Claude && p.Person != "" && settings[ChatUnifiedKey] == "on" && !s.trialIdentity(settings, p.Person) {
		pinned = claudeHost(settings, p.Person)
	}
	// A login whose first fleet by name is down while another of its fleets
	// is up (claude-fleet#2477: an old per-repo fleet left behind): the live
	// one stands for the login, the down one is passed over.
	upOn := map[string]bool{}
	for _, r := range rows {
		if r.Present && r.State != fleetStateDown && (repo == "" || hostsRepo(r, repo)) {
			upOn[r.EndpointID] = true
		}
	}
	split := s.splitPods() // claude-fleet#3562: a person's second pod takes its repos alone
	seen := map[string]bool{}
	// skipped says why a machine where the caller has a login gave no
	// candidate (claude-fleet#2882): the refusal names it, never drops it.
	skipped := map[string]string{}
	// A login still being opened, or opened with no fleet reported yet
	// (claude-fleet#2941), is named as such — never 「没有你的登录」.
	for host, why := range s.openingNotes(p.Person) {
		skipped[host] = why
	}
	for _, r := range rows {
		if !r.Present && !seen[r.EndpointID] {
			skipped[strings.ToLower(r.Hostname)] = "fleet not running"
		} else if r.Present && repo != "" && !hostsRepo(r, repo) && skipped[strings.ToLower(r.Hostname)] == "" {
			skipped[strings.ToLower(r.Hostname)] = "no fleet of yours hosts " + repo
		}
		if !r.Present || seen[r.EndpointID] || (repo != "" && !hostsRepo(r, repo)) {
			continue
		}
		if r.State == fleetStateDown && upOn[r.EndpointID] {
			continue
		}
		if pinned != "" && r.Hostname != pinned {
			continue
		}
		if node != "auto" && !sameMachine(r.Hostname, node) {
			continue
		}
		if p.Person == "" && len(s.FleetAdmins) > 0 && !hasString(s.FleetAdmins, r.OSUser) {
			// The operator's doors see every login; placing the operator's
			// own start on a colleague's fleet is never what was meant.
			continue
		}
		seen[r.EndpointID] = true // one fleet per login: the first by name
		c := s.judge(r, settings, accounts, provider, now)
		if node == "auto" && c.Eligible && c.Ready != nil && !*c.Ready {
			// The node says it cannot take a new session (claude-fleet#1475:
			// no gh login, no credential, a missing checkout). auto never
			// sends work there; naming it with --node still does.
			c.Eligible, c.Excluded = false, "not ready: "+c.NotReady
		}
		if node == "auto" && repo != "" && c.Eligible && c.RepoNotReady != "" {
			// Ready for a home session, not for an issue (claude-fleet#3424:
			// only the seed repo, no gh — the worker could not read the issue
			// or open its PR). Same rule: auto passes it over, a name still asks.
			c.Eligible, c.Excluded = false, "not ready: "+c.RepoNotReady
		}
		if c.Eligible && c.Personal && !s.isMachine(r.Hostname, from) {
			// A person's own computer (claude-fleet#1721): only what is
			// asked from it lands there — auto or named.
			c.Eligible, c.Excluded = false, excludedPersonal
		}
		if c.Eligible && s.endpointRole(r.EndpointID) == store.NodeRoleClient {
			// A client runs no task (claude-fleet#4886) — auto or named.
			c.Eligible, c.Excluded = false, excludedClient
		}
		if c.Eligible {
			// A machine the person's allowlist leaves out (claude-fleet#3824):
			// the operator's decision about the person — out for auto AND for
			// a start that names it.
			if why := s.denyEndpoint(mallow, r.EndpointID, r.Hostname); why != "" {
				c.Eligible, c.Excluded = false, MachineDisabledWord+"："+why
			}
		}
		if sp, ok := split[strings.ToLower(firstLabel(r.Hostname))]; ok && node == "auto" && c.Eligible && !splitTakes(sp.Split, repo) {
			// A second pod (claude-fleet#3562) is for its repos: auto
			// passes it over for anything else, a name still asks.
			c.Eligible, c.Excluded = false, excludedSplit+sp.Split
		}
		if r.State == fleetStateDown && c.Eligible {
			c.Eligible, c.Excluded = false, excludedDown
		}
		if why, ok := declined[r.FleetID]; ok && c.Eligible {
			c.Eligible, c.Excluded = false, excludedDeclined+why
			if strings.HasPrefix(why, excludedAskerFull) {
				c.Excluded = why // the asker's own «not here» (claude-fleet T672)
			}
		} else if why := s.placeHolds.held(r.FleetID, now); why != "" && c.Eligible && node == "auto" {
			// It said «not here» a moment ago (claude-fleet T672): auto passes
			// it over until its hold lapses or it asks again without one.
			c.Eligible, c.Excluded = false, excludedAskerFull+why
		}
		pl.Candidates = append(pl.Candidates, c)
	}
	if len(pl.Candidates) == 0 {
		// their pod asleep (claude-fleet#5794): woken, and the start asked again
		if err := s.dispatchWaking(p.Person, now); err != nil {
			return pl, err
		}
		where := "any of your machines"
		if node != "auto" {
			where = node
		}
		more := ""
		if node == "auto" {
			if rest, _ := s.unplacedMachines(pl.Candidates, skipped, now); len(rest) > 0 {
				more = " — " + strings.Join(rest, "; ")
			}
			if snap, err := s.Nodes(now); err == nil && len(adminNodesOnline(snap)) == 0 {
				// nothing will be opened for them either (claude-fleet#2997)
				if more != "" {
					more = "；" + strings.TrimPrefix(more, " — ")
				}
				more = " — " + noLoginOpenerWhy(snap) + more
			}
		}
		if repo == "" {
			return pl, fault("NOT_FOUND", "No fleet on "+where+more)
		}
		return pl, fault("NOT_FOUND", "No fleet hosting "+repo+" on "+where+more)
	}
	best := -1
	for i, c := range pl.Candidates {
		if !c.Eligible {
			continue
		}
		if best < 0 || (pl.Candidates[best].FleetID == last && c.FleetID != last) ||
			((c.FleetID == last) == (pl.Candidates[best].FleetID == last) && better(c, pl.Candidates[best])) {
			best = i
		}
	}
	if node == "auto" && repo != "" && len(split) > 0 {
		// The repo is on a second pod's list and that pod can take it: there
		// (claude-fleet#3562); it cannot — wherever it would have gone.
		pick := -1
		for i, c := range pl.Candidates {
			sp, ok := split[strings.ToLower(firstLabel(c.Machine))]
			if !ok || !c.Eligible || !splitTakes(sp.Split, repo) || (p.Person != "" && !strings.EqualFold(sp.PrincipalID, p.Person)) {
				continue
			}
			if pick < 0 || better(c, pl.Candidates[pick]) {
				pick = i
			}
		}
		if pick >= 0 {
			best = pick
		}
	}
	if best < 0 && len(declined) > 0 {
		reasons := []string{}
		for _, c := range pl.Candidates {
			reasons = append(reasons, c.Machine+": "+c.Excluded)
		}
		return pl, fault("ALL_DECLINED", "every machine that could take it said no — "+strings.Join(reasons, "; "))
	}
	if best < 0 {
		if err := s.dispatchWaking(p.Person, now); err != nil {
			return pl, err // claude-fleet#5794
		}
		// Every other machine the hub could place on, and why it is not a
		// candidate (claude-fleet#2882): a refusal naming one machine read as
		// "there is only one". They are no candidates, so the all-full
		// verdict stays the candidates'; a machine mid-update says so.
		var rest []string
		updating := map[string]string{}
		if node == "auto" {
			rest, updating = s.unplacedMachines(pl.Candidates, skipped, now)
		}
		reasons, full, paused := []string{}, true, false
		for _, c := range pl.Candidates {
			why := c.Excluded
			if ph := updating[strings.ToLower(c.Machine)]; ph != "" {
				why += "；正在更新（" + ph + "）"
			}
			reasons = append(reasons, c.Machine+": "+why)
			full = full && excludedForFullness(c.Excluded)
			paused = paused || strings.HasPrefix(c.Excluded, excludedPaused)
		}
		reasons = append(reasons, rest...)
		msg := "No machine can take a new session now — " + strings.Join(reasons, "; ")
		if full {
			// Every candidate is at its own cap (claude-fleet#1587): say so
			// as the refusal a full machine gives, not as "no machine". One
			// whose own gate is holding (claude-fleet#1836) is full the same
			// way; with none such the wording is byte for byte the old one.
			msg = "all-full: every machine is at its session cap — " + strings.Join(reasons, "; ")
			if paused {
				msg = "all-full: every machine is at its session cap or pausing new sessions — " + strings.Join(reasons, "; ")
			}
			if node != "auto" {
				// The person pinned the machine (claude-fleet#3479): nothing
				// else was tried, so the refusal says so.
				msg = "all-full: " + pinnedFull(pl.Candidates[0].Machine) + " — " + strings.Join(reasons, "; ")
			}
		}
		if full {
			return pl, fault("AT_CAPACITY", msg)
		}
		return pl, fault("NO_ELIGIBLE_NODE", msg)
	}
	c := pl.Candidates[best]
	pl.Machine, pl.FleetID = c.Machine, c.FleetID
	pl.Reason = placementReason(c, pl.Candidates)
	return pl, nil
}

// pinnedFull is how a refusal reads when the person named the machine and it
// is full (claude-fleet#3479): an auto start is tried on the next machine with
// room (claude-fleet#1610), a pinned one never is.
func pinnedFull(machine string) string {
	return "pinned to " + machine + ", which is full"
}

// unplacedMachines is "<machine>: <why>" for every machine the hub could place
// sessions on that gave no candidate (claude-fleet#2882): online (or 维护中)
// hosts — never a person's own computer — with skipped's reason
// where the caller has a login there, else 没有你的登录; a machine its updater
// is switching says so. Sorted by machine. updating maps every machine whose
// updater is mid-switch (lower-cased) to its phase.
func (s *Server) unplacedMachines(cands []Candidate, skipped map[string]string, now time.Time) (out []string, updating map[string]string) {
	updating = map[string]string{}
	snap, err := s.Nodes(now)
	if err != nil {
		return nil, updating
	}
	for _, m := range snap.Machines {
		if ph := updatingPhase(m.Versions); ph != "" {
			updating[strings.ToLower(m.Hostname)] = ph
		}
		if m.Role != MachineRoleHost || m.Personal || m.Online == 0 {
			continue
		}
		in := false
		for _, c := range cands {
			in = in || sameMachine(c.Machine, m.Hostname)
		}
		if in {
			continue
		}
		why := skipped[strings.ToLower(m.Hostname)]
		if why == "" {
			why = "没有你的登录"
		}
		if ph := updating[strings.ToLower(m.Hostname)]; ph != "" {
			why += "；正在更新（" + ph + "）"
		}
		out = append(out, m.Hostname+": "+why)
	}
	sort.Strings(out)
	return out, updating
}

// updatingPhase is the updater's phase when a tick is mid-switch, "" when idle
// or unknown.
func updatingPhase(v *control.Versions) string {
	if v == nil || v.Update == nil || v.Update.Phase == "idle" {
		return ""
	}
	return v.Update.Phase
}

// judge scores one candidate login.
func (s *Server) judge(r store.FleetRow, settings map[string]string, accounts map[string]string, provider string, now time.Time) Candidate {
	c := Candidate{Machine: r.Hostname, OSUser: r.OSUser, EndpointID: r.EndpointID, FleetID: r.FleetID, FleetName: r.Name}
	hb, status, _ := s.nodeStatusOf(r.EndpointID, now)
	memTotal, memFree := s.podMem(r.Hostname, hb.MemTotalBytes, hb.MemFreeBytes)
	floor := memFloor
	if isUserPod(r.Hostname) {
		floor = podMemFloor
	}
	c.Sessions, c.MemFreeBytes = hb.SessionsCount(), memFree
	c.MemTotalBytes, c.MemPressure = memTotal, hb.MemPressure
	if c.Sessions == nil {
		c.SessionsUnknown = strings.Join(hb.UnreadableFleets(), "; ")
	}
	c.Ready, c.NotReady = hb.Ready, hb.NotReady
	c.Personal = s.personalOf(r.EndpointID, hb)
	if hb.Ready == nil || *hb.Ready {
		c.NotReady, c.RepoNotReady = "", hb.RepoNotReady
	}
	if hb.NCPU > 0 {
		l := hb.Load1 / float64(hb.NCPU)
		c.LoadPerCore = &l
	}
	cpuOut, cpuEq := cpuVerdict(hb.CPUBusy, hb.MaxCPUBusy, c.LoadPerCore)
	if hb.CPUBusy != nil {
		c.CPUBusy, c.CPUBusyMax = hb.CPUBusy, cpuCeiling(hb.MaxCPUBusy)
	}
	if n, ok := s.nodeCap(r.Hostname, settings); ok {
		c.Cap = &n
	}
	full, used, own := hb.Full()
	c.MaxSessions, c.CapSessions = hb.MaxSessions, hb.CapSessions
	paused, pausedWhy := hb.Paused()
	c.Admit, c.AdmitWhy, c.Room = hb.Admit, hb.AdmitWhy, hb.Room
	c.Recent = s.recent.count(r.EndpointID, c.Sessions, now)
	if !paused && c.Recent > 0 && hb.Room != nil && *hb.Room-c.Recent < 1 {
		// The room the node reported is spoken for by what was just sent
		// there (claude-fleet#2077): one more would be refused on arrival.
		paused, pausedWhy = true, fmt.Sprintf("内存余量不够再开一个（room %d，刚派出 %d 个还没算进去）", *hb.Room, c.Recent)
	}
	if acct := accounts[r.EndpointID]; acct != "" {
		if snap, err := s.Store.LatestLimits(acct); err == nil && snap != nil {
			u := math.Max(snap.FiveHour.Utilization, snap.SevenDay.Utilization)
			c.QuotaUsedPct = &u
		}
	}
	connErr := s.writableAnywhere(context.Background(), r.EndpointID)
	maint, flagged := maintenanceOf(r.Hostname, settings)
	cv := s.computeFor(r.EndpointID, r.Hostname, hb, settings, provider, now)
	switch {
	case status != "online":
		c.Excluded = "offline"
	case cv.Off:
		// 只协调 (claude-fleet#1719): the login asked for no sessions, or its
		// egress region closed it (#1720) — out for auto AND for a start
		// that names it.
		c.Excluded = cv.Reason()
	case flagged:
		// 维护中 (claude-fleet#1427): the operator is taking the machine down.
		// Out for auto AND for a start that names it — unlike not-ready, this
		// is a decision about the machine, not a report from it.
		c.Excluded = "maintenance"
		if maint.Reason != "" {
			c.Excluded += ": " + maint.Reason
		}
	case otherLoginExcluded(r.Hostname, r.OSUser, settings) != "":
		// One login takes new sessions on this machine (claude-fleet#2430):
		// the operator's choice, out for auto AND for a start that names it.
		c.Excluded = otherLoginExcluded(r.Hostname, r.OSUser, settings)
	case connErr != nil:
		c.Excluded = errorObject(connErr)["message"]
	case cpuOut != "":
		c.Excluded = cpuOut
	case memTotal > 0 && float64(memFree) < floor(memTotal):
		c.Excluded = fmt.Sprintf("free memory %.1f GiB < %.1f GiB", float64(memFree)/(1<<30), floor(memTotal)/(1<<30))
	case hb.MemPressure >= memPressureWarn:
		c.Excluded = fmt.Sprintf("memory pressure %s", memPressureName(hb.MemPressure))
	case c.Cap != nil && c.Sessions == nil:
		c.Excluded = fmt.Sprintf("session count unknown (%s); the per-person cap %d cannot be checked", c.SessionsUnknown, *c.Cap)
	case c.Cap != nil && *c.Sessions >= *c.Cap:
		c.Excluded = fmt.Sprintf("%s (%d/%d sessions)", excludedPersonCap, *c.Sessions, *c.Cap)
	case full:
		// The login's own cap (claude-fleet#1587): its spawn gate would refuse
		// the start, so it is no candidate — named or auto.
		c.Excluded = fmt.Sprintf("%s (%d/%d sessions, the login's own cap)", excludedFull, used, own)
	case paused:
		// The login's own gate is holding new sessions (claude-fleet#1836:
		// memory tight, load high, or no room for one more) — a start placed
		// there would be refused on arrival, so it is no candidate, named or
		// auto, and counts as full for the all-full verdict.
		c.Excluded = excludedPaused + "：" + pausedWhy
	default:
		c.Eligible = true
	}
	score := recentScore(cpuEq, hb.NCPU, memFree, memTotal, c.Recent)
	if c.Sessions == nil {
		// A login whose fleet could not be read may run any number of
		// sessions (claude-fleet#1465): never scored as the idle 0 the
		// heartbeat's sum says. better() also ranks it after every known one.
		score *= unknownSessionsWeight
	}
	c.Score = math.Round(score*1000) / 1000
	return c
}

// loadScore is how much room a machine has (claude-fleet#1994): the tighter of
// its CPU idle (1 − load per core / maxLoadPerCore) and its memory idle (free /
// total), each clamped to 0..1 — whichever runs out first decides. A reading
// the node did not give counts as middling (0.5), never as best.
func loadScore(loadPerCore *float64, memFree, memTotal uint64) float64 {
	cpu, mem := 0.5, 0.5
	if loadPerCore != nil {
		cpu = clamp01(1 - *loadPerCore/maxLoadPerCore)
	}
	if memTotal > 0 {
		mem = clamp01(float64(memFree) / float64(memTotal))
	}
	return math.Min(cpu, mem)
}

func clamp01(x float64) float64 { return math.Max(0, math.Min(1, x)) }

// memPressureName spells a darwin memory-pressure level.
func memPressureName(lv int) string {
	switch lv {
	case 2:
		return "warn"
	case 4:
		return "critical"
	}
	return strconv.Itoa(lv)
}

// excludedFull opens the verdict on a login at its own session cap
// (claude-fleet#1587); excludedPersonCap the one at the hub's per-person cap;
// excludedPaused the one whose own gate is holding new sessions
// (claude-fleet#1836) — 「机器暂停接新：<原因>」, the reason in the gate's words;
// excludedDeclined the one whose spawn already said no to this send
// (claude-fleet#1610), its own reason after it.
const (
	excludedFull      = "full"
	excludedPersonCap = "at the per-person cap"
	excludedPaused    = "机器暂停接新"
	excludedDeclined  = "declined: "
	// excludedDown: the fleet's tmux server is not running there
	// (claude-fleet#2477) — its node reports the fleet `down`; a start sent
	// there opens nothing.
	excludedDown = "tmux 服务没在跑"
	// excludedSplit: a person's second pod, for its own repos (claude-fleet#3562)
	excludedSplit = "这个 pod 只开 "
)

// fleetStateDown is the state a node reports for a fleet whose tmux server is
// not running (fleet_control.py's workers: the adapter's exit 3).
const fleetStateDown = "down"

// excludedForFullness reports whether a candidate is out only because it has
// no free session slot — its own cap, the per-person cap, or its own gate
// holding (claude-fleet#1836): when every candidate is, placement refuses
// AT_CAPACITY "all-full" (claude-fleet#1587) rather than NO_ELIGIBLE_NODE.
func excludedForFullness(why string) bool {
	return strings.HasPrefix(why, excludedFull) || strings.HasPrefix(why, excludedPersonCap) || strings.HasPrefix(why, excludedPaused)
}

// unknownSessionsWeight discounts the score of a candidate whose session count
// is unknown (claude-fleet#1465).
const unknownSessionsWeight = 0.5

// better orders two eligible candidates: a known session count before an
// unknown one (claude-fleet#1465), then score, then fewer sessions (those
// just sent there counted, claude-fleet#2077), then name.
func better(a, b Candidate) bool {
	if (a.Sessions == nil) != (b.Sessions == nil) {
		return a.Sessions != nil
	}
	if a.Score != b.Score {
		return a.Score > b.Score
	}
	if a.Sessions != nil && *a.Sessions+a.Recent != *b.Sessions+b.Recent {
		return *a.Sessions+a.Recent < *b.Sessions+b.Recent
	}
	return a.Machine+"/"+a.OSUser < b.Machine+"/"+b.OSUser
}

func placementReason(c Candidate, all []Candidate) string {
	parts := []string{fmt.Sprintf("chose %s (score %.3f", c.Machine, c.Score)}
	if c.CPUBusy != nil {
		parts = append(parts, fmt.Sprintf("CPU busy %.0f%%", *c.CPUBusy*100))
	}
	if c.LoadPerCore != nil {
		parts = append(parts, fmt.Sprintf("load %.2f/core", *c.LoadPerCore))
	}
	if c.MemTotalBytes > 0 {
		parts = append(parts, fmt.Sprintf("%.1f/%.0f GiB free", float64(c.MemFreeBytes)/(1<<30), float64(c.MemTotalBytes)/(1<<30)))
	}
	switch {
	case c.Sessions == nil:
		parts = append(parts, "sessions unknown: "+c.SessionsUnknown)
	case c.Cap != nil:
		parts = append(parts, fmt.Sprintf("%d/%d sessions", *c.Sessions, *c.Cap))
	default:
		parts = append(parts, fmt.Sprintf("%d sessions", *c.Sessions))
	}
	if c.Recent > 0 {
		parts = append(parts, fmt.Sprintf("%d just placed", c.Recent))
	}
	out := strings.Join(parts, ", ") + ")"
	others := []string{}
	for _, o := range all {
		if o.EndpointID == c.EndpointID {
			continue
		}
		if o.Eligible {
			others = append(others, fmt.Sprintf("%s scored %.3f", o.Machine, o.Score))
		} else {
			others = append(others, o.Machine+" excluded: "+o.Excluded)
		}
	}
	sort.Strings(others)
	if len(others) > 0 {
		out += "; " + strings.Join(others, "; ")
	}
	return out
}

// --- settings ----------------------------------------------------------

// handleFleetSettings serves GET/PUT /v1/fleet/settings — the operator's
// (mounted behind adminOnly). fleet.node_cap.<machine> is an integer 0–256,
// or "" to fall back to the default;
// fleet.node_maintenance.<machine> (claude-fleet#1427) a reason — any text,
// "" to end the maintenance — stored as the dated record the roster shows;
// fleet.client_defaults.<KEY> (claude-fleet#1722) a client's team default;
// fleet.node_trust.<machine> (claude-fleet#1968) trusted | untrusted;
// fleet.node_relay.<machine> (claude-fleet#1974) "" only — a revocation.
func (s *Server) handleFleetSettings(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	switch r.Method {
	case http.MethodGet:
	case http.MethodPut, http.MethodPost:
		var body struct {
			Key   string `json:"key"`
			Value string `json:"value"`
		}
		// 64 KiB: the materials fact book (fleet.materials.facts) is the one
		// long value; every other key's own check bounds it far lower.
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&body); err != nil {
			httpError(w, http.StatusBadRequest, "body must be {\"key\":…,\"value\":…}")
			return
		}
		credRouteWrite := false // a fleet.cred_route.<machine> write: every node leases after it
		switch {
		case strings.HasPrefix(body.Key, NodeMaintenancePrefix) && nodeNameRE.MatchString(body.Key[len(NodeMaintenancePrefix):]):
			machine, now := body.Key[len(NodeMaintenancePrefix):], time.Now()
			reason := strings.TrimSpace(body.Value)
			if len(reason) > 200 {
				httpError(w, http.StatusBadRequest, "the maintenance reason is at most 200 characters")
				return
			}
			if reason == "" {
				was, err := s.leaveMaintenance(machine, now)
				if err != nil {
					httpError(w, http.StatusInternalServerError, err.Error())
					return
				}
				s.maintenanceAudit(actorOf(r), machine, map[bool]string{true: "LEAVE", false: "NOT_FLAGGED"}[was], now)
			} else {
				m, already, err := s.enterMaintenance(machine, reason, actorOf(r), now)
				if err != nil {
					httpError(w, http.StatusInternalServerError, err.Error())
					return
				}
				s.maintenanceAudit(actorOf(r), machine, map[bool]string{true: "ALREADY", false: "ENTER"}[already]+": "+m.Reason, now)
			}
			s.writeFleetSettings(w)
			return
		case strings.HasPrefix(body.Key, NodeTrustPrefix) && nodeNameRE.MatchString(body.Key[len(NodeTrustPrefix):]):
			// Trust (claude-fleet#1968): trusted | untrusted, "" drops the
			// key (= untrusted). The operator's only — no node route sets it.
			v := strings.TrimSpace(body.Value)
			if v != "" && v != TrustTrusted && v != TrustUntrusted {
				httpError(w, http.StatusBadRequest, "a machine's trust is trusted | untrusted, or \"\" (untrusted)")
				return
			}
			if _, err := s.setTrust(body.Key[len(NodeTrustPrefix):], v, time.Now()); err != nil {
				httpError(w, http.StatusInternalServerError, err.Error())
				return
			}
			s.relayCacheReset()
			s.writeFleetSettings(w)
			return
		case strings.HasPrefix(body.Key, CredRoutePrefix) && nodeNameRE.MatchString(body.Key[len(CredRoutePrefix):]):
			// A machine's credential route (fleet_cred_route.go): central, or
			// "" for the road its trust gives. The operator's only.
			v := strings.ToLower(strings.TrimSpace(body.Value))
			if v != "" && v != CredRouteCentral {
				httpError(w, http.StatusBadRequest, "a machine's credential route is central, or \"\" (the road its trust gives)")
				return
			}
			if v == CredRouteCentral && !credRouteNodeReads {
				httpError(w, http.StatusConflict, credRouteNotYet)
				return
			}
			if v == CredRouteCentral {
				if code, why := s.credRouteCoreReady(r.Context()); why != "" {
					httpError(w, code, why)
					return
				}
			}
			body.Key = CredRoutePrefix + strings.ToLower(body.Key[len(CredRoutePrefix):])
			body.Value = v
			credRouteWrite = true
		case strings.HasPrefix(body.Key, NodeRelayPrefix) && nodeNameRE.MatchString(body.Key[len(NodeRelayPrefix):]):
			// A machine's relay credentials (claude-fleet#1974): the
			// operator only drops them ("" = revoke every login's); a
			// node mints its own through /v1/node/relay-credential.
			if body.Value != "" {
				httpError(w, http.StatusBadRequest, "a relay credential is only revoked here (value \"\"); a node mints its own")
				return
			}
			if err := s.revokeRelay(body.Key[len(NodeRelayPrefix):], time.Now()); err != nil {
				httpError(w, http.StatusInternalServerError, err.Error())
				return
			}
			s.writeFleetSettings(w)
			return
		case body.Key == store.IDSwitchSetting:
			// The ID switch (EPIC T497 C6): "on", or "" (off — the old road).
			if body.Value != "" && body.Value != "on" {
				httpError(w, http.StatusBadRequest, "fleet.id_switch is \"on\", or \"\" (off)")
				return
			}
			_ = s.Store.FleetAudit(actorOf(r), "id_switch", "", map[bool]string{true: "on", false: "off"}[body.Value == "on"], "", time.Now())
		case strings.HasPrefix(body.Key, ClientDefaultsPrefix):
			// A client's team default (claude-fleet#1722): whitelisted
			// keys, plain one-line values, never a credential; "" clears.
			if body.Value != "" {
				if why := clientDefaultCheck(body.Key, body.Value); why != "" {
					httpError(w, http.StatusBadRequest, why)
					return
				}
			}
		case strings.HasPrefix(body.Key, UserPodLimitsPrefix) && principalKeyRE.MatchString(body.Key[len(UserPodLimitsPrefix):]):
			// A person's pod ceiling (claude-fleet#3550): cpu=…,memory=…,disk=…;
			// "" removes it (= the template's default).
			if body.Value != "" {
				l, err := ParseUserPodLimits(body.Value)
				if err != nil {
					httpError(w, http.StatusBadRequest, err.Error())
					return
				}
				body.Value = l.String()
			}
		case strings.HasPrefix(body.Key, UserPodSleepPrefix) && principalKeyRE.MatchString(body.Key[len(UserPodSleepPrefix):]):
			// A person kept awake (claude-fleet#5794): off, or "" (the pass decides).
			if body.Value != "" && body.Value != "off" {
				httpError(w, http.StatusBadRequest, UserPodSleepPrefix+"<principal> is off, or \"\" (sleeps when quiet)")
				return
			}
		case strings.HasPrefix(body.Key, AutoAssignPersonPrefix) && principalKeyRE.MatchString(body.Key[len(AutoAssignPersonPrefix):]):
			// A person nothing opens a login or pod for by itself: off, or ""
			// (fleet.auto_assign decides).
			if v := strings.ToLower(strings.TrimSpace(body.Value)); v != "" && v != "off" {
				httpError(w, http.StatusBadRequest, AutoAssignPersonPrefix+"<principal> is off, or \"\" (fleet.auto_assign decides)")
				return
			} else {
				body.Value = v
			}
		case strings.HasPrefix(body.Key, UserPodSplitPrefix) && principalKeyRE.MatchString(body.Key[len(UserPodSplitPrefix):]):
			// A person's second pod (claude-fleet#3562): owner/name,…;
			// "" makes no more (a standing one is removed by hand).
			if body.Value != "" {
				v, err := ParseUserPodSplit(body.Value)
				if err != nil {
					httpError(w, http.StatusBadRequest, err.Error())
					return
				}
				body.Value = v
			}
		case strings.HasPrefix(body.Key, MemberLimitsPrefix) && principalKeyRE.MatchString(body.Key[len(MemberLimitsPrefix):]):
			// A trial member's limits (claude-fleet T789):
			// until=…,tokens=…,sessions=…,since=…; "" removes them (= 转正).
			if body.Value != "" {
				l, err := parseMemberLimits(body.Value)
				if err != nil {
					httpError(w, http.StatusBadRequest, err.Error())
					return
				}
				if l.Since.IsZero() {
					l.Since = time.Now()
				}
				body.Value = l.String()
			}
		case strings.HasPrefix(body.Key, WorkingLimitPrefix) && principalKeyRE.MatchString(body.Key[len(WorkingLimitPrefix):]):
			// A person's sessions working at once (claude-fleet#5795): <n>,
			// 0 = no limit; "" removes it (= their class's, fleet.working_limits).
			if body.Value != "" {
				n, err := parseWorkingCount(body.Key, body.Value)
				if err != nil {
					httpError(w, http.StatusBadRequest, err.Error())
					return
				}
				body.Value = strconv.Itoa(n)
			}
		case func() bool { _, ok := taskRunnerEnginePersonKey(body.Key); return ok }():
			// A person's task runner engine (docs/dev/TASK-RUNNER.md «Engines»):
			// full · light, or "" to remove it (= fleet.task_runner.engine).
			if v := strings.ToLower(strings.TrimSpace(body.Value)); v != "" && v != store.RunnerEngineFull && v != store.RunnerEngineLight {
				httpError(w, http.StatusBadRequest, TaskRunnerEnginePrefix+"<person> is full or light, or \"\" to remove it")
				return
			} else {
				body.Value = v
			}
		case func() bool { _, ok := taskRunnerPersonKey(body.Key); return ok }():
			// A person the shared task runner holds (docs/dev/TASK-RUNNER.md):
			// on, off (kept off the runner under fleet.task_runner=all), or ""
			// to remove them (back to their pod; under all: on the runner).
			if v := strings.ToLower(strings.TrimSpace(body.Value)); v != "" && v != "on" && v != "off" {
				httpError(w, http.StatusBadRequest, TaskRunnerPrefix+"<person> is on or off, or \"\" to remove it")
				return
			} else {
				body.Value = v
			}
		case strings.HasPrefix(body.Key, OrgBudgetPrefix) && orgIDRE.MatchString(body.Key[len(OrgBudgetPrefix):]):
			// An organization's budget (task PNWW): 5h=…,week=…,month=…; "" removes it.
			if body.Value != "" {
				b, err := parseOrgBudget(body.Value)
				if err != nil {
					httpError(w, http.StatusBadRequest, err.Error())
					return
				}
				body.Value = b.String()
			}
		case strings.HasPrefix(body.Key, PersonBudgetPrefix) && principalKeyRE.MatchString(body.Key[len(PersonBudgetPrefix):]):
			// A person's budget (claude-fleet#1977): 5h=<tokens>,week=<tokens>;
			// "" removes it (= no limit).
			if body.Value != "" {
				b, err := parsePersonBudget(body.Value)
				if err != nil {
					httpError(w, http.StatusBadRequest, err.Error())
					return
				}
				body.Value = b.String()
			}
		case (strings.HasPrefix(body.Key, SvcBudgetPrefix) && svcLabelRE.MatchString(body.Key[len(SvcBudgetPrefix):])) ||
			svcTenantBudgetKey(body.Key):
			// A service's budget, whole or per tenant (claude-fleet#4006):
			// day=<tokens>,week=<tokens>; "" removes it (distinct tenants fall back to the uniform budget).
			if body.Value != "" {
				b, err := ParseSvcBudget(body.Value)
				if err != nil {
					httpError(w, http.StatusBadRequest, err.Error())
					return
				}
				body.Value = b.String()
				if body.Value == "" && strings.HasPrefix(body.Key, SvcTenantBudgetPrefix) &&
					strings.Contains(strings.TrimPrefix(body.Key, SvcTenantBudgetPrefix), ".") {
					body.Value = "day=0,week=0"
				}
			}
			// While the service's standing pass is open to DeepSeek (a paid
			// key), its whole budget cannot be taken away: cleared or all
			// zero (credgate.SvcBudgetEffective, the same rule as opening).
			if name, whole := strings.CutPrefix(body.Key, SvcBudgetPrefix); whole && !credgate.SvcBudgetEffective(body.Value) {
				settings, err := s.Store.FleetSettings()
				if err != nil {
					httpError(w, http.StatusInternalServerError, err.Error())
					return
				}
				if hasString(credgate.SvcStandingProviders(settings[credgate.SvcProvidersKey("svc:"+name)]), credgate.DeepSeek) {
					httpError(w, http.StatusBadRequest, "service svc:"+name+"'s standing pass is open to DeepSeek, a paid API key: its budget cannot be cleared or set to 0 — close DeepSeek first ("+credgate.SvcProvidersKey("svc:"+name)+" without deepseek)")
					return
				}
			}
		case strings.HasPrefix(body.Key, "fleet.svc.") && strings.HasSuffix(body.Key, ".tenants") &&
			svcLabelRE.MatchString(strings.TrimSuffix(strings.TrimPrefix(body.Key, "fleet.svc."), ".tenants")):
			if body.Value != "" {
				tenants := strings.Split(body.Value, ",")
				for i, tenant := range tenants {
					tenants[i] = strings.TrimSpace(tenant)
					if !svcTenantRE.MatchString(tenants[i]) {
						httpError(w, http.StatusBadRequest, "tenants is a comma list of [a-z0-9-]{1,32}, or empty to disable all named tenants")
						return
					}
				}
				body.Value = strings.Join(tenants, ",")
			}
		case strings.HasPrefix(body.Key, "fleet.svc.") && strings.HasSuffix(body.Key, ".yield_pct") &&
			svcLabelRE.MatchString(strings.TrimSuffix(strings.TrimPrefix(body.Key, "fleet.svc."), ".yield_pct")):
			// When a service yields the pool to people (claude-fleet#4006).
			if body.Value != "" {
				if n, err := strconv.Atoi(body.Value); err != nil || n < 1 || n > 100 {
					httpError(w, http.StatusBadRequest, "a service's yield threshold is a percent 1–100, or \"\" for the default (80)")
					return
				}
			}
		case strings.HasPrefix(body.Key, "fleet.svc.") && strings.HasSuffix(body.Key, ".pass_rate") &&
			svcLabelRE.MatchString(strings.TrimSuffix(strings.TrimPrefix(body.Key, "fleet.svc."), ".pass_rate")):
			// A service's standing pass at the central proxy: its own per-pass
			// limit (svcproviders.go SvcPassRate). "" = the default 30/120.
			if body.Value != "" {
				rate, burst, ok := credgate.SvcPassRate(body.Value)
				if !ok {
					httpError(w, http.StatusBadRequest, "a service's standing-pass limit is <rate>/<burst> (requests a second per proxy replica, at least 0.01; the bucket's size), <rate>, \"off\", or \"\" for the default (30/120)")
					return
				}
				if rate == 0 {
					body.Value = "off"
				} else {
					body.Value = strconv.FormatFloat(rate, 'f', -1, 64) + "/" + strconv.Itoa(burst)
				}
			}
		case strings.HasPrefix(body.Key, "fleet.svc.") && strings.HasSuffix(body.Key, ".providers") &&
			svcLabelRE.MatchString(strings.TrimSuffix(strings.TrimPrefix(body.Key, "fleet.svc."), ".providers")):
			// What a service's standing pass may cover: "" = Codex alone (the
			// default), else a comma list of codex / claude / deepseek
			// (svcproviders.go). DeepSeek's allowlist rule is the ordinary
			// one (at the mint, as for Codex); being a paid API key, opening
			// it needs the service to have a budget (fleet.svc_budget.<n>) —
			// without one only its pass_rate would cap the spend.
			if body.Value != "" {
				for _, word := range strings.Split(body.Value, ",") {
					if word = strings.ToLower(strings.TrimSpace(word)); !hasString(credgate.SvcStandingProvidersAll, word) {
						httpError(w, http.StatusBadRequest, "a service's standing-pass providers are a comma list of "+strings.Join(credgate.SvcStandingProvidersAll, " / ")+", or \"\" for the default (codex)")
						return
					}
				}
				body.Value = strings.Join(credgate.SvcStandingProviders(body.Value), ",")
				if name := strings.TrimSuffix(strings.TrimPrefix(body.Key, "fleet.svc."), ".providers"); hasString(strings.Split(body.Value, ","), credgate.DeepSeek) {
					settings, err := s.Store.FleetSettings()
					if err != nil {
						httpError(w, http.StatusInternalServerError, err.Error())
						return
					}
					if !svcBudgetEffective(settings, name) {
						httpError(w, http.StatusBadRequest, "cannot open DeepSeek: it is a paid API key, and service svc:"+name+" has no budget — set "+SvcBudgetPrefix+name+" (day=<tokens>,week=<tokens>, a window above 0) first")
						return
					}
				}
				if strings.Contains(body.Value, credgate.Claude) {
					// opening Claude needs an allowlist that names Claude
					// accounts: "*" does not cover Claude for a standing pass
					principal := "svc:" + strings.TrimSuffix(strings.TrimPrefix(body.Key, "fleet.svc."), ".providers")
					pol, err := s.credPolicyFor("", principal)
					if err != nil {
						httpError(w, http.StatusInternalServerError, err.Error())
						return
					}
					if s.CredRemote != nil {
						// the core answers the sources: the service's documents on it first
						ctx, cancel := context.WithTimeout(r.Context(), credEnsureTimeout)
						err := s.credDocsEnsure(ctx, principal, svcStandingMachine)
						cancel()
						if err != nil {
							httpError(w, http.StatusServiceUnavailable, "the credential gateway core could not be told this service's documents")
							return
						}
					}
					listed, err := s.sessionBindChoices(principal, "", credgate.Claude)
					if err != nil {
						httpError(w, http.StatusInternalServerError, err.Error())
						return
					}
					if why := credgate.SvcStandingClaudeWhy(pol, principal, listed); why != "" {
						httpError(w, http.StatusBadRequest, "cannot open Claude: "+why)
						return
					}
				}
			}
		case body.Key == ComputeAutoKey:
			// The team policy (claude-fleet#1720): on opens a login whose
			// fresh probe is ok; "" or off is the default — only a hint.
			if body.Value != "" && body.Value != "on" && body.Value != "off" {
				httpError(w, http.StatusBadRequest, ComputeAutoKey+" is on | off, or \"\" for the default (off)")
				return
			}
			s.computeAutoAudit(body.Value, time.Now())
		case isHubSettingKey(body.Key):
			// The hub's own settings (claude-fleet#1986): hub.*, pool.*,
			// fleet.auto_assign / routes_extra and
			// user.<id>.machine_login — checked, stored and audited in one
			// place (hub_settings.go).
			if code, why := s.putHubSetting(actorOf(r), body.Key, body.Value, time.Now()); code != http.StatusOK {
				httpError(w, code, why)
				return
			}
			s.writeFleetSettings(w)
			return
		case strings.HasPrefix(body.Key, NodeUserCapPrefix) && nodeNameRE.MatchString(body.Key[len(NodeUserCapPrefix):]):
			// How many logins a machine may hold (claude-fleet#2263).
			if body.Value != "" {
				if n, err := strconv.Atoi(body.Value); err != nil || n < 0 || n > 256 {
					httpError(w, http.StatusBadRequest, "a machine's login cap is an integer 0–256, or \"\" for the default (10)")
					return
				}
			}
		case strings.HasPrefix(body.Key, SpareMaxPrefix) && clusterNameRE.MatchString(body.Key[len(SpareMaxPrefix):]):
			// One cluster's spare pods (claude-fleet#3553).
			if body.Value != "" {
				if n, err := strconv.Atoi(body.Value); err != nil || n < 0 || n > spareMaxCeiling() {
					httpError(w, http.StatusBadRequest, "a cluster's spare count is an integer 0–"+strconv.Itoa(spareMaxCeiling())+", or \"\" for fleet.spare_max")
					return
				}
			}
		case strings.HasPrefix(body.Key, ClusterRegionPrefix) && clusterNameRE.MatchString(body.Key[len(ClusterRegionPrefix):]):
			// A cluster's region (task J7BN): cn | global.
			v, why := checkClusterRegion(body.Value)
			if why != "" {
				httpError(w, http.StatusBadRequest, why)
				return
			}
			body.Value = v
		case strings.HasPrefix(body.Key, DoorClusterPrefix):
			// The cluster a door stands in (task P0D4).
			if d := body.Key[len(DoorClusterPrefix):]; !nodeNameRE.MatchString(d) || isUserPodName(d) {
				httpError(w, http.StatusBadRequest, DoorClusterPrefix+"<door> names a door machine, not "+strconv.Quote(d))
				return
			}
			v := strings.ToLower(strings.TrimSpace(body.Value))
			if v != "" && (!clusterNameRE.MatchString(v) || isUserPodName(v)) {
				httpError(w, http.StatusBadRequest, DoorClusterPrefix+"<door> is a cluster name (a-z 0-9 . -, the name its fleet-ops reports), or \"\" for none")
				return
			}
			body.Value = v
		case strings.HasPrefix(body.Key, DoorAddressPrefix):
			// One door's own address (BREAK-IT door-geodns-wrong-cluster).
			if d := body.Key[len(DoorAddressPrefix):]; !nodeNameRE.MatchString(d) || isUserPodName(d) {
				httpError(w, http.StatusBadRequest, DoorAddressPrefix+"<door> names a door machine, not "+strconv.Quote(d))
				return
			}
			v := strings.ToLower(strings.TrimSpace(body.Value))
			if _, _, ok := doorAddress(v); v != "" && !ok {
				httpError(w, http.StatusBadRequest, DoorAddressPrefix+"<door> is that door's own address from outside, a host name or address, optionally :port (door-b.example.com:22022), or \"\" for none")
				return
			}
			body.Value = v
		case strings.HasPrefix(body.Key, CredPodProvidersPrefix) && clusterNameRE.MatchString(body.Key[len(CredPodProvidersPrefix):]):
			// One cluster's pod providers (task J7BN), over fleet.cred_pod_providers.
			if strings.TrimSpace(body.Value) != "" {
				v, why := checkCredPodProviders(s, body.Value)
				if why != "" {
					httpError(w, http.StatusBadRequest, strings.Replace(why, CredPodProvidersKey, CredPodProvidersPrefix+"<cluster>", 1))
					return
				}
				body.Value = v
			}
		case strings.HasPrefix(body.Key, NodeLoginPrefix) && nodeNameRE.MatchString(body.Key[len(NodeLoginPrefix):]):
			// The one login that takes new sessions there (claude-fleet#2430).
			if v := strings.TrimSpace(body.Value); v != "" && !control.ValidExistingLogin(v) {
				httpError(w, http.StatusBadRequest, "a machine's accepting login is a login name, or \"\" for every login")
				return
			}
		case strings.HasPrefix(body.Key, NodeCapPrefix) && nodeNameRE.MatchString(body.Key[len(NodeCapPrefix):]):
			if body.Value != "" {
				if n, err := strconv.Atoi(body.Value); err != nil || n < 0 || n > 256 {
					httpError(w, http.StatusBadRequest, "a node cap is an integer 0–256, or \"\" for the default")
					return
				}
			}
		case body.Key == SvcLoginsKey || body.Key == SvcPerLoginKey:
			// the service logins and their slots (claude-fleet#4086)
			if why := svcLoginsSettingCheck(body.Key, body.Value); why != "" {
				httpError(w, http.StatusBadRequest, why)
				return
			}
		default:
			httpError(w, http.StatusBadRequest, "only fleet.node_cap.<machine>, "+SvcLoginsKey+", "+SvcPerLoginKey+", "+NodeUserCapPrefix+"<machine>, "+SpareMaxPrefix+"<cluster>, "+ClusterRegionPrefix+"<cluster>, "+DoorClusterPrefix+"<door>, "+DoorAddressPrefix+"<door>, "+CredPodProvidersPrefix+"<cluster>, "+NodeLoginPrefix+"<machine>, "+NodeMaintenancePrefix+"<machine>, "+NodeTrustPrefix+"<machine>, "+CredRoutePrefix+"<machine>, "+NodeRelayPrefix+"<machine> (\"\" only), "+ClientDefaultsPrefix+"<KEY>, "+PersonBudgetPrefix+"<principal>, "+AutoAssignPersonPrefix+"<principal>, "+OrgBudgetPrefix+"<org>, "+MemberLimitsPrefix+"<principal>, "+WorkingLimitPrefix+"<principal>, "+SvcBudgetPrefix+"<svc>, "+SvcTenantBudgetPrefix+"<svc>[.<tenant>], fleet.svc.<svc>.tenants, fleet.svc.<svc>.yield_pct, fleet.svc.<svc>.providers, fleet.svc.<svc>.pass_rate, "+ComputeAutoKey+", "+userSettingPrefix+"<id>"+machineLoginSuffix+" and "+strings.Join(hubSettingKeys(), ", ")+" are settable")
			return
		}
		now := time.Now()
		before, err := s.Store.FleetSettings()
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		if err := s.Store.SetFleetSetting(body.Key, body.Value, now); err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		// Every settings change is one audit row (claude-fleet#1986).
		s.settingAudit(actorOf(r), body.Key, before[body.Key], body.Value, now)
		if credRouteWrite && before[body.Key] != body.Value {
			// every node leases now: a central machine's subscription copies
			// leave at once, a cleared one gets them back (fleet_cred_route.go)
			s.BroadcastCreds("cred route")
		}
	default:
		w.Header().Set("Allow", "GET, PUT")
		httpError(w, http.StatusMethodNotAllowed, "GET or PUT")
		return
	}
	s.writeFleetSettings(w)
}

// writeFleetSettings answers a settings call: what is set, and what applies.
func (s *Server) writeFleetSettings(w http.ResponseWriter) {
	settings, err := s.Store.FleetSettings()
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	eff := map[string]any{}
	for k, v := range settings {
		if strings.HasPrefix(k, NodeMaintenancePrefix) {
			eff[k] = parseMaintenance(k[len(NodeMaintenancePrefix):], v)
			continue
		}
		if strings.HasPrefix(k, NodeTrustPrefix) {
			eff[k] = v
			continue
		}
		if strings.HasPrefix(k, PersonBudgetPrefix) {
			if b, err := parsePersonBudget(v); err == nil {
				eff[k] = b
			}
			continue
		}
		if strings.HasPrefix(k, SvcBudgetPrefix) || strings.HasPrefix(k, SvcTenantBudgetPrefix) {
			if b, err := ParseSvcBudget(v); err == nil {
				eff[k] = b
			}
			continue
		}
		if n, err := strconv.Atoi(v); err == nil {
			eff[k] = n
		}
	}
	// A relay credential's hash never leaves the hub (claude-fleet#1974).
	settings = relayRedact(settings)
	for k, v := range settings {
		if strings.HasPrefix(k, NodeRelayPrefix) {
			eff[k] = v
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"settings": settings, "effective": eff, "hub": s.hubSettingsView(settings)})
}

// reapPolicyRE is the shape of a session's reap policy (claude-fleet#1902,
// bin/fleet_reap_policy.py is the grammar): merged[:<dur>] · done[:<dur>] ·
// idle[:<dur>] (T694) · loop-end · at:<ISO time | HH:MM | epoch> · keep. "" = the kind's default.
var reapPolicyRE = regexp.MustCompile(`^(?:(?:merged|done|idle)(?::[1-9][0-9]{0,6}[smhd]?)?|loop-end|keep|at:[0-9][0-9TZ:+-]{0,31})$`)

func reapPolicyOK(p string) bool { return p == "" || reapPolicyRE.MatchString(p) }

// reapDurRE / reapAtRE: what validReapPolicy reads past the shape.
var (
	reapDurRE = regexp.MustCompile(`^([1-9][0-9]{0,6})([smhd]?)$`)
	reapAtRE  = regexp.MustCompile(`^(?:[1-9][0-9]{8,10}|(?:[01]?[0-9]|2[0-3]):[0-5][0-9])$`)
)

// validReapPolicy is worker_reap_policy's check (claude-fleet#2368): the shape
// above, not empty, and fleet_reap_policy.parse's own limits — <dur> up to
// 366d, an `at:` an epoch, HH:MM or ISO-8601 with an offset. The node parses it
// again and is the one that resolves an `at:HH:MM` to its moment.
func validReapPolicy(p string) bool {
	if p == "" || !reapPolicyRE.MatchString(p) {
		return false
	}
	head, arg, hasArg := strings.Cut(p, ":")
	switch head {
	case "keep", "loop-end":
		return !hasArg
	case "merged", "done", "idle":
		if !hasArg {
			return true
		}
		m := reapDurRE.FindStringSubmatch(arg)
		if m == nil {
			return false
		}
		n, _ := strconv.Atoi(m[1])
		unit := map[string]int{"": 1, "s": 1, "m": 60, "h": 3600, "d": 86400}[m[2]]
		return n*unit <= 366*86400
	case "at":
		if reapAtRE.MatchString(arg) {
			return true
		}
		t := strings.ReplaceAll(arg, "z", "Z")
		if strings.HasSuffix(t, "Z") {
			t = strings.TrimSuffix(t, "Z") + "+00:00"
		}
		for _, layout := range []string{"2006-01-02T15:04:05-07:00", "2006-01-02T15:04:05-0700",
			"2006-01-02T15:04-07:00", "2006-01-02T15:04-0700"} {
			if _, e := time.Parse(layout, t); e == nil {
				return true
			}
		}
	}
	return false
}
