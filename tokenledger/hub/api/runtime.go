package api

import (
	"context"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"
)

// Connection secrets, in-flight OAuth and the configuration history share
// a sealed, CAS-protected person document. The public views below are
// explicit allowlists. A connection's generation changes on every rebind.
// Profiles and queued tasks pin it, never a credential.
const runtimePurpose = "agent-runtime-v1"
const runtimePath = "/v1/me/runtime"
const runtimeCallback = runtimePath + "/callback"
const runtimeOpen = runtimePath + "/open/"
const runtimeStats = "/v1/fleet/runtime-demand"

type runtimePreset struct {
	Tier          string   `json:"tier"`
	Registered    bool     `json:"registered,omitempty"`
	SetupRequired bool     `json:"setup_required,omitempty"`
	ID            string   `json:"id"`
	Name          string   `json:"name"`
	Category      string   `json:"category"`
	URL           string   `json:"url"`
	Auth          []string `json:"auth"`
	Docs          string   `json:"docs"`
	ZH            string   `json:"zh"`
	EN            string   `json:"en"`
}

//go:embed runtime_presets.json
var runtimePresetsJSON []byte
var runtimePresets = func() []runtimePreset {
	var p []runtimePreset
	if err := json.Unmarshal(runtimePresetsJSON, &p); err != nil {
		panic(err)
	}
	return p
}()
var runtimeSlug = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,30}$`)
var runtimeRefRE = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,30}@[1-9][0-9]{0,6}$`)

type runtimeConnection struct {
	ID, Generation, Preset, URL, Auth  string
	Secret, Workspace, SpaceName, User string
	AccountName                        string
	Named, TaskFolder                  string // a result-page space's chosen name and «Tokenman 任务» folder (fleet_schedule_artifact_space.go)
	OAuth                              *runtimeOAuth
	Expires                            time.Time
	Tools                              map[string]string // name -> approved schema and description digest
}

type runtimeProfile struct {
	Name         string              `json:"name"`
	Revision     int                 `json:"revision"`
	Agent        string              `json:"agent"`
	Model        string              `json:"model,omitempty"`
	Site         string              `json:"site"`
	Engine       string              `json:"engine"`
	Instructions string              `json:"instructions,omitempty"`
	Tools        map[string][]string `json:"tools"`
	Pins         map[string]string   `json:"pins,omitempty"`
}

func (p runtimeProfile) ref() string { return fmt.Sprintf("%s@%d", p.Name, p.Revision) }

type runtimeDocument struct {
	revision    int64
	Subject     string
	Connections map[string]runtimeConnection
	Profiles    map[string]runtimeProfile
	Pending     map[string]runtimePending
}

func runtimeRand() string {
	var b [32]byte
	if _, e := rand.Read(b[:]); e != nil {
		panic(e)
	}
	return hex.EncodeToString(b[:])
}

func (s *Server) runtimeLoad(pid string) (*runtimeDocument, error) {
	if pid == "" || s.Store == nil {
		return nil, errors.New("sign in as a person")
	}
	rev, sealed, e := s.Store.RuntimeDocument(pid)
	if e != nil {
		return nil, errors.New("runtime storage unavailable")
	}
	d := &runtimeDocument{revision: rev, Connections: map[string]runtimeConnection{}, Profiles: map[string]runtimeProfile{}, Pending: map[string]runtimePending{}}
	if rev > 0 {
		k := s.hubSeal()
		if k == nil || k.OpenPerson(sealed, d, pid, runtimePurpose) != nil {
			return nil, errors.New("runtime settings cannot be opened")
		}
	}
	for id, p := range d.Pending {
		if time.Now().After(p.Until) {
			delete(d.Pending, id)
		}
	}
	return d, nil
}

var runtimeConflict = errors.New("settings changed. Reload and try again")

func (s *Server) runtimeSave(pid string, d *runtimeDocument) error {
	k := s.hubSeal()
	if k == nil {
		return errors.New("runtime encryption is unavailable")
	}
	sealed, e := k.SealPerson(d, pid, runtimePurpose)
	if e != nil || len(sealed) > 2<<20 {
		return errors.New("could not seal runtime settings")
	}
	ok, e := s.Store.SaveRuntimeDocument(pid, d.revision, sealed)
	if e != nil {
		return errors.New("runtime storage unavailable")
	}
	if !ok {
		return runtimeConflict
	}
	d.revision++
	return nil
}

type runtimePending struct {
	Connection                          runtimeConnection
	Until                               time.Time
	State, Verifier, Redirect, Previous string
}

func (d *runtimeDocument) stage(c runtimeConnection) (string, error) {
	if len(d.Pending) >= 12 {
		return "", errors.New("too many pending connections. Wait ten minutes")
	}
	if len(d.Connections) >= 32 && d.Connections[c.ID].ID == "" {
		return "", errors.New("at most 32 connections")
	}
	id := runtimeRand()
	d.Pending[id] = runtimePending{Connection: c, Until: time.Now().Add(10 * time.Minute), Previous: d.Connections[c.ID].Generation}
	return id, nil
}

func runtimeTarget(id, preset, endpoint, auth string) (runtimeConnection, error) {
	c := runtimeConnection{ID: id, Preset: preset, URL: endpoint, Auth: auth, Generation: runtimeRand(), Tools: map[string]string{}}
	if !runtimeSlug.MatchString(id) || id == "constructor" {
		return c, errors.New("use a short lowercase connection ID")
	}
	if id != preset && slices.ContainsFunc(runtimePresets, func(v runtimePreset) bool { return v.ID == id }) {
		return c, errors.New("this ID belongs to another preset")
	}
	if (id == "livepage") != (preset == "livepage") {
		return c, errors.New("livepage is reserved")
	}
	if preset != "" {
		i := slices.IndexFunc(runtimePresets, func(p runtimePreset) bool { return p.ID == preset })
		if i < 0 || !slices.Contains(runtimePresets[i].Auth, auth) || endpoint != "" {
			return c, errors.New("choose an authentication method for the preset. Its URL is fixed")
		}
		c.URL = runtimePresets[i].URL
	} else {
		if !slices.Contains([]string{"none", "bearer", "oauth", "x-api-key"}, auth) {
			return c, errors.New("unsupported authentication")
		}
		u, e := runtimeURL(endpoint)
		if e != nil {
			return c, e
		}
		host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
		if host == "getlivepage.com" || strings.HasSuffix(host, ".getlivepage.com") {
			return c, errors.New("use the built-in LivePage connection")
		}
		if u.RawQuery != "" || u.ForceQuery {
			return c, errors.New("remove query parameters. Enter secrets only in the secure field")
		}
	}
	return c, nil
}

func (d *runtimeDocument) validateProfile(p runtimeProfile) error {
	if !runtimeSlug.MatchString(p.Name) || p.Name == "constructor" || len([]rune(p.Instructions)) > 4000 {
		return errors.New("invalid profile name or instructions")
	}
	if p.Agent != "claude" && p.Agent != "codex" {
		return errors.New("choose claude or codex")
	}
	if !slices.Contains([]string{"global", "cn", "auto"}, p.Site) || !slices.Contains([]string{"auto", "light", "full"}, p.Engine) {
		return errors.New("invalid site or engine")
	}
	if p.Site == "cn" && (p.Agent != "codex" || p.Engine != "light") {
		return errors.New("cn requires Codex light")
	}
	if len(p.Tools) > 8 {
		return errors.New("at most eight connections")
	}
	count := 0
	for id, names := range p.Tools {
		c, ok := d.Connections[id]
		if !ok || c.Generation != p.Pins[id] || len(names) == 0 {
			return errors.New("connection missing or changed. Review the profile")
		}
		if !c.Expires.IsZero() && time.Now().After(c.Expires) && (c.OAuth == nil || c.OAuth.Refresh == "") {
			return errors.New("connection expired. Reconnect in the console")
		}
		seen := map[string]bool{}
		for _, name := range names {
			if c.Tools[name] == "" || seen[name] {
				return errors.New("tool not approved or duplicated")
			}
			seen[name] = true
			count++
		}
	}
	if count > 32 {
		return errors.New("at most 32 tools in a profile")
	}
	return nil
}

func (s *Server) runtimeProfileFor(pid, ref string) (runtimeProfile, *runtimeDocument, error) {
	var p runtimeProfile
	if !runtimeRefRE.MatchString(ref) {
		return p, nil, errors.New("profile must include a version, e.g. daily@1")
	}
	d, e := s.runtimeLoad(pid)
	if e != nil {
		return p, nil, e
	}
	p, ok := d.Profiles[ref]
	if !ok {
		return p, d, errors.New("unknown profile version")
	}
	if _, f := s.checkMCPModel(p.Agent, p.Model); f != nil {
		return p, d, errors.New(f.Message)
	}
	if e = s.runtimeEnabled(p); e != nil {
		return p, d, e
	}
	for id := range p.Tools {
		if !s.runtimeClientReady(d.Connections[id]) {
			return p, d, errors.New("OAuth application unavailable. Review this connection")
		}
	}
	return p, d, d.validateProfile(p)
}

func (s *Server) runtimeProfileSave(pid string, d *runtimeDocument, p runtimeProfile) (any, error) {
	latest := 0
	for _, prev := range d.Profiles {
		if prev.Name == p.Name && prev.Revision > latest {
			latest = prev.Revision
		}
	}
	if p.Revision != latest {
		return nil, runtimeConflict
	}
	if len(d.Profiles) >= 256 {
		return nil, errors.New("profile history is full")
	}
	p.Revision++
	p.Pins = map[string]string{}
	for id := range p.Tools {
		p.Pins[id] = d.Connections[id].Generation
	}
	if p.Agent == "" {
		p.Agent = "codex"
	}
	if p.Engine == "" {
		p.Engine = "auto"
	}
	if p.Site == "" {
		p.Site = "auto"
	}
	if p.Tools == nil {
		p.Tools = map[string][]string{}
	}
	if e := d.validateProfile(p); e != nil {
		return nil, e
	}
	model, f := s.checkMCPModel(p.Agent, p.Model)
	if f != nil {
		return nil, errors.New(f.Message)
	}
	p.Model = model
	d.Profiles[p.ref()] = p
	if e := s.runtimeSave(pid, d); e != nil {
		return nil, e
	}
	return map[string]any{"profile": p.ref(), "revision": p.Revision}, nil
}

// Discovery tiers do not grant access. Even a keyless built-in needs
// informed tool selection before any task can send it data.
func runtimeTier(preset string) string {
	switch preset {
	case "":
		return "custom"
	case "livepage", "exa", "firecrawl":
		return "builtin"
	default:
		return "marketplace"
	}
}

func runtimeConnectionView(c runtimeConnection) map[string]any {
	names := []string{}
	for n := range c.Tools {
		names = append(names, n)
	}
	sort.Strings(names)
	host := ""
	if u, e := url.Parse(c.URL); e == nil {
		host = u.Hostname()
	}
	state := "connected"
	if !c.Expires.IsZero() && time.Now().After(c.Expires) && (c.OAuth == nil || c.OAuth.Refresh == "") {
		state = "expired"
	}
	return map[string]any{"id": c.ID, "preset": c.Preset, "tier": runtimeTier(c.Preset), "host": host, "auth": c.Auth, "tools": names, "workspace": c.SpaceName, "status": state}
}

func (s *Server) runtimeList(pid string, d *runtimeDocument, details bool) map[string]any {
	conns := []map[string]any{}
	for _, c := range d.Connections {
		view := runtimeConnectionView(c)
		if !s.runtimeClientReady(c) {
			view["status"] = "setup_required"
		}
		if details && c.Preset == "" {
			view["endpoint"] = c.URL
		}
		conns = append(conns, view)
	}
	sort.Slice(conns, func(i, j int) bool { return conns[i]["id"].(string) < conns[j]["id"].(string) })
	remote, cloud := s.settingOn(runtimeRemoteKey), s.settingOn(runtimeCloudKey)
	profiles := []map[string]any{}
	for ref, p := range d.Profiles {
		v := map[string]any{"profile": ref, "name": p.Name, "revision": p.Revision, "agent": p.Agent, "model": p.Model, "engine": p.Engine, "site": p.Site, "tools": p.Tools, "ready": d.validateProfile(p) == nil}
		for id := range p.Tools {
			if (id != "livepage" && !remote) || !s.runtimeClientReady(d.Connections[id]) {
				v["ready"] = false
			}
		}
		if details {
			v["instructions"] = p.Instructions
		}
		profiles = append(profiles, v)
	}
	sort.Slice(profiles, func(i, j int) bool {
		if profiles[i]["name"] == profiles[j]["name"] {
			return profiles[i]["revision"].(int) > profiles[j]["revision"].(int)
		}
		return profiles[i]["name"].(string) < profiles[j]["name"].(string)
	})
	out := map[string]any{"connections": conns, "profiles": profiles, "presets": s.runtimePresetViews(), "models": s.mcpModels(), "runner": cloud && s.taskRunnerFor(pid), "remote": remote, "sealed": s.hubSeal() != nil, "livepage_signup": s.runtimePartnerReady() && s.settingOn(runtimeSignupKey), "light": s.runnerEngineFor(pid) == "light", "cn": s.runnerACKOn()}
	if c, ok := d.Connections["livepage"]; details && ok {
		var recent []map[string]any
		if pages, e := s.Store.RecentRuntimePages(pid, runtimePageBinding(c)); e == nil {
			for _, p := range pages {
				v := s.runtimePageReceipt(c, p.RuntimePage)
				v["updated"] = p.Started
				v["ref"] = p.Key
				recent = append(recent, v)
			}
		}
		out["recent"] = recent
	}
	if st, e := s.tmPlanState(pid, time.Now()); e == nil && st.Customer {
		out["tokens_left"] = st.Left
	}
	return out
}

// One owner's schedules are checked on mutation, not every scheduler tick.
// The actual dispatch and each tool call independently recheck the grant.
func (s *Server) runtimeChanged(pid string, d *runtimeDocument) {
	rows, err := s.Store.Schedules(pid)
	if err != nil {
		return
	}
	for _, row := range rows {
		if !row.Spec.Enabled || row.Spec.Deleted || row.Spec.Profile == "" {
			continue
		}
		if p, ok := d.Profiles[row.Spec.Profile]; !ok || d.validateProfile(p) != nil {
			_ = s.Store.ScheduleSynced(row, "pending", "cloud profile needs attention", "{}")
		}
	}
}

func (s *Server) runtimeApprove(ctx context.Context, pid string, d *runtimeDocument, ticket string, tools map[string]string) (any, error) {
	p, ok := d.Pending[ticket]
	c := p.Connection
	if !ok || !time.Now().Before(p.Until) || p.State != "" || len(tools) == 0 || len(tools) > 64 {
		return nil, errors.New("select up to 64 tools from a current connection test")
	}
	old := d.Connections[c.ID]
	if old.Generation != p.Previous || (old.Generation == "" && len(d.Connections) >= 32) {
		return nil, runtimeConflict
	}
	for name, digest := range tools {
		if digest == "" || c.Tools[name] != digest {
			return nil, errors.New("unrecognized tool. Test again")
		}
	}
	c.Tools = tools
	d.Connections[c.ID] = c
	if c.ID == "livepage" {
		d.livePageProfile(c)
	}
	delete(d.Pending, ticket)
	if e := s.runtimeSave(pid, d); e != nil {
		return nil, e
	}
	if old.Generation != "" {
		s.runtimeChanged(pid, d)
	}
	if old.Auth == "tokenman" && old.Secret != c.Secret {
		s.runtimeRevokePartner(ctx, old)
	}
	return runtimeConnectionView(c), nil
}

func (s *Server) runtimeStageTools(ctx context.Context, pid string, d *runtimeDocument, id string) (any, error) {
	p, ok := d.Pending[id]
	if !ok || p.State != "" {
		return nil, errors.New("complete authorization first")
	}
	c := p.Connection
	tools, e := s.runtimeDiscover(ctx, c)
	if e != nil {
		return nil, e
	}
	c.Tools = map[string]string{}
	for _, v := range tools {
		c.Tools[v.Name] = v.Digest
	}
	p.Connection = c
	d.Pending[id] = p
	if e = s.runtimeSave(pid, d); e != nil {
		return nil, e
	}
	view := runtimeConnectionView(c)
	if c.ID == "livepage" && c.Auth == "oauth" {
		view["account"] = c.AccountName
		view["workspace_id"] = c.Workspace
	}
	view["status"] = "review"
	view["catalog"] = tools
	view["ticket"] = id
	return view, nil
}

func runtimeValidateSecret(auth, secret string) error {
	if auth == "bearer" || auth == "x-api-key" {
		if secret == "" || len(secret) > 8192 || strings.IndexFunc(secret, func(r rune) bool { return r <= 32 || r >= 127 }) != -1 {
			return errors.New("enter a valid key in the secure field")
		}
	} else if secret != "" {
		return errors.New("unexpected secret")
	}
	return nil
}
