package api

import (
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A person's own secrets (fleet secrets, docs/dev/FLEET-HUB.md «个人凭据»).
//
// The agent-config layers never carry a secret (a literal token is refused;
// "${VAR}" is the rule), and the home base is secret-scanned — so every new
// login of a person used to need gh auth, its secrets.env and git identity
// typed again. This holds them ONCE, sealed to the person (hubSeal, purpose
// personSecretsPurpose), and hands them to that person's own logins on
// trusted machines, which apply them (bin/fleet-person-secrets.py).
//
//	GET  PersonSecretsPath              names, version — never a value
//	PUT  PersonSecretsPath              {"base":N,"set":{k:v},"rm":[k]}
//	GET  PersonSecretsPath?values=1     a node login's own person's values:
//	                                    trusted machine only; ?have=N answers
//	                                    304 while N is current (no audit)
//
// Callers: the person (a session, or a node token speaking for its owner);
// the operator for a named person (?principal=) — names and writes, never a
// value. A connected agent (MCP) is refused: secrets are not a tool's.
const PersonSecretsPath = "/v1/fleet/person-secrets"

const personSecretsPurpose = "person-secrets"

var (
	// personSecretsMax bounds one value and the whole document (sealed).
	personSecretValueMax = 8 << 10
	personSecretsMax     = 64 << 10
	personSecretsKeysMax = 64
	personSecretEnvRE    = regexp.MustCompile(`^env:[A-Z_][A-Z0-9_]{0,63}$`)
	personSecretFixed    = map[string]string{
		"github_token": "a GitHub token for gh (gh auth login --with-token; gh auth setup-git)",
		"git_name":     "git config --global user.name",
		"git_email":    "git config --global user.email",
	}
)

// personSecretsDoc is the sealed document.
type personSecretsDoc struct {
	Items map[string]string `json:"items"`
}

func validPersonSecretKey(k string) bool {
	if _, ok := personSecretFixed[k]; ok {
		return true
	}
	return personSecretEnvRE.MatchString(k)
}

type personSecretsReq struct {
	Base int               `json:"base"`
	Set  map[string]string `json:"set"`
	Rm   []string          `json:"rm"`
}

func (s *Server) handleFleetPersonSecrets(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	now := time.Now()
	if r.Method != http.MethodGet && r.Method != http.MethodPut {
		w.Header().Set("Allow", "GET, PUT")
		httpError(w, http.StatusMethodNotAllowed, "GET or PUT")
		return
	}
	if s.hubSeal() == nil {
		httpError(w, http.StatusServiceUnavailable, "this hub seals nothing (no vault and no "+"CCQUOTA_FLEET_HUB_SEAL_KEY): personal secrets are off")
		return
	}
	if doorOf(r.Context()) == doorAgent {
		httpError(w, http.StatusForbidden, "personal secrets are set by the person, never by a connected agent")
		return
	}
	// Who: a node login (its owner), else a session / the operator.
	var (
		actor, person string
		operator      bool
		ep            *store.Endpoint
		host, user    string
	)
	if e, _ := s.nodeAuthOpt(r); e != nil {
		ep = e
		host, user = s.peerSelf(ep)
		actor = "node:" + user + "@" + host
		owner, err := s.nodeLoginPrincipal(ep.ID, host, user)
		switch {
		case errors.Is(err, store.ErrNoPrincipal) || (err == nil && owner == ""):
			httpError(w, http.StatusNotFound, "no person for this login")
			return
		case err != nil:
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		person = owner
	} else if id, ok := s.sshRelayHTTPIdentity(r); ok {
		actor, person = id.Actor, id.Principal
		if id.Operator && !id.Admin {
			operator = true
		} else if id.Admin {
			person = id.Actor
		}
	} else {
		w.Header().Set("WWW-Authenticate", `Bearer realm="ccquota"`)
		httpError(w, http.StatusUnauthorized, "a session, a viewer token or a node token is required")
		return
	}
	want := strings.TrimSpace(r.URL.Query().Get("principal"))
	if operator {
		if want == "" {
			httpError(w, http.StatusBadRequest, "the operator names the person: ?principal=<id>")
			return
		}
		person = want
	}
	if person == "" {
		httpError(w, http.StatusNotFound, "no person for this login")
		return
	}
	p, err := s.Store.Principal(person)
	if errors.Is(err, store.ErrNoPrincipal) {
		httpError(w, http.StatusNotFound, fmt.Sprintf("the hub knows no person %q", person))
		return
	} else if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if !operator && want != "" {
		if q, err := s.Store.Principal(want); err != nil || q.ID != p.ID {
			s.personSecretsAudit(actor, want, "person_secrets_read", "FORBIDDEN", now)
			httpError(w, http.StatusForbidden, "personal secrets are their owner's alone")
			return
		}
	}
	person = p.ID

	cur, err := s.Store.PersonSecretsOf(person)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	doc := personSecretsDoc{Items: map[string]string{}}
	version := 0
	if cur != nil {
		if err := s.hubSeal().OpenPerson(cur.Sealed, &doc, person, personSecretsPurpose); err != nil {
			httpError(w, http.StatusInternalServerError, "the stored secrets do not open under this hub's key: "+err.Error())
			return
		}
		if doc.Items == nil {
			doc.Items = map[string]string{}
		}
		version = cur.Version
	}

	switch {
	case r.Method == http.MethodGet && r.URL.Query().Get("values") != "":
		s.personSecretValues(w, r, ep, host, actor, person, version, doc, now)
	case r.Method == http.MethodGet:
		names := make([]string, 0, len(doc.Items))
		for k := range doc.Items {
			names = append(names, k)
		}
		sort.Strings(names)
		out := map[string]any{"principal": person, "version": version, "names": names, "kinds": personSecretFixed,
			"env": "env:<NAME> — a line NAME=… in the login's secrets.env"}
		if cur != nil {
			out["updated"], out["updated_by"] = cur.Updated.UTC().Format(time.RFC3339), cur.Actor
		}
		writeJSON(w, http.StatusOK, out)
	default:
		var req personSecretsReq
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, int64(personSecretsMax)+4096)).Decode(&req); err != nil {
			httpError(w, http.StatusBadRequest, "body must be JSON: {\"base\":N,\"set\":{…},\"rm\":[…]}")
			return
		}
		for _, k := range req.Rm {
			if _, ok := doc.Items[k]; !ok {
				httpError(w, http.StatusBadRequest, fmt.Sprintf("no secret %q to remove", k))
				return
			}
			delete(doc.Items, k)
		}
		for k, v := range req.Set {
			if !validPersonSecretKey(k) {
				httpError(w, http.StatusBadRequest, fmt.Sprintf("%q is not a secret name: github_token, git_name, git_email, or env:<NAME> (A-Z, 0-9, _)", k))
				return
			}
			if v == "" || len(v) > personSecretValueMax || strings.ContainsAny(v, "\r\n\x00") {
				httpError(w, http.StatusBadRequest, fmt.Sprintf("%s: a value is one line, 1–%d bytes", k, personSecretValueMax))
				return
			}
			doc.Items[k] = v
		}
		if len(doc.Items) > personSecretsKeysMax {
			httpError(w, http.StatusBadRequest, fmt.Sprintf("at most %d secrets", personSecretsKeysMax))
			return
		}
		sealed, err := s.hubSeal().SealPerson(doc, person, personSecretsPurpose)
		if err != nil {
			httpError(w, http.StatusInternalServerError, "seal: "+err.Error())
			return
		}
		if len(sealed) > personSecretsMax*2 {
			httpError(w, http.StatusRequestEntityTooLarge, "the secrets are too large together")
			return
		}
		v, err := s.Store.PutPersonSecrets(person, req.Base, sealed, actor, now)
		if errors.Is(err, store.ErrPersonSecretsBase) {
			writeJSON(w, http.StatusConflict, map[string]any{"error": "changed since that version — read it again", "version": version})
			return
		} else if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		changed := make([]string, 0, len(req.Set)+len(req.Rm))
		for k := range req.Set {
			changed = append(changed, "set "+k)
		}
		for _, k := range req.Rm {
			changed = append(changed, "rm "+k)
		}
		sort.Strings(changed)
		s.personSecretsAudit(actor, person, "person_secrets_put", "OK v"+strconv.Itoa(v)+" · "+strings.Join(changed, ", "), now)
		writeJSON(w, http.StatusOK, map[string]any{"principal": person, "version": v})
	}
}

// personSecretValues hands the values to one of the person's own logins, on
// a machine the operator trusts — nobody else, whatever their door.
func (s *Server) personSecretValues(w http.ResponseWriter, r *http.Request, ep *store.Endpoint, host, actor, person string, version int, doc personSecretsDoc, now time.Time) {
	if ep == nil {
		httpError(w, http.StatusForbidden, "values go only to the person's own logins (a node token), never to a page or the operator")
		return
	}
	trustSet, err := s.trustSettings(now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if t, src := s.endpointTrust(ep.ID, host, trustSet); t != TrustTrusted {
		s.personSecretsAudit(actor, person, "person_secrets_read", "REFUSED untrusted", now)
		httpError(w, http.StatusForbidden, untrustedWhy(host, src))
		return
	}
	if have, err := strconv.Atoi(r.URL.Query().Get("have")); err == nil && have == version {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	s.personSecretsAudit(actor, person, "person_secrets_read", "OK v"+strconv.Itoa(version), now)
	writeJSON(w, http.StatusOK, map[string]any{"principal": person, "version": version, "items": doc.Items})
}

func (s *Server) personSecretsAudit(actor, person, action, outcome string, now time.Time) {
	if err := s.Store.FleetAudit(actor, action, person, outcome, "", now); err != nil {
		log.Printf("fleet audit: %v", err)
	}
}

// dropOrphanPersonSecrets deletes the secrets of people the hub no longer
// knows: run on the alerts sweep, so a removal by any road leaves none behind.
func (s *Server) dropOrphanPersonSecrets() {
	if n, err := s.Store.DropOrphanPersonSecrets(); err != nil {
		log.Printf("person secrets: drop orphans: %v", err)
	} else if n > 0 {
		log.Printf("person secrets: %d document(s) of removed people deleted", n)
	}
}
