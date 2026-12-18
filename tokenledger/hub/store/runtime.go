package store

import (
	"database/sql"
	"errors"
	"strings"
	"time"
)

// One versioned, sealed document per person. No credential or OAuth state in
// runner_tasks, a schedule or the event stream. CAS works across hub replicas.
const runtimeSchema = `
CREATE TABLE IF NOT EXISTS hub_runtime (
 principal TEXT PRIMARY KEY,
 revision INTEGER NOT NULL,
 sealed BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS runtime_pages (
 principal TEXT NOT NULL,
 page_key TEXT NOT NULL,
 binding TEXT NOT NULL,
 page_id TEXT NOT NULL DEFAULT '',
 version_id TEXT NOT NULL DEFAULT '',
 state TEXT NOT NULL DEFAULT '',
 operation TEXT NOT NULL DEFAULT '',
 latest_url TEXT NOT NULL DEFAULT '',
 PRIMARY KEY(principal,page_key)
);
CREATE TABLE IF NOT EXISTS runtime_page_ops (
 principal TEXT NOT NULL,
 page_key TEXT NOT NULL,
 operation TEXT NOT NULL,
 binding TEXT NOT NULL,
 page_id TEXT NOT NULL DEFAULT '',
 version_id TEXT NOT NULL DEFAULT '',
 state TEXT NOT NULL,
 latest_url TEXT NOT NULL DEFAULT '',
 started BIGINT NOT NULL,
 PRIMARY KEY(principal,page_key,operation)
);
CREATE INDEX IF NOT EXISTS runtime_page_ops_started ON runtime_page_ops(started);
CREATE INDEX IF NOT EXISTS runner_tasks_created ON runner_tasks(created);
CREATE TABLE IF NOT EXISTS runner_mcp_usage (
 task_id INTEGER NOT NULL,
 turn INTEGER NOT NULL,
 preset TEXT NOT NULL,
 succeeded INTEGER NOT NULL DEFAULT 0,
 PRIMARY KEY(task_id,turn,preset)
);`

func (s *Store) RuntimeDocument(person string) (int64, []byte, error) {
	var rev int64
	var sealed []byte
	err := s.write.QueryRow("SELECT revision,sealed FROM hub_runtime WHERE principal=?", person).Scan(&rev, &sealed)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, nil, nil
	}
	return rev, sealed, err
}

func (s *Store) SaveRuntimeDocument(person string, prev int64, sealed []byte) (bool, error) {
	if person == "" || len(sealed) == 0 || prev < 0 {
		return false, errors.New("invalid runtime document")
	}
	var res sql.Result
	var err error
	if prev == 0 {
		res, err = s.write.Exec(`INSERT INTO hub_runtime (principal,revision,sealed) VALUES (?,1,?) ON CONFLICT(principal) DO NOTHING`, person, sealed)
	} else {
		res, err = s.write.Exec(`UPDATE hub_runtime SET revision=revision+1,sealed=? WHERE principal=? AND revision=?`, sealed, person, prev)
	}
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
}

func (s *Store) EraseRuntimeDocument(person string) error {
	tx, e := s.write.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	for _, q := range []string{"DELETE FROM runner_mcp_usage WHERE task_id IN (SELECT id FROM runner_tasks WHERE principal=?)", "DELETE FROM runtime_page_ops WHERE principal=?", "DELETE FROM runtime_pages WHERE principal=?", "DELETE FROM hub_runtime WHERE principal=?"} {
		if _, e = tx.Exec(q, person); e != nil {
			return e
		}
	}
	return tx.Commit()
}

// Retain the last page and any unresolved write. A matured receipt need
// only outlive its schedule runs and the 28-day aggregate window.
func (s *Store) pruneRuntime(cutoff time.Time) error {
	if _, err := s.write.Exec("DELETE FROM runner_mcp_usage WHERE task_id IN (SELECT id FROM runner_tasks WHERE created<?)", svcTime(cutoff)); err != nil {
		return err
	}
	_, err := s.write.Exec("DELETE FROM runtime_page_ops WHERE started<? AND state IN ('published','failed') AND NOT EXISTS (SELECT 1 FROM runtime_pages p WHERE p.principal=runtime_page_ops.principal AND p.page_key=runtime_page_ops.page_key AND p.operation=runtime_page_ops.operation)", cutoff.Unix())
	return err
}

// Each turn contributes at most once to a preset's reach, even on retries.
// Custom hosts and tool names never become dimensions.
func (s *Store) RecordRuntimeUse(id int64, turn int, preset string, ok bool) error {
	n := 0
	if ok {
		n = 1
	}
	_, err := s.write.Exec(`INSERT INTO runner_mcp_usage (task_id,turn,preset,succeeded) VALUES (?,?,?,?)
 ON CONFLICT(task_id,turn,preset) DO UPDATE SET succeeded=CASE WHEN excluded.succeeded=1 THEN 1 ELSE runner_mcp_usage.succeeded END`, id, turn, preset, n)
	return err
}

type RuntimeStat struct {
	Key        string `json:"key"`
	People     int    `json:"people"`
	Tasks      int    `json:"tasks"`
	Scheduled  int    `json:"scheduled"`
	Successful int    `json:"successful"`
}

// RuntimeDemand reports fixed, overlapping task scenarios using only SQL
// aggregates. Suppress cells with fewer than five people. No raw query,
// prompt, URL, identity, or user-chosen label is returned to the caller.
func (s *Store) RuntimeDemand(start, end time.Time) (map[string][]RuntimeStat, error) {
	out := map[string][]RuntimeStat{"scenarios": {}, "presets": {}}
	for _, group := range []string{"scenarios", "presets"} {
		base := `SELECT 'all' AS label, principal, id, idem_key, CASE WHEN state='idle' THEN 1 ELSE 0 END AS success FROM sample`
		if group == "scenarios" {
			for _, row := range [][2]string{
				{"research", "新闻|资讯|舆情|热点|调研|搜索|监测|research|news|search"},
				{"finance", "股票|财经|汇率|行情|基金|股市|crypto|stock|price"},
				{"reports", "日报|周报|月报|报告|总结|简报|活页|report|brief|livepage"},
				{"collaboration", "日历|日程|会议|提醒|待办|文档|表格|邮件|飞书|calendar|notion|slack"},
				{"engineering", "代码|编程|仓库|报错|接口|开发|github|debug|deploy|commit"},
				{"business", "营销|销售|竞品|客户|广告|订单|运营|crm|sales|leads"},
			} {
				cond := "0=1"
				for _, word := range strings.Split(row[1], "|") {
					cond += " OR words LIKE '%" + word + "%'"
				}
				base += " UNION ALL SELECT '" + row[0] + "',principal,id,idem_key,CASE WHEN state='idle' THEN 1 ELSE 0 END FROM sample WHERE " + cond
			}
		} else {
			base = `SELECT u.preset AS label,t.principal,t.id,t.idem_key,MAX(u.succeeded) AS success FROM sample t JOIN runner_mcp_usage u ON u.task_id=t.id GROUP BY u.preset,t.principal,t.id,t.idem_key`
		}
		q := `WITH sample AS (SELECT id,principal,idem_key,state,lower(title) AS words FROM runner_tasks WHERE created>=? AND created<?),
     labeled AS (` + base + `) SELECT label,COUNT(DISTINCT principal),COUNT(*),
     CASE WHEN COUNT(DISTINCT CASE WHEN idem_key LIKE 'schedule:%' THEN principal END)>=5 THEN SUM(CASE WHEN idem_key LIKE 'schedule:%' THEN 1 ELSE 0 END) ELSE -1 END,
     CASE WHEN COUNT(DISTINCT CASE WHEN success=1 THEN principal END)>=5 THEN SUM(success) ELSE -1 END FROM labeled GROUP BY label HAVING COUNT(DISTINCT principal)>=5 ORDER BY 2 DESC,1`
		rows, err := s.read.Query(q, svcTime(start), svcTime(end))
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var r RuntimeStat
			if err = rows.Scan(&r.Key, &r.People, &r.Tasks, &r.Scheduled, &r.Successful); err != nil {
				rows.Close()
				return nil, err
			}
			out[group] = append(out[group], r)
		}
		rows.Close()
		if err = rows.Err(); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// A scheduled series reuses a single page. A lost write reply is not a
// license to publish again. An unresolved write stays fenced for review.
type RuntimePage struct {
	Key, Binding, Page, Version, State, Operation, URL string
}

func (s *Store) RuntimePage(pid, key string) (RuntimePage, error) {
	p := RuntimePage{Key: key}
	e := s.write.QueryRow("SELECT binding,page_id,version_id,state,operation,latest_url FROM runtime_pages WHERE principal=? AND page_key=?", pid, key).Scan(&p.Binding, &p.Page, &p.Version, &p.State, &p.Operation, &p.URL)
	if errors.Is(e, sql.ErrNoRows) {
		return p, nil
	}
	return p, e
}
func (s *Store) RuntimePageOperation(pid, key, op string) (RuntimePage, error) {
	p := RuntimePage{Key: key}
	e := s.write.QueryRow("SELECT binding,page_id,version_id,state,operation,latest_url FROM runtime_page_ops WHERE principal=? AND page_key=? AND operation=?", pid, key, op).Scan(&p.Binding, &p.Page, &p.Version, &p.State, &p.Operation, &p.URL)
	if errors.Is(e, sql.ErrNoRows) {
		return p, nil
	}
	return p, e
}
func (s *Store) BeginRuntimePage(pid, key, binding, op string, previous *string) (bool, error) {
	tx, e := s.write.Begin()
	if e != nil {
		return false, e
	}
	defer tx.Rollback()
	res, e := tx.Exec(`INSERT INTO runtime_page_ops (principal,page_key,binding,operation,state,started) VALUES (?,?,?,?,'writing',?)
 ON CONFLICT(principal,page_key,operation) DO NOTHING`, pid, key, binding, op, time.Now().Unix())
	if e != nil {
		return false, e
	}
	if n, e := res.RowsAffected(); e != nil || n != 1 {
		return false, e
	}
	check, prior := 0, ""
	if previous != nil {
		check, prior = 1, *previous
	}
	res, e = tx.Exec(`INSERT INTO runtime_pages (principal,page_key,binding,operation,state) VALUES (?,?,?,?,'writing')
 ON CONFLICT(principal,page_key) DO UPDATE SET operation=excluded.operation,state='writing',version_id='',latest_url=''
 WHERE runtime_pages.binding=excluded.binding AND runtime_pages.operation<>excluded.operation AND runtime_pages.state IN ('published','failed') AND (?=0 OR runtime_pages.version_id=?)`, pid, key, binding, op, check, prior)
	if e != nil {
		return false, e
	}
	n, e := res.RowsAffected()
	if n != 1 || e != nil {
		return false, e
	}
	return true, tx.Commit()
}
func (s *Store) SaveRuntimePage(pid string, p RuntimePage) error {
	tx, e := s.write.Begin()
	if e != nil {
		return e
	}
	defer tx.Rollback()
	const receipt = ` SET page_id=?,version_id=?,state=?,latest_url=?
 WHERE principal=? AND page_key=? AND binding=? AND operation=? AND state IN ('writing','processing')`
	args := []any{p.Page, p.Version, p.State, p.URL, pid, p.Key, p.Binding, p.Operation}
	requireSingleReceipt := func(res sql.Result, e error) error {
		if e != nil {
			return e
		}
		n, e := res.RowsAffected()
		if n != 1 || e != nil {
			return errors.New("page receipt changed")
		}
		return nil
	}
	if e := requireSingleReceipt(tx.Exec("UPDATE runtime_pages"+receipt, args...)); e != nil {
		return e
	}
	if e := requireSingleReceipt(tx.Exec("UPDATE runtime_page_ops"+receipt, args...)); e != nil {
		return e
	}
	return tx.Commit()
}

// Only the active binding's confirmed pages appear in the owner's recent
// results. Page content, unconfirmed writes and other workspaces stay out.
type RuntimeRecent struct {
	RuntimePage
	Started int64
}

func (s *Store) RecentRuntimePages(pid, binding string) ([]RuntimeRecent, error) {
	rows, e := s.read.Query(`SELECT p.page_key,p.version_id,p.state,p.latest_url,o.started
 FROM runtime_pages p JOIN runtime_page_ops o ON o.principal=p.principal AND o.page_key=p.page_key AND o.binding=p.binding AND o.operation=p.operation
 WHERE p.principal=? AND p.binding=? AND p.state='published' ORDER BY o.started DESC,p.page_key DESC LIMIT 10`, pid, binding)
	if e != nil {
		return nil, e
	}
	defer rows.Close()
	var out []RuntimeRecent
	for rows.Next() {
		var p RuntimeRecent
		if e := rows.Scan(&p.Key, &p.Version, &p.State, &p.URL, &p.Started); e != nil {
			return nil, e
		}
		out = append(out, p)
	}
	return out, rows.Err()
}
