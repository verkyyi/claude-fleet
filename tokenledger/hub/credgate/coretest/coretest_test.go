package coretest_test

import (
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/coretest"
)

// TestBothWays runs the shared suite on both ways and compares them (hub/api
// runs the same, on its Postgres leg too).
func TestBothWays(t *testing.T) {
	var emb, rem []coretest.Line
	t.Run("embedded", func(t *testing.T) { emb = coretest.Run(t, coretest.Embedded) })
	t.Run("remote", func(t *testing.T) { rem = coretest.Run(t, coretest.Remote) })
	coretest.Compare(t, emb, rem)
}
