package credgate

import (
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// Store is the core's storage interface (docs/dev/CRED-GATEWAY.md P1 ②):
// every read and write of the tables the core owns. It is defined in the
// leaf package corestore — the vault holds one, and credgate imports the
// vault — and named here as an alias: the same interface.
type Store = corestore.Store

// The core's row types, named here so a caller of Store needs no hub/store
// import. hub/store's names are aliases of the same types.
type (
	Credential           = corestore.Credential
	CredAudit            = corestore.CredAudit
	CredRevocation       = corestore.CredRevocation
	VaultKey             = corestore.VaultKey
	CredentialQuotaRead  = corestore.CredentialQuotaRead
	CodexAffinity        = corestore.CodexAffinity
	SessionCred          = corestore.SessionCred
	SessionBind          = corestore.SessionBind
	PlanCapacityRevision = corestore.PlanCapacityRevision
	PlanCapacityCatalog  = corestore.PlanCapacityCatalog
	PlanCapacityProfile  = corestore.PlanCapacityProfile
	PlanCapacityWindow   = corestore.PlanCapacityWindow
	PoolUsage            = corestore.PoolUsage
	SourceUsage          = corestore.SourceUsage
	PersonUsageRow       = corestore.PersonUsageRow
	PersonModelUsage     = corestore.PersonModelUsage
	SvcUsageRow          = corestore.SvcUsageRow
	OrgUsageRow          = corestore.OrgUsageRow
	Caller               = corestore.Caller
	CallerKey            = corestore.CallerKey
	Doc                  = corestore.Doc
	Event                = corestore.Event
)

// The core's row constants and errors, the same values as hub/store's.
const (
	PoolPrincipal = corestore.PoolPrincipal
	SourceBYO     = corestore.SourceBYO
	SourceAPI     = corestore.SourceAPI

	CredIssue  = corestore.CredIssue
	CredDeny   = corestore.CredDeny
	CredPut    = corestore.CredPut
	CredReauth = corestore.CredReauth
	CredDelete = corestore.CredDelete
)

var (
	ErrNoCredential     = corestore.ErrNoCredential
	ErrNoSessionBind    = corestore.ErrNoSessionBind
	ErrNoSessionCred    = corestore.ErrNoSessionCred
	ErrCapacityConflict = corestore.ErrCapacityConflict
)

// *store.Store is the embedded core's store, method for method.
var _ Store = (*store.Store)(nil)

// StoreOf is the embedded core's store: the hub's own *store.Store, handed
// over as is — every call runs exactly the method it ran before, on the same
// database, and a nil store stays a nil-receiver call as it was. No data
// moves in this step; a remote core (③) opens a store of its own.
func StoreOf(st *store.Store) Store { return st }

// hub/store's sentinel errors a core method may answer (a lease's owner,
// through Hub.PrincipalForLease), as they cross the wire to a remote core's
// caller.
func init() {
	wireSentinel("no_principal", store.ErrNoPrincipal)
}
