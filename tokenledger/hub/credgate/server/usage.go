package server

import (
	"errors"
	"net/url"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The usage callback's limits (CRED-GATEWAY.md §7 ⑤b 第 3 条): the proxy's
// key and one pass file a report only for a request that pass could have
// made.

// UsageGrace is how long past its expiry a pass's report is still filed: the
// longest one request can run before its report is sent. A request is
// answered within the proxy's response-header wait (10 min); its stream then
// runs as long as the model writes — 128k output tokens at a slow ~50
// tokens/s is ~43 min; the proxy may have served it on a resolution kept
// past its pass by its stale window (15 min); and the report itself has its
// timeout and retries (a few minutes). 10 + 43 + 15 + ~5 ≈ 73 min, rounded
// up: 90 minutes. A report after that is not a request still running.
const UsageGrace = 90 * time.Minute

// UsageFieldMax is the most one count of one report may say: twice the
// largest context window (1M tokens) — one request cannot read, write or
// cache more than that.
const UsageFieldMax = 2_000_000

// UsageWordMax bounds a report's words (owner, account, model, …).
const UsageWordMax = 256

// The usage callback's refusals.
const (
	UsagePassExpired     = "usage_pass_expired"      // 403: expired longer ago than UsageGrace
	UsagePassRevoked     = "usage_pass_revoked"      // 403: the pass, or its person / machine, revoked longer ago than UsageGrace
	UsageAccountNotBound = "usage_account_not_bound" // 403: an account this pass's session never had
	UsageNotFallback     = "usage_not_fallback"      // 403: source=bedrock, and this pass was never granted the fallback
	UsageOutOfRange      = "usage_out_of_range"      // 400: a count or a word past its bound
)

// passNS is the namespace of a pass's marks in the core's credgate_seen
// table: the accounts it was resolved to, the fallback it was granted.
func passNS(id string) string { return "pass:" + id }

// accountMark names the provider too: an account resolved for one provider
// never stands for a report on another (⑤b review).
func accountMark(provider, owner, account string) string {
	return markKey("acct", provider, owner, account)
}

func bedrockMark(account string) string { return markKey("bedrock", account) }

// markKey is a mark's key: its kind, then each word query-escaped, joined by
// ':'. An escaped word holds no ':' and no byte outside printable ASCII, and
// escaping is one-to-one, so two different (kind, words) never share a key —
// and the key is text every database stores. The first spelling joined the
// words with NUL bytes, which Postgres refuses in a TEXT value (SQLSTATE
// 08P01): on a Postgres core no mark was ever written, and reading one failed
// the usage report with 500.
func markKey(kind string, words ...string) string {
	var b strings.Builder
	b.WriteString(kind)
	for _, w := range words {
		b.WriteByte(':')
		b.WriteString(url.QueryEscape(w))
	}
	return b.String()
}

// legacyAccountMark / legacyBedrockMark are the first, NUL-joined spelling:
// read beside the new one so a mark a SQLite core wrote before the upgrade
// still counts until it runs out (a pass's expiry + UsageGrace). Never
// written. On Postgres no such row can exist, and the store answers «not
// seen» for a key holding NUL without asking the database.
// compat-1v: 下一批删
func legacyAccountMark(provider, owner, account string) string {
	return "acct\x00" + provider + "\x00" + owner + "\x00" + account
}

func legacyBedrockMark(account string) string { return "bedrock\x00" + account } // compat-1v: 下一批删

// seenMark is whether the pass id holds the mark key, or its legacy spelling.
func (s *Server) seenMark(id, key, legacy string, now time.Time) (bool, error) {
	ok, err := s.cfg.Store.CredgateSeen(passNS(id), key, now)
	if err != nil || ok {
		return ok, err
	}
	return s.cfg.Store.CredgateSeen(passNS(id), legacy, now) // compat-1v: 下一批删
}

// markPass records that the pass c (exp, unix) was handed key: kept until
// the pass's report could still arrive. A mark that cannot be written is
// logged — the answer already given stands; the usage report then needs the
// session's current binding instead.
func (s *Server) markPass(id string, exp int64, key string) {
	if id == "" {
		return
	}
	until := time.Unix(exp, 0).Add(UsageGrace)
	if now := s.cfg.Now(); until.Before(now.Add(UsageGrace)) {
		until = now.Add(UsageGrace)
	}
	if err := s.cfg.Store.MarkCredgateSeen(passNS(id), key, until); err != nil {
		s.cfg.Logf("credgate: usage mark for pass %q not written: %s", id, errLine(err))
	}
}

// markResolved marks the account a resolve / rebind answered for the pass.
func (s *Server) markResolved(pass, provider, owner, account string) {
	if account == "" {
		return
	}
	core, _ := s.coreFor(nil)
	c, _ := core.ParsePass(pass, s.cfg.Now())
	if c == nil {
		return
	}
	s.markPass(c.ID, c.Exp, accountMark(provider, owner, account))
}

// passRevokedAt is when the pass id — or its person or machine — was revoked
// (the earliest of them), read from the core's own rows (an expired pass's
// VerifyPass stops at its expiry and never reads them); revoked false when
// none of them is. No row for the pass: revoked at the zero time — nothing a
// report can be filed on. A service's standing pass is revoked, too, when its
// key was (the key's revoked_at) or ran out (its expires_at).
func (s *Server) passRevokedAt(id string, now time.Time) (time.Time, bool, error) {
	row, err := s.deps.SessionCredByID(id)
	if errors.Is(err, store.ErrNoSessionCred) {
		return time.Time{}, true, nil
	}
	if err != nil {
		return time.Time{}, false, err
	}
	var at time.Time
	revoked := false
	if row.RevokedAt != nil {
		at, revoked = *row.RevokedAt, true
	}
	// the earliest revocation of the person / machine, never the latest: a
	// second revocation does not reopen the grace
	first, err := s.cfg.Store.EarliestRevocationFor(row.Machine, row.PrincipalID)
	if err != nil {
		return time.Time{}, false, err
	}
	if first != nil && (!revoked || first.Before(at)) {
		at, revoked = *first, true
	}
	if prefix, ok := strings.CutPrefix(row.WorkerKey, credgate.SelfPassKeyWord); ok && row.Machine == credgate.SvcStandingMachine {
		keys, err := s.cfg.Store.CredgateCallerKeys(strings.TrimPrefix(row.PrincipalID, "svc:"))
		if err != nil {
			return time.Time{}, false, err
		}
		for _, k := range keys {
			if k.Prefix != prefix {
				continue
			}
			for _, t := range []*time.Time{k.RevokedAt, k.ExpiresAt} {
				if t != nil && !t.After(now) && (!revoked || t.Before(at)) {
					at, revoked = *t, true
				}
			}
		}
	}
	return at, revoked, nil
}

// The marks of a revocation no row gives a time for (a service's tenant or
// caller disabled, its key gone): the core keeps the first time it saw it.
const (
	revokedSeenMark  = "revoked-seen"  // kept past the pass's own usage window
	revokedGraceMark = "revoked-grace" // kept UsageGrace from the first sight
)

// revokedPastGrace is whether a revocation no row gives a time for is older
// than UsageGrace, counted from the first time this core (any replica, any
// restart — credgate_seen) saw the pass revoked: the first sight marks both
// and is within. revoked-seen outlives every report the pass's expiry still
// lets in, so a pruned grace row never opens a second grace.
func (s *Server) revokedPastGrace(c *credgate.PassClaims, now time.Time) (bool, error) {
	ns := passNS(c.ID)
	seen, err := s.cfg.Store.CredgateSeen(ns, revokedSeenMark, now)
	if err != nil {
		return false, err
	}
	if seen {
		in, err := s.cfg.Store.CredgateSeen(ns, revokedGraceMark, now)
		return !in, err
	}
	keep := time.Unix(c.Exp, 0).Add(UsageGrace)
	if g := now.Add(UsageGrace); keep.Before(g) {
		keep = g
	}
	if err := s.cfg.Store.MarkCredgateSeen(ns, revokedGraceMark, now.Add(UsageGrace)); err != nil {
		return false, err
	}
	return false, s.cfg.Store.MarkCredgateSeen(ns, revokedSeenMark, keep)
}

// usageBound is whether owner/account is one this pass's session was bound
// or resolved to: the session's binding now, else a mark of this pass's.
func (s *Server) usageBound(c *credgate.PassClaims, provider, owner, account string, now time.Time) (bool, error) {
	b, err := s.deps.SessionBindFor(c.WorkerID, provider)
	switch {
	case err == nil && b.Owner == owner && b.Account == account:
		return true, nil
	case err != nil && !errors.Is(err, store.ErrNoSessionBind):
		return false, err
	}
	return s.seenMark(c.ID, accountMark(provider, owner, account), legacyAccountMark(provider, owner, account), now)
}
