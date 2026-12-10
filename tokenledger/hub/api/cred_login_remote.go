package api

import (
	"errors"
	"log"
	"net/http"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// The browser sign-in and the token import with a remote core
// (docs/dev/CRED-GATEWAY.md §2.16, P2b). The hub keeps what it judged before:
// who may sign in (viewerOnly / adminOnly, the person's own rows), whether
// the name is free, the words, the audit and the broadcast. The core does
// the rest in one call each — mints the flow and its verifier, opens it,
// spends its one-time state, exchanges the code and probes a pasted token
// from its own network — so no verifier, code answer or token crosses the
// hub, and the hub needs no OAuthExchange of its own.
//
// Embedded nothing here runs (s.CredRemote is nil): the handlers keep their
// own path, byte for byte.

// errRemoteLoginUnsupported is a road the core does not carry: a core of
// another version (the route is unknown to it — hub, core and proxy are
// released together), or one not configured to exchange or probe. Never
// «try again later»: retrying will not help.
const errRemoteLoginUnsupported = "远程接法不支持这条路（核心没有这条路线或没有配置）：请确认 hub 与凭据核心同版本发布"

// loginWords is one route's words for the core's refusal codes; a code it
// does not name answers the core's own status and fixed message.
type loginWords map[string]string

var adminLoginWords = loginWords{
	credgate.CodeLoginExpired:   "授权已过期或不属于本次登录，请重新授权",
	credgate.CodeLoginUsed:      "本次授权已使用，请重新授权",
	credgate.CodeLoginClaudeWeb: errAdminClaudeWeb,
	credgate.CodeLoginPaste:     "授权码不匹配，请使用本次授权页面给出的完整代码",
	credgate.CodeLoginRefused:   "授权码无效或过期，请重新授权",
	credgate.CodeLoginUpstream:  "授权服务连接中断，请重新授权后重试",
	credgate.CodeLoginState:     "无法校验授权状态，请重试",
	credgate.CodeTokenInvalid:   "OAuth Token 无效或已失效",
	credgate.CodeTokenUnchecked: "暂时无法验证 OAuth Token（凭据核心连不上上游），没有保存，请稍后重试",
}

var meLoginWords = loginWords{
	credgate.CodeLoginExpired:  "这次登录过期了，重新打开登录页再来一次",
	credgate.CodeLoginUsed:     "这次登录已经用过了，重新打开登录页再来一次",
	credgate.CodeLoginUpstream: "现在换不到令牌（凭据核心连不上登录服务），过一会儿再试",
	credgate.CodeLoginState:    "现在没法校验这次登录，过一会儿再试",
}

// remoteLoginRefused answers one refusal of the core's sign-in / import
// call; false = err is not one this knows (the caller answers it).
func remoteLoginRefused(w http.ResponseWriter, err error, words loginWords) bool {
	var rf *credgate.Refusal
	var un *credgate.Unavailable
	switch {
	// first: an Unavailable reads as a 503 Refusal too (wire.go)
	case errors.Is(err, credgate.ErrRemoteUnsupported), errors.As(err, &un) && un.Status == http.StatusNotFound:
		// a core without the route answers 404: another version
		httpError(w, http.StatusNotImplemented, errRemoteLoginUnsupported)
		return true
	case errors.As(err, &un):
		// the core not answering (a transport failure, its ingress's 5xx):
		// the hub's one 503 for it, before an Unavailable reads as a Refusal
		credRefuse(w, err)
		return true
	case errors.As(err, &rf):
		switch {
		case rf.Code == credgate.CodeLoginUnsupported:
			httpError(w, http.StatusNotImplemented, errRemoteLoginUnsupported)
		case rf.Code == credgate.CodeLoginRefused && words[rf.Code] == "":
			// the member's card: the provider's OAuth error word, as before
			httpError(w, http.StatusUnprocessableEntity, "没接上：登录服务不认这串（"+rf.Message+"）。重新打开登录页再来一次")
		case words[rf.Code] != "":
			httpError(w, rf.Status, words[rf.Code])
		default:
			httpError(w, rf.Status, rf.Message)
		}
		return true
	case errors.Is(err, credgate.ErrLocked):
		httpError(w, http.StatusServiceUnavailable, "凭据库暂时锁着，请稍后重试")
		return true
	case errors.Is(err, credgate.ErrUnavailable):
		credRefuse(w, err)
		return true
	}
	return false
}

// remoteLoginStart starts a sign-in on the core and answers the flow.
func (s *Server) remoteLoginStart(w http.ResponseWriter, kind, principal, provider, account string, again bool, words loginWords) {
	ls, err := s.cred().LoginStart(kind, principal, provider, account, again)
	if err != nil {
		if !remoteLoginRefused(w, err, words) {
			log.Printf("credgate login: start %s %s/%s: %v", kind, provider, account, err)
			httpError(w, http.StatusServiceUnavailable, "暂时无法开始授权，请重试")
		}
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"flow": ls.Flow, "authorize_url": ls.AuthorizeURL, "paste": ls.Paste, "expires_at": ls.ExpiresAt})
}

// remoteAdminFinish finishes an admin's pool sign-in on the core.
func (s *Server) remoteAdminFinish(w http.ResponseWriter, r *http.Request, flow, paste string) {
	c, duplicate, err := s.cred().LoginFinish(r.Context(), credgate.LoginPool, actorOf(r), flow, paste)
	if err != nil && remoteLoginRefused(w, err, adminLoginWords) {
		return
	}
	s.adminSubSaved(w, r, c, duplicate, err)
}

// remoteAdminToken imports a pasted token on the core: probed there,
// refused on the spot when bad.
func (s *Server) remoteAdminToken(w http.ResponseWriter, r *http.Request, provider, account, token string, again bool) {
	c, duplicate, err := s.cred().ImportToken(r.Context(), store.PoolPrincipal, provider, account, token, again)
	if err != nil && !errors.Is(err, credgate.ErrImportExists) && !errors.Is(err, credgate.ErrImportMissing) &&
		remoteLoginRefused(w, err, adminLoginWords) {
		return
	}
	s.adminSubSaved(w, r, c, duplicate, err)
}

// remoteMeFinish finishes a member's own sign-in on the core; the rest —
// the allowlists, the audit, the broadcast, the card — is the hub's, as
// embedded.
func (s *Server) remoteMeFinish(w http.ResponseWriter, r *http.Request, pid, flow, paste string) {
	c, _, err := s.cred().LoginFinish(r.Context(), credgate.LoginOwn, pid, flow, paste)
	if err != nil {
		if !remoteLoginRefused(w, err, meLoginWords) {
			credInternal(w, err)
		}
		return
	}
	s.meSubConnected(w, r, pid, *c, false)
}

// meSubConnected is a member's subscription just stored: kept usable by
// them in strict mode, audited, broadcast and answered as their card.
func (s *Server) meSubConnected(w http.ResponseWriter, r *http.Request, pid string, c store.Credential, again bool) {
	uuid := s.cred().AccountUUID(c)
	allowed := s.ownAllow(pid, uuid, true, actorOf(r))
	_ = s.cred().Audit(store.CredAudit{Action: store.CredPut, PrincipalID: pid, Provider: c.Provider, Account: c.Account,
		Detail: "own · signed in in the browser" + optional(" · again", again) + optional(" · allowlists +"+allowed, allowed != "") + " · by " + actorOf(r)})
	s.BroadcastCreds("own subscription connected")
	settings, _ := s.Store.FleetSettings()
	writeJSON(w, http.StatusOK, s.mySub(c, settings))
}

// remotePutChecked is POST /v1/fleet/credentials put with a remote core:
// the core asks the provider before it keeps the secret (§5.8, P2b), so a
// bad token is a 400 on the spot instead of a 200 found out at first use.
// true = answered (refused); false = kept, the caller goes on.
func (s *Server) remotePutChecked(w http.ResponseWriter, r *http.Request, req FleetCredentialRequest) bool {
	err := s.cred().PutChecked(r.Context(), req.PrincipalID, req.Provider, req.Account, req.Secret)
	if err == nil {
		return false
	}
	var rf *credgate.Refusal
	switch {
	case errors.As(err, &rf) && rf.Code == credgate.CodeTokenInvalid:
		httpError(w, http.StatusBadRequest, "the provider refused this token — nothing was stored (log in again and store the new one)")
	case errors.As(err, &rf) && rf.Code == credgate.CodeTokenUnchecked:
		httpError(w, http.StatusBadGateway, "the token could not be checked with its provider from the credential gateway core — nothing was stored; try again")
	case errors.As(err, &rf) && rf.Code == credgate.CodeTokenSpent:
		httpError(w, http.StatusConflict, "a stored credential already rotated this refresh token, so it no longer works — nothing was stored; store the current one or log in again")
	case errors.Is(err, credgate.ErrSetupTokenExpired):
		httpError(w, http.StatusBadRequest, err.Error()) // Put's own refusal, as before
	case remoteLoginRefused(w, err, nil):
	default:
		// a core error that is no refusal (its store, an internal word): not
		// the caller's request — the secret's own faults come as secret_bad
		log.Printf("credgate put: %s/%s: %v", req.Provider, req.Account, err)
		httpError(w, http.StatusServiceUnavailable, "the credential gateway core could not store the credential — nothing changed; try again")
	}
	return true
}
