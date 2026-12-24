package api

import (
	"errors"
	"net/http"
	"strconv"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// The whole hub, in the admin area (claude-fleet#2515, EPIC #2512 C3). An
// admin's Overview, Sessions and Devices show only their own now (ownView,
// roles.go); what those pages used to show an admin moved here, behind
// adminOnly: All sessions, By person and All devices. Each is the uncut
// implementation the daily route had, mounted where only an admin reaches it.
const (
	// AdminSessionsPath is fleet_sessions, every person's.
	AdminSessionsPath = "/v1/admin/sessions"
	// AdminOverviewPath is the hub by login: tokens, sessions and machines.
	AdminOverviewPath = "/v1/admin/overview"
	// AdminDevicesPath is /v1/fleet/devices, every person's.
	AdminDevicesPath = "/v1/admin/devices"
)

// handleAdminSessions serves GET AdminSessionsPath: fleet_sessions with no
// cut — the answer /v1/fleet/fleet_sessions gave an admin before #2515.
func (s *Server) handleAdminSessions(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET")
		httpError(w, http.StatusMethodNotAllowed, "GET")
		return
	}
	args := map[string]any{}
	if b, err := strconv.ParseBool(r.URL.Query().Get("refresh")); err == nil {
		args["refresh"] = b
	}
	out, err := s.CallFleetTool(r, "fleet_sessions", args)
	writeFleetResult(w, r, out, err)
}

// AdminOverview is AdminOverviewPath's answer. People is one row per person
// (claude-fleet#3228, EPIC #3225 C3): their pool usage, their sessions and the
// (服务节点, 登录) pairs they hold, never a login's row; Pool is every
// subscription in the vault with who is on it right now.
type AdminOverview struct {
	Since  time.Time     `json:"since"`
	Until  time.Time     `json:"until"`
	People []AdminPerson `json:"people"`
	Pool   []AdminSub    `json:"pool"`
	Totals struct {
		Tokens      int64 `json:"tokens"`
		TokensToday int64 `json:"tokens_today"`
		// TokensUnattributed is the part of Tokens no person owns: a row whose
		// (endpoint, login) is no one's account, or two people's. It is in no
		// person's row, and counted here rather than dropped (claude-fleet#3406).
		TokensUnattributed int64 `json:"tokens_unattributed"`
		Sessions           int   `json:"sessions"`
		Running            int   `json:"running"`
		Machines           int   `json:"machines"`
		MachinesOnline     int   `json:"machines_online"`
	} `json:"totals"`
	// Nodes are fleet_sessions' machines, for the lost / maintenance list.
	Nodes []FleetNode `json:"nodes"`
	// Fleet is false on a hub without the fleet module: nothing but zeros
	// (pool usage is the fleet module's).
	Fleet bool `json:"fleet"`
}

// runningStates are the worker states the pages count as running.
var runningStates = map[string]bool{"working": true, "waiting": true, "blocked": true}

// handleAdminOverview serves GET AdminOverviewPath[?since=7d]: every person's
// tokens over the range and today (UTC), their open sessions and logins, and
// the subscription pool with who is on each — the By person page, with the
// hub's totals. The tokens are the transcript scan (usage_events, through
// usage_hourly) filed under a person by endpoint → login → principal
// (claude-fleet#3406), the same rows 我的用量 reads: pool_usage started empty
// and misses whatever no proxy saw, so it is only the budget's.
func (s *Server) handleAdminOverview(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET")
		httpError(w, http.StatusMethodNotAllowed, "GET")
		return
	}
	if s.Store == nil {
		httpError(w, http.StatusNotFound, "no store")
		return
	}
	now := time.Now().UTC()
	start := now.Add(-7 * 24 * time.Hour)
	if v := r.URL.Query().Get("since"); v != "" {
		t, ok := parseWhen(v, now)
		if !ok || !t.Before(now) {
			httpError(w, http.StatusBadRequest, "since: want RFC3339 or a relative duration like 7d")
			return
		}
		start = t
	}
	out := AdminOverview{Since: start, Until: now, People: []AdminPerson{}, Pool: []AdminSub{}, Nodes: []FleetNode{}, Fleet: s.Fleet}
	// Pool usage, passes and logins are the fleet module's tables: a hub
	// without it has no person's number to show.
	if s.Fleet {
		if !s.adminByPerson(w, r, &out, now) {
			return
		}
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, out)
}

// adminByPerson fills out's people, pool and totals; false = it answered an
// error.
func (s *Server) adminByPerson(w http.ResponseWriter, r *http.Request, out *AdminOverview, now time.Time) bool {
	start := out.Since
	day := now.Truncate(24 * time.Hour)
	from := start
	if day.Before(from) {
		from = day
	}
	fail := func(err error) bool {
		credInternal(w, err)
		return false
	}
	usage, err := s.Store.EventUsageSince(nil, from)
	if err != nil {
		return fail(err)
	}
	in := adminPeopleIn{Usage: usage, Since: start, Today: day, Names: map[string]string{}}
	if settings, err := s.Store.FleetSettings(); err == nil {
		in.Budgets = personBudgets(settings)
	}
	ps, err := s.Store.Principals()
	if err != nil {
		return fail(err)
	}
	for _, p := range ps {
		in.Names[p.ID] = p.DisplayName
		if in.Names[p.ID] == "" {
			in.Names[p.ID] = p.Login
		}
	}
	whose, err := s.eventOwners(ps)
	if err != nil {
		return fail(err)
	}
	for i := range usage {
		usage[i].Principal = whose[store.EndpointLogin{EndpointID: usage[i].EndpointID, OSUser: usage[i].Login}]
	}
	creds, err := s.cred().ListSources("")
	if err != nil {
		return fail(err)
	}
	passes, err := s.livePasses(now)
	if err != nil {
		return fail(err)
	}
	in.Subs = passSubs(passes)
	if in.Accounts, err = s.Store.FleetAccounts(""); err != nil {
		return fail(err)
	}

	fs, err := s.FleetSessions(r) // no ownView here: every person's
	if err != nil {
		writeFleetResult(w, r, nil, err)
		return false
	}
	sessions, _ := fs["sessions"].([]FleetSession)
	nodes, _ := fs["nodes"].([]FleetNode)
	for _, fsn := range sessions {
		if fsn.Worker["kind"] == directSessionKind {
			continue // a login's own session outside any window: relayed, not a fleet session
		}
		st, _ := fsn.Worker["state"].(string)
		in.Sessions = append(in.Sessions, adminSession{Host: fsn.MachineName, Login: fsn.OSUser, Running: runningStates[st]})
		out.Totals.Sessions++
		if runningStates[st] {
			out.Totals.Running++
		}
	}
	if nodes != nil {
		out.Nodes = nodes
	}
	out.Totals.Machines = len(out.Nodes)
	for _, n := range out.Nodes {
		if n.Availability == "online" {
			out.Totals.MachinesOnline++
		}
	}
	for _, u := range usage {
		if !u.At.Before(start) {
			out.Totals.Tokens += u.Tokens()
			if u.Principal == "" {
				out.Totals.TokensUnattributed += u.Tokens()
			}
		}
		if !u.At.Before(day) {
			out.Totals.TokensToday += u.Tokens()
		}
	}
	out.People = adminPeople(in)
	out.Pool = adminPool(creds, passes, in.Names, func(c store.Credential) (string, *model.LimitsSnapshot) {
		return c.Account, s.credentialSnapshot(c)
	}, func(c store.Credential) string { return s.credAtLimit(c, now) }, func(c store.Credential) string {
		if !s.cred().On() {
			return ""
		}
		return s.cred().CredentialID(c)
	})
	if err := s.adminOrgFields(out, creds); err != nil {
		return fail(err)
	}
	return true
}

// adminOrgFields fills each person's organization and each subscription's
// pool (task PNWW).
func (s *Server) adminOrgFields(out *AdminOverview, creds []store.Credential) error {
	for i := range out.People {
		org, role, err := s.Store.PersonOrg(out.People[i].Principal)
		if err != nil {
			return err
		}
		out.People[i].Org, out.People[i].OrgRole = org, role
	}
	type key struct{ provider, owner, account string }
	pools := map[key]string{}
	for _, c := range creds {
		pools[key{c.Provider, c.PrincipalID, c.Account}] = store.EffectivePoolID(c)
	}
	seen := map[string]*store.Pool{}
	for i := range out.Pool {
		sub := &out.Pool[i]
		id := pools[key{sub.Provider, sub.Owner, sub.Account}]
		if id == "" {
			continue
		}
		p, ok := seen[id]
		if !ok {
			var err error
			if p, err = s.Store.PoolByID(id); err != nil && !errors.Is(err, store.ErrNoPool) {
				return err
			}
			seen[id] = p
		}
		sub.Pool = id
		if p != nil {
			sub.PoolName, sub.PoolOwner = p.Name, p.OwnerKind
			if p.OwnerID != "" {
				sub.PoolOwner += ":" + p.OwnerID
			}
		}
	}
	return nil
}

// eventOwners is whose each (endpoint, login) is: every person's own cut
// (loginPairsOf → OwnerOf), inverted. One claimed by two people is nobody's
// — never a guess between them; it is counted as unattributed.
func (s *Server) eventOwners(ps []store.Principal) (map[store.EndpointLogin]string, error) {
	out := map[store.EndpointLogin]string{}
	both := map[store.EndpointLogin]bool{}
	for _, p := range ps {
		pairs, err := s.loginPairsOf(p.ID)
		if err != nil {
			return nil, err
		}
		if len(pairs) == 0 {
			continue
		}
		o, err := s.Store.OwnerOf(pairs)
		if err != nil {
			return nil, err
		}
		for _, l := range o.Logins {
			if who, ok := out[l]; ok && who != p.ID {
				both[l] = true
			}
			out[l] = p.ID
		}
	}
	for l := range both {
		delete(out, l)
	}
	return out, nil
}
