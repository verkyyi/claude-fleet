package store

import (
	"bytes"
	"fmt"
	"strings"
	"time"
)

// The hub's own sealed blobs (CRED-GATEWAY.md §8 #8, P2a): what the hub keeps
// at rest for one person — the chat mirror, a LivePage key, a trial's kept
// conversation — sealed to that principal and a purpose (api hubSeal). These
// are the rows `ccquota credgate reseal-hub` moves from the vault key to the
// hub's own key (CCQUOTA_FLEET_HUB_SEAL_KEY) and back.

// HubSealed is one sealed blob and the row that holds it.
type HubSealed struct {
	Table string
	// Key is the row's key: hub_chat_mirrors' principal column (a person's
	// Codex copy is <principal>#codex), the others' principal.
	Key string
	// Principal is whom the blob is sealed to (Key without a #suffix).
	Principal string
	Sealed    []byte
}

// HubSealedTables are the tables HubSealedPage reads, in their order.
var HubSealedTables = []string{"hub_chat_mirrors", "hub_partner_creds", "hub_trial_convos", "hub_runtime", "hub_schedule_creds", "hub_person_secrets"}

// hubSealedPage is one page of a table's live blobs after a key, and the
// compare-and-swap that replaces one.
func hubSealedQuery(table string) (sel, swap string, err error) {
	switch table {
	case "hub_chat_mirrors", "hub_trial_convos":
		return `SELECT principal, sealed FROM ` + table + ` WHERE principal > ? AND expires_at > ? ORDER BY principal LIMIT ?`,
			`UPDATE ` + table + ` SET sealed = ? WHERE principal = ? AND sealed = ?`, nil
	case "hub_person_secrets":
		return `SELECT principal, sealed FROM hub_person_secrets WHERE principal > ? AND ? >= 0 ORDER BY principal LIMIT ?`,
			`UPDATE hub_person_secrets SET sealed = ? WHERE principal = ? AND sealed = ?`, nil
	case "hub_runtime":
		return `SELECT principal,sealed FROM hub_runtime WHERE principal > ? AND ? >= 0 ORDER BY principal LIMIT ?`,
			`UPDATE hub_runtime SET sealed=? WHERE principal=? AND sealed=?`, nil
	case "hub_partner_creds", "hub_schedule_creds":
		kind := PartnerLivePage
		if table == "hub_schedule_creds" {
			kind = PartnerSchedulePage
		}
		return `SELECT principal, enc_token FROM hub_partner_creds WHERE principal > ? AND kind = '` + kind +
				`' AND enc_token IS NOT NULL AND revoked_at = 0 AND (until = 0 OR until > ?) ORDER BY principal LIMIT ?`,
			`UPDATE hub_partner_creds SET enc_token = ? WHERE principal = ? AND kind = '` + kind + `' AND enc_token = ?`, nil
	}
	return "", "", fmt.Errorf("not a table of the hub's sealed blobs: %s", table)
}

// HubSealedPage is up to limit non-empty, unexpired blobs of table after the
// key after (in key order); none and no error for a table this database does
// not have. An expired blob is never read again (its row goes with the next
// purge), so it is not moved either.
func (s *Store) HubSealedPage(table, after string, limit int, now time.Time) ([]HubSealed, error) {
	sel, _, err := hubSealedQuery(table)
	if err != nil {
		return nil, err
	}
	if ok, err := s.d.tableExists(s.write, table); err != nil || !ok {
		return nil, err
	}
	rows, err := s.write.Query(sel, after, now.Unix(), limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []HubSealed
	for rows.Next() {
		var r HubSealed
		if err := rows.Scan(&r.Key, &r.Sealed); err != nil {
			return nil, err
		}
		r.Table = table
		r.Principal, _, _ = strings.Cut(r.Key, "#")
		if len(r.Sealed) > 0 {
			out = append(out, r)
		} else {
			out = append(out, HubSealed{Table: table, Key: r.Key}) // keeps the page's place
		}
	}
	return out, rows.Err()
}

// SwapHubSealed replaces r's blob with sealed — only while the row still
// holds r.Sealed: a blob written since (a newer chat copy, a re-provisioned
// key) is not overwritten, and ok is false.
func (s *Store) SwapHubSealed(r HubSealed, sealed []byte) (ok bool, err error) {
	_, swap, err := hubSealedQuery(r.Table)
	if err != nil {
		return false, err
	}
	if bytes.Equal(r.Sealed, sealed) {
		return true, nil
	}
	res, err := s.write.Exec(swap, sealed, r.Key, r.Sealed)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n == 1, err
}
