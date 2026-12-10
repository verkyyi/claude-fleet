package credgate

import (
	"context"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
)

// QuotaJob is the quota reader's job among a core's replicas (leader.Elector).
const QuotaJob = "credgate-quota"

// ReplicaElector is what a core's replicas elect through (*leader.Elector).
type ReplicaElector interface {
	Elected() bool
	Name() string
	Leader(ctx context.Context, job string) bool
	Release(job string)
	Lock(ctx context.Context, name string) (func(), error)
}

// WireReplicas joins a core's vault and quota reader to its replicas'
// elector (CRED-GATEWAY §5.6 末尾, #5903 review): a source's refresh is held
// across replicas (vault.CrossLock, as the hub's replicas hold it), and one
// replica reads the quota (QuotaJob). A replica whose vault is locked cannot
// read a source: it gives the job up and does not ask for it while locked, so
// a replica that can read takes it. A single core (Elected false) leaves the
// vault alone; its reader still steps aside while the vault is locked.
// vault or reader may be nil.
func WireReplicas(e ReplicaElector, vault *credvault.Vault, reader *QuotaReader) {
	if vault != nil && e.Elected() {
		vault.CrossLock, vault.Replica = e.Lock, e.Name()
	}
	if reader == nil {
		return
	}
	reader.Leader = func(ctx context.Context) bool {
		if vault != nil && vault.Locked() != nil {
			e.Release(QuotaJob)
			return false
		}
		return e.Leader(ctx, QuotaJob)
	}
}
