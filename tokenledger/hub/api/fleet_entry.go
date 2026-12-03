package api

import (
	"context"
	"crypto/rand"
	"crypto/rsa"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"regexp"
	"sort"
	"strings"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// The direct door's book on the hub (claude-fleet#3068, EPIC #3067 C1).
//
// Each person keeps their public keys, one address name and one home (the
// machine + login their address points at) here; the home machine keeps the
// door's key files from it. Nothing here is a credential: a public key is
// public, and a private key pasted by mistake is refused before it is parsed,
// stored or logged.
//
// A person's doors (their session, or an admin's on their own book):
//
//	GET    /v1/fleet/entry/keys            keys · name · home · the homes they may pick
//	POST   /v1/fleet/entry/keys            {public_key, name?}
//	PATCH  /v1/fleet/entry/keys/<id>       {name}       a label (the home sees it with its next list)
//	DELETE /v1/fleet/entry/keys/<id>       revoke
//	PUT    /v1/fleet/entry/name            {name}
//	PUT    /v1/fleet/entry/home            {machine, login?}  only a login with a live fleet
//
// The operator names the person (?principal=) and may read, revoke and move a
// home — never add a key or pick a name for someone. The one name the hub
// gives a person itself is the suggested one (entrySuggestedName: their
// GitHub login), claimed the moment they have a home and no name
// (entryEnsureName, claude-fleet#3337 — the person's ruling); they rename it
// on the keys page like any other.
//
// A machine's doors (its node program's machine token, claude-fleet#2333):
//
//	GET  /v1/node/entry-keys    every login homed on it, with its live keys
//	POST /v1/node/entry-audit   the door's record, sent late when the hub was away
//
// Every change a home machine must hear moves one version up and pushes
// entry_keys {version} to the machines it concerns (CapEntryKeys). With
// fleet.entry off (the default) every door answers 404 and nothing is pushed.

// EntryKey is the hub setting that switches the direct door's book on.
const EntryKey = "fleet.entry"

// EntryDomainKey is the hub setting naming the zone every address lives
// under (cf.example.com: an address is <name>.cf.example.com). Unset, the
// keys page says the address is not set up yet (claude-fleet#3069).
const EntryDomainKey = "fleet.entry_domain"

// entryDomainRE is a DNS zone: dot-separated labels of a-z 0-9 -.
var entryDomainRE = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)

// entryPort is the door's port on every home machine (EPIC #3067 decision 3).
const entryPort = 22022

// entryNameRE is an address name: 3–20 of a-z 0-9 -, no dash at either end.
var entryNameRE = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{1,18}[a-z0-9]$`)

// entryNameReserved are names nobody gets.
var entryNameReserved = map[string]bool{"ssh": true, "www": true, "hub": true, "admin": true, "api": true, "fleet": true, "root": true}

// entryKeyMax bounds one pasted key; a 16384-bit RSA key fits.
const entryKeyMax = 16 << 10

// entryAuditMax is how many lines one late batch may carry.
const entryAuditMax = 500

var (
	errEntryPrivate = errors.New("这是一把私钥：私钥从不离开你的设备，请贴它的公钥（.pub 那一行）。刚才贴的内容没有保存")
	errEntryOptions = errors.New("只贴一行公钥：<种类> <内容> [备注]，不要带 command= 之类的选项")
)

// entryOn reports whether the direct door's book is switched on.
func (s *Server) entryOn() bool { return s.settingOn(EntryKey) }

// entryLooksPrivate is a pasted private key, in any of the common shapes.
func entryLooksPrivate(text string) bool {
	u := strings.ToUpper(text)
	return strings.Contains(u, "PRIVATE KEY") || strings.Contains(u, "PUTTY-USER-KEY-FILE") ||
		strings.Contains(u, "BEGIN OPENSSH") || strings.Contains(u, "SSH2 ENCRYPTED")
}

// parseEntryKey checks one authorized_keys line: ed25519, ecdsa, or rsa of at
// least 3072 bits; no options, no certificate, one key. It returns the
// key's type, its base64 body, its SHA256 fingerprint and its comment.
func parseEntryKey(line string) (typ, b64, fp, comment string, err error) {
	line = strings.TrimSpace(line)
	if entryLooksPrivate(line) {
		return "", "", "", "", errEntryPrivate
	}
	if line == "" {
		return "", "", "", "", errors.New("贴一行公钥")
	}
	if len(line) > entryKeyMax {
		return "", "", "", "", errors.New("公钥太长")
	}
	pub, comment, opts, rest, perr := ssh.ParseAuthorizedKey([]byte(line))
	if perr != nil {
		return "", "", "", "", errors.New("看不懂这一行：贴 ssh-ed25519 / ecdsa-sha2-… / ssh-rsa 开头的一整行公钥")
	}
	if len(opts) > 0 {
		return "", "", "", "", errEntryOptions
	}
	if len(strings.TrimSpace(string(rest))) > 0 {
		return "", "", "", "", errors.New("一次只贴一把钥匙")
	}
	if _, cert := pub.(*ssh.Certificate); cert {
		return "", "", "", "", errors.New("这是一张证书，不是钥匙：贴公钥本身")
	}
	switch pub.Type() {
	case ssh.KeyAlgoED25519, ssh.KeyAlgoECDSA256, ssh.KeyAlgoECDSA384, ssh.KeyAlgoECDSA521:
	case ssh.KeyAlgoRSA:
		cpk, ok := pub.(ssh.CryptoPublicKey)
		rk, ok2 := (*rsa.PublicKey)(nil), false
		if ok {
			rk, ok2 = cpk.CryptoPublicKey().(*rsa.PublicKey)
		}
		if !ok2 || rk.N.BitLen() < 3072 {
			return "", "", "", "", errors.New("RSA 钥匙至少 3072 位；更好的是 ed25519")
		}
	default:
		return "", "", "", "", fmt.Errorf("不收 %s：用 ed25519、ecdsa 或 3072 位以上的 RSA", pub.Type())
	}
	return pub.Type(), base64.StdEncoding.EncodeToString(pub.Marshal()), ssh.FingerprintSHA256(pub), strings.TrimSpace(comment), nil
}

// entryLabel cleans a key's label: one line, at most 40 characters.
func entryLabel(s string) string {
	s = strings.Join(strings.Fields(s), " ")
	if r := []rune(s); len(r) > 40 {
		s = string(r[:40])
	}
	return s
}

// entryNameCheck says why name cannot be an address, "" when it can.
func entryNameCheck(name string) string {
	switch {
	case !entryNameRE.MatchString(name):
		return "名字是 3–20 个小写字母、数字或「-」，不以「-」开头或结尾"
	case entryNameReserved[name]:
		return "「" + name + "」留作他用，换一个"
	}
	return ""
}

// entrySuggestName turns a sign-in name into an address name, "" when it
// cannot be one.
func entrySuggestName(login string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(login) {
		switch {
		case r >= 'a' && r <= 'z', r >= '0' && r <= '9':
			b.WriteRune(r)
		default:
			b.WriteByte('-')
		}
	}
	n := strings.Trim(b.String(), "-")
	if len(n) > 20 {
		n = strings.TrimRight(n[:20], "-")
	}
	if entryNameCheck(n) != "" {
		return ""
	}
	return n
}

func entryID(prefix string) string {
	b := make([]byte, 9)
	_, _ = rand.Read(b)
	return prefix + hex.EncodeToString(b)
}

// entryCaller is who is asking and whose book it is.
type entryCaller struct {
	actor    string
	operator bool
	person   string
}

// entryCallerOf authenticates a person's door and resolves whose book: the
// caller's own, or for the operator the one ?principal= names. ok=false has
// answered already.
func (s *Server) entryCallerOf(w http.ResponseWriter, r *http.Request) (entryCaller, bool) {
	w.Header().Set("Cache-Control", "no-store")
	if !s.entryOn() {
		httpError(w, http.StatusNotFound, "the direct door is off on this hub ("+EntryKey+")")
		return entryCaller{}, false
	}
	c, code, msg := s.entryCallerFor(r)
	if code != 0 {
		if code == http.StatusUnauthorized {
			w.Header().Set("WWW-Authenticate", `Bearer realm="ccquota"`)
		}
		httpError(w, code, msg)
		return entryCaller{}, false
	}
	return c, true
}

// entryCallerFor is entryCallerOf's answer without the writing: the caller,
// or an HTTP status and why (the keys page draws its own refusal).
func (s *Server) entryCallerFor(r *http.Request) (entryCaller, int, string) {
	id, ok := s.sshRelayHTTPIdentity(r)
	if !ok {
		return entryCaller{}, http.StatusUnauthorized, "sign in first"
	}
	want := strings.TrimSpace(r.URL.Query().Get("principal"))
	c := entryCaller{actor: id.Actor, person: id.Principal}
	if id.Admin && (want == "" || strings.EqualFold(want, id.Actor)) {
		c.person = id.Actor // an admin's own book is theirs as anyone's is
	} else if id.Operator {
		if want == "" {
			return entryCaller{}, http.StatusBadRequest, "the operator names the person: ?principal=<id>"
		}
		c.operator, c.person = true, want
	} else if want != "" {
		// Someone else's book does not exist for this caller.
		if q, err := s.Store.Principal(want); err != nil || !strings.EqualFold(q.ID, id.Principal) {
			return entryCaller{}, http.StatusNotFound, "no such person"
		}
	}
	p, err := s.Store.Principal(c.person)
	switch {
	case errors.Is(err, store.ErrNoPrincipal):
		return entryCaller{}, http.StatusNotFound, "no such person"
	case err != nil:
		return entryCaller{}, http.StatusInternalServerError, err.Error()
	}
	c.person = p.ID
	return c, 0, ""
}

func (s *Server) entryAudit(a store.EntryAudit) {
	if a.ID == "" {
		a.ID = entryID("ea_")
	}
	if _, err := s.Store.AddEntryAudit([]store.EntryAudit{a}); err != nil {
		log.Printf("entry audit: %v", err)
	}
}

// EntryHomeChoice is one (machine, login) a person may make their home.
type EntryHomeChoice struct {
	Machine string `json:"machine"`
	Login   string `json:"login"`
	Online  bool   `json:"online"`
	// Name is the machine as a person knows it (entryMachineName), filled
	// on GET EntryKeysPath's answer.
	Name string `json:"name,omitempty"`
}

// EntryView is GET EntryKeysPath's answer.
type EntryView struct {
	Person        string            `json:"person"`
	Name          string            `json:"name,omitempty"`
	SuggestedName string            `json:"suggested_name,omitempty"`
	Home          *store.EntryHome  `json:"home"`
	HomeChoices   []EntryHomeChoice `json:"home_choices"`
	Keys          []store.EntryKey  `json:"keys"`
	Version       int               `json:"version"`
	// Door is how the person's way in stands (claude-fleet#3930): what the
	// new console's 设备 draws; GET's answer only.
	Door *EntryDoor `json:"door,omitempty"`
}

// entryHomeChoices is every (machine, login) of person's that has a live
// fleet on it right now: an active login of theirs on that machine, the
// fleet registered there, its node not lost. A fleet admin's login never is.
func (s *Server) entryHomeChoices(person string, now time.Time) ([]EntryHomeChoice, error) {
	_, _, byHost, err := s.managedLoginsOf(person)
	if err != nil {
		return nil, err
	}
	rows, avail, err := s.liveFleetRows(now)
	if err != nil {
		return nil, err
	}
	seen := map[string]bool{}
	out := []EntryHomeChoice{}
	for _, r := range rows {
		a := avail[r.EndpointID]
		for h, login := range byHost {
			if login != r.OSUser || !sameMachine(r.Hostname, h) {
				continue
			}
			k := strings.ToLower(r.Hostname) + "\x00" + login
			if seen[k] {
				continue
			}
			seen[k] = true
			out = append(out, EntryHomeChoice{Machine: r.Hostname, Login: login, Online: a == "online" || a == "maintenance"})
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Machine != out[j].Machine {
			return out[i].Machine < out[j].Machine
		}
		return out[i].Login < out[j].Login
	})
	return out, nil
}

// entryEnsureHome gives person a first home when they have none: the
// machine `fleet` would enter (homePick) when it is one of their live
// fleets, else the first of those. None live → still none. After this a
// home only moves by hand.
func (s *Server) entryEnsureHome(person string, choices []EntryHomeChoice, now time.Time) (*store.EntryHome, error) {
	if h, ok, err := s.Store.EntryHomeOf(person); err != nil || ok {
		if ok {
			return &h, nil
		}
		return nil, err
	}
	if len(choices) == 0 {
		return nil, nil
	}
	pick := choices[0]
	if hp, err := s.homePick(person, "", now); err == nil && hp.Machine != nil {
		for _, c := range choices {
			if sameMachine(c.Machine, hp.Machine.Hostname) {
				pick = c
				break
			}
		}
	}
	h := store.EntryHome{Person: person, Machine: pick.Machine, Login: pick.Login, SetBy: "auto", SetAt: now.UTC()}
	v, err := s.Store.SetEntryHome(h)
	if err != nil {
		return nil, err
	}
	if v > 0 {
		s.entryAudit(store.EntryAudit{At: now, Kind: "home_set", Person: person, Login: h.Login, Machine: h.Machine, Result: "auto", Actor: "hub"})
		if nv := s.entryEnsureName(person, now, false); nv > v {
			v = nv // one push carries both
		}
		s.broadcastEntry(v, h.Machine)
	}
	return &h, nil
}

// chatHomeOf is a person's home for the conversation: their own, else the
// first one entryEnsureHome gives them (task GXR5). A member who goes
// straight to the chat never opened 我的连接 — until now the only page that
// set a first home — and was told 「你还没有家」 on a login that was ready.
func (s *Server) chatHomeOf(person string) (store.EntryHome, bool, error) {
	if h, ok, err := s.Store.EntryHomeOf(person); err != nil || ok || person == "" {
		return h, ok, err
	}
	now := time.Now()
	choices, err := s.entryHomeChoices(person, now)
	if err != nil || len(choices) == 0 {
		return store.EntryHome{}, false, err
	}
	h, err := s.entryEnsureHome(person, choices, now)
	if err != nil || h == nil {
		return store.EntryHome{}, false, err
	}
	s.entryEnsureName(person, now, true)
	return *h, true, nil
}

// entryViewOf is a person's book as GET EntryKeysPath answers it, and as
// the keys page draws it (claude-fleet#3069).
func (s *Server) entryViewOf(c entryCaller, now time.Time) (EntryView, error) {
	choices, err := s.entryHomeChoices(c.person, now)
	if err != nil {
		return EntryView{}, err
	}
	home, err := s.entryEnsureHome(c.person, choices, now)
	if err != nil {
		return EntryView{}, err
	}
	if home != nil {
		s.entryEnsureName(c.person, now, true)
	}
	out := EntryView{Person: c.person, Home: home, HomeChoices: choices}
	if out.Keys, err = s.Store.EntryKeys(c.person, c.operator); err != nil {
		return EntryView{}, err
	}
	if n, ok, err := s.Store.EntryName(c.person); err != nil {
		return EntryView{}, err
	} else if ok {
		out.Name = n.Name
	} else {
		out.SuggestedName = s.entrySuggestedName(c.person)
	}
	out.Version, _ = s.Store.EntryVersion()
	return out, nil
}

func (s *Server) writeEntryView(w http.ResponseWriter, c entryCaller, now time.Time) {
	out, err := s.entryViewOf(c, now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	for i := range out.HomeChoices {
		out.HomeChoices[i].Name = s.entryMachineName(out.HomeChoices[i].Machine)
	}
	d := s.entryDoorOf(out, now)
	out.Door = &d
	writeJSON(w, http.StatusOK, out)
}

// entryEnsureName claims person's suggested name when they have a home and
// no name (claude-fleet#3337): an address nobody claimed resolves nowhere,
// so a home without a name is a door nobody can find. No suggestion, or it
// was taken a moment ago → still none, and the keys page asks as before.
// It answers the version the claim made (0: none); push=false leaves the
// push to a caller that is about to push anyway (a home just set).
func (s *Server) entryEnsureName(person string, now time.Time, push bool) int {
	if _, ok, err := s.Store.EntryName(person); err != nil || ok {
		return 0
	}
	if _, ok, err := s.Store.EntryHomeOf(person); err != nil || !ok {
		return 0
	}
	name := s.entrySuggestedName(person)
	if name == "" {
		return 0
	}
	v, err := s.Store.SetEntryName(person, name, now)
	if err != nil {
		if !errors.Is(err, store.ErrEntryNameTaken) {
			log.Printf("entry: claim %s's suggested name: %v", person, err)
		}
		return 0
	}
	if v > 0 {
		s.entryAudit(store.EntryAudit{At: now, Kind: "name_set", Person: person, Result: name, Actor: "hub"})
		if push {
			s.entryPushPerson(person, v)
		}
	}
	return v
}

// entryEnsureNames runs entryEnsureName for every person with a home — the
// ones homed before #3337 get their name on the first tick after a deploy.
func (s *Server) entryEnsureNames(now time.Time) {
	homes, err := s.Store.EntryHomes()
	if err != nil {
		log.Printf("entry: read the homes: %v", err)
		return
	}
	for _, h := range homes {
		s.entryEnsureName(h.Person, now, true)
	}
}

// entrySuggestedName is the name a first visit offers: the GitHub login,
// else the principal's login, made into an address name — "" when neither
// fits or someone else has it.
func (s *Server) entrySuggestedName(person string) string {
	var cands []string
	if l := s.personLogin(person); l != "" {
		cands = append(cands, l)
	}
	if p, err := s.Store.Principal(person); err == nil {
		cands = append(cands, p.Login)
	}
	names, _ := s.Store.EntryNames(time.Now())
	for _, c := range cands {
		n := entrySuggestName(c)
		if n == "" {
			continue
		}
		free := true
		for _, en := range names {
			if en.Name == n && en.Person != person {
				free = false
			}
		}
		if free {
			return n
		}
	}
	return ""
}

// EntryKeyRequest is POST EntryKeysPath / PATCH …/<id>.
type EntryKeyRequest struct {
	PublicKey string `json:"public_key"`
	Name      string `json:"name"`
}

// handleEntryKeys serves EntryKeysPath and EntryKeysPath+"/<id>".
func (s *Server) handleEntryKeys(w http.ResponseWriter, r *http.Request) {
	c, ok := s.entryCallerOf(w, r)
	if !ok {
		return
	}
	now := time.Now()
	id := strings.Trim(strings.TrimPrefix(r.URL.Path, control.EntryKeysPath), "/")
	switch {
	case id == "" && r.Method == http.MethodGet:
		s.writeEntryView(w, c, now)
	case id == "" && r.Method == http.MethodPost:
		if c.operator {
			httpError(w, http.StatusForbidden, "a key is added by its owner alone")
			return
		}
		s.addEntryKey(w, r, c, now)
	case id != "" && r.Method == http.MethodPatch:
		if c.operator {
			httpError(w, http.StatusForbidden, "a key's name is its owner's")
			return
		}
		var req EntryKeyRequest
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
			httpError(w, http.StatusBadRequest, "body must be JSON {name}")
			return
		}
		k, err := s.Store.RenameEntryKey(c.person, id, entryLabel(req.Name))
		if errors.Is(err, store.ErrEntryKeyNotFound) {
			httpError(w, http.StatusNotFound, "no such key")
			return
		} else if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, k)
	case id != "" && r.Method == http.MethodDelete:
		k, code, err := s.entryRevoke(c, id, now)
		if err != nil {
			httpError(w, code, err.Error())
			return
		}
		writeJSON(w, http.StatusOK, k)
	default:
		w.Header().Set("Allow", "GET, POST, PATCH, DELETE")
		httpError(w, http.StatusMethodNotAllowed, "GET or POST "+control.EntryKeysPath+"; PATCH or DELETE "+control.EntryKeysPath+"/<id>")
	}
}

func (s *Server) addEntryKey(w http.ResponseWriter, r *http.Request, c entryCaller, now time.Time) {
	var req EntryKeyRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, entryKeyMax+4096)).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "body must be JSON {public_key, name?}")
		return
	}
	k, added, code, err := s.entryAdd(c, req.PublicKey, req.Name, now)
	req.PublicKey = "" // nothing below this line holds what was pasted
	if err != nil {
		httpError(w, code, err.Error())
		return
	}
	if added {
		writeJSON(w, http.StatusCreated, k)
		return
	}
	writeJSON(w, http.StatusOK, k)
}

// entryAdd adds one pasted key to c's book: the key, whether it is new, and
// on a refusal the HTTP status and the sentence a person reads. What was
// pasted is held by nothing after this returns.
func (s *Server) entryAdd(c entryCaller, pasted, label string, now time.Time) (store.EntryKey, bool, int, error) {
	typ, b64, fp, comment, err := parseEntryKey(pasted)
	if err != nil {
		result := "refused"
		if errors.Is(err, errEntryPrivate) {
			result = "refused: private key"
		}
		s.entryAudit(store.EntryAudit{At: now, Kind: "key_add", Person: c.person, Result: result, Actor: c.actor})
		return store.EntryKey{}, false, http.StatusUnprocessableEntity, err
	}
	name := entryLabel(label)
	if name == "" {
		name = entryLabel(comment)
	}
	k, added, v, err := s.Store.AddEntryKey(store.EntryKey{ID: entryID("k_"), Person: c.person, FP: fp, Type: typ, B64: b64, Name: name, Created: now.UTC()})
	if errors.Is(err, store.ErrEntryKeyTaken) {
		s.entryAudit(store.EntryAudit{At: now, Kind: "key_add", Person: c.person, FP: fp, Result: "refused: another person's key", Actor: c.actor})
		return store.EntryKey{}, false, http.StatusConflict, errors.New("这把钥匙已经登记在别人名下：每个人用自己的钥匙")
	} else if err != nil {
		return store.EntryKey{}, false, http.StatusInternalServerError, err
	}
	if added {
		s.entryAudit(store.EntryAudit{At: now, Kind: "key_add", Person: c.person, FP: fp, Result: "ok", Actor: c.actor})
		s.entryPushPerson(c.person, v)
	}
	return k, added, http.StatusOK, nil
}

// entryRevoke revokes one of c's keys and tells their home machine.
func (s *Server) entryRevoke(c entryCaller, id string, now time.Time) (store.EntryKey, int, error) {
	k, v, err := s.Store.RevokeEntryKey(c.person, id, now)
	if errors.Is(err, store.ErrEntryKeyNotFound) {
		return k, http.StatusNotFound, errors.New("no such key")
	} else if err != nil {
		return k, http.StatusInternalServerError, err
	}
	if v > 0 {
		s.entryAudit(store.EntryAudit{At: now, Kind: "key_revoke", Person: c.person, FP: k.FP, Result: "ok", Actor: c.actor})
		s.entryPushPerson(c.person, v)
	}
	return k, http.StatusOK, nil
}

// EntryNameRequest is PUT EntryNamePath.
type EntryNameRequest struct {
	Name string `json:"name"`
}

// handleEntryName serves EntryNamePath: a person picks or changes their own
// address name. The operator picks no one's — the one name the hub gives a
// person without asking is their suggested name, claimed with their home
// (entryEnsureName, claude-fleet#3337), never one named here.
func (s *Server) handleEntryName(w http.ResponseWriter, r *http.Request) {
	c, ok := s.entryCallerOf(w, r)
	if !ok {
		return
	}
	if r.Method != http.MethodPut {
		w.Header().Set("Allow", "PUT")
		httpError(w, http.StatusMethodNotAllowed, "PUT {name}")
		return
	}
	if c.operator {
		httpError(w, http.StatusForbidden, "an address name is its owner's to pick")
		return
	}
	var req EntryNameRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "body must be JSON {name}")
		return
	}
	name, v, code, err := s.entrySetName(c, req.Name, time.Now())
	if err != nil {
		httpError(w, code, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"name": name, "version": v})
}

// entrySetName gives c the address name: the name as stored, the version.
func (s *Server) entrySetName(c entryCaller, raw string, now time.Time) (string, int, int, error) {
	name := strings.ToLower(strings.TrimSpace(raw))
	if why := entryNameCheck(name); why != "" {
		return name, 0, http.StatusUnprocessableEntity, errors.New(why)
	}
	v, err := s.Store.SetEntryName(c.person, name, now)
	if errors.Is(err, store.ErrEntryNameTaken) {
		return name, 0, http.StatusConflict, errors.New("「" + name + "」已经有人用了，换一个")
	} else if err != nil {
		return name, 0, http.StatusInternalServerError, err
	}
	if v > 0 {
		s.entryAudit(store.EntryAudit{At: now, Kind: "name_set", Person: c.person, Result: name, Actor: c.actor})
		s.entryPushPerson(c.person, v)
	}
	return name, v, http.StatusOK, nil
}

// EntryHomeRequest is PUT EntryHomePath.
type EntryHomeRequest struct {
	Machine string `json:"machine"`
	Login   string `json:"login,omitempty"`
}

// handleEntryHome serves EntryHomePath: GET the home and the choices, PUT
// one of the choices.
func (s *Server) handleEntryHome(w http.ResponseWriter, r *http.Request) {
	c, ok := s.entryCallerOf(w, r)
	if !ok {
		return
	}
	now := time.Now()
	switch r.Method {
	case http.MethodGet:
		s.writeEntryView(w, c, now)
		return
	case http.MethodPut:
	default:
		w.Header().Set("Allow", "GET, PUT")
		httpError(w, http.StatusMethodNotAllowed, "GET or PUT {machine, login?}")
		return
	}
	var req EntryHomeRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil || strings.TrimSpace(req.Machine) == "" {
		httpError(w, http.StatusBadRequest, "body must be JSON {machine, login?}")
		return
	}
	h, v, code, err := s.entrySetHome(c, req.Machine, req.Login, now)
	if err != nil {
		httpError(w, code, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"home": h, "version": v})
}

// entrySetHome moves c's home to one of their choices (machine by hostname
// or alias; login when they have several there): the home, the version.
func (s *Server) entrySetHome(c entryCaller, machine, login string, now time.Time) (store.EntryHome, int, int, error) {
	choices, err := s.entryHomeChoices(c.person, now)
	if err != nil {
		return store.EntryHome{}, 0, http.StatusInternalServerError, err
	}
	want := strings.TrimSpace(machine)
	aliases := map[string]string{} // hostname → its routes alias
	for _, m := range s.fleetMachines() {
		aliases[strings.ToLower(m.Hostname)] = m.alias()
	}
	var pick *EntryHomeChoice
	for i, ch := range choices {
		named := sameMachine(ch.Machine, want) || (aliases[strings.ToLower(ch.Machine)] != "" && strings.EqualFold(aliases[strings.ToLower(ch.Machine)], want))
		if named && (login == "" || login == ch.Login) {
			if pick != nil && login == "" {
				return store.EntryHome{}, 0, http.StatusConflict, errors.New("you have more than one login there with a live fleet — name the login")
			}
			pick = &choices[i]
		}
	}
	if pick == nil {
		return store.EntryHome{}, 0, http.StatusUnprocessableEntity, errors.New("只能换到你有登录、且上面有在用的 fleet 的机器")
	}
	old, hadOld, err := s.Store.EntryHomeOf(c.person)
	if err != nil {
		return store.EntryHome{}, 0, http.StatusInternalServerError, err
	}
	h := store.EntryHome{Person: c.person, Machine: pick.Machine, Login: pick.Login, SetBy: c.actor, SetAt: now.UTC()}
	v, err := s.Store.SetEntryHome(h)
	if err != nil {
		return store.EntryHome{}, 0, http.StatusInternalServerError, err
	}
	if v > 0 {
		s.entryAudit(store.EntryAudit{At: now, Kind: "home_set", Person: c.person, Login: h.Login, Machine: h.Machine, Result: "ok", Actor: c.actor})
		if nv := s.entryEnsureName(c.person, now, false); nv > v {
			v = nv // one push carries both
		}
		// Both the new home and the one it left hear it.
		hosts := []string{h.Machine}
		if hadOld {
			hosts = append(hosts, old.Machine)
		}
		s.broadcastEntry(v, hosts...)
	} else {
		h = old
	}
	return h, v, http.StatusOK, nil
}

// entryPushPerson pushes v to person's home machine — none when they have
// no home yet.
func (s *Server) entryPushPerson(person string, v int) {
	if h, ok, err := s.Store.EntryHomeOf(person); err == nil && ok {
		s.broadcastEntry(v, h.Machine)
	}
}

// nodeHost is the machine a connected endpoint is on.
func (s *Server) nodeHost(endpointID string) string {
	ep, err := s.Store.EndpointByID(endpointID)
	if err != nil || ep == nil {
		return ""
	}
	host, _ := s.peerSelf(ep)
	if host == "" {
		host = s.endpointHost(*ep)
	}
	return host
}

// pushEntry tells one connection the version v (0 = the current one) when it
// has not heard it yet. Off, no capability, or nothing ever changed → no
// message. A failed write is not recorded: the next beat tries again.
func (s *Server) pushEntry(endpointID string, nc *nodeConn, v int) {
	if !nc.canEntryKeys || !s.entryOn() {
		return
	}
	if v <= 0 {
		cur, err := s.Store.EntryVersion()
		if err != nil {
			log.Printf("node %s: read the entry version: %v", endpointID, err)
			return
		}
		v = cur
	}
	nc.pushMu.Lock()
	defer nc.pushMu.Unlock()
	if v <= 0 || nc.entrySent.Load() >= int64(v) {
		return
	}
	msg, err := control.New(control.TypeEntryKeys, control.EntryKeys{Version: v})
	if err != nil {
		return
	}
	wctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if s.nodes.get(endpointID) != nc {
		return // a newer link took over; it hears the version on its own first beat
	}
	if err := s.SendNodeWrite(wctx, endpointID, msg); err != nil {
		return
	}
	nc.entrySent.Store(int64(v))
}

// broadcastEntry pushes v to every connection with CapEntryKeys on one of
// hosts — and to no other machine.
func (s *Server) broadcastEntry(v int, hosts ...string) {
	if !s.entryOn() || len(hosts) == 0 {
		return
	}
	hosts = s.withDoors(hosts)
	// The machine reports how the outside reaches it right after it applies
	// the list (claude-fleet#3199): that report is checked, never answered
	// from the last check.
	s.entryReachAt.Range(func(k, _ any) bool {
		for _, h := range hosts {
			if h != "" && (sameMachine(k.(string), h) || sameMachine(h, k.(string))) {
				s.entryReachAt.Delete(k)
			}
		}
		return true
	})
	s.nodes.each(func(id string, c *nodeConn) {
		if !c.canEntryKeys {
			return
		}
		go func() {
			host := s.nodeHost(id)
			if host == "" {
				return
			}
			for _, h := range hosts {
				if h != "" && (sameMachine(host, h) || sameMachine(h, host)) {
					s.pushEntry(id, c, v)
					return
				}
			}
		}()
	})
}

// entryMachineOf authenticates a machine's own door: the bearer must be the
// machine program's token (its link says CapMachine, or the endpoint is
// root's). It returns the machine's name; "" has answered already.
func (s *Server) entryMachineOf(w http.ResponseWriter, r *http.Request) string {
	w.Header().Set("Cache-Control", "no-store")
	if !nodeAuthHeld(r) {
		w.Header().Set("WWW-Authenticate", `Bearer realm="ccquota"`)
	}
	// Its signature, else its token (claude-fleet#3710).
	ep, _, ok := s.nodeEndpointOr(w, r, "the machine's node token is required", "unrecognised node token")
	if !ok {
		return ""
	}
	if !s.entryOn() {
		httpError(w, http.StatusNotFound, "the direct door is off on this hub ("+EntryKey+")")
		return ""
	}
	return s.nodeMachineHost(w, r, ep)
}

// nodeMachineHost is the machine a machine's node program (ccquota agent
// --machine, or the node's root) speaks for; "" with the answer written when
// the caller is a login's own agent or the machine has no name yet. A machine's
// program is the endpoint that ENROLLED as root by an operator's or the hub's
// code (nodeSelf, task MPCX) — never a login, a hello's capability or a report
// that says root.
func (s *Server) nodeMachineHost(w http.ResponseWriter, r *http.Request, ep *store.Endpoint) string {
	self := s.nodeSelf(ep)
	host := self.Host
	link := false
	if c := s.nodes.get(ep.ID); c != nil && c.machineLink {
		link = true
	} else if peer, ok := s.peerOf(r.Context(), ep.ID); ok && peer.HasCap(control.CapMachine) {
		link = true
	}
	if !self.Machine && !self.machineByLegacy(link) {
		httpError(w, http.StatusForbidden, "only the machine's node program (ccquota agent --machine) reads the door's list")
		return ""
	}
	if host == "" {
		host = s.endpointHost(*ep)
	}
	if host == "" {
		httpError(w, http.StatusConflict, "this machine has not said its name yet — wait for its first heartbeat")
		return ""
	}
	return host
}

// handleNodeEntryKeys serves EntryKeysNodePath.
func (s *Server) handleNodeEntryKeys(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		httpError(w, http.StatusMethodNotAllowed, "GET")
		return
	}
	host := s.entryMachineOf(w, r)
	if host == "" {
		return
	}
	if isUserPodName(host) {
		// a pod whose sshd takes the keys it pulls (claude-fleet#4193)
		s.noteJump(r, host, false, time.Now())
	}
	out, err := s.entryNodeList(host)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	writeJSON(w, http.StatusOK, out)
}

// entryNodeList is host's list: every login homed on it — never a fleet
// admin's — with its owner's live keys.
func (s *Server) entryNodeList(host string) (control.EntryNodeList, error) {
	out := control.EntryNodeList{Logins: map[string]control.EntryNodeLogin{}, DoorCA: s.doorCAFor()}
	// The version first: a change racing this read makes the node pull again.
	v, err := s.Store.EntryVersion()
	if err != nil {
		return out, err
	}
	out.Version = v
	homes, err := s.Store.EntryHomes()
	if err != nil {
		return out, err
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return out, err
	}
	for _, h := range homes {
		if !sameMachine(host, h.Machine) && !sameMachine(h.Machine, host) {
			continue
		}
		if s.isFleetAdmin(h.Login) || !control.ValidExistingLogin(h.Login) {
			continue
		}
		if prev, dup := out.Logins[h.Login]; dup {
			log.Printf("entry: %s on %s is home to %s and %s; keeping %s", h.Login, host, prev.Person, h.Person, prev.Person)
			continue
		}
		l := control.EntryNodeLogin{Person: h.Person, Keys: []control.EntryNodeKey{}}
		if machineDenied(settings, host, h.Person) != "" {
			// The person's machine allowlist leaves this home out
			// (claude-fleet#3824): the login stays listed, with no key —
			// the door lets nobody in as them until the list lets it back.
			out.Logins[h.Login] = l
			continue
		}
		keys, err := s.Store.EntryKeys(h.Person, false)
		if err != nil {
			return out, err
		}
		for _, k := range keys {
			l.Keys = append(l.Keys, control.EntryNodeKey{FP: k.FP, Type: k.Type, B64: k.B64, Name: k.Name})
		}
		out.Logins[h.Login] = l
	}
	return out, nil
}

// EntryAuditLine is one line a machine sends: Machine is the hub's to fill.
type EntryAuditLine struct {
	ID       string    `json:"id"`
	At       time.Time `json:"at"`
	Kind     string    `json:"kind,omitempty"`
	Person   string    `json:"person,omitempty"`
	Login    string    `json:"login,omitempty"`
	FP       string    `json:"fp,omitempty"`
	SourceIP string    `json:"source_ip,omitempty"`
	Result   string    `json:"result,omitempty"`
}

// EntryAuditRequest is POST EntryAuditNodePath.
type EntryAuditRequest struct {
	Lines []EntryAuditLine `json:"lines"`
}

var entryAuditIDRE = regexp.MustCompile(`^[A-Za-z0-9._:-]{1,80}$`)

// handleNodeEntryAudit serves EntryAuditNodePath: lines already recorded
// (the same id) are skipped, so a node resends its backlog freely.
func (s *Server) handleNodeEntryAudit(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST {lines:[…]}")
		return
	}
	host := s.entryMachineOf(w, r)
	if host == "" {
		return
	}
	var req EntryAuditRequest
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&req); err != nil {
		httpError(w, http.StatusBadRequest, "body must be JSON {lines:[…]}")
		return
	}
	if len(req.Lines) > entryAuditMax {
		httpError(w, http.StatusRequestEntityTooLarge, fmt.Sprintf("at most %d lines a request", entryAuditMax))
		return
	}
	now := time.Now()
	lines := make([]store.EntryAudit, 0, len(req.Lines))
	for _, l := range req.Lines {
		if !entryAuditIDRE.MatchString(l.ID) {
			httpError(w, http.StatusBadRequest, "every line needs an id (letters, digits, . _ : -, at most 80)")
			return
		}
		at := l.At
		if at.IsZero() || at.After(now.Add(time.Hour)) {
			at = now
		}
		kind := clip(l.Kind, 40)
		if kind == "" {
			kind = "enter"
		}
		// The machine's own name, never what the line says; the id is the
		// machine's own too, so two machines never collide.
		lines = append(lines, store.EntryAudit{ID: "n:" + clip(strings.ToLower(firstLabel(host)), 60) + ":" + l.ID, At: at,
			Kind: kind, Person: clip(l.Person, 200), Login: clip(l.Login, 64), FP: clip(l.FP, 120),
			Machine: host, SourceIP: clip(l.SourceIP, 64), Result: clip(l.Result, 200), Actor: "node"})
	}
	n, err := s.Store.AddEntryAudit(lines)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.doorJumpWakes(host, lines, now) // claude-fleet#5794: a jump to a pod asleep wakes it
	for _, l := range lines {
		if l.Person != "" && l.FP != "" && (l.Result == "ok" || l.Result == "accepted") {
			if err := s.Store.TouchEntryKey(l.Person, l.FP, l.At); err != nil {
				log.Printf("entry audit: last used: %v", err)
			}
		}
	}
	writeJSON(w, http.StatusOK, map[string]int{"stored": n, "skipped": len(lines) - n})
}
