package store

import (
	"database/sql"
	"errors"
	"strings"
	"time"
)

// 快速物料台 (materials desk, phase 1): one row per generation — the
// ledger by person and by organization (model, kind, cost) and the person's
// history in one table. An image's bytes sit in the hub's own bucket (S3Key)
// when one is set, else here (Content, base64, small images only): a
// vendor's direct link expires, so it is never what a row keeps.
const materialsSchema = `
CREATE TABLE IF NOT EXISTS materials_generations (
  id          TEXT PRIMARY KEY,
  principal   TEXT NOT NULL,
  org_id      TEXT NOT NULL DEFAULT '',
  kind        TEXT NOT NULL,
  pack        TEXT NOT NULL,
  product     TEXT NOT NULL DEFAULT '',
  topic       TEXT NOT NULL DEFAULT '',
  driver      TEXT NOT NULL,
  model       TEXT NOT NULL DEFAULT '',
  state       TEXT NOT NULL,
  error       TEXT NOT NULL DEFAULT '',
  copy_json   TEXT NOT NULL DEFAULT '',
  prompt      TEXT NOT NULL DEFAULT '',
  width       INTEGER NOT NULL DEFAULT 0,
  height      INTEGER NOT NULL DEFAULT 0,
  mime        TEXT NOT NULL DEFAULT '',
  size        INTEGER NOT NULL DEFAULT 0,
  s3_key      TEXT NOT NULL DEFAULT '',
  content     TEXT NOT NULL DEFAULT '',
  cost_usd    REAL NOT NULL DEFAULT 0,
  text_model  TEXT NOT NULL DEFAULT '',
  text_in     INTEGER NOT NULL DEFAULT 0,
  text_out    INTEGER NOT NULL DEFAULT 0,
  created     TEXT NOT NULL,
  finished    TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS materials_generations_principal ON materials_generations(principal, created);
CREATE INDEX IF NOT EXISTS materials_generations_org ON materials_generations(org_id, created);`

// Materials kinds and states.
const (
	MaterialImage = "image"
	MaterialVideo = "video"

	MaterialRunning = "running"
	MaterialDone    = "done"
	MaterialFailed  = "failed"
)

// MaterialsWorkerPrefix names the worker on the model pass of a generation's
// copy step: its tokens come back from pool_usage under the person.
const MaterialsWorkerPrefix = "materials/"

// ErrNoMaterial is an id that is not the person's, or not there.
var ErrNoMaterial = errors.New("no such generation")

// Material is one generation.
type Material struct {
	ID        string
	Principal string
	OrgID     string
	Kind      string
	Pack      string
	Product   string
	Topic     string
	Driver    string
	Model     string
	State     string
	Error     string
	CopyJSON  string
	Prompt    string
	Width     int
	Height    int
	Mime      string
	Size      int64
	S3Key     string
	Content   string // base64; "" when in S3, and in list reads
	CostUSD   float64
	TextModel string
	TextIn    int64
	TextOut   int64
	Created   time.Time
	Finished  *time.Time

	// phase 2: the way it was made (code · mix · image; "" = a phase-1 piece
	// the page composes), its thread and version, what was asked and answered
	Mode    string
	Thread  string
	Version int
	Parent  string
	Ask     string
	Reply   string
	Change  string // text · style · layout · image · size · redraw · revert · new
	HTML    string // the design with its placeholders; single reads only
	Checks  string // JSON: what the layout check found on the final render
	// the picture under the design: BgFrom names the row that holds its bytes
	// (this one, or an earlier version it is reused from)
	BgFrom    string
	BgKey     string
	BgMime    string
	BgContent string // base64; single reads only
	Images    int    // image-model calls against the daily limit
}

func (s *Store) ensureMaterials() error {
	if _, err := s.write.Exec(s.d.ddl(materialsSchema)); err != nil {
		return err
	}
	// phase 2 (docs/dev/MATERIALS.md «二期»): a piece is a thread of versions,
	// each made by one of three ways and rendered on the hub. images is how
	// many image-model calls a row stands for against the daily limit: a row
	// from before counts 1, as it always did.
	for _, c := range []struct{ col, spec string }{
		{"mode", "TEXT NOT NULL DEFAULT ''"}, {"thread", "TEXT NOT NULL DEFAULT ''"},
		{"version", "INTEGER NOT NULL DEFAULT 0"}, {"parent", "TEXT NOT NULL DEFAULT ''"},
		{"ask", "TEXT NOT NULL DEFAULT ''"}, {"reply", "TEXT NOT NULL DEFAULT ''"},
		{"change_kind", "TEXT NOT NULL DEFAULT ''"}, {"html", "TEXT NOT NULL DEFAULT ''"},
		{"checks", "TEXT NOT NULL DEFAULT ''"}, {"bg_from", "TEXT NOT NULL DEFAULT ''"},
		{"bg_key", "TEXT NOT NULL DEFAULT ''"}, {"bg_mime", "TEXT NOT NULL DEFAULT ''"},
		{"bg_content", "TEXT NOT NULL DEFAULT ''"}, {"images", "INTEGER NOT NULL DEFAULT 1"},
	} {
		if err := s.addColumn("materials_generations", c.col, c.spec); err != nil {
			return err
		}
	}
	_, err := s.write.Exec(s.d.ddl(`CREATE INDEX IF NOT EXISTS materials_generations_thread ON materials_generations(thread, version)`))
	return err
}

// AddMaterial records a generation as it starts (State running): the row
// holds its place against the person's daily limit while it runs.
func (s *Store) AddMaterial(m Material) error {
	_, err := s.write.Exec(`INSERT INTO materials_generations (id, principal, org_id, kind, pack, product, topic,
		driver, model, state, copy_json, prompt, width, height, text_model, created,
		mode, thread, version, parent, ask, change_kind, html, bg_from, images, text_in, text_out)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		m.ID, m.Principal, m.OrgID, m.Kind, m.Pack, m.Product, m.Topic, m.Driver, m.Model, m.State,
		m.CopyJSON, m.Prompt, m.Width, m.Height, m.TextModel, svcTime(m.Created),
		m.Mode, m.Thread, m.Version, m.Parent, m.Ask, m.Change, m.HTML, m.BgFrom, m.Images, m.TextIn, m.TextOut)
	return err
}

// SetMaterialCopy records the copy step's answer and its tokens.
func (s *Store) SetMaterialCopy(id, copyJSON, prompt string, in, out int64) error {
	_, err := s.write.Exec(`UPDATE materials_generations SET copy_json = ?, prompt = ?, text_in = ?, text_out = ?
		WHERE id = ? AND state = ?`, copyJSON, prompt, in, out, id, MaterialRunning)
	return err
}

// SetMaterialWork records what a running phase-2 generation has so far: its
// way, its size and pack (a size change moves it), the design, the picture it
// stands on and the tokens spent.
func (s *Store) SetMaterialWork(m Material) error {
	_, err := s.write.Exec(`UPDATE materials_generations SET mode = ?, pack = ?, width = ?, height = ?, html = ?, prompt = ?,
		copy_json = ?, reply = ?, change_kind = ?, bg_from = ?, bg_key = ?, bg_mime = ?, bg_content = ?, driver = ?, model = ?,
		text_in = ?, text_out = ?, text_model = ? WHERE id = ? AND state = ?`,
		m.Mode, m.Pack, m.Width, m.Height, m.HTML, m.Prompt, m.CopyJSON, m.Reply, m.Change, m.BgFrom, m.BgKey, m.BgMime, m.BgContent,
		m.Driver, m.Model, m.TextIn, m.TextOut, m.TextModel, m.ID, MaterialRunning)
	return err
}

// ChargeMaterialImage books one image-model call on a running row.
func (s *Store) ChargeMaterialImage(id string) error {
	_, err := s.write.Exec(`UPDATE materials_generations SET images = images + 1 WHERE id = ? AND state = ?`, id, MaterialRunning)
	return err
}

// FinishMaterial ends a running generation: done with its image, or failed
// with why. A row that is no longer running is left as it is.
func (s *Store) FinishMaterial(m Material, now time.Time) error {
	_, err := s.write.Exec(`UPDATE materials_generations SET state = ?, error = ?, model = ?, mime = ?, size = ?,
		s3_key = ?, content = ?, cost_usd = ?, checks = ?, reply = ?, text_model = ?, finished = ? WHERE id = ? AND state = ?`,
		m.State, m.Error, m.Model, m.Mime, m.Size, m.S3Key, m.Content, m.CostUSD, m.Checks, m.Reply, m.TextModel, svcTime(now), m.ID, MaterialRunning)
	return err
}

// FailStaleMaterials fails every generation still running that started
// before before: its replica went away mid-run. How many rows.
func (s *Store) FailStaleMaterials(before, now time.Time) (int64, error) {
	res, err := s.write.Exec(`UPDATE materials_generations SET state = ?, error = ?, finished = ?
		WHERE state = ? AND created < ?`, MaterialFailed, "interrupted: the hub restarted mid-run", svcTime(now),
		MaterialRunning, svcTime(before))
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

const materialCols = `id, principal, org_id, kind, pack, product, topic, driver, model, state, error, copy_json, prompt,
	width, height, mime, size, s3_key, cost_usd, text_model, text_in, text_out, created, finished,
	mode, thread, version, parent, ask, reply, change_kind, checks, bg_from, bg_key, bg_mime, images`

func scanMaterial(sc interface{ Scan(...any) error }, extra ...any) (Material, error) {
	var m Material
	var created, finished string
	dst := []any{&m.ID, &m.Principal, &m.OrgID, &m.Kind, &m.Pack, &m.Product, &m.Topic, &m.Driver, &m.Model,
		&m.State, &m.Error, &m.CopyJSON, &m.Prompt, &m.Width, &m.Height, &m.Mime, &m.Size, &m.S3Key, &m.CostUSD,
		&m.TextModel, &m.TextIn, &m.TextOut, &created, &finished,
		&m.Mode, &m.Thread, &m.Version, &m.Parent, &m.Ask, &m.Reply, &m.Change, &m.Checks, &m.BgFrom, &m.BgKey, &m.BgMime, &m.Images}
	if err := sc.Scan(append(dst, extra...)...); err != nil {
		return m, err
	}
	if t := svcTimeRead(created); t != nil {
		m.Created = *t
	}
	m.Finished = svcTimeRead(finished)
	return m, nil
}

// Material reads one of principal's generations, its content, design and
// picture included.
func (s *Store) Material(principal, id string) (Material, error) {
	var content, html, bg string
	m, err := scanMaterial(s.write.QueryRow(`SELECT `+materialCols+`, content, html, bg_content FROM materials_generations
		WHERE id = ? AND principal = ?`, id, principal), &content, &html, &bg)
	if errors.Is(err, sql.ErrNoRows) {
		return m, ErrNoMaterial
	}
	m.Content, m.HTML, m.BgContent = content, html, bg
	return m, err
}

// MaterialThread lists one of principal's threads, oldest version first,
// without content.
func (s *Store) MaterialThread(principal, thread string) ([]Material, error) {
	rows, err := s.write.Query(`SELECT `+materialCols+` FROM materials_generations WHERE principal = ? AND thread = ?
		ORDER BY version, created, id`, principal, thread)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Material
	for rows.Next() {
		m, err := scanMaterial(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// MaterialNextVersion is the version a new row of thread takes.
func (s *Store) MaterialNextVersion(principal, thread string) (int, error) {
	var n sql.NullInt64
	err := s.write.QueryRow(`SELECT MAX(version) FROM materials_generations WHERE principal = ? AND thread = ?`, principal, thread).Scan(&n)
	return int(n.Int64) + 1, err
}

// Materials lists principal's generations, newest first, without content.
func (s *Store) Materials(principal string, limit int) ([]Material, error) {
	if limit <= 0 || limit > 200 {
		limit = 200
	}
	rows, err := s.write.Query(`SELECT `+materialCols+` FROM materials_generations WHERE principal = ?
		ORDER BY created DESC, id DESC LIMIT ?`, principal, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Material
	for rows.Next() {
		m, err := scanMaterial(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// MaterialsSince lists principal's generations of every state created at or
// after since, oldest first, without content — the usage page's and the
// daily limit's read.
func (s *Store) MaterialsSince(principal string, since time.Time) ([]Material, error) {
	rows, err := s.write.Query(`SELECT `+materialCols+` FROM materials_generations WHERE principal = ? AND created >= ?
		ORDER BY created, id`, principal, svcTime(since))
	if err != nil {
		if isMissingSchema(err) {
			return nil, nil
		}
		return nil, err
	}
	defer rows.Close()
	var out []Material
	for rows.Next() {
		m, err := scanMaterial(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// MaterialsCounted is how many of principal's kind generations since since
// stand against a daily limit: the image-model calls of the running and the
// done (a failed one cost nothing and holds no place; a version made by code
// alone called no image model and counts 0).
func (s *Store) MaterialsCounted(principal, kind string, since time.Time) (int, error) {
	var n sql.NullInt64
	err := s.write.QueryRow(`SELECT SUM(images) FROM materials_generations WHERE principal = ? AND kind = ?
		AND created >= ? AND state IN (?, ?)`, principal, kind, svcTime(since), MaterialRunning, MaterialDone).Scan(&n)
	return int(n.Int64), err
}

// MaterialsUsageSince reads the copy steps' tokens off the gateway ledger:
// the person's pool_usage rows on a materials pass.
func (s *Store) MaterialsUsageSince(principal string, since time.Time) ([]PoolUsage, error) {
	if principal == "" {
		return nil, nil
	}
	rows, err := s.read.Query(`SELECT worker_id, provider, model, tokens_in, cache_write,
		cache_read, tokens_out, requests, at_unix
		FROM pool_usage WHERE principal = ? AND at_unix >= ? AND worker_id LIKE ?
		ORDER BY at_unix, id`, principal, since.Unix(), MaterialsWorkerPrefix+"%")
	if err != nil {
		if isMissingSchema(err) {
			return nil, nil
		}
		return nil, err
	}
	defer rows.Close()
	var out []PoolUsage
	for rows.Next() {
		var u PoolUsage
		var at int64
		if err := rows.Scan(&u.WorkerID, &u.Provider, &u.Model, &u.In, &u.CacheWrite,
			&u.CacheRead, &u.Out, &u.Requests, &at); err != nil {
			return nil, err
		}
		if !strings.HasPrefix(u.WorkerID, MaterialsWorkerPrefix) {
			continue
		}
		u.At = time.Unix(at, 0).UTC()
		// every generation's pass is one line on the page: 物料台
		u.Principal, u.Node, u.WorkerID, u.Session = principal, "materials", "", "物料台"
		out = append(out, u)
	}
	return out, rows.Err()
}
