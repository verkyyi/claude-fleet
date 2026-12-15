package api

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// People and their logins on every machine (claude-fleet#1411).
//
// A person signs in with GitHub; gh:<their GitHub ID> is their principal. The hub mints ONE login name for them and keeps, per
// machine, whether that login exists there. Opening it is not the hub's to do
// — the hub cannot reach a machine — so it is an op sent down the machine's
// control channel to its admin agent: the operator's own login there, which
// already has password-less sudo, running claude-fleet's own onboarding
// script with arguments the node fixes itself.
//
// Two rails keep "only see your own" true at the hub: every view of the fleet
// a signed-in person gets is filtered through FleetScope, and only the
// operator (a shared viewer token, or an admin — never a user's session) can
// assign, adopt or remove.

// principalKey carries the person behind a signed-in request.
type principalKey struct{}

// principalOf names the person behind r, or "" when the request did not come
// through a sign-in (the shared viewer token — the operator's door, which
// sees every node as it always has).
func principalOf(ctx context.Context) string {
	p, _ := ctx.Value(principalKey{}).(string)
	return p
}

// FleetScope is the hub-side half of "only see your own" for every fleet view
// (the roster here, C2's fleet and session lists): nil means the caller sees
// everything; otherwise only the (machine, login) pairs it returns true for.
// A person sees exactly their ACTIVE logins — a pending or failed one has no
// fleet to show, and a login merely sharing their name on a machine the hub
// never assigned them is not theirs.
func (s *Server) FleetScope(r *http.Request) (func(hostname, osUser string) bool, error) {
	pid := principalOf(r.Context())
	// An admin (claude-fleet#1984) sees the whole fleet, as the operator's
	// shared doors always have — but on a daily page's route only their own
	// (ownView, claude-fleet#2515).
	if pid == "" || (roleOf(r.Context()) == roleAdmin && !isOwnView(r.Context())) {
		return nil, nil
	}
	return s.ownScope(pid)
}

// ownScope is pid's own (machine, login) pairs, whatever their role: the cut
// FleetScope makes for a user, and every "mine" view makes for an admin too
// (我的额度, claude-fleet#2517).
func (s *Server) ownScope(pid string) (func(hostname, osUser string) bool, error) {
	accts, err := s.Store.FleetAccounts(pid)
	if err != nil {
		return nil, err
	}
	mine := map[[2]string]bool{}
	for _, a := range accts {
		if a.State == store.AccountActive {
			mine[[2]string{a.Hostname, a.Login}] = true
		}
	}
	// A GitHub user's mapped machine login (claude-fleet#1985) is theirs only
	// where the hub recorded it as theirs — adopted on the machines whose
	// agent runs as it (adoptMappedLogins). The name alone matched the same
	// login on every machine, so `ubuntu` on one box saw `ubuntu` on every
	// other (claude-fleet#2514).
	return func(hostname, osUser string) bool {
		return mine[[2]string{hostname, osUser}]
	}, nil
}

func (s *Server) isFleetAdmin(osUser string) bool {
	if osUser == "" {
		return false
	}
	for _, a := range s.FleetAdmins {
		if a == osUser {
			return true
		}
	}
	return false
}

// onPrincipalSignIn records a person at their GitHub sign-in and gives them
// their logins. Never in the way of the sign-in: a failure here is logged,
// and the person is still let in.
//
// Three cases, in this order (claude-fleet#1458):
//
//   - mapped (user.<id>.machine_login, claude-fleet#1986): the person is
//     recorded under THAT login — a login already on the machines, never
//     minted — and it is adopted wherever the roster shows an agent running
//     as it. A login the hub still has under an identity from before GitHub
//     sign-in (an enterprise-WeChat id) is moved to the person first
//     (takeOverLegacyLogin, claude-fleet#2094). No op is ever sent.
//   - auto-assign (fleet.auto_assign, claude-fleet#1411): a login is minted and
//     queued for creation on those machines, as before.
//   - neither: nothing. Not even a principal row — a row mints a login name,
//     and AdoptPrincipal refuses to change one later, so a row for a person
//     the operator has not placed would be exactly the trap the map exists
//     to close. The operator's `adopt` on /v1/fleet/accounts records them
//     when there is somewhere to record them on.
func (s *Server) onPrincipalSignIn(principal, displayName string) {
	s.placePrincipal(principal, displayName, principal)
	if s.Fleet {
		if err := s.Store.NamePrincipal(principal, displayName); err != nil {
			log.Printf("fleet: sign-in of %s: record name %q: %v", principal, displayName, err)
		}
	}
}

// placePrincipal is onPrincipalSignIn with the actor the audit names (the
// person at their sign-in, the operator mapping them). It returns the login
// it moved off an old identity (claude-fleet#2094), nil when none moved.
func (s *Server) placePrincipal(principal, displayName, actor string) *store.RekeyResult {
	return s.placePrincipalRuntime(principal, displayName, actor, false)
}

// A saved schedule is an explicit request for a personal runtime. Full members
// use the existing account/spare provisioner even when sign-in auto-assign is off.
// Trial claims and existing logins keep their original gates.
func (s *Server) placePrincipalRuntime(principal, displayName, actor string, scheduled bool) *store.RekeyResult {
	if !s.Fleet {
		return nil
	}
	if s.taskRunnerOnly(principal) {
		// fleet.task_runner=all (P2): a person the runner holds gets no
		// login or pod — their tasks run on the shared runner over MCP.
		return nil
	}
	now := time.Now()
	if login, ok := s.mappedLoginFor(principal); ok {
		moved, err := s.takeOverLegacyLogin(principal, login, displayName, actor, now, false)
		if err != nil {
			log.Printf("fleet: sign-in of %s: mapped to login %s but %v", principal, login, err)
			return nil
		}
		if _, err := s.Store.AdoptPrincipal(principal, login, displayName, now); err != nil {
			// The usual cause: a row minted for this person before the map
			// named them. The operator `forget`s it; nothing is guessed.
			log.Printf("fleet: sign-in of %s: mapped to login %s but %v", principal, login, err)
			return moved
		}
		s.adoptMappedLogins(now)
		return moved
	}
	if s.autoAssignOffFor(principal) {
		// fleet.auto_assign.<principal>=off: nothing opens for them by
		// itself — their machines are their own (a person moved hubs with
		// their Macs, `ccquota db move-principals`).
		return nil
	}
	if s.trialPerson(principal) {
		// Came in through the trial (claude-fleet#3590): placed only by
		// its claim, in line order, and only into a ready spare.
		return nil
	}
	if s.placesOne() && s.holdsLogin(principal) {
		// least-busy opens ONE login (claude-fleet T789): every sign-in
		// picked the least busy machine again and opened another there.
		return nil
	}
	hosts := s.autoAssign()
	if len(hosts) == 0 && (s.invitedPrincipal(principal) || scheduled && s.scheduleMember(principal)) {
		// Came in on an invite (claude-fleet#2261): their login is opened
		// whatever fleet.auto_assign says — on the least-busy machine when
		// the setting names none.
		if h := s.leastBusyMachine(now); h != "" {
			hosts = []string{h}
		}
	}
	if len(hosts) == 0 {
		return nil
	}
	// A ready spare on a machine where they have no login yet is theirs now
	// (claude-fleet#2263; a person already recorded too, claude-fleet#3501);
	// a machine with none ready opens their own name.
	for _, claimed := range s.claimSpares(principal, displayName, actor, hosts, now) {
		hosts = dropHost(hosts, claimed)
	}
	if len(hosts) == 0 {
		return nil
	}
	p, err := s.Store.EnsurePrincipalAs(principal, displayName, s.preferredLogin(principal, displayName),
		control.MaxLoginLen, control.ValidLogin, now)
	if err != nil {
		log.Printf("fleet: record principal %q: %v", principal, err)
		return nil
	}
	queued := false
	for _, host := range hosts {
		if s.isCluster(host) {
			// A pod of their own: the pool had none ready (claude-fleet#3553).
			s.placeOnCluster(p, host, now)
			continue
		}
		if err := s.creatableLogin(p, host); err != nil {
			log.Printf("fleet: queue %s on %s: %v", p.Login, host, err)
			continue
		}
		created, err := s.Store.RequestAccount(p, host, false, now)
		if err != nil {
			log.Printf("fleet: queue %s on %s: %v", p.Login, host, err)
			continue
		}
		if created {
			log.Printf("fleet: first sign-in of %s: queued login %s on %s", principal, p.Login, host)
			queued = true
		}
	}
	if queued {
		go s.dispatchAccounts()
	}
	return nil
}

// reservedLogins are names a machine already has for itself: a GitHub
// username that spells one is never the login opened for a person
// (claude-fleet#2069) — the create would meet the system's own account.
var reservedLogins = map[string]bool{
	"root": true, "admin": true, "administrator": true, "daemon": true, "nobody": true,
	"guest": true, "shared": true, "system": true, "staff": true, "wheel": true,
	"operator": true, "support": true, "fleet": true, "claude": true, "sudo": true,
	"bin": true, "sys": true, "sync": true, "games": true, "mail": true, "www": true,
	"ftp": true, "sshd": true, "git": true, "user": true, "test": true,
}

// preferredLogin is the login a GitHub person's first auto-assigned account
// is opened under (claude-fleet#2069): their GitHub username, lowercased —
// the name they already answer to — when it is a login a node makes
// (control.ValidLogin), not a system name, and no machine or person already
// has it: an OS login on the roster, an admin login, or a name the operator
// mapped to someone. "" otherwise, and the hub mints gh<id> as before (a
// username another principal already holds falls back there too, in the
// store). Only a GitHub principal: any other id has no username to borrow.
func (s *Server) preferredLogin(principal, displayName string) string {
	if !isPerson(principal) {
		return ""
	}
	name := displayName
	if l := s.personLogin(principal); l != "" {
		name = l
	}
	name = strings.ToLower(strings.TrimSpace(name))
	if len(name) > control.MaxLoginLen || !control.ValidLogin(name) || reservedLogins[name] {
		return ""
	}
	if hasString(s.FleetAdmins, name) {
		return ""
	}
	for _, l := range s.principalLogins() {
		if strings.EqualFold(l, name) {
			return ""
		}
	}
	if nodes, err := s.Store.Nodes(); err == nil {
		for _, n := range nodes {
			if strings.EqualFold(n.OSUser, name) {
				return ""
			}
		}
	}
	return name
}

// leastBusyMachine is fleet.auto_assign=least-busy's pick
// (claude-fleet#2069): among the machines the roster hears right now —
// online (not 维护中, not lost), not only-coordinating, not a person's own
// computer, not one person's pod, with a connected admin node to open the login
// and a session count it can read, and — a machine's own node program
// opening it (a Linux machine) — one the relay trusts, since its create ends
// by fetching the login's relay credential (claude-fleet#3294) — and one where
// a new login could run at all: newLoginCompute, placement's own rule, so an
// egress region the providers do not serve is never picked
// (claude-fleet#3312), judged as a NEW login's egress (directProbe,
// claude-fleet#3426) — first one with room for the newcomer's sessions
// (placement's CPU gate, and its logins not all holding new sessions —
// claude-fleet#3426), then the one that can finish the opening first: a
// ready spare, then an opener whose link has
// stayed up openerSettle, then a machine that has opened a login before, then
// one whose last create did not fail. Then a machine whose fleets already host
// a repo (a newcomer's first session opens in one), then placement's own
// score (loadScore: the tighter of CPU and memory room, so a loaded 4-core
// machine never wins over an idle Mac), then the fewest sessions, then the
// name. "" when none is fit. A machine skip names is never picked (a drill's
// own computer).
func (s *Server) leastBusyMachine(now time.Time, skip ...string) string {
	host, _ := s.pickMachine(now, false, skip)
	return host
}

// trialMachine is leastBusyMachine among the machines holding a ready spare
// only (claude-fleet#4259): a trial is only ever a spare, so a machine with
// room and none ready — one whose failed spare stops its refill — would hold
// the trial in line for good. noSpare: "" because every fit machine lacks a
// ready spare (not because none is fit).
func (s *Server) trialMachine(now time.Time, skip ...string) (host string, noSpare bool) {
	return s.pickMachine(now, true, skip)
}

func (s *Server) pickMachine(now time.Time, spareOnly bool, skip []string) (string, bool) {
	snap, err := s.Nodes(now)
	if err != nil {
		log.Printf("fleet: least-busy: roster: %v", err)
		return "", false
	}
	admin := adminNodesOnline(snap)
	settings, err := s.trustSettings(now)
	if err != nil {
		log.Printf("fleet: least-busy: trust: %v", err)
		settings = map[string]string{}
	}
	type cand struct {
		m                                        MachineView
		room, settled, opened, lastFailed, spare bool
		score                                    float64
	}
	spare := s.spareReadyHosts()
	var fit []cand
	spareless := false
	for _, m := range snap.Machines {
		if m.Status != "online" || m.ComputeOff || m.Personal ||
			m.Sessions == nil || !admin[strings.ToLower(m.Hostname)] || hasFold(skip, m.Hostname) {
			continue
		}
		// One person's pod is theirs alone (claude-fleet T789): its node
		// program refuses any other login (exit 3), so a newcomer placed there
		// never gets a home — u-drillcn4150 took two that way.
		if isUserPodName(m.Hostname) {
			continue
		}
		// A mainland (cn) cluster or its pods (task J7BN): only the
		// operator's assign naming it places someone there.
		if s.cnHost(settings, m.Hostname) {
			continue
		}
		if cv := newLoginCompute(snap, m.Hostname, settings, now); cv.Off {
			log.Printf("fleet: least-busy: %s skipped: a login opened there could not run — %s", m.Hostname, cv.Why)
			continue
		}
		c := cand{m: m, spare: spare[strings.ToLower(m.Hostname)] > 0, settled: true}
		if since, machine, ok := s.nodes.openerInfo(m.Hostname); ok {
			if machine && !s.machineTrusted(strings.ToLower(firstLabel(m.Hostname)), settings) {
				log.Printf("fleet: least-busy: %s skipped: its node program opens logins, and the relay does not trust it", m.Hostname)
				continue
			}
			c.settled = now.Sub(since) >= openerSettle
		}
		if c.opened, c.lastFailed, err = s.Store.HostOpenRecord(m.Hostname); err != nil {
			log.Printf("fleet: least-busy: %s: %v", m.Hostname, err)
		}
		var perCore *float64
		if m.NCPU > 0 {
			v := m.Load1 / float64(m.NCPU)
			perCore = &v
		}
		// Placement's own CPU gate and its admission verdict rank first
		// (claude-fleet#3426): C9's 27th drill opened the newcomer on
		// linux-a at load 39 on 4 cores over mac-d at 2.4 on 10 with
		// admit=true, the tiers above the score having decided it.
		excluded, eq := cpuVerdict(m.CPUBusy, m.MaxCPUBusy, perCore)
		c.room = excluded == "" && hostAdmits(snap, m.Hostname)
		c.score = loadScore(eq, m.MemFree, m.MemTotal)
		if spareOnly && !c.spare {
			spareless = true
			continue
		}
		fit = append(fit, c)
	}
	if len(fit) == 0 {
		return "", spareless
	}
	sort.SliceStable(fit, func(a, b int) bool {
		fa, fb := fit[a], fit[b]
		// A machine that can take the newcomer's sessions at all first: under
		// placement's CPU ceiling and not holding new sessions.
		if fa.room != fb.room {
			return fa.room
		}
		// A ready spare first (claude-fleet#2263): the newcomer is in at once.
		if fa.spare != fb.spare {
			return fa.spare
		}
		if fa.settled != fb.settled {
			return fa.settled
		}
		if fa.opened != fb.opened {
			return fa.opened
		}
		if fa.lastFailed != fb.lastFailed {
			return fb.lastFailed
		}
		if ra, rb := len(fa.m.Repos) > 0, len(fb.m.Repos) > 0; ra != rb {
			return ra
		}
		if fa.score != fb.score {
			return fa.score > fb.score
		}
		if *fa.m.Sessions != *fb.m.Sessions {
			return *fa.m.Sessions < *fb.m.Sessions
		}
		return fa.m.Hostname < fb.m.Hostname
	})
	return fit[0].m.Hostname, false
}

// hostAdmits is false when the machine's logins that state an admission
// verdict (claude-fleet#1836) all say they are holding new sessions; a
// machine whose logins say nothing admits, as placement reads it.
func hostAdmits(snap NodesSnapshot, host string) bool {
	said, yes := false, false
	for _, n := range snap.Nodes {
		if n.Admit == nil || n.Status == "lost" || !strings.EqualFold(n.Hostname, host) {
			continue
		}
		said = true
		yes = yes || *n.Admit
	}
	return !said || yes
}

// openerSettle is how long a machine's login opener must have stayed
// connected before a create prefers it (claude-fleet#3294): a node program
// that restarted a minute ago — four times in 13 minutes in C9's 23rd drill —
// is not where a newcomer's first minute should go while a steady one can.
const openerSettle = 10 * time.Minute

// adminNodesOnline is every machine (lower-cased) with an admin node the
// roster hears right now that can open a login there — one that hands the
// login its join code (LoginJoin, claude-fleet#3032). A machine with none
// cannot open one (claude-fleet#2997: the sweep had booted the admin login's
// own agent out on both machines, and the newcomer heard only 「No fleet」;
// #3032: the only admin left was an old agent restored from the attic, and
// the login it opened never came up).
func adminNodesOnline(snap NodesSnapshot) map[string]bool {
	admin := map[string]bool{}
	for _, n := range snap.Nodes {
		if n.LoginJoin && n.Connected && n.Status == "online" {
			admin[strings.ToLower(n.Hostname)] = true
		}
	}
	return admin
}

// noLoginOpener is the newcomer's word when no machine can open a login:
// none has an admin node online (claude-fleet#2997).
const noLoginOpener = "没有能开号的机器：没有一台机器的管理员节点在线"

// noLoginOpenerWhy is noLoginOpener, or — when admin nodes are online but
// every one is too old to hand a login its join code — which ones, so the
// admin knows what to update (claude-fleet#3032).
func noLoginOpenerWhy(snap NodesSnapshot) string {
	var stale []string
	for _, n := range snap.Nodes {
		if n.Admin && !n.LoginJoin && n.Connected && n.Status == "online" {
			v := n.AgentVersion
			if v == "" {
				v = "unknown"
			}
			stale = append(stale, n.OSUser+"@"+n.Hostname+" (ccquota "+v+")")
		}
	}
	if len(stale) == 0 {
		return noLoginOpener
	}
	sort.Strings(stale)
	return noLoginOpener + "（管理员节点太旧，开的登录拿不到加入码：" + strings.Join(stale, "、") + " —— 把它的 ccquota 换成发布版）"
}

func hasFold(list []string, v string) bool {
	for _, x := range list {
		if strings.EqualFold(x, v) {
			return true
		}
	}
	return false
}

// takeOverLegacyLogin moves login to the GitHub person principal when the
// hub has it recorded under an identity from before GitHub sign-in — an
// enterprise-WeChat id like CaoJian (claude-fleet#2094). Record-only: the old
// principal row and everything naming it is re-keyed in one transaction
// (store.RekeyPrincipal), no op is sent. Idempotent: nothing to move ⇒ nil,
// nil. Refuses — the login stays where it is — when it is another GitHub
// person's (errLoginHeld names them) or principal already has a login of its
// own. remap is the operator mapping principal to login right now
// (handOverLegacyMap, claude-fleet#2108): an old map entry naming the old
// identity gives way, and the re-key drops it.
func (s *Server) takeOverLegacyLogin(principal, login, displayName, actor string, now time.Time, remap bool) (*store.RekeyResult, error) {
	if !isPerson(principal) {
		return nil, nil
	}
	owner, err := s.Store.PrincipalByLogin(login)
	if errors.Is(err, store.ErrNoPrincipal) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if strings.EqualFold(owner.ID, principal) {
		return nil, nil
	}
	if isPerson(owner.ID) {
		return nil, &errLoginHeld{login: login, word: personWord(owner.ID), owner: s.personName(owner.ID)}
	}
	if l, ok := s.principalLogins()[strings.ToLower(owner.ID)]; ok && l == login && !remap {
		// The operator still maps the old identity to it: their word stands
		// until they clear it.
		return nil, fmt.Errorf("login %s is still mapped to %s (%s) — clear that first",
			login, owner.ID, machineLoginSettingKey(strings.ToLower(owner.ID)))
	}
	res, err := s.rekeyPrincipal(owner.ID, principal, displayName, actor, now)
	if err != nil {
		return nil, err
	}
	log.Printf("fleet: moved login %s (%s) from the old identity %s to %s (by %s)",
		login, strings.Join(res.Hosts, ","), res.From, principal, actor)
	return res, nil
}

// errLoginHeld: the mapped login is another GitHub person's on the hub.
type errLoginHeld struct{ login, word, owner string }

func (e *errLoginHeld) Error() string {
	return fmt.Sprintf("login %s belongs to another %s, %s", e.login, e.word, e.owner)
}

// personName is how a principal reads to a person: a person's name on the
// list and id, else the id.
func (s *Server) personName(pid string) string {
	if l := s.personLogin(pid); l != "" {
		return l + " (" + pid + ")"
	}
	if s.Store != nil {
		if p, err := s.Store.Principal(pid); err == nil && p.DisplayName != "" && !strings.EqualFold(p.DisplayName, pid) {
			return p.DisplayName + " (" + pid + ")"
		}
	}
	return pid
}

// ensurePerson is onPrincipalSignIn for a request that arrived on a session
// cookie minted earlier (claude-fleet#1472). The GitHub callback runs the placement once,
// at the sign-in — but the cookie lives on, and a person
// whose row was not there at that moment (the operator mapped them after
// they had signed in; their first visit predates the map) reached
// /fleet/login, /connect and the certificate with no principal and was told
// to ask the operator. So the doors that need the row run the same placement
// first. It is idempotent (an adopted row is left alone, an existing login is
// never renamed), a failure is logged and never in the way, and for the
// operator's doors — no person — it does nothing. Returns the principal.
func (s *Server) ensurePerson(r *http.Request) string {
	pid := principalOf(r.Context())
	if pid == "" {
		return ""
	}
	var name string
	if sess := sessionOf(r.Context()); sess != nil {
		name = sess.Name // the GitHub username, kept on the request by the gate
	}
	s.onPrincipalSignIn(pid, name)
	return pid
}

// mappedLoginFor is the machine login on record for principal: a GitHub
// person's hub_users row, else user.<id>.machine_login (claude-fleet#1986).
//
// The comparison folds case (claude-fleet#1472): the operator types the map
// by hand, and two spellings of one principal are one person here. The map
// is a handful of entries; a scan is fine.
func (s *Server) mappedLoginFor(principal string) (string, bool) {
	if u, err := s.personRow(principal); err == nil && u != nil && u.MachineLogin != "" {
		return u.MachineLogin, true
	}
	for pid, login := range s.principalLogins() {
		if strings.EqualFold(pid, principal) {
			return login, true
		}
	}
	return "", false
}

// mappedLogin reports whether login is anyone's on record.
func (s *Server) mappedLogin(login string) bool {
	if login == "" {
		return false
	}
	return s.machineLoginOwner(login) != ""
}

// adoptMappedLogins records, for every mapped person the hub already knows,
// their login as ACTIVE on each roster machine where an agent runs as that
// login. The roster is the evidence: an agent connecting as `dave` on
// `mac-c` proves the login exists there, and the operator's map says whose
// it is. Nothing runs on a node. Called at a mapped sign-in and at every
// node hello (a machine that joins after the person signed in), so the two
// orders converge on the same rows. A row whose op is in flight, or that is
// already active, is left alone.
//
// It walks the people the hub knows and asks the map about each — not the
// other way round — so the row keeps its own spelling of the principal
// and the map may spell it any way (claude-fleet#1472). A mapped person with
// no row yet has not signed in; nothing to adopt for them until they do.
func (s *Server) adoptMappedLogins(now time.Time) {
	if !s.Fleet {
		return
	}
	nodes, err := s.Store.Nodes()
	if err != nil {
		log.Printf("fleet: adopt mapped logins: roster: %v", err)
		return
	}
	people, err := s.Store.Principals()
	if err != nil {
		log.Printf("fleet: adopt mapped logins: principals: %v", err)
		return
	}
	// Each node as the hub holds it (task MPCX): the machine and login it is
	// routed to by, and — for a device road's endpoint — whose device it is.
	// A report naming another machine or login adopts nothing there, and a
	// device adopts a login only for its own person.
	type heldNode struct {
		host, user   string
		devicePeople []string
		byDevice     bool
	}
	held := make([]heldNode, 0, len(nodes))
	for _, n := range nodes {
		ep, err := s.Store.EndpointByID(n.EndpointID)
		if err != nil || ep.RetiredAt != nil {
			continue
		}
		h := heldNode{}
		h.host, h.user = s.routeSelf(ep, s.nodeSelfFrom(ep, n.Hostname, n.OSUser))
		h.devicePeople, h.byDevice = s.deviceEnrolled(ep.ID)
		held = append(held, h)
	}
	for i := range people {
		p := &people[i]
		login, ok := s.mappedLoginFor(p.ID)
		if !ok || p.Login != login {
			continue // not mapped, or a pre-map row; sign-in already logged it
		}
		seen := map[string]bool{}
		for _, n := range held {
			if n.user != login || n.host == "" || seen[n.host] {
				continue
			}
			if n.byDevice && !hasFold(n.devicePeople, p.ID) {
				continue
			}
			seen[n.host] = true
			adopted, err := s.Store.AdoptAccountIfOpen(p, n.host, now)
			if err != nil {
				log.Printf("fleet: adopt %s on %s for %s: %v", login, n.host, p.ID, err)
			} else if adopted {
				log.Printf("fleet: adopted login %s on %s for %s (agent runs as it)", login, n.host, p.ID)
			}
		}
	}
}

// fullNameFor is the display name sysadminctl gets: the person's name when the
// hub knows one the node will accept, else their principal, else the login.
func fullNameFor(p *store.Principal) string {
	for _, n := range []string{p.DisplayName, p.ID} {
		if control.ValidFullName(n) {
			return n
		}
	}
	return p.Login
}

// dispatchAccounts sends every queued account op whose machine has an admin
// node connected. Each op is recorded as sent BEFORE it is written to the
// link; one that provably never left goes back in the queue, one whose write
// failed half-way is unknown and waits for the operator or the node's answer.
func (s *Server) dispatchAccounts() {
	if !s.Fleet {
		return
	}
	s.accountsMu.Lock()
	defer s.accountsMu.Unlock()
	s.reaskAccounts(time.Now())
	rows, err := s.Store.FleetAccountsInState(store.AccountPending, store.AccountRemovePending, store.AccountResetPending)
	if err != nil {
		log.Printf("fleet: read queued account ops: %v", err)
		return
	}
	for _, a := range rows {
		// A remove (or reset) of the login on a pod the hub made is the
		// pod's destroy, through its cluster (claude-fleet#3553).
		if a.State == store.AccountRemovePending || a.State == store.AccountResetPending {
			if p := s.clusterPodOf(a.Hostname); p != nil {
				s.sendClusterDestroy(a, p, time.Now())
				continue
			}
		}
		// A create goes only to an admin that hands the login its join code
		// (claude-fleet#3032); a remove to any admin of the machine; a reset
		// to one that can recycle (claude-fleet#3504).
		var epID string
		var ok bool
		from, to := a.State, store.AccountCreating
		switch a.State {
		case store.AccountRemovePending:
			epID, ok = s.nodes.adminFor(a.Hostname)
			to = store.AccountRemoving
		case store.AccountResetPending:
			epID, ok = s.nodes.recyclerFor(a.Hostname)
			to = store.AccountResetting
			if !ok {
				// The admin there now cannot recycle (an older node, or
				// one whose logins are not separated): close it the old way.
				if _, has := s.nodes.adminFor(a.Hostname); has {
					if moved, err := s.Store.ResetToRemove(a.PrincipalID, a.Hostname,
						"this machine's admin cannot recycle a login: removed instead", time.Now()); err == nil && moved {
						log.Printf("fleet: reset %s on %s: no recycler there — removing it instead", a.Login, a.Hostname)
					}
				}
				continue
			}
		default:
			epID, ok = s.nodes.openerFor(a.Hostname)
		}
		if !ok {
			continue
		}
		if a.State == store.AccountResetPending {
			// The person's hub-side pieces go before the wash starts: the
			// reset re-joins the login with a fresh code, and nothing of
			// theirs may stand beside the spare's new node. A wash that keeps
			// the login's root-held node token (claude-fleet#4195) keeps it
			// enrolled: only the person's passes, leases and link go now.
			keep := ""
			if s.nodes.recyclerKeeps(epID) {
				keep = recycleKeepAll
			}
			s.recycleClearAs(a, time.Now(), keep)
		}
		op, err := s.accountOpFor(a, map[string]string{store.AccountRemovePending: control.AccountRemove,
			store.AccountResetPending: control.AccountReset}[a.State])
		if err != nil {
			continue
		}
		now := time.Now()
		msg, err := s.accountMessage(op, control.NewOpID(), epID, a.Hostname, now)
		if err != nil {
			continue
		}
		sent, err := s.Store.MarkAccountSent(a.PrincipalID, a.Hostname, from, to, msg.OpID, epID, now)
		if err != nil || !sent {
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		err = s.SendNodeWrite(ctx, epID, msg)
		cancel()
		switch {
		case err == nil:
			log.Printf("fleet: sent %s %s to %s (op %s)", op.Op, a.Login, a.Hostname, msg.OpID)
		case errors.Is(err, ErrNodeOffline), errors.Is(err, control.ErrIncompatible):
			_ = s.Store.RevertAccountSent(msg.OpID, from, "not sent: "+err.Error(), time.Now())
		default:
			_, _ = s.Store.FinishAccountOp(msg.OpID, epID, store.AccountUnknown, "send failed: "+err.Error(), time.Now())
		}
	}
}

// accountOpFor is the op a row sends: kind (control.AccountRemove or
// AccountReset — a reset with a fresh join code the washed login re-joins
// with, claude-fleet#3504), else ("") its create (with a fresh join code).
func (s *Server) accountOpFor(a store.FleetAccount, kind string) (control.AccountOp, error) {
	op := control.AccountOp{Op: control.AccountCreate, Login: a.Login}
	if kind == control.AccountRemove || kind == control.AccountReset {
		op.Op = kind
		if kind == control.AccountReset {
			op.JoinCode = s.loginJoinCode(a, time.Now())
		}
		return op, nil
	}
	p, err := s.Store.Principal(a.PrincipalID)
	if err != nil {
		log.Printf("fleet: principal %q for %s: %v", a.PrincipalID, a.Hostname, err)
		return op, err
	}
	op.FullName = fullNameFor(p)
	if !control.ValidLogin(a.Login) {
		op.Existing = s.loginHeldElsewhere(a.PrincipalID, a.Login, a.Hostname)
	}
	op.JoinCode = s.loginJoinCode(a, time.Now())
	return op, nil
}

// An op whose link dropped before the node answered is unknown — and the
// node may still know (claude-fleet#2918: the machine's agent was restarted by
// the very create it ran). The hub asks it again: the same op under the same
// op_id, at most once per accountReaskEvery, only on the link it was sent on.
// A node that ran it answers from its book without running it twice (one that
// never got it runs it now); one silent past accountUnknownGiveUp is failed,
// saying why, so nobody waits on it for good.
const (
	accountReaskEvery    = 5 * time.Minute
	accountUnknownGiveUp = 30 * time.Minute
)

// accountGiveUpMark is in the detail of an op reaskAccounts gave up on: the
// link dropped and the node never answered — interrupted, not refused.
const accountGiveUpMark = "after the link dropped"

// reaskAccounts runs under accountsMu.
func (s *Server) reaskAccounts(now time.Time) {
	rows, err := s.Store.FleetAccountsInState(store.AccountUnknown)
	if err != nil {
		log.Printf("fleet: read unknown account ops: %v", err)
		return
	}
	if s.accountAsked == nil {
		s.accountAsked = map[string]time.Time{}
	}
	live := map[string]bool{}
	for _, a := range rows {
		if a.OpID == "" || a.EndpointID == "" {
			continue
		}
		if now.Sub(a.UpdatedAt) > accountUnknownGiveUp {
			detail := fmt.Sprintf("no answer from %s in %d min %s (%s): check the login there, then retry or remove it",
				a.Hostname, int(accountUnknownGiveUp.Minutes()), accountGiveUpMark, a.Detail)
			if ok, err := s.Store.FinishAccountOp(a.OpID, a.EndpointID, store.AccountFailed, truncate(detail, 4000), now); err == nil && ok {
				log.Printf("fleet: %s %s on %s (op %s): unknown past %s, failed", a.Op, a.Login, a.Hostname, a.OpID, accountUnknownGiveUp)
			}
			continue
		}
		live[a.OpID] = true
		if !s.nodes.adminLink(a.EndpointID, a.Hostname) {
			continue
		}
		if at, ok := s.accountAsked[a.OpID]; ok && now.Sub(at) < accountReaskEvery {
			continue
		}
		op, err := s.accountOpFor(a, map[string]string{"remove": control.AccountRemove, "reset": control.AccountReset}[a.Op])
		if err != nil {
			continue
		}
		// A seat's re-ask carries a fresh ticket under the same nonce: one
		// that ran it answers from its book, one that never got it runs it once.
		msg, err := s.accountMessage(op, a.OpID, a.EndpointID, a.Hostname, now)
		if err != nil {
			continue
		}
		s.accountAsked[a.OpID] = now
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		err = s.SendNodeWrite(ctx, a.EndpointID, msg)
		cancel()
		log.Printf("fleet: asked %s again about %s %s (op %s): err=%v", a.Hostname, op.Op, a.Login, a.OpID, err)
	}
	for id := range s.accountAsked {
		if !live[id] {
			delete(s.accountAsked, id)
		}
	}
}

// loginJoinCodeTTL is how long the join code of a create stays redeemable: the
// node runs its account ops one at a time, each up to 15 minutes.
const loginJoinCodeTTL = time.Hour

// loginJoinCode mints the one-time join code a create carries (claude-fleet
// #2652): with it the new login enrolls as its own node — the only way the hub
// sees the fleet it brings up, and so the only way the person's first session
// finds a machine. "" when it cannot be minted: the create goes without it.
func (s *Server) loginJoinCode(a store.FleetAccount, now time.Time) string {
	code, err := MintJoinCode()
	if err != nil {
		log.Printf("fleet: join code for %s@%s: %v", a.Login, a.Hostname, err)
		return ""
	}
	label := a.Hostname + "-" + a.Login
	// The code names its machine (claude-fleet#3300): the login enrolls as
	// a.Hostname, so it holds that machine's trust like every login there.
	// A login the hub opened on a machine is a managed node (claude-fleet
	// #4886): the fleet runs its tasks there.
	if err := s.Store.CreateJoinCodeFor(HashToken(code), label, store.NodeKindFixed, "", store.NodeRoleManaged, a.Hostname, now, loginJoinCodeTTL); err != nil {
		log.Printf("fleet: join code for %s@%s: %v", a.Login, a.Hostname, err)
		return ""
	}
	if err := s.Store.FleetAudit("hub", "node_join_code", "join:"+label, "MINTED fixed (opened login)", "", now); err != nil {
		log.Printf("join code audit: %v", err)
	}
	return code
}

// existsDetail opens the detail of a create that met a login already there.
const existsDetail = "a login with this name already exists on this machine; adopt it only if it is theirs. "

// applyAccountResult records a node's answer to an account op and acks it, so
// the node stops re-sending it. A result from a node that is not an admin is
// refused; a duplicate or stale one is acked and changes nothing.
func (s *Server) applyAccountResult(ctx context.Context, wire nodeWire, epID string, nc *nodeConn, m control.Message) {
	if !nc.accountNode() {
		refuse(ctx, wire, m.OpID, control.CodeNotAdmin, "this node is not an admin node")
		return
	}
	var res control.AccountResult
	if err := json.Unmarshal(m.Payload, &res); err != nil {
		refuse(ctx, wire, m.OpID, control.CodeBadMessage, "malformed account result")
		return
	}
	state, detail := store.AccountFailed, res.Detail
	switch {
	case res.OK && res.Op == control.AccountCreate && !spareReady(res.Credsep, nc) && s.isSpareOp(m.OpID):
		// A spare that is not credential-separated is never handed out
		// (claude-fleet#2263): the login exists, but it is failed here.
		detail = "spare opened without credential separation (credsep=" + res.Credsep + "); not handed out. " + detail
	case res.OK && res.Op == control.AccountCreate:
		state = store.AccountActive
	case res.OK && res.Op == control.AccountRemove:
		state = store.AccountRemoved
	case res.Op == control.AccountRemove && res.Exit == control.RemoveExitNoLogin:
		// fleet-login-remove.sh found no such login (claude-fleet#2696): a
		// create that never made it, or one closed by hand — nothing is left
		// to remove, so it is removed, never a failure that keeps it listed.
		state = store.AccountRemoved
		detail = "no such login on this machine: nothing to remove. " + detail
	case res.Exists:
		// Never success: the name may be someone else's login. The operator
		// adopts it if it is this person's.
		detail = existsDetail + detail
	}
	// The login's check before it is handed out (claude-fleet#4673), kept
	// before the answer lands so a spare is never active without it.
	s.recordAccountCheck(m.OpID, epID, res, time.Now())
	var applied bool
	var err error
	if res.Op == control.AccountReset {
		// A clean wash is a new spare, anything else a failed row
		// (claude-fleet#3504).
		state, applied, err = s.applyReset(m.OpID, epID, res, time.Now())
	} else {
		applied, err = s.Store.FinishAccountOp(m.OpID, epID, state, truncate(detail, 4000), time.Now())
	}
	if err != nil {
		log.Printf("fleet: record account result %s: %v", m.OpID, err)
		return // no ack: the node re-sends it on the next connection
	}
	// One line per answer (claude-fleet#2941): an opening that never ends
	// has a timeline only if the hub says when the node answered — and
	// whether the answer landed (a stale or foreign op_id is acked unapplied).
	log.Printf("fleet: %s %s answered by %s (op %s): ok=%v exit=%d → %s applied=%v",
		res.Op, res.Login, epID, m.OpID, res.OK, res.Exit, state, applied)
	if applied && state == store.AccountFailed && res.Op == control.AccountCreate {
		go s.replaceFailedCreate(m.OpID, time.Now())
	}
	ack := control.Message{Type: control.TypeAck, OpID: m.OpID, Proto: control.Proto}
	wctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	_ = wire.write(wctx, ack)
}

// replaceMax is how many machines a person's first login is tried on before
// the hub stops and leaves it to the operator.
const replaceMax = 3

// replaceFailedCreate is the next machine for a person whose only login's
// create failed (claude-fleet T789): least-busy placement picked a machine
// that would not open it, and the person — approved, signed in — heard only
// 「你还没有家」 for good. Only a person the hub places by least-busy (the
// setting, or an invite with none named) — a named fleet.auto_assign is the
// operator's list; never while a login of theirs is active or on its way,
// never on a machine one of theirs already failed on, at most replaceMax
// machines in all.
func (s *Server) replaceFailedCreate(opID string, now time.Time) {
	a, err := s.Store.AccountByOp(opID)
	if err != nil || a == nil || a.Op != control.AccountCreate || !isPerson(a.PrincipalID) {
		return
	}
	if v := strings.TrimSpace(s.setting(AutoAssignKey)); !strings.EqualFold(v, leastBusyValue) &&
		!(v == "" && s.invitedPrincipal(a.PrincipalID)) {
		return
	}
	accts, err := s.Store.FleetAccounts(a.PrincipalID)
	if err != nil {
		log.Printf("fleet: re-place %s: %v", a.PrincipalID, err)
		return
	}
	var failed []string
	for _, o := range accts {
		switch o.State {
		case store.AccountFailed:
			failed = append(failed, o.Hostname)
		case store.AccountRemoved:
		default:
			return // a login of theirs is there, or on its way
		}
	}
	if len(failed) >= replaceMax {
		log.Printf("fleet: re-place %s: failed on %d machines (%s); left to the operator",
			a.PrincipalID, len(failed), strings.Join(failed, ", "))
		return
	}
	host := s.leastBusyMachine(now, failed...)
	if host == "" {
		log.Printf("fleet: re-place %s: no other machine fit after %s failed", a.PrincipalID, a.Hostname)
		return
	}
	p, err := s.Store.Principal(a.PrincipalID)
	if err != nil || p == nil {
		return
	}
	if err := s.creatableLogin(p, host); err != nil {
		log.Printf("fleet: re-place %s on %s: %v", p.Login, host, err)
		return
	}
	created, err := s.Store.RequestAccount(p, host, false, now)
	if err != nil {
		log.Printf("fleet: re-place %s on %s: %v", p.Login, host, err)
		return
	}
	if created {
		log.Printf("fleet: create of %s failed on %s: queued it on %s", p.Login, a.Hostname, host)
		s.dispatchAccounts()
	}
}

// applyAccountRefusal records a node refusing an op outright (not an admin,
// arguments off its whitelist): the op did not run.
func (s *Server) applyAccountRefusal(epID string, m control.Message) {
	applied, err := s.Store.FinishAccountOp(m.OpID, epID, store.AccountFailed,
		"node refused: "+m.Error.Code+": "+m.Error.Message, time.Now())
	if err != nil {
		log.Printf("fleet: record account refusal %s: %v", m.OpID, err)
		return
	}
	if applied {
		go s.replaceFailedCreate(m.OpID, time.Now())
	}
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[len(s)-n:]
}

// FleetMe is the body of /v1/fleet/me.
type FleetMe struct {
	// Signed says a signed-in person is behind this request (the
	// operator's token is not a person). Person is who: gh:<GitHub ID>,
	// present even before the hub has a row for them, so "signed in but nowhere yet" is distinguishable from the
	// operator's own view (claude-fleet#1458).
	Signed    bool                 `json:"signed_in"`
	Person    string               `json:"person,omitempty"`
	Principal *store.Principal     `json:"principal"`
	Accounts  []store.FleetAccount `json:"accounts"`
}

// handleFleetMe tells a signed-in person who the hub thinks they are and where
// their login exists. The operator's doors name no person: principal null.
func (s *Server) handleFleetMe(w http.ResponseWriter, r *http.Request) {
	out := FleetMe{Accounts: []store.FleetAccount{}}
	if pid := principalOf(r.Context()); pid != "" {
		out.Signed, out.Person = true, pid
		p, err := s.Store.Principal(pid)
		if err != nil && !errors.Is(err, store.ErrNoPrincipal) {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		if p != nil {
			out.Principal = p
			if out.Accounts, err = s.Store.FleetAccounts(pid); err != nil {
				httpError(w, http.StatusInternalServerError, err.Error())
				return
			}
		}
	}
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, out)
}

// FleetAccountsView is the body of GET /v1/fleet/accounts.
type FleetAccountsView struct {
	Principals []store.Principal    `json:"principals"`
	Accounts   []store.FleetAccount `json:"accounts"`
	// Spares are the spare logins (claude-fleet#2263), apart from anyone's;
	// absent when there are none. `forget` takes their principal_id. Each
	// carries its op's check (claude-fleet#4673) once one was answered.
	Spares []store.FleetAccount `json:"spares,omitempty"`
	// Logins is each person's machine·login pairs keyed by principal_id,
	// with the home (家) and the machine's kind marked (claude-fleet#3302).
	Logins map[string][]PersonLogin `json:"logins"`
}

// FleetAccountRequest is the body of POST /v1/fleet/accounts.
//
//	assign  hand the person a ready spare on hostname when it holds one
//	        (active at once, login fleetu<N>, nothing sent — claude-fleet#3501),
//	        else queue their own login there (creates the person if new);
//	        own_name skips the spare
//	retry   re-queue a create that failed, went unknown or was removed
//	remove  close the login on hostname (the home is archived, not deleted).
//	        Where spares are on and the machine's admin can recycle, the
//	        login is washed into a new spare instead of deleted (reset,
//	        claude-fleet#3504); delete: true closes it the old way
//	adopt   record a login that already exists there as theirs; runs nothing
//	forget  drop the hub's record: the account row on hostname, or — with no
//	        hostname — the person and every row of theirs. Only rows that
//	        never reached a machine (pending / failed / removed) can be
//	        forgotten; an active login is `remove`d, an op in flight or
//	        unknown is waited out or `retry`d. Runs nothing (claude-fleet#1458).
//	rekey   move the person principal_id — their row and every account,
//	        credential, certificate, device and usage row — to
//	        to_principal_id, logins and states unchanged: an identity from
//	        before GitHub sign-in handed to its GitHub person. Runs nothing
//	        (claude-fleet#2094). to_principal_id must have no row of its own.
type FleetAccountRequest struct {
	Action        string `json:"action"`
	PrincipalID   string `json:"principal_id"`
	Hostname      string `json:"hostname"`
	Login         string `json:"login,omitempty"`
	EndpointID    string `json:"endpoint_id,omitempty"` // preview-bind/unbind: explicit admin attestation
	DisplayName   string `json:"display_name,omitempty"`
	ToPrincipalID string `json:"to_principal_id,omitempty"`
	// OwnName (assign only, claude-fleet#3501): skip the machine's ready
	// spares and open the person's own login name there, as before spares.
	OwnName bool `json:"own_name,omitempty"`
	// Delete (remove only, claude-fleet#3504): delete the OS login even where
	// it would be recycled into a spare.
	Delete bool `json:"delete,omitempty"`
	// MachineGone (forget only, claude-fleet#3957): the operator says the
	// machine will not come back — close a remove that never landed there
	// (fleet_account_gone.go), refused while the machine is connected.
	MachineGone bool `json:"machine_gone,omitempty"`
}

// handleFleetAccounts is the operator's view and control of every account.
func (s *Server) handleFleetAccounts(w http.ResponseWriter, r *http.Request) {
	switch r.Method {
	case http.MethodGet:
		ps, err := s.Store.Principals()
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		all, err := s.Store.FleetAccounts("")
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		view := FleetAccountsView{Principals: ps, Accounts: []store.FleetAccount{}}
		checks, err := s.Store.AccountChecks()
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		for _, a := range all {
			if store.IsSparePrincipal(a.PrincipalID) {
				if c, ok := checks[a.OpID]; ok && a.OpID != "" {
					a.Check = &c // its check before it is handed out (claude-fleet#4673)
				}
				view.Spares = append(view.Spares, a)
			} else {
				view.Accounts = append(view.Accounts, a)
			}
		}
		view.Logins = s.personLogins(view.Accounts)
		w.Header().Set("Cache-Control", "no-store")
		writeJSON(w, http.StatusOK, view)
	case http.MethodPost:
		var req FleetAccountRequest
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<16)).Decode(&req); err != nil {
			httpError(w, http.StatusBadRequest, "malformed request")
			return
		}
		req.PrincipalID, req.Hostname = strings.TrimSpace(req.PrincipalID), strings.TrimSpace(req.Hostname)
		if req.Action == "rekey" {
			s.rekeyAccount(w, r, req)
			return
		}
		if req.Action == "rename" {
			s.renameAccount(w, r, req)
			return
		}
		if req.PrincipalID == "" || (req.Hostname == "" && req.Action != "forget") {
			httpError(w, http.StatusBadRequest, "principal_id and hostname are required")
			return
		}
		if req.DisplayName != "" && !control.ValidFullName(req.DisplayName) {
			httpError(w, http.StatusBadRequest, "display_name must be 1-64 printable characters")
			return
		}
		if req.Action == "preview-bind" || req.Action == "preview-unbind" {
			if !sameOrigin(r) {
				httpError(w, http.StatusForbidden, "same-origin request required")
				return
			}
			if err := s.Store.BindPreviewEnrollment(req.PrincipalID, req.Hostname, req.Login, req.EndpointID, actorOf(r), req.Action == "preview-bind", time.Now()); err != nil {
				httpError(w, http.StatusBadRequest, err.Error())
				return
			}
			writeJSON(w, http.StatusOK, map[string]any{"endpoint_id": req.EndpointID, "bound": req.Action == "preview-bind"})
			return
		}
		if req.Action == "relogin" {
			if err := s.relogin(req, actorOf(r)); err != nil {
				code := http.StatusBadRequest
				if errors.Is(err, store.ErrAccountState) {
					code = http.StatusConflict
				}
				httpError(w, code, err.Error())
				return
			}
		} else if err := s.changeAccount(req, actorOf(r)); err != nil {
			code := http.StatusBadRequest
			if errors.Is(err, store.ErrAccountState) {
				code = http.StatusConflict
			}
			httpError(w, code, err.Error())
			return
		}
		go s.dispatchAccounts()
		as, err := s.Store.FleetAccounts(req.PrincipalID)
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{"accounts": as})
	default:
		w.Header().Set("Allow", "GET, POST")
		httpError(w, http.StatusMethodNotAllowed, "GET or POST")
	}
}

// rekeyAccount is the operator's hand on a re-key (claude-fleet#2094): the
// same move a mapped GitHub person's sign-in makes, for any pair the
// automatic one would not reach. Audited with the caller as the actor.
func (s *Server) rekeyAccount(w http.ResponseWriter, r *http.Request, req FleetAccountRequest) {
	to := strings.TrimSpace(req.ToPrincipalID)
	if req.PrincipalID == "" || to == "" {
		httpError(w, http.StatusBadRequest, "rekey needs principal_id (from) and to_principal_id")
		return
	}
	if id, err := strconv.ParseInt(to, 10, 64); err == nil && id > 0 {
		to = githubPrincipal(id) // a bare GitHub ID, as user.<id>.* spells it
	}
	if req.DisplayName != "" && !control.ValidFullName(req.DisplayName) {
		httpError(w, http.StatusBadRequest, "display_name must be 1-64 printable characters")
		return
	}
	res, err := s.rekeyPrincipal(req.PrincipalID, to, req.DisplayName, actorOf(r), time.Now())
	switch {
	case errors.Is(err, store.ErrNoPrincipal):
		httpError(w, http.StatusNotFound, "no such principal: "+req.PrincipalID)
		return
	case errors.Is(err, store.ErrRekeyTarget):
		httpError(w, http.StatusConflict, err.Error())
		return
	case err != nil:
		httpError(w, http.StatusBadRequest, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, res)
}

// renameAccount is the supported rename (claude-fleet#2456): the person
// record's login takes the login of their active account on req.Hostname —
// the way to settle a relogin (#2210) without forget + adopt. Audited.
func (s *Server) renameAccount(w http.ResponseWriter, r *http.Request, req FleetAccountRequest) {
	if req.PrincipalID == "" || req.Hostname == "" {
		httpError(w, http.StatusBadRequest, "rename needs principal_id and hostname (the machine whose login the person record takes)")
		return
	}
	now := time.Now()
	target := req.PrincipalID + "@" + req.Hostname
	from, to, err := s.Store.AlignPrincipalLogin(req.PrincipalID, req.Hostname)
	if err != nil {
		_ = s.Store.HubAudit(actorOf(r), "account.rename", target, "refused", err.Error(), now)
		switch {
		case errors.Is(err, store.ErrNoPrincipal):
			httpError(w, http.StatusNotFound, "no such principal: "+req.PrincipalID)
		case errors.Is(err, store.ErrAccountState), errors.Is(err, store.ErrRenameTaken):
			httpError(w, http.StatusConflict, err.Error())
		default:
			httpError(w, http.StatusInternalServerError, err.Error())
		}
		return
	}
	_ = s.Store.HubAudit(actorOf(r), "account.rename", target, "ok", from+" → "+to, now)
	if from != to {
		log.Printf("fleet: rename %s: person login %s → %s (as on %s)", req.PrincipalID, from, to, req.Hostname)
	}
	writeJSON(w, http.StatusOK, map[string]any{"principal_id": req.PrincipalID, "from": from, "login": to, "changed": from != to})
}

// creatableLogin is the node's create rule (control.ValidCreateLogin), judged
// before an op is queued, so an assign the node would refuse is a 400 here
// and never a failed row (claude-fleet#2105). A login the hub minted passes;
// an adopted digit-leading one (`acme`) passes only as a second machine's
// copy of a login the person already holds active elsewhere.
func (s *Server) creatableLogin(p *store.Principal, hostname string) error {
	if control.ValidLogin(p.Login) {
		return nil
	}
	if !control.ValidCreateLogin(p.Login, true) {
		return fmt.Errorf("login %q cannot be created: a node makes only 2-16 lowercase letters and digits with at least one letter", p.Login)
	}
	if !s.loginHeldElsewhere(p.ID, p.Login, hostname) {
		return fmt.Errorf("login %q starts with a digit: a node creates one only as the same person's login already active on another machine — adopt it where it exists first", p.Login)
	}
	return nil
}

// loginHeldElsewhere says login is principal's active login on a machine other
// than hostname — what makes a create of it "existing" (control.AccountOp).
func (s *Server) loginHeldElsewhere(principal, login, hostname string) bool {
	as, err := s.Store.FleetAccounts(principal)
	if err != nil {
		log.Printf("fleet: accounts of %q: %v", principal, err)
		return false
	}
	for _, a := range as {
		if a.State == store.AccountActive && a.Managed() && a.Login == login && !strings.EqualFold(a.Hostname, hostname) {
			return true
		}
	}
	return false
}

// relogin moves a person's login on one machine to a new name and queues its
// creation there (claude-fleet#2210): the admin node runs the same fixed create
// it runs for any assign, so the new login is a standard user, and the old one
// is never touched — no remove is ever sent. It exists for the person whose
// existing login there must not run their sessions (an admin login with
// passwordless sudo). The new name passes the node's own create rule, is never
// an admin login or a machine's reserved name, and never another person's
// (UNIQUE (hostname, login)). Undo: `adopt` of the old login. Audited.
func (s *Server) relogin(req FleetAccountRequest, actor string) error {
	login := strings.TrimSpace(req.Login)
	switch {
	case req.Hostname == "":
		return errors.New("relogin needs a hostname")
	case !control.ValidLogin(login) || reservedLogins[login]:
		return fmt.Errorf("login %q cannot be created: a node makes only 2-16 lowercase letters and digits, starting with a letter", login)
	case s.isFleetAdmin(login):
		return fmt.Errorf("login %q is an admin login: a person's sessions never run there", login)
	}
	if _, err := s.Store.Principal(req.PrincipalID); err != nil {
		return err
	}
	now := time.Now()
	from, err := s.Store.RequestRelogin(req.PrincipalID, req.Hostname, login, now)
	if err != nil {
		_ = s.Store.HubAudit(actor, "account.relogin", req.PrincipalID+"@"+req.Hostname, "refused", err.Error(), now)
		return err
	}
	_ = s.Store.HubAudit(actor, "account.relogin", req.PrincipalID+"@"+req.Hostname, "ok", from+" → "+login, now)
	log.Printf("fleet: relogin %s on %s: %s → %s (create queued; %s left as is)", req.PrincipalID, req.Hostname, from, login, from)
	return nil
}

func (s *Server) changeAccount(req FleetAccountRequest, actor string) error {
	now := time.Now()
	switch req.Action {
	case "assign", "retry":
		if req.Action == "assign" && !req.OwnName {
			// A ready spare there first (claude-fleet#3501): active in this
			// request, nothing sent to the machine.
			if s.claimSpareOn(req.PrincipalID, req.DisplayName, actor, req.Hostname, now) != nil {
				return nil
			}
		}
		p, err := s.Store.EnsurePrincipal(req.PrincipalID, req.DisplayName, control.MaxLoginLen, control.ValidLogin, now)
		if err != nil {
			return err
		}
		if s.isCluster(req.Hostname) {
			// A cluster is never a machine to queue a login on: its name is
			// its ops machine's too, and a login asked there is nobody's
			// pod. With the pool off as this replica reads it (a setting
			// just turned on is read here up to FleetSettingsTTL later) the
			// assign refuses, nothing queued (BREAK-IT `assign-cluster-pool-off`).
			if !s.clusterPoolOn() {
				return fmt.Errorf("%s is a cluster: a pod of their own is opened only while the pod pool is on (fleet.spares on, an account key) — nothing queued; check `fleet hub get fleet.spares` and assign again", req.Hostname)
			}
			// No ready spare pod: a pod of their own (claude-fleet#3553).
			if !s.placeOnCluster(p, req.Hostname, now) {
				return fmt.Errorf("%s already holds a pod on %s, or it could not be recorded", p.ID, req.Hostname)
			}
			return nil
		}
		if err := s.creatableLogin(p, req.Hostname); err != nil {
			return err
		}
		_, err = s.Store.RequestAccount(p, req.Hostname, req.Action == "retry", now)
		return err
	case "adopt":
		if !control.ValidExistingLogin(req.Login) {
			return errors.New("adopt needs a login of 2-16 lowercase letters and digits")
		}
		// A relogin'd row (claude-fleet#2210) carries a login that is not the
		// person's: adopting THAT login settles the row as active — the create
		// failed late, and the admin finished the login by hand.
		if p, err := s.Store.Principal(req.PrincipalID); err == nil && p.Login != req.Login && req.Hostname != "" {
			return s.Store.AdoptReloginAccount(p.ID, req.Hostname, req.Login, now)
		}
		p, err := s.Store.AdoptPrincipal(req.PrincipalID, req.Login, req.DisplayName, now)
		if err != nil {
			return err
		}
		return s.Store.AdoptAccount(p, req.Hostname, now)
	case "remove":
		if !req.Delete && s.recycleOn(req.PrincipalID, req.Hostname) {
			return s.Store.RequestAccountReset(req.PrincipalID, req.Hostname, now)
		}
		return s.Store.RequestAccountRemoval(req.PrincipalID, req.Hostname, now)
	case "forget":
		if req.MachineGone {
			return s.closeAccountMachineGone(req, actor, now)
		}
		if err := s.podStillStands(req.PrincipalID, req.Hostname); err != nil {
			return err
		}
		left := s.forgottenPods(req.PrincipalID, req.Hostname)
		if err := s.Store.ForgetPrincipal(req.PrincipalID, req.Hostname); err != nil {
			return err
		}
		s.settleForgottenPods(left, actor)
		return nil
	default:
		return errors.New("action must be assign, retry, remove, adopt, forget, relogin or rekey")
	}
}

// noHomeWhy is the sentence a person with no home hears (claude-fleet T789):
// where their first login stands — on its way, failed and left to the
// operator — rather than one line that told an approved newcomer to pick a
// machine they cannot pick.
func (s *Server) noHomeWhy(person string) string {
	const pick = "你还没有家：先在「我的连接」里选一台机器"
	accts, err := s.Store.FleetAccounts(person)
	if err != nil || len(accts) == 0 {
		return pick
	}
	failed := false
	for _, a := range accts {
		switch a.State {
		case store.AccountPending, store.AccountCreating, store.AccountUnknown:
			if why := s.podQueuedWhy(a.Hostname, time.Now()); why != "" {
				return why // its pod waits for a place (claude-fleet#5793)
			}
			return "正在为你开家（" + a.Hostname + "），通常一两分钟，稍后刷新"
		case store.AccountFailed:
			failed = true
		}
	}
	if failed {
		return "给你开家没有成功，管理员会看到并处理；稍后再来看看"
	}
	return pick
}

// placesOne says a newcomer's login is placed on one picked machine —
// fleet.auto_assign=least-busy, or unset (an invite's least-busy) — rather
// than on each machine of a named list.
func (s *Server) placesOne() bool {
	v := strings.TrimSpace(s.setting(AutoAssignKey))
	return v == "" || strings.EqualFold(v, leastBusyValue)
}

// holdsLogin says principal has a login somewhere, or one on its way.
func (s *Server) holdsLogin(principal string) bool {
	accts, err := s.Store.FleetAccounts(principal)
	if err != nil {
		return false
	}
	for _, a := range accts {
		if a.State != store.AccountFailed && a.State != store.AccountRemoved {
			return true
		}
	}
	return false
}
