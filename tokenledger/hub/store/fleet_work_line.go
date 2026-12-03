package store

import (
	"database/sql"
	"errors"
	"time"
)

// A person's line for a working slot (claude-fleet#5795). The hub never holds
// a refused start: a caller over its person's limit gets its place in the line
// and asks again with the same ref; the head of the line is let in when a
// slot frees. Everything here is in the database so every hub replica sees one
// line.
const (
	// WorkLineStale drops a waiting ticket nobody asked about again: its
	// caller gave up, and it must not hold the people behind it.
	WorkLineStale = 90 * time.Second
	// WorkLineReserve counts an admitted start as working until the node's
	// beat can show it, so a burst cannot all pass on one stale count.
	WorkLineReserve = 45 * time.Second
	// WorkLineKeep answers a repeated ask for an admitted ticket «admitted»
	// again (a retry after a lost answer opens nothing twice in the line).
	WorkLineKeep = 2 * time.Minute
)

// WorkTicket is one ask's answer.
type WorkTicket struct {
	Admitted bool
	Position int // 1-based place among the person's waiters; 0 when admitted
	Waiting  int // the person's waiters, this one included
	Reserved int // admitted in the last WorkLineReserve, counted as working
}

// WorkLineEntry is one ticket, for the operator's view.
type WorkLineEntry struct {
	Principal, Ref, Road, Label string
	Enqueued, Seen, Admitted    time.Time
}

// AdmitWork asks for one of principal's working slots: limit is theirs,
// working what the hub sees running now (reservations are added here). A
// ticket already admitted within WorkLineKeep is admitted again.
func (s *Store) AdmitWork(principal, ref, road, label string, limit, working int, now time.Time) (WorkTicket, error) {
	var t WorkTicket
	if principal == "" || ref == "" {
		return t, errors.New("work line: principal and ref are required")
	}
	tx, err := s.write.Begin()
	if err != nil {
		return t, err
	}
	defer tx.Rollback()
	if _, err = tx.Exec(`INSERT INTO fleet_work_line_owners(principal,revision) VALUES (?,0) ON CONFLICT(principal) DO NOTHING`, principal); err != nil {
		return t, err
	}
	if _, err = tx.Exec(`UPDATE fleet_work_line_owners SET revision=revision+1 WHERE principal=?`, principal); err != nil {
		return t, err
	}
	n := now.Unix()
	if _, err = tx.Exec(`DELETE FROM fleet_work_line WHERE principal=? AND ((admitted=0 AND seen<?) OR (admitted>0 AND admitted<?))`,
		principal, n-int64(WorkLineStale/time.Second), n-int64(WorkLineKeep/time.Second)); err != nil {
		return t, err
	}
	var admitted, enqueued int64
	err = tx.QueryRow(`SELECT admitted,enqueued FROM fleet_work_line WHERE principal=? AND ref=?`, principal, ref).Scan(&admitted, &enqueued)
	switch {
	case err == nil && admitted > 0:
		t.Admitted = true
		return t, tx.Commit()
	case err == nil:
		if _, err = tx.Exec(`UPDATE fleet_work_line SET seen=?,road=?,label=? WHERE principal=? AND ref=?`, n, road, label, principal, ref); err != nil {
			return t, err
		}
	case errors.Is(err, sql.ErrNoRows):
		enqueued = n
		if _, err = tx.Exec(`INSERT INTO fleet_work_line(principal,ref,road,label,enqueued,seen,admitted) VALUES (?,?,?,?,?,?,0)`,
			principal, ref, road, label, n, n); err != nil {
			return t, err
		}
	default:
		return t, err
	}
	if err = tx.QueryRow(`SELECT COUNT(*) FROM fleet_work_line WHERE principal=? AND admitted>=?`,
		principal, n-int64(WorkLineReserve/time.Second)).Scan(&t.Reserved); err != nil {
		return t, err
	}
	if err = tx.QueryRow(`SELECT COUNT(*) FROM fleet_work_line WHERE principal=? AND admitted=0`, principal).Scan(&t.Waiting); err != nil {
		return t, err
	}
	var ahead int
	if err = tx.QueryRow(`SELECT COUNT(*) FROM fleet_work_line WHERE principal=? AND admitted=0 AND (enqueued<? OR (enqueued=? AND ref<?))`,
		principal, enqueued, enqueued, ref).Scan(&ahead); err != nil {
		return t, err
	}
	t.Position = ahead + 1
	if free := limit - working - t.Reserved; t.Position <= free {
		if _, err = tx.Exec(`UPDATE fleet_work_line SET admitted=? WHERE principal=? AND ref=?`, n, principal, ref); err != nil {
			return t, err
		}
		t.Admitted, t.Position = true, 0
		t.Waiting--
		t.Reserved++
	}
	return t, tx.Commit()
}

// WorkLine lists every live ticket (waiting, or admitted within WorkLineKeep),
// oldest first — what the operator's roster counts.
func (s *Store) WorkLine(now time.Time) ([]WorkLineEntry, error) {
	n := now.Unix()
	rows, err := s.read.Query(`SELECT principal,ref,road,label,enqueued,seen,admitted FROM fleet_work_line
WHERE (admitted=0 AND seen>=?) OR (admitted>0 AND admitted>=?) ORDER BY enqueued, ref`,
		n-int64(WorkLineStale/time.Second), n-int64(WorkLineKeep/time.Second))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []WorkLineEntry
	for rows.Next() {
		var e WorkLineEntry
		var enq, seen, adm int64
		if err := rows.Scan(&e.Principal, &e.Ref, &e.Road, &e.Label, &enq, &seen, &adm); err != nil {
			return nil, err
		}
		e.Enqueued, e.Seen = time.Unix(enq, 0), time.Unix(seen, 0)
		if adm > 0 {
			e.Admitted = time.Unix(adm, 0)
		}
		out = append(out, e)
	}
	return out, rows.Err()
}
