package store

import (
	"database/sql"
	"errors"
	"fmt"
	"time"
)

// A person's own secrets (fleet secrets): the few values every login of
// theirs needs and the agent-config layers refuse to carry — a GitHub token
// for gh, the KEY=VALUE pairs their secrets.env holds for MCP ${VAR}
// references, their git identity. The hub keeps ONE sealed document per
// person (api hubSeal, purpose person-secrets) and hands it only to that
// person's own logins on trusted machines (api fleet_person_secrets.go).
//
// A write names the version it was made on (base); any other current version
// refuses it with ErrPersonSecretsBase. The row goes with the person
// (ForgetPrincipal) and with every principal the hub no longer knows
// (DropOrphanPersonSecrets, the alerts sweep); `ccquota credgate reseal-hub`
// moves it with the hub's other sealed blobs (HubSealedTables).
const hubPersonSecretsSchema = `
CREATE TABLE IF NOT EXISTS hub_person_secrets (
  principal TEXT PRIMARY KEY,
  version   INTEGER NOT NULL,
  updated   TEXT NOT NULL,
  actor     TEXT NOT NULL DEFAULT '',
  sealed    BLOB NOT NULL
);`

// ErrPersonSecretsBase is a write made on a version that is no longer current.
var ErrPersonSecretsBase = errors.New("the person's secrets changed since that version")

// PersonSecrets is one person's stored, sealed secrets document.
type PersonSecrets struct {
	Principal string
	Version   int
	Updated   time.Time
	Actor     string
	Sealed    []byte
}

func (s *Store) ensureHubPersonSecrets() error {
	if _, err := s.write.Exec(s.d.ddl(hubPersonSecretsSchema)); err != nil {
		return fmt.Errorf("create hub_person_secrets: %w", err)
	}
	return nil
}

// PersonSecretsOf is the person's stored document; nil and no error when none.
func (s *Store) PersonSecretsOf(principal string) (*PersonSecrets, error) {
	var p PersonSecrets
	var updated string
	err := s.read.QueryRow(`SELECT principal, version, updated, actor, sealed FROM hub_person_secrets WHERE principal = ?`, principal).
		Scan(&p.Principal, &p.Version, &updated, &p.Actor, &p.Sealed)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	p.Updated, _ = time.Parse(rfc, updated)
	return &p, nil
}

// PutPersonSecrets stores a new sealed document when base is the person's
// current version (0: none stored yet) and returns the new version; any other
// base is ErrPersonSecretsBase and nothing is written.
func (s *Store) PutPersonSecrets(principal string, base int, sealed []byte, actor string, at time.Time) (int, error) {
	tx, err := s.write.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback() //nolint:errcheck — a no-op after Commit
	var cur int
	err = tx.QueryRow(`SELECT version FROM hub_person_secrets WHERE principal = ?`, principal).Scan(&cur)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return 0, err
	}
	if base != cur {
		return 0, ErrPersonSecretsBase
	}
	if cur == 0 {
		_, err = tx.Exec(`INSERT INTO hub_person_secrets (principal, version, updated, actor, sealed) VALUES (?, ?, ?, ?, ?)`,
			principal, 1, at.UTC().Format(rfc), actor, sealed)
	} else {
		_, err = tx.Exec(`UPDATE hub_person_secrets SET version = ?, updated = ?, actor = ?, sealed = ? WHERE principal = ? AND version = ?`,
			cur+1, at.UTC().Format(rfc), actor, sealed, principal, cur)
	}
	if isUniqueViolation(err) {
		return 0, ErrPersonSecretsBase // another writer's first document won the race
	}
	if err != nil {
		return 0, err
	}
	return cur + 1, tx.Commit()
}

// DropOrphanPersonSecrets deletes every document whose person the hub no
// longer knows — however they were removed — and says how many went.
func (s *Store) DropOrphanPersonSecrets() (int64, error) {
	if ok, err := s.d.tableExists(s.write, "hub_person_secrets"); err != nil || !ok {
		return 0, err
	}
	res, err := s.write.Exec(`DELETE FROM hub_person_secrets WHERE principal NOT IN (SELECT principal_id FROM fleet_principals)`)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}
