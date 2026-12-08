package api

// The budget translation's oracle (P1 ③b): today's judgement, copied verbatim
// from hub/api before the move (only renamed legacy*, its store reads through
// s.Store), so TestBudgetTranslationEquivalent can hold the translated
// rules — evaluated by the credential gateway core — to it, verdict for
// verdict. Never called outside the test.

import (
	"fmt"
	"log"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/pricing"
)

// legacyPersonBudgetStates answers for one person, or everyone with a budget or
// any usage this week when principal is "".
func (s *Server) legacyPersonBudgetStates(principal string, now time.Time) ([]PersonBudgetState, error) {
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return nil, err
	}
	budgets := personBudgets(settings)
	rows, err := s.Store.PersonUsageSince(principal, now.Add(-budgetWindowWeek))
	if err != nil {
		return nil, err
	}
	by := map[string][]store.PersonUsageRow{}
	for _, r := range rows {
		by[r.Principal] = append(by[r.Principal], r)
	}
	var ids []string
	if principal != "" {
		ids = []string{principal}
	} else {
		seen := map[string]bool{}
		for id := range budgets {
			seen[id] = true
		}
		for id := range by {
			seen[id] = true
		}
		for k := range settings {
			if strings.HasPrefix(k, MemberLimitsPrefix) {
				seen[k[len(MemberLimitsPrefix):]] = true
			}
		}
		for id := range seen {
			ids = append(ids, id)
		}
		sort.Strings(ids)
	}
	out := make([]PersonBudgetState, 0, len(ids))
	for _, id := range ids {
		st := legacyBudgetState(id, budgets[id], by[id], now)
		if l, ok := memberLimitsOf(settings, id); ok {
			s.legacyApplyMemberLimits(&st, l, now)
			st.UpgradeAsked = upgradeAskedOf(settings, id)
		}
		s.applyTmPlan(&st, now)
		out = append(out, st)
	}
	return out, nil
}

// legacyPersonBudgetState is one person's.
func (s *Server) legacyPersonBudgetState(principal string, now time.Time) (PersonBudgetState, error) {
	st, err := s.legacyPersonBudgetStates(principal, now)
	if err != nil || len(st) == 0 {
		return PersonBudgetState{Principal: principal}, err
	}
	// …and their organization's (task PNWW): over it, refused with org_budget_exceeded
	if err := s.legacyApplyOrgBudget(&st[0], now); err != nil {
		return st[0], err
	}
	return st[0], nil
}

// legacyBudgetState sums one person's buckets (oldest first) into both windows.
func legacyBudgetState(id string, b PersonBudget, rows []store.PersonUsageRow, now time.Time) PersonBudgetState {
	st := PersonBudgetState{Principal: id, Budget: b.String(), Limit5h: b.H5, LimitWeek: b.Week}
	cut5h := now.Add(-budgetWindow5h)
	var in5h []store.PersonUsageRow
	for _, r := range rows {
		st.UsedWeek += r.Tokens
		if !store.PersonBucketStart(r.Bucket).Add(store.PersonUsageBucket).Before(cut5h) {
			st.Used5h += r.Tokens
			st.Requests5h += r.Requests
			in5h = append(in5h, r)
		}
	}
	over := func(window string, used, limit int64, win time.Duration, rs []store.PersonUsageRow) bool {
		if limit <= 0 || used < limit {
			return false
		}
		// frees up when enough of the oldest buckets leave the window
		left := used
		var at time.Time
		for _, r := range rs {
			left -= r.Tokens
			if left < limit {
				at = store.PersonBucketStart(r.Bucket).Add(store.PersonUsageBucket + win)
				break
			}
		}
		st.Over, st.Window, st.Error = true, window, PersonBudgetExceeded
		if !at.IsZero() {
			st.ResetAt = &at
		}
		st.Message = budgetMessage(window, used, limit, at, now)
		return true
	}
	if !over("5h", st.Used5h, b.H5, budgetWindow5h, in5h) {
		over("week", st.UsedWeek, b.Week, budgetWindowWeek, rows)
	}
	return st
}

// legacyMemberSpendUSD prices pid's pool usage since since at API rates.
func (s *Server) legacyMemberSpendUSD(pid string, since time.Time) (float64, error) {
	rows, err := s.Store.PersonModelUsageSince(pid, since)
	if err != nil {
		return 0, err
	}
	return legacyPriceUsage(rows), nil
}

func legacyPriceUsage(rows []store.PersonModelUsage) float64 {
	const perM = 1_000_000.0
	var usd float64
	for _, r := range rows {
		rt, ok := pricing.RatesFor(r.Model)
		if !ok {
			rt = credgate.UnpricedRates
		}
		cw := rt.CacheWrite5m
		if cw == 0 {
			cw = rt.Input
		}
		usd += float64(r.In)/perM*rt.Input + float64(r.Out)/perM*rt.Output +
			float64(r.CacheWrite)/perM*cw + float64(r.CacheRead)/perM*rt.CacheRead
	}
	return usd
}

// legacyMemberTokens counts pid's pool tokens since since, as every limit counts
// them (store.PoolUsage.Tokens: a cache read is not counted).
func (s *Server) legacyMemberTokens(pid string, since time.Time) (int64, error) {
	rows, err := s.Store.PersonModelUsageSince(pid, since)
	if err != nil {
		return 0, err
	}
	var n int64
	for _, r := range rows {
		n += r.In + r.CacheWrite + r.Out
	}
	return n, nil
}

// legacyApplyMemberLimits turns st over when pid's trial has ended or its dollars
// are spent; a budget already over keeps its own message.
func (s *Server) legacyApplyMemberLimits(st *PersonBudgetState, l MemberLimits, now time.Time) {
	st.TrialUntil, st.TrialUSD, st.TrialTokens = nil, 0, 0
	if !l.Until.IsZero() {
		u := l.Until
		st.TrialUntil = &u
	}
	st.TrialUSD, st.TrialTokens, st.TrialSessions = l.USD, l.Tokens, l.Sessions
	if !l.Since.IsZero() {
		since := l.Since
		st.TrialSince = &since
	}
	if l.Tokens > 0 {
		used, err := s.legacyMemberTokens(st.Principal, l.Since)
		if err != nil {
			log.Printf("fleet: member limits of %s: %v", st.Principal, err)
		}
		st.TrialUsedTokens = used
	}
	if l.USD > 0 {
		spent, err := s.legacyMemberSpendUSD(st.Principal, l.Since)
		if err != nil {
			log.Printf("fleet: member limits of %s: %v", st.Principal, err)
		}
		st.TrialSpentUSD = spent
	}
	if st.Over {
		return
	}
	switch {
	case !l.Until.IsZero() && !now.Before(l.Until):
		st.Over, st.Window, st.Error = true, "trial", PersonBudgetExceeded
		st.Message = "试用期已于 " + l.Until.In(chinaTZ).Format("2006-01-02 15:04") +
			" 结束：请联系管理员转正后继续使用（" + PersonBudgetExceeded + "）"
	case l.Tokens > 0 && st.TrialUsedTokens >= l.Tokens:
		st.Over, st.Window, st.Error = true, "trial_tokens", PersonBudgetExceeded
		st.Message = fmt.Sprintf("试用额度已用完：已用 %s / 上限 %s tokens，请联系管理员转正或加额度（%s）",
			zhTokens(st.TrialUsedTokens), zhTokens(l.Tokens), PersonBudgetExceeded)
	case l.USD > 0 && st.TrialSpentUSD >= l.USD:
		st.Over, st.Window, st.Error = true, "trial_usd", PersonBudgetExceeded
		st.Message = fmt.Sprintf("试用额度已用完：已用约 $%.2f / 上限 $%s，请联系管理员转正或加额度（%s）",
			st.TrialSpentUSD, strconv.FormatFloat(l.USD, 'f', -1, 64), PersonBudgetExceeded)
	}
}

// legacyOrgBudgetState is org's standing now; a budget that does not parse is no
// budget (the settings PUT refuses one).
func (s *Server) legacyOrgBudgetState(org string, now time.Time) (OrgBudgetState, error) {
	st := OrgBudgetState{OrgID: org}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return st, err
	}
	b, _ := parseOrgBudget(settings[OrgBudgetPrefix+org])
	st.Budget, st.Limit5h, st.LimitWeek, st.LimitMonth = b.String(), b.H5, b.Week, b.Month
	rows, err := s.Store.OrgUsageSince(org, now.Add(-budgetWindowMonth))
	if err != nil {
		return st, err
	}
	in := func(win time.Duration) []store.OrgUsageRow {
		cut := now.Add(-win)
		var out []store.OrgUsageRow
		for _, r := range rows {
			if !r.At.Before(cut) {
				out = append(out, r)
			}
		}
		return out
	}
	sum := func(rs []store.OrgUsageRow) (n int64) {
		for _, r := range rs {
			n += r.Tokens
		}
		return n
	}
	r5, rw := in(budgetWindow5h), in(budgetWindowWeek)
	st.Used5h, st.UsedWeek, st.UsedMonth = sum(r5), sum(rw), sum(rows)
	over := func(window string, used, limit int64, win time.Duration, rs []store.OrgUsageRow) bool {
		if limit <= 0 || used < limit {
			return false
		}
		left := used
		var at time.Time
		for _, r := range rs {
			left -= r.Tokens
			if left < limit {
				at = r.At.Add(win)
				break
			}
		}
		st.Over, st.Window, st.Error = true, window, OrgBudgetExceeded
		if !at.IsZero() {
			st.ResetAt = &at
		}
		name := map[string]string{"5h": "近 5 小时", "week": "近 7 天", "month": "近 30 天"}[window]
		st.Message = fmt.Sprintf("已达组织额度（%s）：%s已用 %s / 上限 %s token", org, name, humanTokens(used), humanTokens(limit))
		if !at.IsZero() {
			d := at.Sub(now).Round(time.Minute)
			if d < time.Minute {
				d = time.Minute
			}
			st.Message += "，约 " + humanDur(d) + "后恢复"
		}
		st.Message += "（" + OrgBudgetExceeded + "；额度由管理员或组织管理员设置）"
		return true
	}
	if !over("5h", st.Used5h, b.H5, budgetWindow5h, r5) && !over("week", st.UsedWeek, b.Week, budgetWindowWeek, rw) {
		over("month", st.UsedMonth, b.Month, budgetWindowMonth, rows)
	}
	return st, nil
}

// legacyApplyOrgBudget holds st (a person not over their own budget) to their
// organization's: over it, st reads over with org_budget_exceeded.
func (s *Server) legacyApplyOrgBudget(st *PersonBudgetState, now time.Time) error {
	if st.Over || st.Principal == "" || isSvcPrincipal(st.Principal) {
		return nil
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return err
	}
	org, _, err := s.Store.PersonOrg(st.Principal)
	if err != nil || org == "" {
		return err
	}
	if strings.TrimSpace(settings[OrgBudgetPrefix+org]) == "" {
		return nil // no budget: no query
	}
	os, err := s.legacyOrgBudgetState(org, now)
	if err != nil {
		return err
	}
	if os.Over {
		st.Over, st.Window, st.Error, st.Message, st.ResetAt = true, "org_"+os.Window, OrgBudgetExceeded, os.Message, os.ResetAt
	}
	return nil
}

// legacySvcBudgetState sums rows (oldest first; any tenants) into both windows.
func legacySvcBudgetState(who string, b SvcBudget, rows []store.SvcUsageRow, code string, now time.Time) SvcBudgetState {
	st := SvcBudgetState{Budget: b.String(), LimitDay: b.Day, LimitWeek: b.Week}
	cutDay, cutWeek := now.Add(-svcWindowDay), now.Add(-svcWindowWeek)
	var inDay, inWeek []store.SvcUsageRow
	for _, r := range rows {
		end := store.PersonBucketStart(r.Bucket).Add(store.PersonUsageBucket)
		if end.Before(cutWeek) {
			continue
		}
		st.UsedWeek += r.Tokens()
		inWeek = append(inWeek, r)
		if !end.Before(cutDay) {
			st.UsedDay += r.Tokens()
			inDay = append(inDay, r)
		}
	}
	over := func(window string, used, limit int64, win time.Duration, rs []store.SvcUsageRow) bool {
		if limit <= 0 || used < limit {
			return false
		}
		left := used
		var at time.Time
		for _, r := range rs {
			left -= r.Tokens()
			if left < limit {
				at = store.PersonBucketStart(r.Bucket).Add(store.PersonUsageBucket + win)
				break
			}
		}
		st.Over, st.Window, st.ErrorCode = true, window, code
		if !at.IsZero() {
			st.ResetAt = &at
		}
		st.Message = fmt.Sprintf("%s over its %s budget: %s / %s tokens (%s)", who,
			map[string]string{"day": "24-hour", "week": "7-day"}[window], humanTokens(used), humanTokens(limit), code)
		if !at.IsZero() {
			st.Message += ", frees up at " + at.UTC().Format(time.RFC3339)
		}
		return true
	}
	if !over("day", st.UsedDay, b.Day, svcWindowDay, inDay) {
		over("week", st.UsedWeek, b.Week, svcWindowWeek, inWeek)
	}
	return st
}

// legacySvcUsageRows is principal's metered buckets of the last week, every tenant.
func (s *Server) legacySvcUsageRows(principal string, now time.Time) ([]store.SvcUsageRow, error) {
	since := store.PersonBucketStart(now.Add(-svcWindowWeek).Unix() / int64(store.PersonUsageBucket/time.Second))
	return s.Store.SvcUsageSince(principal, "", since, time.Time{})
}

func legacySvcRowsOf(rows []store.SvcUsageRow, tenant string) []store.SvcUsageRow {
	var out []store.SvcUsageRow
	for _, r := range rows {
		if r.Tenant == tenant {
			out = append(out, r)
		}
	}
	return out
}

// legacySvcBudgetCheck is whether a run of principal for tenant may use the pool
// now: the zero state when it may, else the refusal — the whole service's
// first (quota_exceeded), then the tenant's (tenant_limit). No ceiling set ⇒
// nothing is read and nothing refused.
func (s *Server) legacySvcBudgetCheck(principal, tenant string, now time.Time) (SvcBudgetState, error) {
	if !isSvcPrincipal(principal) {
		return SvcBudgetState{}, nil
	}
	settings, err := s.Store.FleetSettings()
	if err != nil {
		return SvcBudgetState{}, err
	}
	whole, _ := svcBudgets(settings, principal)
	per := svcTenantBudget(settings, principal, tenant)
	if !whole.set() && !per.set() {
		return SvcBudgetState{}, nil
	}
	rows, err := s.legacySvcUsageRows(principal, now)
	if err != nil {
		return SvcBudgetState{}, err
	}
	if st := legacySvcBudgetState(principal, whole, rows, SvcErrQuotaExceeded, now); st.Over {
		return st, nil
	}
	if per.set() {
		if st := legacySvcBudgetState(principal+" tenant "+tenant, per, legacySvcRowsOf(rows, tenant), SvcErrTenantLimit, now); st.Over {
			return st, nil
		}
	}
	return SvcBudgetState{}, nil
}
