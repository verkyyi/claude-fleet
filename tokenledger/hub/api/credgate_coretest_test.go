package api

import (
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/coretest"
)

// TestCredgateBothWays (§7 ④): the core's shared suite, on the embedded core
// and on the same core reached through Remote, the two transcripts held to
// each other — here so the store's Postgres leg runs it too.
func TestCredgateBothWays(t *testing.T) {
	var emb, rem []coretest.Line
	t.Run("embedded", func(t *testing.T) { emb = coretest.Run(t, coretest.Embedded) })
	t.Run("remote", func(t *testing.T) { rem = coretest.Run(t, coretest.Remote) })
	coretest.Compare(t, emb, rem)
}
