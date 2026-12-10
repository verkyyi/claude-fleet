package store

import (
	"bytes"
	"fmt"
	"strings"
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

// HubSealedTables are the tables HubSealedRows reads, in its order.
var HubSealedTables = []string{"hub_chat_mirrors", "hub_partner_creds", "hub_trial_convos"}

func hubSealedQuery(table string) (sel, swap string, err error) {
	switch table {
	case "hub_chat_mirrors", "hub_trial_convos":
		return `SELECT principal, sealed FROM ` + table + ` ORDER BY principal`,
			`UPDATE ` + table + ` SET sealed = ? WHERE principal = ? AND sealed = ?`, nil
	case "hub_partner_creds":
		return `SELECT principal, enc_token FROM hub_partner_creds WHERE kind = '` + PartnerLivePage + `' AND enc_token IS NOT NULL ORDER BY principal`,
			`UPDATE hub_partner_creds SET enc_token = ? WHERE principal = ? AND kind = '` + PartnerLivePage + `' AND enc_token = ?`, nil
	}
	return "", "", fmt.Errorf("not a table of the hub's sealed blobs: %s", table)
}

// HubSealedRows is every non-empty blob in table.
func (s *Store) HubSealedRows(table string) ([]HubSealed, error) {
	sel, _, err := hubSealedQuery(table)
	if err != nil {
		return nil, err
	}
	rows, err := s.write.Query(sel)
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
		if len(r.Sealed) == 0 {
			continue
		}
		r.Table = table
		r.Principal, _, _ = strings.Cut(r.Key, "#")
		out = append(out, r)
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
