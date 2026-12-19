package api

import (
	"bytes"
	"context"
	"crypto"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// a made-up APIv3 key: 32 bytes
var tmTestV3Key = strings.Repeat("k", 32)

// fakeWxPay is WeChat Pay's API: orders it was given, their state, every
// answer signed with the platform key.
type fakeWxPay struct {
	t        *testing.T
	platform *rsa.PrivateKey
	merchant *rsa.PublicKey
	mu       sync.Mutex
	orders   map[string]int64 // out_trade_no → fen
	state    map[string]string
	closed   []string
	srv      *httptest.Server
}

func newFakeWxPay(t *testing.T, merchant *rsa.PublicKey) *fakeWxPay {
	pk, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	f := &fakeWxPay{t: t, platform: pk, merchant: merchant, orders: map[string]int64{}, state: map[string]string{}}
	f.srv = httptest.NewServer(http.HandlerFunc(f.serve))
	t.Cleanup(f.srv.Close)
	return f
}

// sign puts the four signature headers on an answer or a notification.
func (f *fakeWxPay) sign(h http.Header, body []byte) {
	ts, nonce := strconv.FormatInt(time.Now().Unix(), 10), "n0nce"
	sum := sha256.Sum256([]byte(ts + "\n" + nonce + "\n" + string(body) + "\n"))
	sig, _ := rsa.SignPKCS1v15(rand.Reader, f.platform, crypto.SHA256, sum[:])
	h.Set("Wechatpay-Timestamp", ts)
	h.Set("Wechatpay-Nonce", nonce)
	h.Set("Wechatpay-Serial", "PUB_KEY_ID_1")
	h.Set("Wechatpay-Signature", base64.StdEncoding.EncodeToString(sig))
}

func (f *fakeWxPay) serve(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	// the merchant's signature over method, path, time, nonce, body
	auth := r.Header.Get("Authorization")
	field := func(k string) string {
		i := strings.Index(auth, k+`="`)
		if i < 0 {
			return ""
		}
		rest := auth[i+len(k)+2:]
		return rest[:strings.Index(rest, `"`)]
	}
	sum := sha256.Sum256([]byte(r.Method + "\n" + r.URL.RequestURI() + "\n" + field("timestamp") + "\n" + field("nonce_str") + "\n" + string(body) + "\n"))
	sig, _ := base64.StdEncoding.DecodeString(field("signature"))
	if !strings.HasPrefix(auth, "WECHATPAY2-SHA256-RSA2048 ") || rsa.VerifyPKCS1v15(f.merchant, crypto.SHA256, sum[:], sig) != nil {
		w.WriteHeader(http.StatusUnauthorized)
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	reply := func(v any) {
		b, _ := json.Marshal(v)
		f.sign(w.Header(), b)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(b)
	}
	switch {
	case r.Method == http.MethodPost && r.URL.Path == "/v3/pay/transactions/native":
		var in struct {
			OutTradeNo string `json:"out_trade_no"`
			Amount     struct{ Total int64 }
		}
		_ = json.Unmarshal(body, &in)
		f.orders[in.OutTradeNo] = in.Amount.Total
		f.state[in.OutTradeNo] = "NOTPAY"
		reply(map[string]string{"code_url": "weixin://wxpay/bizpayurl?pr=" + in.OutTradeNo})
	case r.Method == http.MethodGet && strings.HasPrefix(r.URL.Path, "/v3/pay/transactions/out-trade-no/"):
		no := strings.TrimPrefix(r.URL.Path, "/v3/pay/transactions/out-trade-no/")
		fen, ok := f.orders[no]
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`{"code":"ORDER_NOT_EXIST"}`))
			return
		}
		reply(map[string]any{"out_trade_no": no, "transaction_id": "wx" + no, "trade_state": f.state[no],
			"mchid": "1600000000", "appid": "wxapp", "amount": map[string]int64{"total": fen}})
	case r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/close"):
		no := strings.TrimSuffix(strings.TrimPrefix(r.URL.Path, "/v3/pay/transactions/out-trade-no/"), "/close")
		f.closed = append(f.closed, no)
		f.state[no] = "CLOSED"
		w.WriteHeader(http.StatusNoContent)
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

func (f *fakeWxPay) pay(no string) {
	f.mu.Lock()
	f.state[no] = "SUCCESS"
	f.mu.Unlock()
}

// notify is WeChat's notification for an order, encrypted and signed.
func (f *fakeWxPay) notify(t *testing.T, no string) (http.Header, []byte) {
	plain, _ := json.Marshal(map[string]any{"out_trade_no": no, "trade_state": "SUCCESS"})
	blk, _ := aes.NewCipher([]byte(tmTestV3Key))
	g, _ := cipher.NewGCMWithNonceSize(blk, 12)
	nonce := "abcdefghijkl"
	ct := g.Seal(nil, []byte(nonce), plain, []byte("transaction"))
	body, _ := json.Marshal(map[string]any{"event_type": "TRANSACTION.SUCCESS", "resource": map[string]string{
		"algorithm": "AEAD_AES_256_GCM", "ciphertext": base64.StdEncoding.EncodeToString(ct), "nonce": nonce, "associated_data": "transaction"}})
	h := http.Header{}
	f.sign(h, body)
	return h, body
}

func pemOf(t *testing.T, typ string, der []byte) string {
	return strings.ReplaceAll(string(pem.EncodeToMemory(&pem.Block{Type: typ, Bytes: der})), "\n", `\n`)
}

func newTmHarness(t *testing.T, mode string, probe ...string) (*Server, *fakeWxPay) {
	t.Helper()
	mk, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	f := newFakeWxPay(t, &mk.PublicKey)
	der, _ := x509.MarshalPKCS8PrivateKey(mk)
	pub, _ := x509.MarshalPKIXPublicKey(&f.platform.PublicKey)
	p, err := NewWxPay(WxPayConfig{Mode: mode, MchID: "1600000000", AppID: "wxapp", SerialNo: "SER1",
		KeyPEM: pemOf(t, "PRIVATE KEY", der), APIv3Key: tmTestV3Key, PlatformKeyPEM: pemOf(t, "PUBLIC KEY", pub),
		PlatformKeyID: "PUB_KEY_ID_1", NotifyURL: "https://pay.example.com/pay/wx/notify", ProbePeople: strings.Join(probe, ",")})
	if err != nil {
		t.Fatal(err)
	}
	p.base = f.srv.URL
	return &Server{Store: tmStore(t), WxPay: p}, f
}

func tmStore(t *testing.T) *store.Store {
	return openFleetTestStore(t) // pool_usage and the tm_* tables
}

func tmCall(t *testing.T, s *Server, h http.HandlerFunc, method, target, pid string, body any) (int, map[string]any) {
	t.Helper()
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req := httptest.NewRequest(method, target, rd)
	if pid != "" {
		req = req.WithContext(withPrincipal(req.Context(), pid))
	}
	rec := httptest.NewRecorder()
	h(rec, req)
	var out map[string]any
	_ = json.Unmarshal(rec.Body.Bytes(), &out)
	return rec.Code, out
}

func tmUse(t *testing.T, s *Server, pid string, tokens int64) {
	t.Helper()
	if err := s.Store.AddPoolUsage(store.PoolUsage{Principal: pid, Provider: "anthropic", Model: "claude-opus", In: tokens, Requests: 1, At: time.Now()}); err != nil {
		t.Fatal(err)
	}
}

// Buy a month: the order, WeChat's notify (twice: credited once), the trial
// lifted, usage before the purchase free, the quota held, an add-on on top.
func TestTmPlanBuyAndHold(t *testing.T) {
	s, f := newTmHarness(t, "on")
	pid := "p:buyer"
	now := time.Now()
	_ = s.Store.SetFleetSetting(MemberLimitsPrefix+pid, "until=2099-01-01T00:00:00Z,tokens=1000000,sessions=1", now)
	tmUse(t, s, pid, 900_000) // a trial's usage: never charged

	// an add-on needs a plan
	if code, _ := tmCall(t, s, s.handleTmOrders, http.MethodPost, TmOrdersPath, pid, map[string]string{"product": "addon_2m"}); code != http.StatusConflict {
		t.Fatalf("addon without a plan: %d; want 409", code)
	}
	code, out := tmCall(t, s, s.handleTmOrders, http.MethodPost, TmOrdersPath, pid, map[string]string{"product": "basic_month"})
	if code != http.StatusOK || !strings.HasPrefix(out["code_url"].(string), "weixin://") || out["amount_fen"].(float64) != 4900 {
		t.Fatalf("order: %d %v", code, out)
	}
	no := out["id"].(string)
	if !strings.HasPrefix(no, "TM") || len(no) != 28 {
		t.Fatalf("order id %q", no)
	}

	// a forged notify: refused, nothing paid
	h, body := f.notify(t, no)
	h.Set("Wechatpay-Signature", base64.StdEncoding.EncodeToString(make([]byte, 256)))
	rec := httptest.NewRecorder()
	s.handleTmNotify(rec, httptest.NewRequest(http.MethodPost, TmNotifyPath, bytes.NewReader(body)).WithContext(context.Background()))
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("forged notify: %d", rec.Code)
	}

	// notified before WeChat says SUCCESS: nothing credited
	h, body = f.notify(t, no)
	req := httptest.NewRequest(http.MethodPost, TmNotifyPath, bytes.NewReader(body))
	req.Header = h
	rec = httptest.NewRecorder()
	s.handleTmNotify(rec, req)
	if o, _ := s.Store.TmOrder(no); rec.Code != http.StatusNoContent || o.Status != store.TmOrderCreated {
		t.Fatalf("unpaid notify: %d %s", rec.Code, o.Status)
	}

	f.pay(no)
	for i := 0; i < 2; i++ {
		req := httptest.NewRequest(http.MethodPost, TmNotifyPath, bytes.NewReader(body))
		req.Header = h
		rec := httptest.NewRecorder()
		s.handleTmNotify(rec, req)
		if rec.Code != http.StatusNoContent {
			t.Fatalf("notify %d: %d %s", i, rec.Code, rec.Body)
		}
	}
	grants, _ := s.Store.TmGrants(pid)
	if len(grants) != 1 || grants[0].Tokens != 4_000_000 {
		t.Fatalf("grants after two notifies: %+v", grants)
	}
	if code, out := tmCall(t, s, s.handleTmOrders, http.MethodGet, TmOrdersPath+"?id="+no, pid, nil); code != http.StatusOK || out["status"] != "paid" {
		t.Fatalf("poll: %d %v", code, out)
	}
	if code, _ := tmCall(t, s, s.handleTmOrders, http.MethodGet, TmOrdersPath+"?id="+no, "p:other", nil); code != http.StatusNotFound {
		t.Fatalf("someone else's order: %d", code)
	}
	set, _ := s.Store.FleetSettings()
	if v := set[MemberLimitsPrefix+pid]; v != "sessions=3" {
		t.Fatalf("trial not lifted: %q", v)
	}

	st, err := s.personBudgetState(pid, time.Now())
	if err != nil || st.Over || st.Plan == nil || st.Plan.Left != 4_000_000 {
		t.Fatalf("after paying: over=%v plan=%+v err=%v", st.Over, st.Plan, err)
	}
	tmUse(t, s, pid, 3_000_000)
	if _, err := s.Store.DrainTmUsage(pid, time.Now()); err != nil {
		t.Fatal(err)
	}
	tmUse(t, s, pid, 1_000_000) // pending, not drained yet: still counted
	st, _ = s.personBudgetState(pid, time.Now())
	if !st.Over || st.Window != "plan_tokens" || !strings.Contains(st.Message, "加量包") {
		t.Fatalf("spent: over=%v window=%q msg=%q left=%d", st.Over, st.Window, st.Message, st.Plan.Left)
	}

	// the add-on, paid by the buyer's own poll
	code, out = tmCall(t, s, s.handleTmOrders, http.MethodPost, TmOrdersPath, pid, map[string]string{"product": "addon_2m"})
	if code != http.StatusOK {
		t.Fatalf("addon: %d %v", code, out)
	}
	f.pay(out["id"].(string))
	if code, out := tmCall(t, s, s.handleTmOrders, http.MethodGet, TmOrdersPath+"?id="+out["id"].(string), pid, nil); code != http.StatusOK || out["status"] != "paid" {
		t.Fatalf("addon poll: %d %v", code, out)
	}
	st, _ = s.personBudgetState(pid, time.Now())
	if st.Over || st.Plan.Left != 2_000_000 {
		t.Fatalf("with the add-on: over=%v left=%d", st.Over, st.Plan.Left)
	}
	if _, err := s.Store.DrainTmUsage(pid, time.Now()); err != nil {
		t.Fatal(err)
	}
	grants, _ = s.Store.TmGrants(pid)
	var used int64
	for _, g := range grants {
		used += g.Used
	}
	if used != 4_000_000 {
		t.Fatalf("drawn %d; want 4000000 (the plan's)", used)
	}

	// an admin who bought (to test) is shown the plan, never held to it;
	// paying leaves an admin's settings alone (no trial to lift)
	admin := "p:admin"
	_ = s.Store.UpsertHubUser(store.HubUser{PrincipalID: admin, Login: "admin", Role: roleAdmin, AddedBy: "test", AddedAt: time.Now()})
	code, out = tmCall(t, s, s.handleTmOrders, http.MethodPost, TmOrdersPath, admin, map[string]string{"product": "basic_month"})
	if code != http.StatusOK {
		t.Fatalf("admin order: %d %v", code, out)
	}
	f.pay(out["id"].(string))
	if _, err := s.tmSettle(context.Background(), out["id"].(string), time.Now()); err != nil {
		t.Fatal(err)
	}
	if set, _ := s.Store.FleetSettings(); set[MemberLimitsPrefix+admin] != "" {
		t.Fatalf("admin's limits written: %q", set[MemberLimitsPrefix+admin])
	}
	tmUse(t, s, admin, 9_000_000)
	if st, _ := s.personBudgetState(admin, time.Now()); st.Over || st.Plan == nil {
		t.Fatalf("admin held: over=%v plan=%+v", st.Over, st.Plan)
	}

	// someone who never bought is untouched
	tmUse(t, s, "p:free", 50_000_000)
	if st, _ := s.personBudgetState("p:free", time.Now()); st.Over || st.Plan != nil {
		t.Fatalf("a non-buyer held: %+v", st)
	}
}

// The grants a plan buys: a year is twelve months staged, a renewal moves
// every running plan grant's end (the roll-over), an add-on runs 3 months.
func TestTmGrantsFor(t *testing.T) {
	at := time.Date(2026, 12, 2, 10, 0, 0, 0, time.UTC)
	year, _ := tmProduct("basic_year")
	p := tmGrantsFor(year, "TMX", time.Time{}, at)
	if len(p.Grants) != 12 || !p.PlanEnd.Equal(at.AddDate(1, 0, 0)) || !p.Grants[11].Starts.Equal(at.AddDate(0, 11, 0)) {
		t.Fatalf("year: end %v, %d grants, last starts %v", p.PlanEnd, len(p.Grants), p.Grants[len(p.Grants)-1].Starts)
	}
	month, _ := tmProduct("basic_month")
	runningEnd := at.Add(10 * 24 * time.Hour)
	p = tmGrantsFor(month, "TMY", runningEnd, at)
	if !p.PlanEnd.Equal(runningEnd.AddDate(0, 1, 0)) || !p.Grants[0].Starts.Equal(at) {
		t.Fatalf("renewal: end %v starts %v", p.PlanEnd, p.Grants[0].Starts)
	}
	add, _ := tmProduct("addon_2m")
	p = tmGrantsFor(add, "TMZ", runningEnd, at)
	if !p.PlanEnd.IsZero() || !p.Grants[0].Expires.Equal(at.AddDate(0, 3, 0)) {
		t.Fatalf("addon: %+v", p)
	}

	// in the store: a renewal keeps last month's leftover to the new end
	s := &Server{Store: tmStore(t)}
	pid := "p:renew"
	_ = s.Store.AddTmOrder(store.TmOrder{ID: "TM1", Person: pid, Product: "basic_month", AmountFen: 4900, Status: store.TmOrderCreated, Created: at, Expires: at})
	_ = s.Store.AddTmOrder(store.TmOrder{ID: "TM2", Person: pid, Product: "basic_month", AmountFen: 4900, Status: store.TmOrderCreated, Created: at, Expires: at})
	for _, id := range []string{"TM1", "TM2"} {
		ok, err := s.Store.PayTmOrder(id, "wx", "SUCCESS", at, func(o store.TmOrder, end time.Time) store.TmPaid { return tmGrantsFor(month, o.ID, end, at) })
		if err != nil || !ok {
			t.Fatalf("pay %s: %v %v", id, ok, err)
		}
	}
	gs, _ := s.Store.TmGrants(pid)
	if len(gs) != 2 || !gs[0].Expires.Equal(at.AddDate(0, 2, 0)) || !gs[1].Expires.Equal(at.AddDate(0, 2, 0)) {
		t.Fatalf("renewed grants: %+v", gs)
	}
}

// Probe: only the named people buy, at 1 fen; a stale open order is closed.
func TestTmProbeAndSweep(t *testing.T) {
	s, f := newTmHarness(t, "probe", "p:tester")
	if code, _ := tmCall(t, s, s.handleTmOrders, http.MethodPost, TmOrdersPath, "p:someone", map[string]string{"product": "basic_month"}); code != http.StatusServiceUnavailable {
		t.Fatalf("probe, not a tester: %d", code)
	}
	code, out := tmCall(t, s, s.handleTmOrders, http.MethodPost, TmOrdersPath, "p:tester", map[string]string{"product": "basic_month"})
	if code != http.StatusOK || out["amount_fen"].(float64) != 1 {
		t.Fatalf("probe order: %d %v", code, out)
	}
	no := out["id"].(string)
	s.TmPlanTick(time.Now().Add(time.Hour))
	if o, _ := s.Store.TmOrder(no); o.Status != store.TmOrderClosed || len(f.closed) != 1 {
		t.Fatalf("stale order: %s closed=%v", o.Status, f.closed)
	}
	// paid after we closed it: WeChat has the money, so it is credited
	f.pay(no)
	if ok, err := s.tmSettle(context.Background(), no, time.Now()); err != nil || !ok {
		t.Fatalf("late payment: %v %v", ok, err)
	}
}

// A spent trial, with the 收银 on, is told what to buy and where — in the
// hub's own words, in the proxy's refusal, and once on WeChat when a task is
// refused; with it off, the words still send the person to an admin.
func TestTmTrialSpentSaysBuy(t *testing.T) {
	s, _ := newTmHarness(t, "on")
	pid := "p:trial"
	now := time.Now()
	_ = s.Store.SetFleetSetting(MemberLimitsPrefix+pid, "until=2099-01-01T00:00:00Z,tokens=1000000,sessions=1", now)
	tmUse(t, s, pid, 1_100_000)
	st, err := s.personBudgetState(pid, time.Now())
	if err != nil || !st.Over || st.Window != "trial_tokens" || !strings.Contains(st.Message, "¥49/月") ||
		!strings.Contains(st.Message, tmPlanPage) || strings.Contains(st.Message, "联系管理员") {
		t.Fatalf("spent trial: over=%v window=%q msg=%q err=%v", st.Over, st.Window, st.Message, err)
	}
	d := personBudgetWords(credgate.BudgetDoc{Rules: []credgate.BudgetRule{{Name: "trial"}}}, s.tmTrialBuyLink())
	if w := d.Rules[0].WordsWhy["tokens"]; !strings.Contains(w, "{used_zh}") || !strings.Contains(w, tmPlanPage) {
		t.Fatalf("proxy words: %q", w)
	}

	s.tmTrialNotice(pid, now)
	s.tmTrialNotice(pid, now) // once
	n := store.Notice{ID: "x", Kind: tmNoticeKind, Owner: pid, Refs: []string{"trial", pid}}
	m, ok, err := s.noticeMsg(n)
	if err != nil || !ok || !strings.Contains(fmt.Sprint(m), "基础套餐") {
		t.Fatalf("notice: ok=%v err=%v msg=%+v", ok, err, m)
	}
	// no longer a spent trial (paid, or limits lifted): nothing is sent
	_ = s.Store.SetFleetSetting(MemberLimitsPrefix+pid, "sessions=3", time.Now())
	if _, ok, _ := s.noticeMsg(n); ok {
		t.Fatal("notice sent to someone no longer on a spent trial")
	}
	// someone who is not on a trial gets no notice written
	s.tmTrialNotice("p:member", now)

	// the 收银 off: the old words, no notice
	s.WxPay = nil
	_ = s.Store.SetFleetSetting(MemberLimitsPrefix+pid, "until=2099-01-01T00:00:00Z,tokens=1000000,sessions=1", time.Now())
	if st, _ := s.personBudgetState(pid, time.Now()); !strings.Contains(st.Message, "联系管理员") {
		t.Fatalf("收银 off: %q", st.Message)
	}
	if _, ok, _ := s.noticeMsg(n); ok {
		t.Fatal("notice with the 收银 off")
	}
}
