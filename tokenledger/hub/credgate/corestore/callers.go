package corestore

import (
	"errors"
	"time"
)

// The core's own tables (docs/dev/CRED-GATEWAY.md §3.2 «核心必须自己持久化的»,
// §5.2): who may call it, with which keys, and what callers pushed — source
// policies, budget rules — plus the events it owes them. Only a remote core
// (P1 ③) reads them; an embedded core's policies and budgets stay in the
// hub's fleet_settings, and these tables are created empty beside it.

// Caller is one caller record (§5.2): a key holder, what it may sign for and
// do, and what it owns. List fields are stored as JSON arrays.
type Caller struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	// PublicKey is the caller's Ed25519 public key (base64) its claims are
	// verified with; "" = it signs none (a self-only caller).
	PublicKey string `json:"public_key,omitempty"`
	// Subjects are the subject prefixes it may sign claims for ("p:*",
	// "svc:<name>").
	Subjects []string `json:"subjects,omitempty"`
	Scopes   []string `json:"scopes,omitempty"`
	// Sources are its own sources / pools; Budgets its own ceiling
	// ("<span>=<tokens>", credgate.CallerBudgetDoc — held beside a pushed
	// svc:<id> document, the stricter wins); Tenants a service's tenant list.
	// There is no fallback field (⑤a): the Bedrock fallback is the full
	// range's, its switch and cap pushed by the hub (decision 10); no route
	// a narrow caller reaches could read one. The table's column stays unread.
	Sources   []string  `json:"sources,omitempty"`
	Budgets   []string  `json:"budgets,omitempty"`
	Tenants   []string  `json:"tenants,omitempty"`
	Enabled   bool      `json:"enabled"`
	CreatedAt time.Time `json:"created_at"`
	UpdatedAt time.Time `json:"updated_at"`
}

// CallerKey is one caller key (fgk_<prefix>_<random>). Only the whole key's
// sha256 and its prefix are kept; the key itself is shown once at mint.
type CallerKey struct {
	Prefix    string     `json:"prefix"`
	CallerID  string     `json:"caller_id"`
	SHA256    string     `json:"-"`
	CreatedAt time.Time  `json:"created_at"`
	ExpiresAt *time.Time `json:"expires_at,omitempty"`
	RevokedAt *time.Time `json:"revoked_at,omitempty"`
}

// Live says whether k still opens the core at t.
func (k CallerKey) Live(t time.Time) bool {
	return k.RevokedAt == nil && (k.ExpiresAt == nil || k.ExpiresAt.After(t))
}

// MaxLiveCallerKeys is how many keys a caller may hold at once — two, so one
// can be rotated in before the other is revoked (§5.2).
const MaxLiveCallerKeys = 2

// Doc is one pushed document: a source policy (key = an opaque policy key,
// "p:<pid>", "m:<machine>", "mode") or a subject's budget rules (key = the
// subject). Body is the JSON as pushed; the store never parses it. A push is
// a whole replacement carrying a version that only grows (§2.12).
type Doc struct {
	Key       string    `json:"key"`
	Body      string    `json:"body"`
	Version   int64     `json:"version"`
	UpdatedAt time.Time `json:"updated_at"`
}

// Event is one entry of the core's outbox (§2.11): an audit line, an alert, a
// re-login notice, «credentials changed». A caller pulls them in id order
// and dedups by id; Body is JSON, opaque here.
type Event struct {
	ID   int64     `json:"id"`
	At   time.Time `json:"at"`
	Kind string    `json:"kind"`
	Body string    `json:"body"`
}

var (
	ErrNoCaller       = errors.New("no such caller")
	ErrNoCallerKey    = errors.New("no such caller key")
	ErrCallerKeyLimit = errors.New("caller already holds two live keys: revoke one first")
	// ErrStaleDoc refuses a push whose version is not above the stored one
	// (an equal version with the same body is an idempotent retry, not this).
	ErrStaleDoc = errors.New("a newer version of this document is stored")
)

// CallerStore is the core's own tables (credgate_*).
type CallerStore interface {
	// credgate_callers
	PutCredgateCaller(c Caller, at time.Time) error
	CredgateCaller(id string) (*Caller, error)
	CredgateCallers() ([]Caller, error)

	// credgate_caller_keys
	AddCredgateCallerKey(k CallerKey) error
	CredgateCallerKeyBySHA(sha string) (*CallerKey, error)
	CredgateCallerKeys(callerID string) ([]CallerKey, error)
	RevokeCredgateCallerKey(prefix string, at time.Time) (bool, error)

	// credgate_policies
	PutCredgatePolicy(d Doc) (applied bool, err error)
	CredgatePolicy(key string) (*Doc, error)
	CredgatePolicies(prefix string) ([]Doc, error)
	DeleteCredgatePolicy(key string, version int64) (bool, error)

	// credgate_budgets
	PutCredgateBudget(d Doc) (applied bool, err error)
	CredgateBudget(subject string) (*Doc, error)
	CredgateBudgets(prefix string) ([]Doc, error)
	DeleteCredgateBudget(subject string, version int64) (bool, error)
	PruneCredgateTombstones(before time.Time) (int, error)
	// the tables' floors: a push or drop below one is stale (§5.8 L1)
	SetCredgateDocFloor(table string, version int64) (int64, error)
	BumpCredgateDoc(table, key, body string, from, to int64) (bool, error)
	CredgateDocFloor(table string) (int64, error)
	CredgateDocTop(table string) (int64, error)

	// credgate_events
	AddCredgateEvent(e Event) (int64, error)
	CredgateEventsAfter(after int64, limit int) ([]Event, error)
	PruneCredgateEvents(before time.Time) (int, error)
}
