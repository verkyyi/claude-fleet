package credgate

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/codex"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/limits"
)

// The subscription sign-in and the setup-token import (docs/dev/CRED-GATEWAY.md
// §2.16, P2b). The providers' own PKCE flow, as their CLIs run it: the
// verifier and the authorize URL are minted here, the person signs in on the
// provider's page in their own browser and pastes back what it hands them,
// and the code is exchanged for the refresh token here. With a remote core
// all of it is the core's — the hub never sees the verifier, the code's
// answer or the token — and the hub keeps who may sign in, the words, the
// audit and the broadcast. An embedded hub runs the same halves itself
// (hub/api me_subs.go, admin_subs.go) through the helpers below.

// The providers' own sign-in: Claude Code's claude.ai login (its manual-code
// redirect), Codex's ChatGPT login.
const (
	ClaudeAuthorizeURL = "https://claude.ai/oauth/authorize"
	ClaudeCodeRedirect = "https://platform.claude.com/oauth/code/callback"
	ClaudeLoginScope   = "user:profile user:inference user:sessions:claude_code"
	CodexAuthorizeURL  = "https://auth.openai.com/oauth/authorize"
	CodexRedirect      = "http://localhost:1455/auth/callback"
	CodexLoginScope    = "openid profile email offline_access"

	// LoginTTL is how long a started sign-in may be finished.
	LoginTTL = 10 * time.Minute
)

// The two sign-ins: a member's own subscription (sealed to and owned by the
// member) and an admin's pool import (sealed to the admin, owned by the
// pool). Each kind's note opens only as that kind.
const (
	LoginOwn  = "own"
	LoginPool = "pool"

	// the notes' sealed purposes — the same as the hub's own since #4035
	OwnLoginPurpose  = "me-sub-login"
	PoolLoginPurpose = "admin-pool-login"
)

// PoolOwner is the pool's principal (store.PoolPrincipal).
const PoolOwner = "pool"

// LoginNote is the sealed half of one sign-in, carried by the browser.
type LoginNote struct {
	Provider string    `json:"p"`
	Account  string    `json:"a"`
	Verifier string    `json:"v"`
	State    string    `json:"s"`
	Expires  time.Time `json:"e"`
	Again    bool      `json:"g,omitempty"`
}

// LoginStarted is a started sign-in: the sealed flow the browser carries,
// the provider's page and what to paste back (code | url).
type LoginStarted struct {
	Flow         string    `json:"flow"`
	AuthorizeURL string    `json:"authorize_url"`
	Paste        string    `json:"paste"`
	ExpiresAt    time.Time `json:"expires_at"`
}

// TokenAnswer is the providers' answer to a sign-in's exchange.
type TokenAnswer struct {
	AccessToken  string `json:"access_token"`
	RefreshToken string `json:"refresh_token"`
	IDToken      string `json:"id_token"`
	ExpiresIn    int64  `json:"expires_in"`
	Scope        string `json:"scope"`
	Account      struct {
		UUID string `json:"uuid"`
	} `json:"account"`
	Error string `json:"error"`
}

// RandURL is n random bytes, base64url.
func RandURL(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

// AuthorizeURL is the provider's sign-in page for note, and what the person
// pastes back: Claude shows a code, ChatGPT redirects to a localhost address.
func AuthorizeURL(note LoginNote) (auth, paste string) {
	sum := sha256.Sum256([]byte(note.Verifier))
	q := url.Values{"response_type": {"code"}, "code_challenge": {base64.RawURLEncoding.EncodeToString(sum[:])},
		"code_challenge_method": {"S256"}, "state": {note.State}}
	paste = "code"
	if note.Provider == Claude {
		q.Set("code", "true")
		q.Set("client_id", ClaudeClientID)
		q.Set("redirect_uri", ClaudeCodeRedirect)
		q.Set("scope", ClaudeLoginScope)
		auth = ClaudeAuthorizeURL + "?" + q.Encode()
	} else {
		q.Set("client_id", CodexClientID)
		q.Set("redirect_uri", CodexRedirect)
		q.Set("scope", CodexLoginScope)
		q.Set("id_token_add_organizations", "true")
		q.Set("codex_cli_simplified_flow", "true")
		auth, paste = CodexAuthorizeURL+"?"+q.Encode(), "url"
	}
	return auth, paste
}

// PastedCode is the authorization code in what the person pasted — Claude's
// «code#state», ChatGPT's redirect address (or either bare code) — checked
// against the sign-in's state when it carries one.
func PastedCode(provider, paste, state string) (string, error) {
	paste = strings.TrimSpace(paste)
	code, got := paste, ""
	if u, err := url.Parse(paste); err == nil && u.Scheme != "" && u.RawQuery != "" {
		q := u.Query()
		if e := q.Get("error"); e != "" {
			return "", fmt.Errorf("登录页说：%s", e)
		}
		code, got = q.Get("code"), q.Get("state")
	} else if c, st, ok := strings.Cut(paste, "#"); ok {
		code, got = c, st
	}
	if code == "" || strings.ContainsAny(code, " \t\n") || len(code) > 2048 {
		return "", errors.New("没接上：贴的不像登录页给的代码。重新打开登录页，整串复制过来")
	}
	if got != "" && got != state {
		return "", errors.New("这串来自另一次登录：用这次打开的登录页再来一次")
	}
	return code, nil
}

// ExchangeForm is the token request that turns code into note's tokens.
func ExchangeForm(note LoginNote, code string) (map[string]string, string) {
	form := map[string]string{"grant_type": "authorization_code", "code": code, "code_verifier": note.Verifier}
	if note.Provider == Claude {
		form["client_id"], form["redirect_uri"], form["state"] = ClaudeClientID, ClaudeCodeRedirect, note.State
		return form, ""
	}
	form["client_id"], form["redirect_uri"] = CodexClientID, CodexRedirect
	return form, control.OAuthEncodingForm
}

// ClaudeSetupProbe asks Anthropic's messages endpoint (messagesURL; "" =
// the API's own) whether a setup-token is good, from this process's own
// network: 200 or 429 — good (a capped account answers 429); 401 — the
// token is refused; anything else, a 403 too (a refused region, an
// organisation's policy, a WAF: it cannot tell which), could not be checked. Only the status and a 403's body are
// read; the token is never logged.
func ClaudeSetupProbe(client *http.Client, messagesURL string) SetupProbe {
	if client == nil {
		client = &http.Client{Timeout: 20 * time.Second}
	}
	return func(ctx context.Context, token string) error {
		c := *client
		base := c.Transport
		if base == nil {
			base = http.DefaultTransport
		}
		capture := &probeStatus{base: base}
		c.Transport = capture
		probe := &limits.Client{HTTP: &c, MessagesURL: messagesURL}
		_, _ = probe.FetchViaInference(ctx, token)
		switch {
		case capture.status == 200 || capture.status == 429:
			return nil
		case capture.status == 401:
			return ErrTokenInvalid
		case capture.status == 403 && capture.region:
			return errors.New("the provider refuses this network's region")
		case capture.status == 0:
			return errors.New("the provider could not be reached")
		}
		return fmt.Errorf("the provider answered %d", capture.status)
	}
}

// probeStatus observes only a probe's status (and whether a 403 refuses the
// network's region), never the request's bearer.
type probeStatus struct {
	base   http.RoundTripper
	status int
	region bool
}

func (t *probeStatus) RoundTrip(r *http.Request) (*http.Response, error) {
	resp, err := t.base.RoundTrip(r)
	if resp != nil {
		t.status = resp.StatusCode
		if resp.StatusCode == 403 {
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
			resp.Body.Close()
			resp.Body = io.NopCloser(bytes.NewReader(body))
			t.region = bytes.Contains(body, []byte("unsupported_country"))
		}
	}
	return resp, err
}

// Aliases of the vault's sign-in parts.
type (
	Exchanger  = credvault.Exchanger
	SetupProbe = credvault.SetupProbe
)

// ErrTokenInvalid: the provider refused the token itself.
var ErrTokenInvalid = credvault.ErrTokenInvalid

// DirectExchange posts a sign-in's code exchange from this process's own
// network (urls overrides a provider's token endpoint).
func DirectExchange(urls map[string]string) Exchanger { return credvault.DirectExchange(urls) }

// The sign-in's refusals: the status and code a route answers (the hub maps
// each code to its own words). Messages are fixed — no provider body or
// error text crosses (⑤b).
const (
	CodeLoginExpired     = "login_expired"     // 410: the flow is not this caller's, was tampered with, or ran out
	CodeLoginUsed        = "login_used"        // 410: the flow was finished already
	CodeLoginClaudeWeb   = "login_claude_web"  // 410/400: a pool Claude subscription comes in by setup-token only
	CodeLoginPaste       = "login_paste"       // 422: what was pasted is not this sign-in's code
	CodeLoginRefused     = "login_refused"     // 422: the provider refused the code
	CodeLoginUpstream    = "login_upstream"    // 502: the provider could not be asked
	CodeLoginState       = "login_state"       // 503: the one-time state could not be checked
	CodeLoginUnsupported = "login_unsupported" // 501: this core does not exchange or probe (not configured)
	CodeTokenInvalid     = "token_invalid"     // 422 (400 on put): the provider refused the token
	CodeTokenUnchecked   = "token_unchecked"   // 502: the token could not be checked; nothing saved
	CodeTokenUnsaved     = "token_unsaved"     // 503 (put): the token rotated, the new one could not be stored
	CodeSecretBad        = "secret_bad"        // 400 (put): a secret Put refuses (Validate's own words)
	CodeStoreFailed      = "store_failed"      // 503 (put): the core's store failed; nothing changed
	CodeTokenSpent       = "token_spent"       // 409 (put): a stored credential already rotated this refresh token
)

var oauthErrWord = regexp.MustCompile(`^[a-z_]{1,40}$`)

func loginPurpose(kind string) (string, bool) {
	switch kind {
	case LoginOwn:
		return OwnLoginPurpose, true
	case LoginPool:
		return PoolLoginPurpose, true
	}
	return "", false
}

// offVault is a vault-less core's answer, the same both ways (the server's
// VaultOff refusal).
func offVault() error {
	return refuse(503, VaultOffCode, "the credential vault is off on this core")
}

func (e embedded) loginNow() time.Time {
	if e.v != nil && e.v.Now != nil {
		return e.v.Now()
	}
	return time.Now()
}

// LoginStart seals a new sign-in for principal: kind LoginOwn (the member's
// own) or LoginPool (an admin's pool import, Codex only). Whether principal
// may sign in, and whether the account exists, is the caller's to have
// checked (§2.16: the core does not judge who may import).
func (e embedded) LoginStart(kind, principal, provider, account string, again bool) (LoginStarted, error) {
	if e.v == nil {
		return LoginStarted{}, offVault()
	}
	purpose, ok := loginPurpose(kind)
	if !ok || principal == "" || account == "" || (provider != Claude && provider != Codex) {
		return LoginStarted{}, refuse(400, "login_bad", "a sign-in is own|pool, for claude|codex, with an account")
	}
	if kind == LoginPool && provider == Claude {
		return LoginStarted{}, refuse(400, CodeLoginClaudeWeb, "a pool Claude subscription comes in by setup-token")
	}
	note := LoginNote{Provider: provider, Account: account, Again: again, Verifier: RandURL(32), State: RandURL(16),
		Expires: e.loginNow().Add(LoginTTL).UTC()}
	blob, err := e.SealNote(note, principal, purpose)
	if err != nil {
		return LoginStarted{}, err
	}
	auth, paste := AuthorizeURL(note)
	return LoginStarted{Flow: base64.RawURLEncoding.EncodeToString(blob), AuthorizeURL: auth, Paste: paste, ExpiresAt: note.Expires}, nil
}

// LoginFinish finishes one sign-in principal started: opens its flow, spends
// its one-time state, exchanges the pasted code from this process's network
// and keeps the subscription — the member's own (Put) or the pool's
// (ImportBrowser: an existing name or the same credential answers as it
// does there). Returns the stored row and whether it was already there.
func (e embedded) LoginFinish(ctx context.Context, kind, principal, flow, paste string) (*Credential, bool, error) {
	purpose, ok := loginPurpose(kind)
	if !ok {
		return nil, false, refuse(400, "login_bad", "a sign-in is own|pool")
	}
	if e.v == nil {
		return nil, false, offVault()
	}
	now := e.loginNow()
	expired := refuse(410, CodeLoginExpired, "the sign-in ran out or is not this caller's")
	blob, err := base64.RawURLEncoding.DecodeString(flow)
	if err != nil {
		return nil, false, expired
	}
	var note LoginNote
	if err := e.OpenNote(blob, &note, principal, purpose); err != nil {
		if errors.Is(err, ErrLocked) {
			return nil, false, err
		}
		return nil, false, expired
	}
	if now.After(note.Expires) || (note.Provider != Claude && note.Provider != Codex) || note.Account == "" {
		return nil, false, expired
	}
	if kind == LoginPool && note.Provider == Claude { // a flow started before Claude's web sign-in was taken out
		return nil, false, refuse(410, CodeLoginClaudeWeb, "a pool Claude subscription comes in by setup-token")
	}
	code, err := PastedCode(note.Provider, paste, note.State)
	if err != nil {
		// the words are the core's own, about the person's own paste
		return nil, false, refuse(422, CodeLoginPaste, err.Error())
	}
	if e.v.Exchange == nil {
		return nil, false, refuse(501, CodeLoginUnsupported, "this core exchanges no sign-in code")
	}
	used, err := e.SpendLoginState(note.State, note.Expires, now)
	if err != nil {
		return nil, false, refuse(503, CodeLoginState, "the sign-in's state cannot be checked")
	}
	if !used {
		return nil, false, refuse(410, CodeLoginUsed, "this sign-in was finished already")
	}
	form, enc := ExchangeForm(note, code)
	status, raw, err := e.v.Exchange(ctx, note.Provider, form, enc)
	if err != nil || status >= 500 {
		return nil, false, refuse(502, CodeLoginUpstream, "the provider's sign-in service could not be asked")
	}
	var ans TokenAnswer
	_ = json.Unmarshal(raw, &ans)
	if status != 200 || ans.AccessToken == "" || ans.RefreshToken == "" {
		why := fmt.Sprintf("HTTP %d", status)
		if status == 200 {
			why = "no tokens"
		} else if oauthErrWord.MatchString(ans.Error) {
			why = ans.Error // the provider's OAuth error code, a word
		}
		return nil, false, refuse(422, CodeLoginRefused, why)
	}
	sec := Secret{RefreshToken: ans.RefreshToken, Scopes: strings.Fields(ans.Scope)}
	acc := Access{AccessToken: ans.AccessToken, Scopes: sec.Scopes}
	if ans.ExpiresIn > 0 {
		exp := now.Add(time.Duration(ans.ExpiresIn) * time.Second).UTC()
		acc.ExpiresAt = &exp
	}
	if note.Provider == Claude {
		sec.AccountUUID = ans.Account.UUID
	} else {
		sec.IDToken, sec.AccountID, sec.SubscriptionType = ans.IDToken, codex.AccountIDFromIDToken(ans.IDToken), codex.PlanFromIDToken(ans.IDToken)
		acc.IDToken, acc.AccountID, acc.SubscriptionType = sec.IDToken, sec.AccountID, sec.SubscriptionType
		if acc.ExpiresAt == nil {
			acc.ExpiresAt = JWTExpiry(ans.AccessToken)
		}
	}
	if kind == LoginPool {
		return e.v.ImportBrowser(ctx, PoolOwner, note.Provider, note.Account, ans.RefreshToken, note.Again,
			func() (Secret, Access, error) { return sec, acc, sec.Validate(note.Provider) })
	}
	if err := e.v.Put(principal, note.Provider, note.Account, sec); err != nil {
		if errors.Is(err, ErrLocked) {
			return nil, false, err
		}
		return nil, false, refuse(422, CodeLoginRefused, "the provider's answer is not a whole credential")
	}
	c, err := e.v.Store.Credential(principal, note.Provider, note.Account)
	if err != nil {
		return nil, false, err
	}
	return c, false, nil
}

// ImportToken validates a pasted token against its provider from this
// process's network — a Claude setup-token by a probe of the messages
// endpoint, a Codex refresh token by a refresh — and keeps it under owner
// as ImportBrowser does. A refused token is CodeTokenInvalid and nothing is
// kept; one that could not be checked is CodeTokenUnchecked. A Claude
// setup-token is kept with expires_at one SetupTokenLife from now
// (ConnectedSetupToken): the paste states none.
func (e embedded) ImportToken(ctx context.Context, owner, provider, account, token string, again bool) (*Credential, bool, error) {
	if e.v == nil {
		return nil, false, offVault()
	}
	token = strings.TrimSpace(token)
	if owner == "" || account == "" || token == "" || (provider != Claude && provider != Codex) {
		return nil, false, refuse(400, "token_bad", "a token import is for claude|codex, with an owner, an account and a token")
	}
	return e.v.ImportBrowser(ctx, owner, provider, account, token, again, func() (Secret, Access, error) {
		return e.checkToken(ctx, provider, token)
	})
}

// checkToken is ImportToken's validation (the hub's validateAdminToken,
// direct).
func (e embedded) checkToken(ctx context.Context, provider, token string) (Secret, Access, error) {
	invalid := refuse(422, CodeTokenInvalid, "the provider refused the token")
	unchecked := refuse(502, CodeTokenUnchecked, "the token could not be checked; nothing was saved")
	if provider == Codex {
		if e.v.Refresher == nil {
			return Secret{}, Access{}, refuse(501, CodeLoginUnsupported, "this core refreshes nothing")
		}
		acc, sec, err := e.v.Refresher.Refresh(ctx, provider, Secret{RefreshToken: token})
		if err != nil {
			var pr *ProviderRefusal
			if errors.As(err, &pr) && pr.Status < 500 {
				return sec, acc, invalid
			}
			return sec, acc, unchecked
		}
		if sec.AccountID == "" {
			sec.AccountID = codex.AccountIDFromIDToken(sec.IDToken)
		}
		if sec.SubscriptionType == "" {
			sec.SubscriptionType = codex.PlanFromIDToken(sec.IDToken)
		}
		acc.AccountID, acc.SubscriptionType = sec.AccountID, sec.SubscriptionType
		if acc.AccessToken == "" || sec.AccountID == "" {
			return sec, acc, invalid
		}
		return sec, acc, nil
	}
	// No end is pasted with a setup token: the row records the latest it can
	// be, so it is leased and reminded about like one whose end was stated.
	sec := ConnectedSetupToken(token, e.loginNow())
	if sec.Validate(provider) != nil {
		return sec, Access{}, invalid
	}
	if e.v.ProbeSetup == nil {
		return sec, Access{}, refuse(501, CodeLoginUnsupported, "this core probes no setup-token")
	}
	switch err := e.v.ProbeSetup(ctx, token); {
	case err == nil:
		return sec, Access{}, nil
	case errors.Is(err, ErrTokenInvalid):
		return sec, Access{}, invalid
	}
	return sec, Access{}, unchecked
}

// PutChecked is Put after asking the provider (§5.8, P2b): a Claude
// setup-token is probed; a Claude or Codex refresh token is refreshed through
// the vault's own locked road (credvault.PutRefreshed — never alongside a
// lease's refresh of the same token, and a token the principal already
// stores is not refreshed again), and the secret the refresh hands back
// (refresh tokens rotate) is what is kept — retried, off the caller's cancel,
// since the pasted token is spent once the provider answered. A refused token
// is CodeTokenInvalid (400, nothing kept), one that could not be checked
// CodeTokenUnchecked (502, nothing kept), a secret Put would refuse
// CodeSecretBad (400), a store that fails CodeStoreFailed (503) —
// CodeTokenUnsaved (503) when it fails after the token rotated, and a refresh
// token a stored credential already rotated CodeTokenSpent (409, nothing
// kept, nothing refreshed). Anything that fails before the refresh — a lock,
// the store, a stored row the core cannot open — is CodeStoreFailed: the
// token was not used. A Bedrock
// key, a GitHub or a DeepSeek one is kept as Put keeps it — nothing to probe
// here.
func (e embedded) PutChecked(ctx context.Context, principal, provider, account string, s Secret) error {
	if e.v == nil {
		return offVault()
	}
	bedrock := s.AWSAccessKeyID != "" || s.AWSSecretAccessKey != "" || s.AWSRegion != ""
	if bedrock || (provider != Claude && provider != Codex) {
		return e.v.Put(principal, provider, account, s)
	}
	if err := s.Validate(provider); err != nil {
		return refuse(400, CodeSecretBad, err.Error()) // Validate's words are fixed: no secret in them
	}
	if exp := s.SecretExpiry(provider); exp != nil && !exp.After(e.loginNow()) {
		return e.v.Put(principal, provider, account, s) // ErrSetupTokenExpired, a sentinel that crosses
	}
	invalid := refuse(400, CodeTokenInvalid, "the provider refused the token; nothing was saved")
	unchecked := refuse(502, CodeTokenUnchecked, "the token could not be checked; nothing was saved")
	stored := func(err error) error {
		if err == nil || errors.Is(err, ErrSetupTokenExpired) || errors.Is(err, ErrLocked) {
			return err
		}
		return refuse(503, CodeStoreFailed, "the core could not store the credential; nothing changed — try again")
	}
	if provider == Claude && s.SetupToken != "" {
		if e.v.ProbeSetup == nil {
			return refuse(501, CodeLoginUnsupported, "this core probes no setup-token")
		}
		switch err := e.v.ProbeSetup(ctx, s.SetupToken); {
		case errors.Is(err, ErrTokenInvalid):
			return invalid
		case err != nil:
			return unchecked
		}
		return stored(e.v.Put(principal, provider, account, s))
	}
	if s.RefreshToken == "" {
		return stored(e.v.Put(principal, provider, account, s))
	}
	if e.v.Refresher == nil {
		return refuse(501, CodeLoginUnsupported, "this core refreshes nothing")
	}
	_, err := e.v.PutRefreshed(ctx, principal, provider, account, s, func(next *Secret) {
		if provider == Codex {
			if next.AccountID == "" {
				next.AccountID = codex.AccountIDFromIDToken(next.IDToken)
			}
			if next.SubscriptionType == "" {
				next.SubscriptionType = codex.PlanFromIDToken(next.IDToken)
			}
		}
	})
	var pr *ProviderRefusal
	switch {
	case err == nil:
		return nil
	case errors.Is(err, credvault.ErrTokenSpent):
		return refuse(409, CodeTokenSpent, "a stored credential already rotated this refresh token, so it is dead; nothing was saved — store the current one or sign in again")
	case errors.Is(err, credvault.ErrPutNotStarted):
		log.Printf("credgate put-checked: %s/%s: %v", provider, account, err)
		return refuse(503, CodeStoreFailed, "the core could not store the credential; the token was not used and nothing changed — try again")
	case errors.Is(err, credvault.ErrRotatedUnsaved):
		return refuse(503, CodeTokenUnsaved, "the provider rotated the token but the core could not save the new one; sign the account in again")
	case errors.As(err, &pr) && pr.Status < 500:
		return invalid
	case errors.As(err, &pr), errors.Is(err, ErrRefreshFailed), errors.Is(err, context.DeadlineExceeded):
		return unchecked
	case errors.Is(err, ErrLocked):
		return err
	}
	return unchecked // a refresh that got no answer: nothing stored
}
