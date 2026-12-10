package api

import (
	"encoding/json"
	"fmt"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Re-sealing the hub's own blobs (CRED-GATEWAY.md §8 #8, P2a): embedded,
// hubSeal is the vault — the chat mirror, a LivePage key and a trial's kept
// conversation are sealed under the vault key. With the core on its own the
// vault key is the core's alone and the hub seals under its own
// (CCQUOTA_FLEET_HUB_SEAL_KEY), so what the vault sealed must move to the
// hub's key at the switch — and back when the hub goes back to embedded.
// `ccquota credgate reseal-hub` runs this, with both keys, in the switch's
// window.

// hubSealedPurpose is each table's purpose: what the blob was sealed for.
var hubSealedPurpose = map[string]string{
	"hub_chat_mirrors":  chatMirrorPurpose,
	"hub_partner_creds": livePagePurpose,
	"hub_trial_convos":  trialConvoPurpose,
}

// HubResealTable is one table's part of a re-seal.
type HubResealTable struct {
	Table string
	Rows  int
	// Moved: opened under from, sealed under to (on a dry run: would be).
	Moved int
	// Already: opens under to — moved before, or written there since.
	Already int
	// Changed: written again between the read and the swap — left for the
	// next run (which finds it under one key or the other).
	Changed int
	// Unopened: opens under neither key — left as it is. A chat copy is
	// replaced by the next read that reaches the person's home, a LivePage
	// key is provisioned again when it does not open, a trial's
	// conversation expires within 24 hours.
	Unopened int
}

// ResealHub moves every blob of the hub's own sealing that opens under from
// to to. Idempotent: a blob that already opens under to is left. dry reads
// and opens, writes nothing.
func ResealHub(st *store.Store, from, to hubseal.Sealer, dry bool) ([]HubResealTable, error) {
	if from == nil || to == nil {
		return nil, fmt.Errorf("reseal: two keys")
	}
	var out []HubResealTable
	for _, table := range store.HubSealedTables {
		purpose := hubSealedPurpose[table]
		rows, err := st.HubSealedRows(table)
		if err != nil {
			return out, fmt.Errorf("reseal %s: %w", table, err)
		}
		t := HubResealTable{Table: table, Rows: len(rows)}
		for _, r := range rows {
			var raw json.RawMessage
			if to.OpenPerson(r.Sealed, &raw, r.Principal, purpose) == nil {
				t.Already++
				continue
			}
			if from.OpenPerson(r.Sealed, &raw, r.Principal, purpose) != nil {
				t.Unopened++
				continue
			}
			sealed, err := to.SealPerson(raw, r.Principal, purpose)
			if err != nil {
				return out, fmt.Errorf("reseal %s %s: %w", table, r.Key, err)
			}
			if dry {
				t.Moved++
				continue
			}
			ok, err := st.SwapHubSealed(r, sealed)
			if err != nil {
				return out, fmt.Errorf("reseal %s %s: %w", table, r.Key, err)
			}
			if ok {
				t.Moved++
			} else {
				t.Changed++
			}
		}
		out = append(out, t)
	}
	return out, nil
}
