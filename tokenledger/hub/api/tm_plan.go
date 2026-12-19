package api

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base32"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Tokenman plans (the 收银, ~/Documents/tokenman-gtm-plan). A person buys a
// plan or an add-on pack with WeChat Pay (wxpay.go); each purchase is token
// grants (store/tm_pay.go):
//
//   - 基础套餐 · 月付 ¥49: 4M tokens, the plan runs one more month.
//   - 基础套餐 · 年付 ¥470: 4M tokens a month, twelve grants, one each month.
//   - 加量包 ¥29: 2M tokens for 3 months; only beside a running plan.
//
// A plan's tokens roll over: every plan grant runs to the plan's end, and a
// renewal moves that end — so what a month leaves is there the next month, as
// long as the plan is renewed. Tokens are counted as every limit here counts
// them (input + cache write + output). A person with any grant is held to
// them: past them (or past the plan with nothing left), every pool request is
// refused with person_budget_exceeded and the words saying what to buy —
// nothing is charged by itself. A person who never bought is not touched.

// tmTickAt is each server's last TmPlanTick (the alert tick is 15 s).
var tmTickAt sync.Map

const (
	tmOrderTTL      = 30 * time.Minute
	tmOrderSweepAge = 35 * time.Minute
	tmQueryEvery    = 3 * time.Second
	tmPlanSessions  = 3
	TmPlanPath      = "/v1/me/plan"
	TmOrdersPath    = "/v1/me/plan/orders"
	TmNotifyPath    = "/pay/wx/notify"
	TmAdminPath     = "/v1/fleet/plans"
	tmNoticeKind    = "tm_plan"
	tmPlanPage      = "/app/me/plan"
)

// TmProduct is one thing on sale.
type TmProduct struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	PriceFen int64  `json:"price_fen"`
	Tokens   int64  `json:"tokens"` // per grant
	Months   int    `json:"months"` // plan months, or the pack's validity
	Kind     string `json:"kind"`   // plan | addon
	Note     string `json:"note"`
}

var tmProducts = []TmProduct{
	{ID: "basic_month", Name: "Tokenman 基础套餐 · 1 个月", PriceFen: 4900, Tokens: 4_000_000, Months: 1, Kind: store.TmGrantPlan,
		Note: "每月 400 万 token，用不完顺延到下月（续费期间有效）"},
	{ID: "basic_year", Name: "Tokenman 基础套餐 · 1 年", PriceFen: 47000, Tokens: 4_000_000, Months: 12, Kind: store.TmGrantPlan,
		Note: "每月发放 400 万 token，共 12 个月，用不完顺延"},
	{ID: "addon_2m", Name: "Tokenman 加量包 · 200 万 token", PriceFen: 2900, Tokens: 2_000_000, Months: 3, Kind: store.TmGrantAddon,
		Note: "200 万 token，3 个月内有效，需有在用的套餐"},
}

func tmProduct(id string) (TmProduct, bool) {
	for _, p := range tmProducts {
		if p.ID == id {
			return p, true
		}
	}
	return TmProduct{}, false
}

var tmB32 = base32.NewEncoding("0123456789ABCDEFGHJKMNPQRSTVWXYZ").WithPadding(base32.NoPadding)

// tmID is prefix + 26 characters: the time, then randomness.
func tmID(prefix string, now time.Time) string {
	b := make([]byte, 16)
	ms := uint64(now.UnixMilli())
	for i := 5; i >= 0; i-- {
		b[i] = byte(ms)
		ms >>= 8
	}
	_, _ = rand.Read(b[6:])
	return prefix + tmB32.EncodeToString(b)[:26]
}

// tmGrantsFor is what product p buys at, given the plan's current end.
func tmGrantsFor(p TmProduct, orderID string, planEnd, at time.Time) store.TmPaid {
	var paid store.TmPaid
	if p.Kind == store.TmGrantAddon {
		paid.Grants = []store.TmGrant{{ID: orderID + "-1", OrderID: orderID, Kind: p.Kind, Tokens: p.Tokens,
			Starts: at, Expires: at.AddDate(0, p.Months, 0)}}
		return paid
	}
	start := at
	if planEnd.After(at) {
		start = planEnd
	}
	end := start.AddDate(0, p.Months, 0)
	paid.PlanEnd = end
	for i := 0; i < p.Months; i++ {
		paid.Grants = append(paid.Grants, store.TmGrant{ID: orderID + "-" + strconv.Itoa(i+1), OrderID: orderID, Kind: p.Kind,
			Tokens: p.Tokens, Starts: start.AddDate(0, i, 0), Expires: end})
	}
	// a renewal while the plan runs: its first month starts now, the rest on schedule
	if planEnd.After(at) {
		paid.Grants[0].Starts = at
	}
	return paid
}

// TmPlanState is a person's plan as they read it.
type TmPlanState struct {
	Customer  bool       `json:"customer"`
	PlanUntil *time.Time `json:"plan_until,omitempty"`
	Left      int64      `json:"left"`     // tokens they may still use now
	Granted   int64      `json:"granted"`  // tokens of the grants running now
	Upcoming  int64      `json:"upcoming"` // a yearly plan's months still to come
	Grants    []tmGrantV `json:"grants,omitempty"`
}

type tmGrantV struct {
	Kind    string    `json:"kind"`
	Tokens  int64     `json:"tokens"`
	Used    int64     `json:"used"`
	Starts  time.Time `json:"starts"`
	Expires time.Time `json:"expires"`
	OrderID string    `json:"order_id,omitempty"`
}

// tmPlanState reads pid's plan at now.
func (s *Server) tmPlanState(pid string, now time.Time) (TmPlanState, error) {
	var st TmPlanState
	ok, err := s.Store.TmCustomer(pid)
	if err != nil || !ok {
		return st, err
	}
	st.Customer = true
	grants, err := s.Store.TmGrants(pid)
	if err != nil {
		return st, err
	}
	var planEnd time.Time
	for _, g := range grants {
		if g.Kind == store.TmGrantPlan && g.Expires.After(planEnd) {
			planEnd = g.Expires
		}
		if !g.Expires.After(now) {
			continue
		}
		st.Grants = append(st.Grants, tmGrantV{Kind: g.Kind, Tokens: g.Tokens, Used: g.Used, Starts: g.Starts, Expires: g.Expires, OrderID: g.OrderID})
		if g.Starts.After(now) {
			st.Upcoming += g.Tokens
			continue
		}
		st.Granted += g.Tokens
		st.Left += g.Tokens - g.Used
	}
	if !planEnd.IsZero() {
		st.PlanUntil = &planEnd
	}
	pending, err := s.Store.TmPendingTokens(pid)
	if err != nil {
		return st, err
	}
	st.Left -= pending
	if st.Left < 0 {
		st.Left = 0
	}
	return st, nil
}

// applyTmPlan holds a person who bought to what they bought.
func (s *Server) applyTmPlan(st *PersonBudgetState, now time.Time) {
	if s.Store == nil {
		return
	}
	p, err := s.tmPlanState(st.Principal, now)
	if err != nil {
		log.Printf("tokenman plan of %s: %v", st.Principal, err)
		return
	}
	if !p.Customer {
		return
	}
	st.Plan = &p
	if st.Over || p.Left > 0 {
		return
	}
	// an admin is never held to a plan: one bought to test the 收银 is not
	// the hub's own budget (2026-12-02, the first live purchase)
	if u, err := s.Store.HubUserByPrincipal(st.Principal); err == nil && u != nil && u.Role == roleAdmin {
		return
	}
	link := s.humanURL(nil) + tmPlanPage
	st.Over, st.Error = true, PersonBudgetExceeded
	if p.PlanUntil == nil || !p.PlanUntil.After(now) {
		st.Window = "plan"
		st.Message = "Tokenman 套餐已到期，续费后任务自动恢复：" + link + "（" + PersonBudgetExceeded + "）"
		return
	}
	st.Window = "plan_tokens"
	st.Message = "Tokenman 本期 token 额度已用完，可购买加量包，或等下个月额度发放：" + link + "（" + PersonBudgetExceeded + "）"
}

// tmPrice is what pid pays for p (1 fen when probing).
func (s *Server) tmPrice(p TmProduct, pid string) (int64, bool) {
	if s.WxPay.Probe {
		return 1, s.WxPay.ProbePeople[pid]
	}
	return p.PriceFen, true
}

// handleTmPlan answers GET /v1/me/plan: the plan, the products, the orders.
func (s *Server) handleTmPlan(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		httpError(w, http.StatusMethodNotAllowed, "GET only")
		return
	}
	pid := principalOf(r.Context())
	if pid == "" || s.Store == nil {
		httpError(w, http.StatusUnauthorized, "sign in")
		return
	}
	now := time.Now()
	st, err := s.tmPlanState(pid, now)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	orders, err := s.Store.TmOrders(pid, 20)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if doorOf(r.Context()) != doorAgent && viewAsOf(r.Context()) == nil {
		s.tmPlanViewed(pid, st, now)
	}
	var products []TmProduct
	for _, p := range tmProducts {
		if s.WxPay != nil {
			if fen, ok := s.tmPrice(p, pid); ok {
				p.PriceFen = fen
				products = append(products, p)
			}
		}
	}
	type orderV struct {
		ID        string     `json:"id"`
		Product   string     `json:"product"`
		Name      string     `json:"name"`
		AmountFen int64      `json:"amount_fen"`
		Status    string     `json:"status"`
		Created   time.Time  `json:"created"`
		PaidAt    *time.Time `json:"paid_at,omitempty"`
	}
	ov := []orderV{}
	for _, o := range orders {
		p, _ := tmProduct(o.Product)
		v := orderV{ID: o.ID, Product: o.Product, Name: p.Name, AmountFen: o.AmountFen, Status: o.Status, Created: o.Created}
		if !o.PaidAt.IsZero() {
			t := o.PaidAt
			v.PaidAt = &t
		}
		ov = append(ov, v)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"enabled": s.WxPay != nil && len(products) > 0, "plan": st, "products": products, "orders": ov,
		"invoice": "需要发票请联系客服，注明订单号",
	})
}

// handleTmOrders: POST {product} places an order (its code_url to show as a
// QR code); GET ?id= is one order, asking WeChat while it is open.
func (s *Server) handleTmOrders(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	pid := principalOf(r.Context())
	if pid == "" || s.Store == nil {
		httpError(w, http.StatusUnauthorized, "sign in")
		return
	}
	switch r.Method {
	case http.MethodGet:
		o, err := s.Store.TmOrder(r.URL.Query().Get("id"))
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		if o == nil || o.Person != pid {
			httpError(w, http.StatusNotFound, "no such order")
			return
		}
		now := time.Now()
		if o.Status == store.TmOrderCreated && s.WxPay != nil && now.Sub(o.QueriedAt) >= tmQueryEvery {
			_ = s.Store.TouchTmOrder(o.ID, now)
			if _, err := s.tmSettle(r.Context(), o.ID, now); err != nil {
				log.Printf("tokenman pay: poll %s: %v", o.ID, err)
			}
			if o, err = s.Store.TmOrder(o.ID); err != nil || o == nil {
				httpError(w, http.StatusInternalServerError, "order lost")
				return
			}
		}
		writeJSON(w, http.StatusOK, map[string]any{"id": o.ID, "status": o.Status, "product": o.Product,
			"amount_fen": o.AmountFen, "expires": o.Expires})
	case http.MethodPost:
		if viewAsOf(r.Context()) != nil {
			httpError(w, http.StatusForbidden, "read-only preview")
			return
		}
		if s.WxPay == nil {
			httpError(w, http.StatusServiceUnavailable, "收银未开通")
			return
		}
		var in struct {
			Product string `json:"product"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&in); err != nil {
			httpError(w, http.StatusBadRequest, "want {product}")
			return
		}
		p, ok := tmProduct(in.Product)
		if !ok {
			httpError(w, http.StatusBadRequest, "no such product")
			return
		}
		fen, ok := s.tmPrice(p, pid)
		if !ok {
			httpError(w, http.StatusServiceUnavailable, "收银测试中，暂未开放")
			return
		}
		now := time.Now()
		if p.Kind == store.TmGrantAddon {
			end, err := s.Store.TmPlanEnd(pid)
			if err != nil {
				httpError(w, http.StatusInternalServerError, err.Error())
				return
			}
			if !end.After(now) {
				httpError(w, http.StatusConflict, "加量包需要有在用的基础套餐，请先开通套餐")
				return
			}
		}
		o := store.TmOrder{ID: tmID("TM", now), Person: pid, Product: p.ID, AmountFen: fen, Status: store.TmOrderCreated,
			Created: now, Expires: now.Add(tmOrderTTL)}
		if err := s.Store.AddTmOrder(o); err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		ctx, cancel := context.WithTimeout(r.Context(), 10*time.Second)
		defer cancel()
		code, err := s.WxPay.NativeOrder(ctx, o.ID, p.Name, fen, o.Expires)
		if err != nil {
			log.Printf("tokenman pay: order %s: %v", o.ID, err)
			_ = s.Store.CloseTmOrder(o.ID, "CREATE_FAILED", now)
			httpError(w, http.StatusBadGateway, "微信支付下单失败，请稍后再试")
			return
		}
		if err := s.Store.SetTmOrderCode(o.ID, code); err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		_ = s.Store.HubAudit(actorOf(r), "tokenman.order", pid, "ok", fmt.Sprintf("%s · %s · %d fen", o.ID, p.ID, fen), now)
		writeJSON(w, http.StatusOK, map[string]any{"id": o.ID, "code_url": code, "amount_fen": fen, "name": p.Name, "expires": o.Expires})
	default:
		w.Header().Set("Allow", "GET, POST")
		httpError(w, http.StatusMethodNotAllowed, "GET or POST")
	}
}

// tmSettle asks WeChat about an order and credits it once paid: the amount,
// merchant and app must be ours. true = this call credited it.
func (s *Server) tmSettle(ctx context.Context, id string, now time.Time) (bool, error) {
	t, err := s.WxPay.QueryOrder(ctx, id)
	if err != nil || t == nil || t.TradeState != "SUCCESS" {
		return false, err
	}
	o, err := s.Store.TmOrder(id)
	if err != nil || o == nil {
		return false, err
	}
	if t.Amount.Total != o.AmountFen || t.MchID != s.WxPay.MchID || t.AppID != s.WxPay.AppID {
		_ = s.Store.HubAudit("tokenman-pay", "tokenman.mismatch", o.Person, "error",
			fmt.Sprintf("%s · wx %d fen %s %s", id, t.Amount.Total, t.MchID, t.AppID), now)
		return false, fmt.Errorf("order %s does not match WeChat's", id)
	}
	p, ok := tmProduct(o.Product)
	if !ok {
		return false, fmt.Errorf("order %s: unknown product %s", id, o.Product)
	}
	paid, err := s.Store.PayTmOrder(id, t.TransactionID, t.TradeState, now, func(o store.TmOrder, planEnd time.Time) store.TmPaid {
		return tmGrantsFor(p, o.ID, planEnd, now)
	})
	if err != nil || !paid {
		return false, err
	}
	_ = s.Store.HubAudit("tokenman-pay", "tokenman.paid", o.Person, "ok",
		fmt.Sprintf("%s · %s · %d fen · wx %s", id, p.ID, o.AmountFen, t.TransactionID), now)
	log.Printf("tokenman pay: %s paid %s (%s)", o.Person, id, p.ID)
	s.tmEndTrial(o.Person, now)
	return true, nil
}

// tmEndTrial makes a paying trial member a member: no end, no trial ceiling,
// tmPlanSessions at once (the key stays, so no sign-in grants a trial again).
func (s *Server) tmEndTrial(pid string, now time.Time) {
	key := MemberLimitsPrefix + pid
	settings, err := s.Store.FleetSettings()
	if err != nil {
		log.Printf("tokenman pay: %s: %v", pid, err)
		return
	}
	old := settings[key]
	// only a trial is lifted: someone with no limits (an admin, a member)
	// keeps none, and a member's own session count stays
	l, ok := memberLimitsOf(settings, pid)
	if !ok || (l.Until.IsZero() && l.Tokens <= 0 && l.USD <= 0) {
		return
	}
	v := MemberLimits{Sessions: tmPlanSessions}.String()
	if old == v {
		return
	}
	if err := s.Store.SetFleetSetting(key, v, now); err != nil {
		log.Printf("tokenman pay: %s: %v", pid, err)
		return
	}
	s.settingAudit("tokenman-pay", key, old, v, now)
}

// handleTmNotify is WeChat's word that an order changed: checked, opened,
// then WeChat is asked itself before anything is credited.
func (s *Server) handleTmNotify(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		httpError(w, http.StatusMethodNotAllowed, "POST only")
		return
	}
	if s.WxPay == nil || s.Store == nil {
		writeJSON(w, http.StatusUnauthorized, map[string]string{"code": "FAIL", "message": "off"})
		return
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, 65537))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"code": "FAIL", "message": "read"})
		return
	}
	ev, t, err := s.WxPay.ParseNotify(r.Header, body)
	if err != nil {
		log.Printf("tokenman pay: notify refused: %v", err)
		writeJSON(w, http.StatusUnauthorized, map[string]string{"code": "FAIL", "message": "verify"})
		return
	}
	if !strings.HasPrefix(ev, "TRANSACTION.") || !strings.HasPrefix(t.OutTradeNo, "TM") {
		w.WriteHeader(http.StatusNoContent)
		return
	}
	if _, err := s.tmSettle(r.Context(), t.OutTradeNo, time.Now()); err != nil {
		log.Printf("tokenman pay: notify %s: %v", t.OutTradeNo, err)
		writeJSON(w, http.StatusInternalServerError, map[string]string{"code": "FAIL", "message": "retry"})
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

// TmPlanTick is the minute's work, on the leader: stale orders settled or
// closed, every buyer's usage drawn from their grants, their notices.
func (s *Server) TmPlanTick(now time.Time) {
	if s.Store == nil {
		return
	}
	if v, ok := tmTickAt.Load(s); ok && now.Sub(v.(time.Time)) < time.Minute {
		return
	}
	tmTickAt.Store(s, now)
	if s.WxPay != nil {
		s.tmSweepOrders(now)
	}
	people, err := s.Store.TmCustomers()
	if err != nil {
		log.Printf("tokenman plan tick: %v", err)
		return
	}
	for _, pid := range people {
		if _, err := s.Store.DrainTmUsage(pid, now); err != nil {
			log.Printf("tokenman plan tick: %s: %v", pid, err)
			continue
		}
		s.tmNotices(pid, now)
	}
}

func (s *Server) tmSweepOrders(now time.Time) {
	stale, err := s.Store.StaleTmOrders(now.Add(-tmOrderSweepAge), 50)
	if err != nil {
		log.Printf("tokenman pay sweep: %v", err)
		return
	}
	for _, o := range stale {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		paid, err := s.tmSettle(ctx, o.ID, now)
		if err == nil && !paid {
			if cur, _ := s.Store.TmOrder(o.ID); cur != nil && cur.Status == store.TmOrderCreated {
				if err = s.WxPay.CloseOrder(ctx, o.ID); err == nil {
					err = s.Store.CloseTmOrder(o.ID, "CLOSED", now)
				}
			}
		}
		cancel()
		if err != nil {
			log.Printf("tokenman pay sweep: %s: %v", o.ID, err)
		}
	}
}

// tmNotices writes the notices pid is owed now, each once: 80% used, all
// used, the plan ending in 3 days. The words are made when it is sent (and
// nothing is sent once it no longer holds).
func (s *Server) tmNotices(pid string, now time.Time) {
	p, err := s.tmPlanState(pid, now)
	if err != nil || !p.Customer || p.PlanUntil == nil {
		return
	}
	end := p.PlanUntil.Unix()
	var due []string
	if p.Granted > 0 && p.PlanUntil.After(now) {
		key := strconv.FormatInt(end, 10) + "-" + strconv.FormatInt(p.Granted, 10)
		switch {
		case p.Left == 0:
			due = append(due, "out-"+key)
		case p.Left*5 <= p.Granted:
			due = append(due, "low-"+key)
		}
	}
	if p.PlanUntil.After(now) && p.PlanUntil.Sub(now) <= 3*24*time.Hour {
		due = append(due, "end-"+strconv.FormatInt(end, 10))
	}
	for _, d := range due {
		n := store.Notice{ID: "nt-tm-" + pid + "-" + d, Kind: tmNoticeKind, Owner: pid, Refs: []string{strings.SplitN(d, "-", 2)[0], pid}}
		if err := s.Store.EnqueueNotice(n, now); err != nil {
			if !isDupNotice(s, n.ID) {
				log.Printf("tokenman plan: notice %s: %v", n.ID, err)
			}
			continue
		}
		s.notifyKick()
	}
}

// tmTrialBuyLink is where a spent trial is sent to buy: the plan page, while
// the 收银 is on; "" when it is off (the words then send the person to an admin).
func (s *Server) tmTrialBuyLink() string {
	if s.WxPay == nil {
		return ""
	}
	return s.humanURL(nil) + tmPlanPage
}

// tmTrialBuyWords is what a spent trial is told to buy, from the price list.
func tmTrialBuyWords() string {
	p, _ := tmProduct("basic_month")
	return fmt.Sprintf("开通基础套餐（¥%s/月，每月 %s token）后任务自动恢复",
		strconv.FormatFloat(float64(p.PriceFen)/100, 'f', -1, 64), zhTokens(p.Tokens))
}

// tmTrialNotice writes, once per trial (its limits as set), the WeChat notice
// that a spent trial's task was refused and what to buy — on the refusal of a
// task itself, so nobody whose trial ran out quietly long ago is written to.
func (s *Server) tmTrialNotice(pid string, now time.Time) {
	if s.Store == nil || s.WxPay == nil || pid == "" {
		return
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return
	}
	l, ok := memberLimitsOf(settings, pid)
	if !ok || (l.Until.IsZero() && l.Tokens <= 0 && l.USD <= 0) {
		return
	}
	sum := sha256.Sum256([]byte(l.String()))
	n := store.Notice{ID: "nt-tm-" + pid + "-trial-" + hex.EncodeToString(sum[:6]), Kind: tmNoticeKind, Owner: pid, Refs: []string{"trial", pid}}
	if err := s.Store.EnqueueNotice(n, now); err != nil {
		if !isDupNotice(s, n.ID) {
			log.Printf("tokenman plan: notice %s: %v", n.ID, err)
		}
		return
	}
	s.notifyKick()
}

// tmNoticeMsg puts a tm_plan notice into words, as things are now.
func (s *Server) tmNoticeMsg(n store.Notice, en bool, base string) (noticeMsg, bool, error) {
	if len(n.Refs) < 2 {
		return noticeMsg{}, false, nil
	}
	now := time.Now()
	if n.Refs[0] == "trial" { // sent only while the trial is still spent and there is something to buy
		if s.tmTrialBuyLink() == "" {
			return noticeMsg{}, false, nil
		}
		st, err := s.personBudgetState(n.Refs[1], now)
		if err != nil {
			return noticeMsg{}, false, err
		}
		if !st.Over || !strings.HasPrefix(st.Window, "trial") {
			return noticeMsg{}, false, nil
		}
		// the card's line is a 20-character field: it carries the whole of it —
		// what happened, and that a tap goes on — and the mail the rest
		on, short := 0, "试用已用完，任务已暂停，点开继续使用"
		if rows, e := s.Store.Schedules(n.Refs[1]); e == nil {
			for _, r := range rows {
				if r.Spec.Enabled && !r.Spec.Deleted {
					on++
				}
			}
		}
		tasks := "定时任务"
		if on > 0 {
			tasks = strconv.Itoa(on) + " 个定时任务"
		}
		if on > 0 && on < 10 {
			short = "试用已用完，" + strconv.Itoa(on) + "个任务已暂停，点开继续使用"
		}
		sn := &store.ServiceNotice{Body: "Tokenman 试用已用完，" + tasks + "已暂停。" + tmTrialBuyWords() + "。", Link: base + tmPlanPage, CreatedAt: now}
		var fields [][2]string
		if s.WxGW != nil {
			fields = s.noticeTplFields()
		}
		m := serviceNoticeMsg(sn, en, base, fields)
		sn.Body = short
		m.Tpl = serviceNoticeMsg(sn, en, base, fields).Tpl
		return m, true, nil
	}
	p, err := s.tmPlanState(n.Refs[1], now)
	if err != nil {
		return noticeMsg{}, false, err
	}
	if !p.Customer || p.PlanUntil == nil {
		return noticeMsg{}, false, nil
	}
	var body string
	switch n.Refs[0] {
	case "out":
		if p.Left > 0 {
			return noticeMsg{}, false, nil
		}
		body = "Tokenman 本期 token 额度已用完，定时任务暂停。购买加量包后自动恢复。"
	case "low":
		if p.Left*5 > p.Granted {
			return noticeMsg{}, false, nil
		}
		body = "Tokenman 本期 token 已用 80% 以上，剩余 " + zhTokens(p.Left) + "。"
	case "end":
		if p.PlanUntil.Sub(now) > 3*24*time.Hour || !p.PlanUntil.After(now) {
			return noticeMsg{}, false, nil
		}
		body = "Tokenman 套餐将于 " + p.PlanUntil.In(chinaTZ).Format("01-02 15:04") + " 到期，到期后定时任务暂停；续费后未用完的额度继续有效。"
	default:
		return noticeMsg{}, false, nil
	}
	sn := &store.ServiceNotice{Body: body, Link: base + tmPlanPage, CreatedAt: now}
	var fields [][2]string
	if s.WxGW != nil {
		fields = s.noticeTplFields()
	}
	return serviceNoticeMsg(sn, en, base, fields), true, nil
}

// handleTmAdmin: GET lists recent orders (?person= one person's, with their
// plan); POST {person, tokens, months} gives a person tokens with no order.
func (s *Server) handleTmAdmin(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if s.Store == nil {
		httpError(w, http.StatusServiceUnavailable, "no store")
		return
	}
	now := time.Now()
	switch r.Method {
	case http.MethodGet:
		pid := r.URL.Query().Get("person")
		orders, err := s.Store.TmOrders(pid, 200)
		if err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		out := map[string]any{"orders": orders}
		if pid != "" {
			st, err := s.tmPlanState(pid, now)
			if err != nil {
				httpError(w, http.StatusInternalServerError, err.Error())
				return
			}
			out["plan"] = st
		}
		writeJSON(w, http.StatusOK, out)
	case http.MethodPost:
		var in struct {
			Person string `json:"person"`
			Tokens int64  `json:"tokens"`
			Months int    `json:"months"`
		}
		if err := json.NewDecoder(io.LimitReader(r.Body, 4096)).Decode(&in); err != nil || in.Person == "" ||
			in.Tokens <= 0 || in.Tokens > 1_000_000_000 || in.Months < 1 || in.Months > 24 {
			httpError(w, http.StatusBadRequest, "want {person, tokens 1..1e9, months 1..24}")
			return
		}
		id := tmID("AD", now)
		g := store.TmGrant{ID: id, Kind: store.TmGrantAdmin, Tokens: in.Tokens, Starts: now, Expires: now.AddDate(0, in.Months, 0)}
		if err := s.Store.AddTmGrants(in.Person, store.TmPaid{Grants: []store.TmGrant{g}}, now); err != nil {
			httpError(w, http.StatusInternalServerError, err.Error())
			return
		}
		_ = s.Store.HubAudit(actorOf(r), "tokenman.grant", in.Person, "ok", fmt.Sprintf("%s · %d tokens · %d months", id, in.Tokens, in.Months), now)
		writeJSON(w, http.StatusOK, map[string]any{"grant": id})
	default:
		w.Header().Set("Allow", "GET, POST")
		httpError(w, http.StatusMethodNotAllowed, "GET or POST")
	}
}
