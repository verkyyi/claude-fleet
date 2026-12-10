package credgate

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/codex"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/limits"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/model"
)

// The core reads the pool's quota itself (docs/dev/CRED-GATEWAY.md §5.6 末尾,
// P2b). With a remote core the hub holds no credential, so the hub's own
// reader (CCQUOTA_FLEET_HUB_QUOTA, hub/api/fleet_hub_quota.go) has nothing to
// read with; `ccquota credgate serve` with CCQUOTA_CREDGATE_QUOTA=direct
// reads every source in its own vault instead, the same two reads the hub's
// direct reader makes:
//
//   - Claude: the one-token probe (limits.FetchViaInference) to
//     api.anthropic.com/v1/messages, read from the rate-limit headers;
//   - Codex: chatgpt.com/backend-api/wham/usage with the vault's access
//     token, parsed by codex.ParseUsage.
//
// Each reading is filed in the core's own tables under the credential's
// identity (FileLimits / FileQuota — what the core's own selection reads:
// AtLimit, Peak, the Codex pick) and the read noted (NoteQuotaRead). Then it
// goes to the hub as one event, quota_read (§2.11): the outcome and the
// reading itself — never a token, and an error only as a fixed word (the
// status code, never an upstream body; ⑤b «错误原文过线»). The hub files
// the reading in its own tables for its pages and the nodes' pool view, and
// runs its own outcome (pool_relogin, the reauth mark through the core,
// telling the admins) exactly as for a reading of its own.
//
// Only direct: a relay read needs the relay to check a quota pass, which it
// asks the hub (/v1/relay/check) and the hub can no longer sign one (P2:
// the relay check moves to the core). `serve` refuses relay rather than read
// nothing.

// QuotaEndpoint / QuotaProfile file the core's readings exactly as the
// hub's own reader files its (hub/api HubQuotaEndpoint): the pages prefer a
// fresh reading from this endpoint and cannot tell the two readers apart.
const (
	QuotaEndpoint = "hub:quota"
	QuotaProfile  = "hub"
)

// The upstreams a direct reader reads.
const (
	DirectClaudeQuotaURL = "https://api.anthropic.com/v1/messages"
	DirectCodexQuotaURL  = "https://chatgpt.com/backend-api" + codex.UsagePath
)

// QuotaReadEvery / QuotaReadMin: the default and the shortest interval (each
// Claude read is a one-token inference call).
const (
	QuotaReadEvery = 5 * time.Minute
	QuotaReadMin   = time.Minute
)

// EventQuotaRead is the core's reading of one source, for the hub (§2.11).
const EventQuotaRead = "quota_read"

// QuotaReadEvent is a quota_read event's body: the outcome, and on success
// the reading as filed in the core (Limits for Claude, Quota for Codex),
// under the credential identity.
type QuotaReadEvent struct {
	Provider     string    `json:"provider"`
	Account      string    `json:"account"`
	Owner        string    `json:"owner"`
	AccountUUID  string    `json:"account_uuid,omitempty"`
	CredentialID string    `json:"credential_id,omitempty"`
	At           time.Time `json:"at"`
	OK           bool      `json:"ok"`
	// Error is a fixed word: «HTTP 401 from the upstream», «reauth_required»…
	Error    string                `json:"error,omitempty"`
	Interval time.Duration         `json:"interval,omitempty"`
	Limits   *model.LimitsSnapshot `json:"limits,omitempty"`
	Quota    *model.QuotaSnapshot  `json:"quota,omitempty"`
}

// QuotaEvents is where the reader's events go: the core's event table.
type QuotaEvents interface {
	AddCredgateEvent(e corestore.Event) (int64, error)
}

// QuotaReader is a remote core's reader of every source's quota.
type QuotaReader struct {
	// Core is the in-process core one round reads through (the server's
	// Core(nil)); Policies the pushed documents (pool.paused.*, own.paused.*).
	Core     func() Core
	Policies PolicySource
	Events   QuotaEvents
	Interval time.Duration // between rounds; < QuotaReadMin = QuotaReadEvery
	// ClaudeURL / CodexURL override the upstreams (tests).
	ClaudeURL string
	CodexURL  string
	Client    *http.Client // nil: 20 s timeout
	Now       func() time.Time
	// Logf: one line per credential when its error changes (never a token).
	Logf func(format string, args ...any)
	// Leader says whether this core replica reads now (several replicas on
	// one Postgres: one reads, the rest wait — two refreshing one OAuth
	// source at once spend a rotated refresh token and the provider revokes
	// the login). nil = a single core, always.
	Leader func(ctx context.Context) bool

	mu   sync.Mutex
	last map[string]string // credential id → last error word ("" = ok)
}

func (q *QuotaReader) now() time.Time {
	if q.Now != nil {
		return q.Now()
	}
	return time.Now()
}

func (q *QuotaReader) interval() time.Duration {
	if q.Interval < QuotaReadMin {
		return QuotaReadEvery
	}
	return q.Interval
}

func (q *QuotaReader) client() *http.Client {
	if q.Client != nil {
		return q.Client
	}
	return &http.Client{Timeout: 20 * time.Second}
}

func (q *QuotaReader) logf(format string, args ...any) {
	if q.Logf != nil {
		q.Logf(format, args...)
	}
}

// Run reads every source now and then every interval, until ctx ends.
func (q *QuotaReader) Run(ctx context.Context) {
	t := time.NewTicker(q.interval())
	defer t.Stop()
	for {
		q.Round(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// Round reads every readable source once, one at a time: github / DeepSeek
// (no windows), a paused pool account and an owner-paused own row are
// skipped, as the hub's reader skips them; a credential read once a round.
func (q *QuotaReader) Round(ctx context.Context) int {
	if q.Leader != nil && !q.Leader(ctx) {
		return 0
	}
	core := q.Core()
	if !core.On() {
		return 0
	}
	if core.Locked() != nil {
		q.logf("credgate quota: the vault is locked, nothing read this round")
		return 0
	}
	creds, err := core.ListSources("")
	if err != nil {
		q.logf("credgate quota: list the sources: %s", oneWord(err))
		return 0
	}
	paused := map[string]bool{}
	var pol map[string]string
	if q.Policies != nil {
		pol, err = q.Policies.Policies("")
		if err != nil {
			// a pause not read is a read of a paused account: one probe
			// token, never a session — read, as before the pause existed
			q.logf("credgate quota: read the pushed pauses: %s", oneWord(err))
		}
	}
	for _, a := range PausedPoolAccounts(pol) {
		paused[a] = true
	}
	seen := map[string]bool{}
	n := 0
	for _, c := range creds {
		if ctx.Err() != nil {
			return n
		}
		if c.Provider == GitHub || c.Provider == DeepSeek || (c.PrincipalID == PoolPrincipal && paused[c.Account]) || OwnPaused(pol, c) {
			continue
		}
		id := core.CredentialID(c)
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		rctx, cancel := context.WithTimeout(ctx, 45*time.Second)
		ev := q.readOne(rctx, core, c)
		cancel()
		q.tell(ev)
		n++
	}
	return n
}

// tell files the event for the hub and logs a change of outcome once.
func (q *QuotaReader) tell(ev QuotaReadEvent) {
	q.mu.Lock()
	if q.last == nil {
		q.last = map[string]string{}
	}
	prev, had := q.last[ev.CredentialID]
	q.last[ev.CredentialID] = ev.Error
	q.mu.Unlock()
	if ev.Error != prev || !had && !ev.OK {
		if ev.OK {
			q.logf("credgate quota: %s/%s read", ev.Provider, ev.Account)
		} else {
			q.logf("credgate quota: %s/%s: %s", ev.Provider, ev.Account, ev.Error)
		}
	}
	if q.Events == nil {
		return
	}
	b, err := json.Marshal(ev)
	if err == nil {
		_, err = q.Events.AddCredgateEvent(corestore.Event{At: ev.At, Kind: EventQuotaRead, Body: string(b)})
	}
	if err != nil {
		q.logf("credgate quota: event for %s/%s: %s", ev.Provider, ev.Account, oneWord(err))
	}
}

func (q *QuotaReader) readOne(ctx context.Context, core Core, c Credential) (ev QuotaReadEvent) {
	ev = QuotaReadEvent{Provider: c.Provider, Owner: c.PrincipalID, Account: c.Account, At: q.now().UTC(),
		AccountUUID: core.AccountUUID(c), CredentialID: core.CredentialID(c), Interval: q.interval()}
	defer func() {
		if err := core.NoteQuotaRead(ev.CredentialID, ev.At, ev.Error); err != nil {
			ev.OK, ev.Error = false, "could not persist quota read status"
			ev.Limits, ev.Quota = nil, nil
		}
	}()
	fail := func(word string) QuotaReadEvent {
		ev.Error = word
		return ev
	}
	id := ev.CredentialID
	acc, err := core.LeaseProbe(ctx, c.PrincipalID, c.Provider, c.Account)
	if err != nil {
		return fail("lease: " + leaseWord(err))
	}
	current, err := core.Source(c.PrincipalID, c.Provider, c.Account)
	if err != nil || current == nil || core.CredentialID(*current) != id {
		return fail("credential changed during read; retry next round")
	}
	switch c.Provider {
	case Claude:
		hc := *q.client()
		capture := &quotaStatus{base: hc.Transport}
		if capture.base == nil {
			capture.base = http.DefaultTransport
		}
		hc.Transport = capture
		url := q.ClaudeURL
		if url == "" {
			url = DirectClaudeQuotaURL
		}
		cl := &limits.Client{HTTP: &hc, MessagesURL: url}
		snap, err := cl.FetchViaInference(ctx, acc.AccessToken)
		if err != nil {
			if capture.region {
				return fail(errQuotaRegion)
			}
			return fail(capture.word("from the messages endpoint"))
		}
		snap.AccountUUID, snap.EndpointID, snap.CredentialLabel = id, QuotaEndpoint, c.Account
		if err := core.FileLimits(snap, ReadingByCore); err != nil {
			return fail("could not file the reading")
		}
		row := *snap
		row.Source = ReadingByCore
		ev.Limits = &row
	case Codex:
		qs, word := q.readCodex(ctx, acc)
		if qs == nil {
			return fail(word)
		}
		qs.AccountUUID, qs.Source, qs.EndpointID, qs.ProfileID = id, model.SourceCodex, QuotaEndpoint, QuotaProfile
		if err := core.FileQuota(*qs); err != nil {
			return fail("could not file the reading")
		}
		ev.Quota = qs
	default:
		return fail("no quota reading for provider " + c.Provider)
	}
	ev.OK = true
	return ev
}

// errQuotaRegion: the upstream refuses this network, not the login — worded
// without «HTTP 403» so the hub never reads it as a bad login.
const errQuotaRegion = "the upstream refuses this core's network (unsupported country/region)"

func (q *QuotaReader) readCodex(ctx context.Context, acc Access) (*model.QuotaSnapshot, string) {
	url := q.CodexURL
	if url == "" {
		url = DirectCodexQuotaURL
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, "upstream unreachable"
	}
	req.Header.Set("Authorization", "Bearer "+acc.AccessToken)
	if acc.AccountID != "" {
		req.Header.Set("ChatGPT-Account-Id", acc.AccountID)
	}
	req.Header.Set("User-Agent", "codex_cli_rs")
	req.Header.Set("Accept", "application/json")
	resp, err := q.client().Do(req)
	if err != nil {
		return nil, "upstream unreachable"
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		// the status only: an upstream body is not ours to pass on
		if resp.StatusCode == http.StatusForbidden && quotaRegion(raw) {
			return nil, errQuotaRegion
		}
		return nil, fmt.Sprintf("HTTP %d from %s", resp.StatusCode, "/chatgpt"+codex.UsagePath)
	}
	qs, err := codex.ParseUsage(raw, q.now().UTC())
	if err != nil {
		return nil, "the usage answer did not parse"
	}
	return qs, ""
}

// quotaStatus sees one read's status (and a region refusal), never its
// bearer or body beyond a 403's.
type quotaStatus struct {
	base   http.RoundTripper
	status int
	region bool
	failed bool
}

func (t *quotaStatus) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := t.base.RoundTrip(r)
	if err != nil {
		t.failed = true
	}
	if resp != nil {
		t.status = resp.StatusCode
		if resp.StatusCode == http.StatusForbidden {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
			resp.Body.Close()
			resp.Body = io.NopCloser(bytes.NewReader(body))
			t.region = quotaRegion(body)
		}
	}
	return resp, err
}

// word is a failed Claude read as a fixed word: the status the upstream
// answered, else that it could not be reached.
func (t *quotaStatus) word(where string) string {
	switch {
	case t.status != 0 && t.status != http.StatusOK:
		return fmt.Sprintf("HTTP %d %s", t.status, where)
	case t.failed || t.status == 0:
		return "upstream unreachable"
	}
	return "HTTP 200 carried no rate-limit headers"
}

func quotaRegion(body []byte) bool { return bytes.Contains(body, []byte("unsupported_country")) }

// leaseWord is a lease's failure as a fixed word the hub's outcome reads
// (authRefused: «reauth_required» is a refused login).
func leaseWord(err error) string {
	var refusal *ProviderRefusal
	switch {
	case errors.Is(err, ErrReauthRequired):
		return "reauth_required"
	case errors.Is(err, ErrLocked):
		return "vault locked"
	case errors.Is(err, ErrRefreshUnavailable):
		return "refresh_unavailable"
	case errors.Is(err, ErrSetupTokenExpired):
		return "setup token expired"
	case errors.Is(err, ErrUpstreamWithdrawn):
		return "the lender withdrew this account"
	case errors.As(err, &refusal):
		return fmt.Sprintf("refresh refused (HTTP %d)", refusal.Status)
	case errors.Is(err, ErrRefreshFailed):
		return "refresh failed"
	}
	return "unavailable"
}

// oneWord is an error for a log line of the core: its first line, bounded.
func oneWord(err error) string {
	s, _, _ := strings.Cut(err.Error(), "\n")
	if len(s) > 200 {
		s = s[:200]
	}
	return s
}
