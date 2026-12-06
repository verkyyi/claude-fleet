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
