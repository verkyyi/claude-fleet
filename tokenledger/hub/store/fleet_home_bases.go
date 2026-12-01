package store

import (
	"database/sql"
	"errors"
	"fmt"
	"time"
)

// A person's home base (claude-fleet#5715, phase 2).
//
// Every login of a person has a home base ~/home (bin/fleet-home-base.sh): the
// directory a no-repo session starts in, with their memory, notes and
// handoffs. Each node keeps it as a git repository; the hub keeps ONE copy per
// person — a git bundle of that repository's whole history — so the person's
// other machines catch up from it and a machine that is rebuilt gets it back.
// The hub never reads the bundle: merging is git's, on the node.
//
// A write names the version it was made on (base); any other current version
// refuses it with ErrHomeBaseBase, and the node fetches, merges and tries
// again. The row goes with the person (ForgetPrincipal) and with every
// principal the hub no longer knows (DropOrphanHomeBases, the alerts sweep).
const fleetHomeBaseSchema = `
CREATE TABLE IF NOT EXISTS fleet_home_bases (
  principal TEXT PRIMARY KEY,
  version   INTEGER NOT NULL,
  sha256    TEXT NOT NULL,
  size      INTEGER NOT NULL,
  host      TEXT NOT NULL DEFAULT '',
  updated   TEXT NOT NULL,
  bundle    BLOB NOT NULL
);`

// ErrHomeBaseBase is a write made on a version that is no longer current.
var ErrHomeBaseBase = errors.New("the home base changed since that version")

// ErrNoHomeBase is a person with no home base on the hub yet.
var ErrNoHomeBase = errors.New("no home base stored")

// FleetHomeBase is one person's stored home base, without its bundle.
type FleetHomeBase struct {
	Principal string
	Version   int
	SHA256    string
	Size      int64
	Host      string
	Updated   time.Time
}

func (s *Store) ensureFleetHomeBases() error {
	if _, err := s.write.Exec(s.d.ddl(fleetHomeBaseSchema)); err != nil {
		return fmt.Errorf("create fleet_home_bases: %w", err)
	}
	return nil
}

// HomeBase is the person's current home base; with body, its bundle too.
func (s *Store) HomeBase(principal string, body bool) (FleetHomeBase, []byte, error) {
	cols := `principal, version, sha256, size, host, updated`
	if body {
		cols += `, bundle`
	}
	row := s.read.QueryRow(`SELECT `+cols+` FROM fleet_home_bases WHERE principal = ?`, principal)
	var h FleetHomeBase
	var updated string
	var b []byte
	dest := []any{&h.Principal, &h.Version, &h.SHA256, &h.Size, &h.Host, &updated}
	if body {
		dest = append(dest, &b)
	}
	if err := row.Scan(dest...); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return FleetHomeBase{}, nil, ErrNoHomeBase
		}
		return FleetHomeBase{}, nil, err
	}
	h.Updated, _ = time.Parse(rfc, updated)
	return h, b, nil
}

// PutHomeBase stores a new bundle for the person when base is their current
// version (0: none stored yet), and returns the new head; any other base is
// ErrHomeBaseBase and nothing is written.
func (s *Store) PutHomeBase(principal string, base int, sha string, bundle []byte, host string, at time.Time) (FleetHomeBase, error) {
	tx, err := s.write.Begin()
	if err != nil {
		return FleetHomeBase{}, err
	}
	defer tx.Rollback() //nolint:errcheck — a no-op after Commit
	var cur int
	err = tx.QueryRow(`SELECT version FROM fleet_home_bases WHERE principal = ?`, principal).Scan(&cur)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return FleetHomeBase{}, err
	}
	if base != cur {
		return FleetHomeBase{}, ErrHomeBaseBase
	}
	h := FleetHomeBase{Principal: principal, Version: cur + 1, SHA256: sha, Size: int64(len(bundle)), Host: host, Updated: at.UTC()}
	if cur == 0 {
		_, err = tx.Exec(`INSERT INTO fleet_home_bases (principal, version, sha256, size, host, updated, bundle)
			VALUES (?, ?, ?, ?, ?, ?, ?)`, principal, h.Version, h.SHA256, h.Size, h.Host, at.UTC().Format(rfc), bundle)
	} else {
		_, err = tx.Exec(`UPDATE fleet_home_bases SET version = ?, sha256 = ?, size = ?, host = ?, updated = ?, bundle = ?
			WHERE principal = ? AND version = ?`, h.Version, h.SHA256, h.Size, h.Host, at.UTC().Format(rfc), bundle, principal, cur)
	}
	if isUniqueViolation(err) {
		return FleetHomeBase{}, ErrHomeBaseBase // another writer's first copy won the race
	}
	if err != nil {
		return FleetHomeBase{}, err
	}
	return h, tx.Commit()
}

// DropHomeBase deletes the person's stored home base, if any.
func (s *Store) DropHomeBase(principal string) error {
	_, err := s.write.Exec(`DELETE FROM fleet_home_bases WHERE `+s.d.eqNocase("principal"), principal)
	return err
}

// DropOrphanHomeBases deletes every home base whose person the hub no longer
// knows — however they were removed — and says how many went.
func (s *Store) DropOrphanHomeBases() (int64, error) {
	res, err := s.write.Exec(`DELETE FROM fleet_home_bases WHERE principal NOT IN (SELECT principal_id FROM fleet_principals)`)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}
