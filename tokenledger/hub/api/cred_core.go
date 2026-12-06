package api

import "github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"

// cred is the hub's one doorway into the credential gateway core
// (docs/dev/CRED-GATEWAY.md, P1 ①). Today it is the vault itself wrapped as
// is (credgate.Embed), derived from Server.Vault on every call so a test that
// sets or swaps the field sees the same core. Outside this file, hub code
// reaches the core only through here; what still reads Server.Vault, imports
// the vault or touches the core's tables directly is the exemption list in
// cred_core_guard_test.go.
func (s *Server) cred() credgate.Core { return credgate.Embed(s.Vault) }

// credStore is the core's own storage interface (P1 ②) for the core's logic
// that still lives in hub/api — the (a) group of the exemption list, which
// moves into the core in ③. Embedded, it is Server.Store itself
// (credgate.StoreOf), so every call runs the method it ran before. Only the
// files in credStoreUsers may call it: hub code that merely READS the core's
// tables (the (b) group) becomes a Core call in ③, never a store call.
func (s *Server) credStore() credgate.Store { return credgate.StoreOf(s.Store) }
