package api

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"regexp"
	"strconv"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A person's home base on the hub (claude-fleet#5715, phase 2): one git bundle
// of ~/home per person, so every machine they work on catches up from it and a
// rebuilt machine gets it back (bin/fleet-home-sync.sh is the node's side).
//
//	GET /v1/node/home-base[?have=N]
//	    → 200 {"version", "sha256", "size", "host", "updated", "bundle": base64}
//	      (have=N and N current: the same without "bundle", "unchanged": true)
//	    → 200 {"version": 0} when the person has none stored yet
//	PUT /v1/node/home-base {"base": N, "bundle": base64, "host"}
//	    → 200 {"version": N+1, …}; 409 {"version": current} when N is not the
//	      current version (fetch, merge, try again); 413 over homeBaseMax
//
// A node's own enrollment token speaks for the person its login is bound to
// (nodeLoginPrincipal) and only for them; a login bound to no person has no
// home base on the hub (404). The hub stores the bytes and never reads them.

// homeBaseMax bounds one person's bundle: memory and notes, not code. A
// variable so tests can shrink it.
var homeBaseMax = 32 << 20

var homeBaseHostRE = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`)

type homeBaseRequest struct {
	Base   int    `json:"base"`
	Bundle string `json:"bundle"`
	Host   string `json:"host"`
}

func homeBaseView(h store.FleetHomeBase) map[string]any {
	return map[string]any{"version": h.Version, "sha256": h.SHA256, "size": h.Size, "host": h.Host,
		"updated": h.Updated.UTC().Format(time.RFC3339)}
}

func (s *Server) handleNodeHomeBase(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodGet && r.Method != http.MethodPut {
		w.Header().Set("Allow", "GET, PUT")
		httpError(w, http.StatusMethodNotAllowed, "GET or PUT")
		return
	}
	ep, ok := s.nodeEndpoint(w, r)
	if !ok {
		return
	}
	host, user := s.peerSelf(ep)
	person, err := s.nodeLoginPrincipal(ep.ID, host, user)
	switch {
	case errors.Is(err, store.ErrNoPrincipal) || (err == nil && person == ""):
		httpError(w, http.StatusNotFound, "no person for this login")
		return
	case err != nil:
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	p, err := s.Store.Principal(person)
	if errors.Is(err, store.ErrNoPrincipal) {
		httpError(w, http.StatusNotFound, "no person for this login")
		return
	}
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	switch r.Method {
	case http.MethodGet:
		have, _ := strconv.Atoi(r.URL.Query().Get("have"))
		head, _, err := s.Store.HomeBase(p.ID, false)
		if errors.Is(err, store.ErrNoHomeBase) {
			writeJSON(w, http.StatusOK, map[string]any{"version": 0})
			return
		}
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		if have > 0 && have == head.Version {
			v := homeBaseView(head)
			v["unchanged"] = true
			writeJSON(w, http.StatusOK, v)
			return
		}
		head, b, err := s.Store.HomeBase(p.ID, true)
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		v := homeBaseView(head)
		v["bundle"] = base64.StdEncoding.EncodeToString(b)
		writeJSON(w, http.StatusOK, v)
	case http.MethodPut:
		limit := int64(base64.StdEncoding.EncodedLen(homeBaseMax)) + 4096
		var req homeBaseRequest
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, limit)).Decode(&req); err != nil {
			var tooBig *http.MaxBytesError
			if errors.As(err, &tooBig) {
				httpError(w, http.StatusRequestEntityTooLarge, "a home base is at most "+strconv.Itoa(homeBaseMax>>20)+" MiB")
				return
			}
			httpError(w, http.StatusBadRequest, "the body must be one JSON object")
			return
		}
		b, err := base64.StdEncoding.DecodeString(req.Bundle)
		if err != nil || len(b) == 0 {
			httpError(w, http.StatusBadRequest, "bundle must be a non-empty base64 git bundle")
			return
		}
		if len(b) > homeBaseMax {
			httpError(w, http.StatusRequestEntityTooLarge, "a home base is at most "+strconv.Itoa(homeBaseMax>>20)+" MiB")
			return
		}
		if req.Base < 0 {
			httpError(w, http.StatusBadRequest, "base must be the version it was made on (0: none yet)")
			return
		}
		hostName := req.Host
		if hostName == "" || !homeBaseHostRE.MatchString(hostName) {
			hostName = host
		}
		sum := sha256.Sum256(b)
		head, err := s.Store.PutHomeBase(p.ID, req.Base, hex.EncodeToString(sum[:]), b, hostName, time.Now())
		if errors.Is(err, store.ErrHomeBaseBase) {
			cur, _, _ := s.Store.HomeBase(p.ID, false)
			writeJSON(w, http.StatusConflict, map[string]any{"version": cur.Version,
				"error": map[string]any{"code": "STALE_BASE", "message": "the home base changed since version " + strconv.Itoa(req.Base) + ": fetch, merge and try again"}})
			return
		}
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, homeBaseView(head))
	}
}

// dropOrphanHomeBases deletes the home bases of people the hub no longer
// knows: run on the alerts sweep, so a removal by any road leaves none behind.
func (s *Server) dropOrphanHomeBases() {
	if n, err := s.Store.DropOrphanHomeBases(); err != nil {
		log.Printf("home base: drop orphans: %v", err)
	} else if n > 0 {
		log.Printf("home base: %d home base(s) of removed people deleted", n)
	}
}
