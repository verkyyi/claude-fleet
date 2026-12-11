package credgate

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
)

// Remote is the Core over HTTP (docs/dev/CRED-GATEWAY.md §5, P1 ③c): the
// hub's side of `ccquota credgate serve`. Every call is one POST to its
// route (wire.go), carrying the hub's caller key and claims signed for that
// one request; the answer is the core's own — a verdict comes back as the
// same error value it is embedded.
//
// When the core cannot be asked (down, timed out, an answer that is not the
// core's, a key it refuses) a call fails with *Unavailable: it Is
// ErrUnavailable and ErrRefreshUnavailable and reads as a 503
// credgate_unavailable — never «no credential», never «revoked»
// (BREAK-IT credgate-down). Only an idempotent route (Route.Idem) is retried.
type Remote struct {
	cfg RemoteConfig

	mu     sync.Mutex
	locked *LockState
	pass   remotePass
}

type remotePass struct {
	at           time.Time
	on           bool
	pub, pubPrev string
}

// RemoteConfig is how the hub reaches its core.
type RemoteConfig struct {
	// URL is the core's base URL (CCQUOTA_FLEET_CREDGATE_URL).
	URL string
	// Key is the hub's caller key (fgk_…); CallerID the caller it belongs to
	// (the claims' iss); SignKey the caller's claims key.
	Key      string
	CallerID string
	SignKey  ed25519.PrivateKey
	// Audience is the core's id (its CCQUOTA_CREDGATE_ID).
	Audience string

	Client *http.Client
	// Timeout for a call (10 s), LongTimeout for a lease that may refresh
	// upstream (30 s); Retries for an idempotent route (2).
	Timeout     time.Duration
	LongTimeout time.Duration
	Retries     int
	Now         func() time.Time
	Logf        func(format string, args ...any)
}

// ClaimsLife is how long the claims of one call live.
const ClaimsLife = 60 * time.Second

// remotePassTTL is how long the pass key state is believed.
const remotePassTTL = time.Minute

// NewRemote is a remote core. It refuses an incomplete configuration.
func NewRemote(cfg RemoteConfig) (*Remote, error) {
	cfg.URL = strings.TrimRight(strings.TrimSpace(cfg.URL), "/")
	switch {
	case cfg.URL == "":
		return nil, errors.New("credgate: remote core needs its URL")
	case credvault.CoreURLOK(cfg.URL) != nil:
		return nil, errors.New("credgate: remote core URL: " + credvault.CoreURLOK(cfg.URL).Error())
	case !strings.HasPrefix(cfg.Key, CallerKeyWord):
		return nil, errors.New("credgate: remote core needs the hub's caller key (fgk_…)")
	case cfg.CallerID == "":
		return nil, errors.New("credgate: remote core needs the hub's caller id")
	case len(cfg.SignKey) != ed25519.PrivateKeySize:
		return nil, errors.New("credgate: remote core needs the hub's claims signing key")
	}
	if cfg.Audience == "" {
		cfg.Audience = "credgate"
	}
	// never follow a redirect: it would carry the key and the claims to
	// whatever host the answer names
	client := &http.Client{}
	if cfg.Client != nil {
		c := *cfg.Client
		client = &c
	}
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	cfg.Client = client
	if cfg.Timeout <= 0 {
		cfg.Timeout = 10 * time.Second
	}
	if cfg.LongTimeout <= 0 {
		cfg.LongTimeout = 30 * time.Second
	}
	if cfg.Retries < 0 {
		cfg.Retries = 0
	} else if cfg.Retries == 0 {
		cfg.Retries = 2
	}
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	if cfg.Logf == nil {
		cfg.Logf = log.Printf
	}
	return &Remote{cfg: cfg}, nil
}

var _ Core = (*Remote)(nil)

func newJTI() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

// Call is one route by name (a Core method's or a server-only GW* route):
// args in order, outs decoded into in order.
func (r *Remote) Call(ctx context.Context, name string, cl *Claims, args []any, outs []any) error {
	return r.call(ctx, name, cl, args, outs)
}

func (r *Remote) call(ctx context.Context, name string, cl *Claims, args []any, outs []any) error {
	rt, ok := RouteOf(name)
	if !ok {
		return fmt.Errorf("%s: %w", name, ErrRemoteUnsupported)
	}
	req := WireRequest{Args: make([]json.RawMessage, 0, len(args))}
	for _, a := range args {
		b, err := json.Marshal(a)
		if err != nil {
			return fmt.Errorf("credgate: %s: encode arguments: %w", name, err)
		}
		req.Args = append(req.Args, b)
	}
	body, err := json.Marshal(req)
	if err != nil {
		return err
	}
	tries := 1
	if rt.Idem {
		tries += r.cfg.Retries
	}
	var last error
	for i := 0; i < tries; i++ {
		if i > 0 {
			select {
			case <-ctx.Done():
				return &Unavailable{Why: name + ": " + ctx.Err().Error()}
			case <-time.After(time.Duration(i) * 200 * time.Millisecond):
			}
		}
		ans, retry, err := r.once(ctx, rt, cl, body)
		if err == nil {
			if ans.Error != nil {
				// the results that came with the error, as the in-process
				// method returns them (④); a short or odd set is left zero
				if len(ans.Out) == len(outs) {
					for j, o := range outs {
						_ = json.Unmarshal(ans.Out[j], o)
					}
				}
				return ans.Error.Err()
			}
			if len(ans.Out) != len(outs) {
				return &Unavailable{Why: fmt.Sprintf("%s: %d results, want %d", name, len(ans.Out), len(outs))}
			}
			for j, o := range outs {
				if err := json.Unmarshal(ans.Out[j], o); err != nil {
					return &Unavailable{Why: fmt.Sprintf("%s: result %d does not decode", name, j)}
				}
			}
			return nil
		}
		last = err
		if !retry {
			break
		}
	}
	return last
}

// once is one attempt: the answer, or why not and whether another attempt
// may help.
func (r *Remote) once(ctx context.Context, rt Route, cl *Claims, body []byte) (*WireAnswer, bool, error) {
	now := r.cfg.Now()
	c := Claims{}
	if cl != nil {
		c = *cl
	}
	c.Iss, c.Aud, c.Act = r.cfg.CallerID, r.cfg.Audience, rt.Act
	c.Iat, c.Exp, c.JTI = now.Unix(), now.Add(ClaimsLife).Unix(), newJTI()
	c.BH = RequestHash(http.MethodPost, rt.Path, body)
	tok, err := SignClaims(r.cfg.SignKey, c)
	if err != nil {
		return nil, false, &Unavailable{Why: rt.Name + ": cannot sign claims"}
	}
	to := r.cfg.Timeout
	if rt.Long {
		to = r.cfg.LongTimeout
	}
	cctx, cancel := context.WithTimeout(ctx, to)
	defer cancel()
	hr, err := http.NewRequestWithContext(cctx, http.MethodPost, r.cfg.URL+rt.Path, bytes.NewReader(body))
	if err != nil {
		return nil, false, &Unavailable{Why: rt.Name + ": bad core URL"}
	}
	hr.Header.Set("Content-Type", "application/json")
	hr.Header.Set("Authorization", "Bearer "+r.cfg.Key)
	hr.Header.Set(ClaimsHeader, tok)
	resp, err := r.cfg.Client.Do(hr)
	if err != nil {
		// the URL and the error's own text are safe; the headers never print
		return nil, true, &Unavailable{Why: rt.Name + ": " + transportWhy(err)}
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 16<<20))
	if err != nil {
		return nil, true, &Unavailable{Why: rt.Name + ": answer cut short"}
	}
	switch {
	case resp.StatusCode == http.StatusOK:
	case resp.StatusCode == http.StatusUnauthorized || resp.StatusCode == http.StatusForbidden:
		var g struct {
			Code string `json:"code"`
		}
		_ = json.Unmarshal(raw, &g)
		return nil, false, &Unavailable{Why: fmt.Sprintf("%s: the core refused the hub (%d %s)", rt.Name, resp.StatusCode, safeCode(g.Code)), Status: resp.StatusCode}
	case resp.StatusCode >= 500:
		return nil, true, &Unavailable{Why: fmt.Sprintf("%s: the core answered %d", rt.Name, resp.StatusCode), Status: resp.StatusCode, Code: answerCode(raw)}
	default:
		return nil, false, &Unavailable{Why: fmt.Sprintf("%s: the core answered %d", rt.Name, resp.StatusCode), Status: resp.StatusCode, Code: answerCode(raw)}
	}
	var ans WireAnswer
	if err := json.Unmarshal(raw, &ans); err != nil {
		return nil, true, &Unavailable{Why: rt.Name + ": the answer is not the core's", Status: resp.StatusCode}
	}
	return &ans, false, nil
}

// answerCode is the "code" of a core's JSON refusal, word characters only;
// "" for an answer that is not one (an ingress's page).
func answerCode(raw []byte) string {
	var g struct {
		Code string `json:"code"`
	}
	if json.Unmarshal(raw, &g) != nil {
		return ""
	}
	return safeCode(g.Code)
}

// safeCode keeps only a code's word characters.
func safeCode(s string) string {
	if len(s) > 40 {
		s = s[:40]
	}
	return strings.Map(func(r rune) rune {
		if r == '_' || r == '-' || r >= 'a' && r <= 'z' || r >= '0' && r <= '9' {
			return r
		}
		return -1
	}, s)
}

func transportWhy(err error) string {
	switch {
	case errors.Is(err, context.DeadlineExceeded):
		return "timed out"
	case errors.Is(err, context.Canceled):
		return "canceled"
	}
	return "unreachable"
}

// lost logs a call whose method has no error to answer with.
func (r *Remote) lost(name string, err error) {
	if err != nil {
		r.cfg.Logf("credgate: remote %s: %v", name, err)
	}
}

// ---- the Core methods written by hand

// On: a remote core is configured.
func (r *Remote) On() bool { return true }

// Locked is the core's lock state as last read; a core that cannot be asked
// keeps its last answer (never a lock it did not report, never «unlocked»
// over a lock it did).
func (r *Remote) Locked() *LockState {
	var ls *LockState
	err := r.call(context.Background(), "Locked", nil, nil, []any{&ls})
	r.mu.Lock()
	defer r.mu.Unlock()
	var rf *Refusal
	if errors.As(err, &rf) && rf.Code == VaultOffCode {
		// a core with no vault holds no key: locked, as a vault with no
		// sealer reads itself (④) — never «unlocked»
		ls, err = &LockState{Reason: "no key"}, nil
	}
	if err != nil {
		r.lost("Locked", err)
		return r.locked
	}
	r.locked = ls
	return ls
}

func (r *Remote) passState() remotePass {
	r.mu.Lock()
	p := r.pass
	r.mu.Unlock()
	if !p.at.IsZero() && r.cfg.Now().Sub(p.at) < remotePassTTL {
		return p
	}
	var on bool
	var pub, prev string
	err := r.call(context.Background(), "PassOn", nil, nil, []any{&on})
	if err == nil {
		err = r.call(context.Background(), "PassPub", nil, nil, []any{&pub})
	}
	if err == nil {
		err = r.call(context.Background(), "PassPubPrev", nil, nil, []any{&prev})
	}
	if err != nil {
		r.lost("PassOn", err)
		if p.at.IsZero() {
			// never read: passes are on, so each call says «unavailable»
			// itself rather than «passes are off»
			p.on = true
		}
		return p
	}
	p = remotePass{at: r.cfg.Now(), on: on, pub: pub, pubPrev: prev}
	r.mu.Lock()
	r.pass = p
	r.mu.Unlock()
	return p
}

func (r *Remote) PassOn() bool        { return r.passState().on }
func (r *Remote) PassPub() string     { return r.passState().pub }
func (r *Remote) PassPubPrev() string { return r.passState().pubPrev }

// ImportBrowser hands the core a function to call back: not on the wire
// (§2.16's LoginFinish / ImportToken is its form, left to P2).
func (r *Remote) ImportBrowser(context.Context, string, string, string, string, bool, func() (Secret, Access, error)) (*Credential, bool, error) {
	return nil, false, fmt.Errorf("ImportBrowser: %w", ErrRemoteUnsupported)
}

func (r *Remote) SealNote(note any, principal, kind string) ([]byte, error) {
	raw, err := json.Marshal(note)
	if err != nil {
		return nil, err
	}
	var blob []byte
	err = r.call(context.Background(), "SealNote", nil, []any{json.RawMessage(raw), principal, kind}, []any{&blob})
	return blob, err
}

func (r *Remote) OpenNote(blob []byte, note any, principal, kind string) error {
	var raw json.RawMessage
	if err := r.call(context.Background(), "OpenNote", nil, []any{blob, nil, principal, kind}, []any{&raw}); err != nil {
		return err
	}
	return json.Unmarshal(raw, note)
}

// UnavailableReason is a pass check's reason when the core could not be
// asked: not «revoked», not «expired».
const UnavailableReason = "credgate_unavailable"

func (r *Remote) VerifyPass(tok, wantPrincipal, wantProvider string, fresh bool, now time.Time) (PassView, *PassClaims) {
	var v PassView
	var c *PassClaims
	if err := r.call(context.Background(), "VerifyPass", nil, []any{tok, wantPrincipal, wantProvider, fresh, now}, []any{&v, &c}); err != nil {
		r.lost("VerifyPass", err)
		return PassView{Reason: UnavailableReason}, nil
	}
	return v, c
}

func (r *Remote) ParsePass(tok string, now time.Time) (*PassClaims, string) {
	var c *PassClaims
	var why string
	if err := r.call(context.Background(), "ParsePass", nil, []any{tok, now}, []any{&c, &why}); err != nil {
		r.lost("ParsePass", err)
		return nil, UnavailableReason
	}
	return c, why
}

func (r *Remote) VerifyRelayPass2(tok string, now time.Time) (*RelayPass2Claims, string) {
	var c *RelayPass2Claims
	var why string
	if err := r.call(context.Background(), "VerifyRelayPass2", nil, []any{tok, now}, []any{&c, &why}); err != nil {
		r.lost("VerifyRelayPass2", err)
		return nil, UnavailableReason
	}
	return c, why
}

// ForgetPass waits for the core's answer — every attempt of the call (10 s,
// retried twice by default). The hub does not call it: its writes go through
// api credForget, which waits at most a second and asks again what the core
// missed (L11 of #5896's second review, BREAK-IT credgate-core-hangs).
func (r *Remote) ForgetPass(id string) {
	r.lost("ForgetPass", r.call(context.Background(), "ForgetPass", nil, []any{id}, nil))
}

// ---- the routes only a remote core has

// PushPolicy / PushBudget replace one pushed document; applied false = the
// same version was already there (a retry). A lower version is ErrStaleDoc.
func (r *Remote) PushPolicy(ctx context.Context, key string, body []byte, version int64) (bool, error) {
	return r.push(ctx, GWPutPolicy, key, body, version)
}

func (r *Remote) PushBudget(ctx context.Context, key string, body []byte, version int64) (bool, error) {
	return r.push(ctx, GWPutBudget, key, body, version)
}

func (r *Remote) push(ctx context.Context, route, key string, body []byte, version int64) (bool, error) {
	var applied bool
	doc := struct {
		Key     string `json:"key"`
		Body    string `json:"body"`
		Version int64  `json:"version"`
	}{key, string(body), version}
	err := r.call(ctx, route, nil, []any{doc}, []any{&applied})
	return applied, err
}

// DropPolicy / DropBudget delete a document no newer than version.
func (r *Remote) DropPolicy(ctx context.Context, key string, version int64) (bool, error) {
	var gone bool
	err := r.call(ctx, GWDeletePolicy, nil, []any{key, version}, []any{&gone})
	return gone, err
}

func (r *Remote) DropBudget(ctx context.Context, key string, version int64) (bool, error) {
	var gone bool
	err := r.call(ctx, GWDeleteBudget, nil, []any{key, version}, []any{&gone})
	return gone, err
}

// PolicyStamps / BudgetStamps are what the core holds: key → version and
// the body's sha256.
func (r *Remote) PolicyStamps(ctx context.Context) (map[string]DocStamp, error) {
	var out map[string]DocStamp
	err := r.call(ctx, GWPolicyKeys, nil, nil, []any{&out})
	return out, err
}

func (r *Remote) BudgetStamps(ctx context.Context) (map[string]DocStamp, error) {
	var out map[string]DocStamp
	err := r.call(ctx, GWBudgetKeys, nil, nil, []any{&out})
	return out, err
}

// StampsMaxKeys bounds the keys one PolicyStampsOf / BudgetStampsOf names.
const StampsMaxKeys = 512

// PolicyStampsOf / BudgetStampsOf are what the core holds of these keys alone
// (absent: not held). A core older than this answers it as a refusal (one
// argument too many): the caller reads every stamp instead.
func (r *Remote) PolicyStampsOf(ctx context.Context, keys []string) (map[string]DocStamp, error) {
	var out map[string]DocStamp
	err := r.call(ctx, GWPolicyKeys, nil, []any{keys}, []any{&out})
	return out, err
}

func (r *Remote) BudgetStampsOf(ctx context.Context, keys []string) (map[string]DocStamp, error) {
	var out map[string]DocStamp
	err := r.call(ctx, GWBudgetKeys, nil, []any{keys}, []any{&out})
	return out, err
}

// PolicyBump / BudgetBump raise the version of documents the core holds
// with the same text (DocBump; at most StampsMaxKeys a call): key → BumpOther,
// BumpRaised or BumpNewer. Nothing else moves — no hold is dropped, no cached
// verdict forgotten: the text is the same. A core older than this answers 404
// (the caller keeps trusting the older version, as before).
func (r *Remote) PolicyBump(ctx context.Context, docs []DocBump) (map[string]int, error) {
	var out map[string]int
	err := r.call(ctx, GWBumpPolicy, nil, []any{docs}, []any{&out})
	return out, err
}

func (r *Remote) BudgetBump(ctx context.Context, docs []DocBump) (map[string]int, error) {
	var out map[string]int
	err := r.call(ctx, GWBumpBudget, nil, []any{docs}, []any{&out})
	return out, err
}

// PolicyFloor / BudgetFloor raise a document table's floor to version (never
// lower it) and answer it: from then on the core refuses a push or a drop
// below it as stale (ErrStaleDoc). A hub sets it after a pass at version
// carried every document of that table, then looks once more (§5.8 L1). A
// version more than FloorAhead above the highest the table holds is set to
// that much (#5916 review M-F1: a floor is the hub's read, never a clock); 0
// only reads it (nothing written); so
// the answer may be below version — or above it, when the core's floor is
// already higher (the hub's counter went back: it jumps past it). A core
// older than this answers 404.
func (r *Remote) PolicyFloor(ctx context.Context, version int64) (int64, error) {
	var out int64
	err := r.call(ctx, GWFloorPolicy, nil, []any{version}, []any{&out})
	return out, err
}

func (r *Remote) BudgetFloor(ctx context.Context, version int64) (int64, error) {
	var out int64
	err := r.call(ctx, GWFloorBudget, nil, []any{version}, []any{&out})
	return out, err
}

// RemoteEvent is one outbox entry the hub pulls.
type RemoteEvent struct {
	ID   int64     `json:"id"`
	At   time.Time `json:"at"`
	Kind string    `json:"kind"`
	Body string    `json:"body"`
}

// Events pulls up to limit events after id after.
func (r *Remote) Events(ctx context.Context, after int64, limit int) ([]RemoteEvent, error) {
	var evs []RemoteEvent
	err := r.call(ctx, GWEvents, nil, []any{after, limit}, []any{&evs})
	return evs, err
}

// RevokeEndpointPasses is RevokeEndpoint, as the Core method: the core
// revokes on its own clock (its route's server half), so now stays here.
func (r *Remote) RevokeEndpointPasses(endpointID, by, reason string, _ time.Time) (int, error) {
	return r.RevokeEndpoint(context.Background(), endpointID, by, reason)
}

// RevokeEndpoint revokes every live pass an endpoint holds (idempotent).
func (r *Remote) RevokeEndpoint(ctx context.Context, endpointID, by, reason string) (int, error) {
	var n int
	err := r.call(ctx, GWRevokeEndpoint, nil, []any{endpointID, by, reason}, []any{&n})
	return n, err
}

// HoldStale tells the core that the document hk ("<half> <key>") has been
// refused past the hub's window: the passes scope names are held — resolve
// and renew answer credgate_stale, retryable, nothing revoked — for ttl on
// the core's clock (at most StaleHoldMax), or until the core takes a push of
// hk. ttl 0 lifts the hold; ttl < 0 lifts it unless the hub asserted it
// within -ttl (the lifter saw the core take hk that long ago — a lift never
// undoes a newer assertion, L4 of #5896's second review; an older core reads
// it as 0). Idempotent: the hub asserts it again each pass while the refusal
// lasts (CRED-GATEWAY §5.8 M1). held: hk is held after the call.
func (r *Remote) HoldStale(ctx context.Context, hk string, scope PassScope, ttl time.Duration) (bool, error) {
	var held bool
	err := r.call(ctx, GWHoldStale, nil, []any{hk, scope, ttl}, []any{&held})
	return held, err
}

// Rekey moves the core's rows from one principal to another (idempotent).
func (r *Remote) Rekey(ctx context.Context, from, to string) (map[string]int64, error) {
	var moved map[string]int64
	err := r.call(ctx, GWRekey, nil, []any{from, to}, []any{&moved})
	return moved, err
}

// LedgerRow is one ledger row with its id.
type LedgerRow struct {
	ID int64 `json:"id"`
	PoolUsage
}

// Ledger reads up to limit pool usage rows with id > after, in id order.
func (r *Remote) Ledger(ctx context.Context, after int64, limit int) ([]LedgerRow, error) {
	var rows []LedgerRow
	err := r.call(ctx, GWLedger, nil, []any{after, limit}, []any{&rows})
	return rows, err
}
