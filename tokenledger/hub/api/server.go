// Package api serves the hub: endpoint ingest, the dashboard's query API, the
// dashboard itself, and the MCP endpoint.
//
// All four live in one process on one port so a self-hoster deploys one thing.
package api

import (
	"context"
	"crypto/ed25519"
	"fmt"
	"io/fs"
	"log"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/hubseal"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/leader"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/matrender"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/objstore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/reportcache"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/sshca"
)

// Server is the hub's HTTP surface.
type Server struct {
	runtimeTransport http.RoundTripper // in-process transport for runtime tests
	idleReports      reportcache.Cache
	Store            *store.Store
	Pricing          *Pricing

	// OAuthExchange posts a member's own sign-in's code exchange
	// (claude-fleet#4035, me_subs.go): direct, or through an admin node's
	// relay — wired beside the vault's refresher. nil = no sign-in here.
	OAuthExchange OAuthExchangeFunc

	// ViewerToken guards the dashboard, the query API and MCP. Endpoint
	// ingest uses per-endpoint enrollment tokens instead.
	ViewerToken string

	// LogWriter receives access-log lines; nil means the standard logger.
	// Tests capture it to assert that a signed-in request is logged with who
	// made it.
	LogWriter func(line string)

	// LimitsPollIntervalS is echoed to agents so a noisy fleet can be backed
	// off centrally without touching every machine.
	LimitsPollIntervalS int

	// Version is the binary's build stamp (main.Version, -ldflags), served
	// on GET /version with the commit it names (claude-fleet#1696).
	Version string

	// UI is the built dashboard, or nil when the binary was built without one.
	UI fs.FS

	// Listeners is where the hub command actually bound, so the door map at
	// /access can print a URL rather than "some port". Presentation only:
	// nothing routes on it, and the zero value just means the page names the
	// doors without their addresses.
	Listeners ListenerFacts

	// GitHub is the GitHub sign-in and its list (claude-fleet#1984). Nil
	// means not wired up — /signin and /auth/github/* 404 and nothing else
	// changes.
	GitHub *GitHubAuth

	// Admins is CCQUOTA_ADMINS (claude-fleet#3603): people the deploy names
	// admin by principal (p:<uuid>, gh:<id>) or by an address they sign in
	// with — the admins CCQUOTA_GITHUB_ADMINS cannot name, who have no
	// GitHub. Empty: only CCQUOTA_GITHUB_ADMINS makes admins, as before.
	Admins []string

	// WeChat and Email are the two ways in that need no GitHub
	// (claude-fleet#3604, EPIC #3570 C11): WeChat's scan and its in-WeChat
	// authorisation, and a mail's link or six-digit code. Nil (or half
	// configured) means that way is not offered; with neither and no GitHub
	// there is no sign-in at all, as before.
	WeChat *WeChatAuth
	Email  *EmailAuth
	// ReviewLogin is the platform reviewers' account (CCQUOTA_REVIEW_LOGIN_*,
	// review_login.go). Nil means /auth/review answers 404.
	ReviewLogin *ReviewLogin
	// WxPay is Tokenman's 收银 (wxpay.go, tm_plan.go); nil = off.
	WxPay *WxPay
	// WxGW is the company service account's road through workbench
	// (claude-fleet#4054, CCQUOTA_WX_INTERNAL_URL / _TOKEN): sign in by
	// following it. Nil means /signin is what it was.
	WxGW *WxGateway
	// LivePage is 活页's partner door (task XA4R, CCQUOTA_LIVEPAGE_PARTNER_URL
	// / _KEY): a trial's account opened, its key taken back. Nil = none.
	LivePage *LivePagePartner
	// Optional one-purpose signer for grants to Tokenman personal workspaces.
	RuntimeSigner ed25519.PrivateKey `json:"-"`
	// Registered clients for service providers that do not support dynamic registration.
	RuntimeApps map[string]RuntimeApp `json:"-"`
	// KfProfileToken (KF_PROFILE_TOKEN) gates the 企微客服 panel's read
	// GET /internal/kf/profile (kf_profile.go); empty = that route is a 404.
	KfProfileToken string
	// SessionSecret (CCQUOTA_SESSION_SECRET) signs the sessions of a hub
	// with no GitHub sign-in. With GitHub on, its client secret signs them,
	// as it always has (sessionKey).
	SessionSecret string

	// MCP handles /mcp when wired up.
	MCP http.Handler

	// ReadOnly is CCQUOTA_READONLY=1 (claude-fleet#2122): the hub's database
	// is being moved, so every write request is answered 503 + Retry-After and
	// every read is served as usual. The caller has also put the store itself
	// read-only (Store.SetReadOnly), which catches the writes no request makes.
	ReadOnly bool

	// Profile is CCQUOTA_PROFILE (hub_profile.go): "" the full hub, "task" a
	// task hub only — conversations live on an internal hub.
	Profile string

	// Site turns the public site on at "/" (CCQUOTA_SITE=on,
	// claude-fleet#3583): a stranger reads it, someone signed in is sent to
	// the console at /app. Off — a self-hoster's default — "/" is /app.
	Site bool
	// SiteEdition picks which front page the site shows (task PNWW): "" is
	// the 中文-first page at / (and /en/); SiteEditionSandbox — the Claude
	// Code sandbox runtime, English at / and 中文 at /zh/ — is
	// CCQUOTA_SITE=sandbox. The legal pages, docs, assets and crawl files are
	// the same in both.
	SiteEdition string
	// SiteHosts is CCQUOTA_SITE_HOSTS (task PNWW, edge.go): a host's own
	// edition ("" or SiteEditionSandbox), overriding SiteEdition for it.
	SiteHosts map[string]string
	// ForwardedHosts is CCQUOTA_FORWARDED_HOSTS (task PNWW, edge.go): the
	// hosts a trusted edge forwards in X-Forwarded-Host ("*.<suffix>" allowed);
	// empty takes no forwarded host.
	ForwardedHosts []string
	// TrustedProxies is CCQUOTA_TRUSTED_PROXIES (task MPCX, edge.go): the
	// peers whose X-Forwarded-* the hub reads; empty reads every peer's, as
	// before. TrustedProxiesLogOnly (CCQUOTA_TRUSTED_PROXIES_MODE=log) keeps
	// reading every peer's and only counts the others.
	TrustedProxies        []netip.Prefix
	TrustedProxiesLogOnly bool
	// untrusted counts X-Forwarded-* from peers outside TrustedProxies.
	untrusted untrustedForwarded
	// CDNEdgeSecret is CCQUOTA_CDN_EDGE_SECRET (edge.go, deploy/aws/cloudfront):
	// a request whose X-Tokenman-Edge carries it is taken from
	// CloudFront-Viewer-Address; empty reads neither header.
	CDNEdgeSecret string
	// GAEdgeIDs is CCQUOTA_GA_EDGE_IDS (edge.go): the mainland L7 accelerators
	// whose GA-ID marks a request taken from X-Real-IP; empty reads neither.
	GAEdgeIDs []string
	// OAuthClientHosts is CCQUOTA_OAUTH_CLIENT_HOSTS (oauth.go): the hosts
	// whose client metadata documents the consent page treats as known — the
	// longer connection and the asked permissions ticked. nil is the default
	// (oauthDefaultClientHosts); empty (the value "none") knows none.
	OAuthClientHosts []string
	// OAuthClientsMax bounds the stored self-registered and metadata-document
	// clients (oauthClientsMax when 0).
	OAuthClientsMax int
	// Optional human portal; machine addresses stay separate.
	PortalURL       string   // CCQUOTA_PORTAL: optional canonical human HTTPS origin
	PortalAliases   []string // exact legacy browser hosts; never preview wildcards
	WeChatPublicURL string   // browser origin allowed inside WeChat
	// PublicHosts is CCQUOTA_PUBLIC_HOSTS: per-host browser origin.
	PublicHosts map[string]string
	// SiteFS is the built public site (web/site, claude-fleet#3584): / and
	// /en/, their assets under /site/; nil = the landing page.
	SiteFS fs.FS
	// DocsFS is the built documentation (web/docs) served at /docs/ and
	// /en/docs/ while Site is on; nil = none.
	DocsFS fs.FS
	// ConsoleFS is the new console's build (web/console, claude-fleet#3925):
	// app/ for /app's entry and assets, admin/ for /admin's; nil = none yet.
	ConsoleFS fs.FS
	// ThemeFS is extras/fleet-theme as packed into web/theme
	// (claude-fleet#3932), served at /app/assets/fleet-theme/ for the way-in
	// pages; nil = none, and those pages draw in the browser's defaults.
	ThemeFS fs.FS

	// counter caches the all-time token total behind the hero counter. Its
	// query is a full scan and the SSE stream pushes several times a second,
	// so it is recomputed on a timer rather than per push.
	counter        Counter
	meter          meterState
	sourceCounters scopedCounters
	quotaLeases    quotaLeases
	loadHist       loadHistory
	// trains is the release ledger's memory (fleet_release_train.go,
	// claude-fleet#3140): which shas are trains, which machines reached them.
	trains trainBook
	// podRoll is the person pods' runtimes and rolls (fleet_user_pod_roll.go,
	// claude-fleet#4174); podRollStable is the stable it rolls toward — nil =
	// Releases.StableSHA — and podRollRuntimes the pods' runtimes — nil = the
	// roster (tests' seams).
	podRoll         podRollBook
	podRollStable   func() string
	podRollRuntimes func(now time.Time) map[string]podRuntime
	// podSleep is the person pods' sleep pass (fleet_user_pod_sleep.go,
	// claude-fleet#5794); podSleepActivity the pods' nodes — nil = the roster.
	podSleep podSleepBook
	// runnerScale is the shared task runner's replicas as this replica last
	// set them (task_runner_scale.go).
	runnerScale runnerScaleBook
	// RunnerBucket overrides fleet.task_runner.bucket (tests).
	RunnerBucket *objstore.Bucket
	// 物料台's seams (materials.go, tests): the environment its upstream keys
	// are read from, the client its vendor calls use, and the copy step's
	// model call (one entry of the chain, materials_text.go). nil = os.Getenv,
	// a 4-minute client, the credential proxy.
	MaterialsEnv  func(string) string
	MaterialsHTTP *http.Client
	MaterialsText func(ctx context.Context, principal, engine, model, effort, system, user string) (string, int64, int64, error)
	// MaterialsSubCheck stands in for the gateway's Codex preflight in tests
	// (materials_codex_image.go); nil asks the gateway.
	MaterialsSubCheck func(principal string) (verdict, reason string)
	// MaterialsRender stands in for the renderer (materials_render.go, tests);
	// nil posts to fleet.materials.render_url.
	MaterialsRender  func(ctx context.Context, req matrender.Request) (matrender.Result, error)
	podSleepActivity func(now time.Time) map[string]podActivity
	podSleepDue      func(now time.Time) map[string]time.Time // nil = the schedules' next runs
	// podChannelRunning keeps one pod channel pass at a time (fleet_pod_channel.go).
	podChannelRunning atomic.Bool
	// serviceHold is each service_failed subject's failed / well run
	// (fleet_services.go, task CVC4).
	serviceHold serviceHoldBook
	// podGone is when each cluster pod was last seen standing
	// (fleet_cluster_pod_gone.go, claude-fleet#4887).
	podGone podGoneBook
	// clusterQueue is each cluster's last list of pods waiting for room
	// (fleet_cluster_full.go, claude-fleet#5793).
	clusterQueue clusterQueueBook
	// releaseRoster is the roster a train snapshots its machines from; nil =
	// Nodes (a test's seam).
	releaseRoster func(now time.Time) (NodesSnapshot, error)

	// LiveStore holds the seconds-scale view of running sessions. In memory
	// only: it describes this minute, and a restart legitimately knows nothing
	// until the agents report again.
	LiveStore *Live

	// osUsers caches the endpoint_id -> os_user map behind attachOSUsers.
	osUsers osUserCache

	// sessionsChanged fires on every recorded fleet heartbeat: a held
	// fleet_sessions long poll (claude-fleet#1526) wakes and reads again.
	sessionsChanged changeBroadcast
	// sessionsHeld counts the fleet_sessions requests being held right now,
	// against fleetSessionsMaxHeld.
	sessionsHeld atomic.Int64
	// revChanged fires on every change of the revocation list: a held
	// list request answers at once (claude-fleet#3560).
	revChanged changeBroadcast
	// nodesChanged fires on every recorded node heartbeat: the app's push
	// channel (/v1/fleet/stream, claude-fleet#2794) reads its nodes topic.
	nodesChanged changeBroadcast

	// Fleet turns on the fleet module (CCQUOTA_FLEET=1, claude-fleet#1408):
	// the node control channel, the node roster and its page. Off, none of
	// those routes exist and the hub is what it was before them. The caller
	// must have run Store.EnsureNodes.
	Fleet bool

	// FleetAdmins is the OS logins whose agents may run account ops
	// (CCQUOTA_FLEET_ADMIN_USERS, claude-fleet#1411): the operator's login on
	// each machine. A node must ALSO say it is an admin in its hello, and
	// refuses the op itself if it was not started as one. Empty means no node
	// is ever sent an account op.
	FleetAdmins []string

	// FleetPersonScopes is the grant a person signed in with GitHub holds
	// on their own logins (CCQUOTA_FLEET_PERSON_SCOPES, claude-fleet#1410);
	// nil means DefaultPersonScopes. The operator's doors hold every scope.
	FleetPersonScopes []string
	// FleetPersonConfigKeys is the config_set keys a person may write
	// (CCQUOTA_FLEET_PERSON_CONFIG_KEYS), with config:write in their scopes.
	// Empty by default: a fleet's caps are the operator's.
	FleetPersonConfigKeys []string
	// ScheduleLimits raises (or lowers) named owners' schedule limits
	// (CCQUOTA_FLEET_SCHEDULE_LIMITS, task PVG9); everyone else gets
	// store.DefaultScheduleLimits. scheduleLimitsFor is the one reader.
	ScheduleLimits store.ScheduleOverrides

	// CredRelayURL is the credential relay a managed machine's sessions use
	// (CCQUOTA_FLEET_CRED_RELAY_URL, claude-fleet#4010): GET /v1/node/desired
	// hands it down as cred_relay_url, and the machine writes it into each
	// login's route settings. Empty: nothing is handed down.
	CredRelayURL string

	// SSHRelayCA is the SSH CA whose user certificates admit a person to the
	// relay (CCQUOTA_FLEET_SSH_CA_PUB, claude-fleet#1413). Empty means a
	// relay needs a session or the viewer token.
	SSHRelayCA []ssh.PublicKey
	// SSHRelayMaxPerUser bounds one person's concurrent relays (0: 8).
	SSHRelayMaxPerUser int
	// SSHRelayRateBPS bounds one person's relay bytes per second, both ways,
	// across all their relays (0: 4 MiB/s; negative: unlimited).
	SSHRelayRateBPS int64

	// ChatRelayMaxPerLogin bounds one login's concurrent chat relays (0: 8;
	// claude-fleet#3644).
	ChatRelayMaxPerLogin int
	// ChatRelayRateBPS bounds one login's chat relay bytes per second, both
	// ways, across all of them (0: 1 MiB/s; negative: unlimited).
	ChatRelayRateBPS int64
	// ChatMaxPerPerson bounds one person's /v1/chat requests in flight (0: 4;
	// negative: unlimited; claude-fleet#3645).
	ChatMaxPerPerson int
	// ChatPerMinute bounds how many chat relays one person opens a minute
	// (0: 60; negative: unlimited).
	ChatPerMinute int
	// ChatFrameOrigins are the origins the console may frame: a page the
	// person's agent published, previewed in its chat card (task T773 ④).
	ChatFrameOrigins []string
	// ChatRelayKeepSecs keeps a person's chat relay open this long idle, for
	// the next request to reuse (task V9DJ B; 0: one relay per request).
	ChatRelayKeepSecs int
	// LinkSampleSecs is how often the hub pings each node link for its record
	// (task PNWW; 0: a minute, negative: never).
	LinkSampleSecs int
	// ChatLinkWaitSecs: a chat request whose home is reconnecting waits this
	// long for its link (task PNWW; 0: chatLinkWaitDefault, negative: never).
	ChatLinkWaitSecs int
	chatPool         chatRelayPool
	// ChatGeoDB is an ip2region xdb (IPv4) the entry reads a chat request's
	// city from, for the person's conversation (claude-fleet#4034;
	// CCQUOTA_FLEET_CHAT_GEO_DB). "" ⇒ the address goes without a city.
	ChatGeoDB   string
	chatGeoOnce sync.Once
	chatGeoDB   *geoDB

	// relays holds the relays in flight.
	sshRelays sshRelayTable
	// chatRelays holds the chat relays in flight, admitted per login.
	chatRelays        sshRelayTable
	PreviewDomain     string
	PreviewHubAliases []string
	previewRelays     sshRelayTable
	// chatGate holds each person's /v1/chat bounds (claude-fleet#3645).
	chatGate chatGate

	// TermMaxPerPerson / TermPerMinute bound one person's browser terminals
	// at once and opened a minute (0: 2 / 20); TermRelayMaxPerLogin and
	// TermRelayRateBPS one login's (0: 8, 1 MiB/s) — claude-fleet#3838.
	TermMaxPerPerson     int
	TermPerMinute        int
	TermRelayMaxPerLogin int
	TermRelayRateBPS     int64
	// termGate / termRelays: the terminals' bounds and the relays in flight.
	termGate   chatGate
	termRelays sshRelayTable
	// trialConvoIO takes a trial's conversation out of its login and puts it
	// into the next (claude-fleet#4060); nil = through the person's own chat
	// relay. Tests put a stand-in here.
	trialConvoIO trialConvoIO
	// trialStopHook stops one ended trial's session in a test (nil = the
	// operator's worker_stop, claude-fleet WACK C8).
	trialStopHook func(ctx context.Context, workerID string) error
	// trialSlots holds which trials are being released now, and when the kept
	// conversations were last purged (claude-fleet#4060).
	trialSlotSt trialSlotState
	// livePageSweep bounds the 活页 key sweep to once a minute (task XA4R).
	livePageSweep livePageSweepState
	// svcLogs are the service logs being followed (claude-fleet#2797): one
	// node stream per service, however many viewers.
	svcLogs svcLogHub
	// clientLeases is each person's one connected client (claude-fleet#1715).
	clientLeases clientLeaseTable

	// fleetScopeHook replaces fleetScope in tests (claude-fleet#1409).
	fleetScopeHook func(*http.Request) (func(hostname, osUser string) bool, error)
	// nodesRowsHook runs in tests between the roster's row read and the
	// in-memory parts read after it (claude-fleet#3396): where a beat that
	// lands mid-read tears the snapshot.
	nodesRowsHook func()
	// certLoginsHook replaces the logins issueCert signs for, in tests that
	// split signing from checking on purpose (claude-fleet#2456).
	certLoginsHook func(pid string, logins []string) []string
	// Vault is the credential vault (claude-fleet#1415): long-lived Claude /
	// Codex credentials sealed under CCQUOTA_FLEET_CRED_KEY, leased to nodes
	// as short-lived tokens. nil (no key configured) leaves every credential
	// route answering 503 and the rest of the fleet module unaffected.
	Vault *credgate.Vault
	// HubQuota is the hub reading every pool subscription's quota itself
	// through the Singapore relay (claude-fleet#2169,
	// CCQUOTA_FLEET_HUB_QUOTA=relay). Nil: the hub reads none, signs no
	// quota pass and the subscriptions page shows the nodes' readings —
	// exactly as before.
	HubQuota *HubQuota
	// CredRemote is the credential gateway core running on its own
	// (CCQUOTA_FLEET_CREDGATE_URL, CRED-GATEWAY.md §5): cred() is it. Nil:
	// the embedded core, exactly as before.
	CredRemote *credgate.Remote
	// HubSeal is the hub's own sealing key with the core on its own
	// (CCQUOTA_FLEET_HUB_SEAL_KEY, CRED-GATEWAY.md §7 ④): the chat mirror,
	// a LivePage key, a trial's conversation. Read only when CredRemote is
	// set — embedded the hub seals with the vault's key, as before
	// (hubSeal, cred_core.go). Nil there: those features are off.
	HubSeal     hubseal.Sealer
	credPushed  credPushState
	credEnsured credEnsureState
	credForgets credForgetState // ForgetPass calls the remote core missed (cred_forget.go)
	credHolds   credHoldState   // the holds this replica asserted at a remote core (M1)
	svcTurn     atomic.Uint64   // where svcDispatch starts (remote only, R5)
	credAcks    credAckFlight
	// CredRefusedWindow is how long a shared document the remote core
	// refuses may stay refused before the calls judged by it fail closed
	// (CCQUOTA_FLEET_CREDGATE_REFUSED_WINDOW, CRED-GATEWAY.md §5.8 M1); 0 is
	// credRefusedWindowDefault. Read only with CredRemote set.
	CredRefusedWindow time.Duration
	runnerReturns     runnerReturnBook
	// SessionCredKey signs session passes for untrusted machines
	// (claude-fleet#1969, CCQUOTA_FLEET_SESSION_CRED_KEY[_FILE]); it never
	// leaves the hub. Nil: /v1/fleet/session-cred answers 503.
	SessionCredKey []byte
	// SessionCredKeyPrev is the key a rotation retires
	// (CCQUOTA_FLEET_SESSION_CRED_KEY_PREV[_FILE], claude-fleet#4138): it
	// only verifies — a pass it signed renews under SessionCredKey. Nil: one key.
	SessionCredKeyPrev []byte
	// SessionCredVerifyToken lets the cluster credential proxy and the relay
	// call POST /v1/fleet/session-cred/verify
	// (CCQUOTA_FLEET_SESSION_CRED_VERIFY_TOKEN[_FILE]); empty = the operator only.
	SessionCredVerifyToken string
	// RevocationsToken admits the Singapore relay's sidecar to the
	// revocation list (claude-fleet#3560,
	// CCQUOTA_FLEET_REVOCATIONS_TOKEN[_FILE]); empty = the list is off.
	RevocationsToken string
	// RelaySignKey signs frl2 relay passes (claude-fleet#3561,
	// CCQUOTA_FLEET_RELAY_SIGN_KEY[_FILE], an Ed25519 seed); its public half
	// rides the revocation list. Nil: relay credentials are frl1, as before.
	RelaySignKey ed25519.PrivateKey
	// RelaySignPubPrev is the public half of the seed a rotation retires
	// (CCQUOTA_FLEET_RELAY_SIGN_KEY_PREV[_FILE], claude-fleet#4138): frl2 /
	// fcp-h2 it signed still verify, and it rides the list as relay_pub_prev.
	RelaySignPubPrev ed25519.PublicKey
	// CredProxyToken admits the cluster credential proxy (`ccquota
	// credproxy`, claude-fleet#1973) to POST /v1/fleet/credproxy/resolve
	// (CCQUOTA_FLEET_CREDPROXY_TOKEN[_FILE]); empty = the route answers 503.
	CredProxyToken string
	// sessCred is the core's cache of verified passes (≤ 30 s), kept here so
	// it outlives one s.cred() call.
	sessCred credgate.PassCache
	// leaseNow replaces the lease clock in tests (claude-fleet#1422).
	leaseNow func() time.Time
	// budgetNow replaces the per-person budget clock in tests (claude-fleet#1977).
	budgetNow func() time.Time
	// IssueMeta names a task's title and its batch (the issue's parent) on
	// 我的用量 (claude-fleet#3227); nil = numbers only, no title, no batch.
	IssueMeta IssueMetaSource

	// NodeLostAfter is how long a node may be silent before the hub records a
	// node_lost alert (FLEET_NODE_LOST_ALERT_SECS, claude-fleet#1630); zero =
	// the 120 s default.
	NodeLostAfter time.Duration
	// PodLostAfter is the same for a machine that is a hub-made cluster pod
	// (FLEET_POD_LOST_ALERT_SECS, claude-fleet#5799); zero = the 10 min
	// default.
	PodLostAfter time.Duration
	// BoxDiskPath is a path on the box's root filesystem
	// (CCQUOTA_BOX_DISK_PATH): box_disk_high / box_disk_full read it. "" = off.
	BoxDiskPath string
	// UsageSilentAfter is how long a login may have a session working with no
	// usage reaching the hub before usage_silent is raised (claude-fleet#3204;
	// FLEET_USAGE_SILENT_ALERT_SECS, 30 min). Negative turns it off; zero is
	// the default.
	UsageSilentAfter time.Duration
	// PoolUsageSilentAfter is how long a person's passes may keep resolving
	// at the credential proxy with no pool_usage row before
	// pool_usage_silent is raised (claude-fleet#3233;
	// FLEET_POOL_USAGE_SILENT_ALERT_SECS, 30 min). Negative turns it off;
	// zero is the default.
	PoolUsageSilentAfter time.Duration
	// NotifyCmd is the hub's FLEET_NOTIFY_CMD (claude-fleet#4007): a notifier
	// run as `<cmd> "<message>"` — the node's convention — when svc_degraded
	// is raised; empty = the alert is only logged and recorded. Notify, when
	// set, replaces it (tests).
	NotifyCmd       string
	Notify          func(msg string)
	usageSilent     usageSilentWatch
	poolUsageSilent poolUsageSilentWatch

	// SSHCA signs people's connection certificates (claude-fleet#1412),
	// loaded from CCQUOTA_FLEET_SSH_CA_KEY — a file from its own k8s Secret,
	// never the database. Nil: no certificates, and no node is asked to trust
	// a CA.
	SSHCA *sshca.CA
	// SSHHostCA signs home machines' entry host keys (claude-fleet T743),
	// loaded from CCQUOTA_FLEET_SSH_HOST_CA_KEY — its own key and Secret, never
	// derived from SSHCA. Nil: no host certificates, no HostCA handed out.
	SSHHostCA *sshca.CA

	// FleetRoutes is the machines people connect to and the ways in
	// (CCQUOTA_FLEET_ROUTES), for the 连接 page and the ssh config snippet.
	FleetRoutes []FleetMachine

	// FleetPublicURL is the hub's address as people know it
	// (CCQUOTA_FLEET_PUBLIC_URL); empty means "as this request reached us".
	FleetPublicURL string
	// MCPPublicURL is the address the Tokenman connector is listed under
	// (CCQUOTA_MCP_PUBLIC_URL, e.g. https://tokenman.io): on that host /mcp and
	// its OAuth metadata name it as resource and issuer, while the browser's
	// sign-in and consent stay on FleetPublicURL, where people's sign-in works.
	// Empty = everything on the request's own address, as before.
	MCPPublicURL string
	// FleetDistDir holds the agent binaries a joining machine downloads,
	// named ccquota-<os>-<arch> (CCQUOTA_FLEET_DIST_DIR, claude-fleet#1418).
	// Empty: the hub serves none and the join script falls back to a local
	// binary or `go install`.
	FleetDistDir string
	// FleetJoinScriptURL is where the join command fetches the script
	// (CCQUOTA_FLEET_JOIN_SCRIPT_URL); empty means <hub>JoinScriptPath.
	FleetJoinScriptURL string
	// Stable is where the client comes from (claude-fleet#1805): GitHub's
	// refs/tags/stable, reported by /version and proxied at
	// /install/stable/<sha>/ (CCQUOTA_FLEET_STABLE_REPO; "off" = nil). Nil:
	// the image's packed client, as before.
	Stable *StableSource
	// Releases keeps a signed node release per stable and serves it at
	// /v1/fleet/release/ (claude-fleet#2335; CCQUOTA_FLEET_RELEASE_KEY +
	// CCQUOTA_FLEET_RELEASE_DIR). Nil: those routes 404.
	Releases *ReleaseStore
	// accountKey signs the admin seat's account tickets (claude-fleet#3557;
	// CCQUOTA_FLEET_ACCOUNT_KEY, SetAccountKey). Nil: no ticket, no seat.
	accountKey ed25519.PrivateKey
	// joinClock replaces the join-code clock in tests.
	joinClock func() time.Time

	// EntryDNS writes every person's address record (claude-fleet#3073);
	// nil when the hub has no DNS token (CCQUOTA_DNS_*) — no call at all.
	EntryDNS *EntryDNS

	// Elector says which replica runs each background loop when two hubs
	// share one Postgres database (claude-fleet#2123). nil — every hub on
	// SQLite — leads everything, exactly as before.
	Elector *leader.Elector

	// SvcRunner starts the environment a service run executes in
	// (claude-fleet#4004, C3 fills it); nil dispatches nothing — runs queue
	// and expire. SvcHTTP sends their callbacks (nil: a 10 s client).
	SvcRunner SvcRunner
	SvcHTTP   *http.Client

	// nodes holds the open node control channels.
	nodes nodeConns
	// Replica is this process as one of several hub replicas
	// (claude-fleet#2124): a call for a node whose link another replica
	// holds is handed to it. Nil — a single hub — forwards nothing.
	Replica *Replica
	// forwarded counts the calls handed to another replica.
	forwarded atomic.Int64
	// replicaLife is when this replica started — its place in the state
	// holder order (claude-fleet#2190); stateForwarded counts the requests
	// handed to the holder, liveFanned the live reports handed to the others,
	// credsFanned the credential pushes handed to the others.
	replicaLife replicaLife
	// drain is closed when this replica starts going away (RMVE): open
	// terminals are told to come back elsewhere
	drain drainState
	// links is every node websocket this replica holds (task PNWW): a
	// draining replica closes them with 1012 and waits for their sessions to
	// end, so the cleanup runs and the agents dial a replica still up.
	links linkSet
	// LinkDrainSpread spreads those closes (0: linkDrainSpreadDefault).
	LinkDrainSpread time.Duration
	// replicaDown is the replicas that refused a connection just now (RMVE)
	replicaDown    sync.Map
	stateForwarded atomic.Int64
	liveFanned     atomic.Int64
	credsFanned    atomic.Int64
	// recent is the starts just sent to each node that its heartbeat may not
	// show yet (claude-fleet#2077); judge counts them as running.
	recent recentTable
	// limits is the accounts the cluster proxy saw a quota 429 on
	// (claude-fleet#2115); the session pick puts them last.
	limits credgate.LimitMemo

	// devices holds `fleet login` device-code logins in progress.
	devices deviceLogins

	// probe is /readyz's last verdict and the deploy probe's last write
	// (claude-fleet#2125).
	probe deployProbe

	// sshCAStatus is each admin node's last answer to the CA install.
	sshCAMu     sync.Mutex
	sshCAStatus map[string]string

	// accountsMu serialises account dispatch, so one queued op is never sent
	// twice by two triggers racing. accountAsked (under it) is when each
	// unknown op was last asked again (claude-fleet#2918).
	accountsMu   sync.Mutex
	accountAsked map[string]time.Time

	// spareMu / spareScanAt pace the spare-login refill (claude-fleet#2263):
	// one scan per spareScanEvery, whichever beat comes first.
	spareMu     sync.Mutex
	spareScanAt time.Time
	// spareCut* count the hub's own retries of a spare an agent restart cut
	// off (claude-fleet NKTP), by principal: at most spareCutOffTries.
	spareCutMu    sync.Mutex
	spareCutTries map[string]int
	// spareAlert* pace the spare alerts (claude-fleet#3509): when the last
	// pass ran, and since when each place has held no ready spare.
	spareAlertMu    sync.Mutex
	spareAlertAt    time.Time
	spareEmptySince map[string]time.Time
	// svcAlert* pace svc_degraded (claude-fleet#4007): when the last pass
	// ran, and which principals were degraded on it (a raise needs two).
	svcAlertMu   sync.Mutex
	svcAlertAt   time.Time
	svcAlertSeen map[string]bool

	// placeHolds is each machine that just said it cannot take a new
	// session (claude-fleet T672, fleet_place.go).
	placeHolds placeHoldBook

	// relayLocks serialises relay dispatch per target endpoint
	// (claude-fleet#1421), so two heartbeat triggers never push one relay
	// twice in the same instant.
	relayLocks sync.Map // endpoint ID → *sync.Mutex
	// podClusters is podCluster's cache: pod → podClusterEntry (task J7BN).
	podClusters sync.Map
	// entryReachAt is machine → the time of its last entry reach check
	// (claude-fleet#3072).
	entryReachAt sync.Map
	// entryReachSeen is machine → entryReachSeen: its last report, checked
	// or not — the keys page's 「正在打开」 (claude-fleet#3199).
	entryReachSeen sync.Map

	// nodeSigSeen remembers a signed request's answer for that request's life
	// (claude-fleet#3710): a nonce is spent once, and one handler may ask
	// nodeAuth twice (an identity tried, then another).
	nodeSigSeen sync.Map // *http.Request → nodeAuthAnswer

	// relayExpiredAt is when pending relays were last expired (UnixNano).
	relayExpiredAt atomic.Int64

	// githubDownAt is when GitHub was last unreachable from a sign-in
	// (UnixNano, 0 = answering): /signin says so beside its button
	// (github_down.go, claude-fleet#4849).
	githubDownAt atomic.Int64

	// httpStats counts this replica's requests and 5xx per minute, for the
	// post-release watch (fleet_release_canary.go, claude-fleet#4915).
	httpStats httpStats
	// callerNet counts who calls the agent door by kind of network
	// (caller_net.go): this replica's counts, flushed to the store each minute.
	callerNet callerNetCounts
	// FrontDoorIPs are a front door's own addresses (an accelerator that
	// ends TLS and forwards over HTTP, CCQUOTA_FRONT_DOOR_IPS): never taken as
	// a caller when reading X-Forwarded-For.
	FrontDoorIPs []netip.Prefix
	publicHealth publicHealthCache
	vantages     vantageCache
	// healthUnrecorded alerts on failed probes the database would not record
	// (health.go): the database-down case the stored count cannot see.
	healthUnrecorded healthUnrecorded
	// healthFlap alerts on scattered failed probes: N in an hour, none three in
	// a row (health.go, #5798).
	healthFlap healthFlap
	// reachCanary bounds the relay canary's open echoes (task FQAR).
	reachCanary reachCanaryGate
	// logQuiet keeps a repeating line to once a window per signature (T906).
	logQuiet logQuiet
	// underivedEPs: endpoints this replica raised fleet_underived for (T906).
	underivedMu  sync.Mutex
	underivedEPs map[string]bool

	// identCache / enrollCache: node identity answers by endpoint (task
	// MPCX, node_identity.go) — keyed on store.IdentityGen, identTTL old at
	// most.
	identCache, enrollCache sync.Map
	identCount, enrollCount atomic.Int64
	// The node-pass road's budgets and used signatures (task MPCX,
	// fleet_login_node.go).
	loginNodeInit sync.Once
	loginNodeLim  *loginNodeLimits
	loginNodeMu   sync.Mutex
	loginNodeSeen map[string]time.Time
	// machineHeld: endpoint → its roster note while its machine id is
	// another node's (store.ErrMachineHeld).
	machineHeld sync.Map
}

// Handler builds the router.
func (s *Server) Handler() http.Handler {
	return s.forwardedTrust(s.portal(s.logRequests(s.previewHosts(s.cookieWriteGuard(s.publicHealthRoutes(s.viewAsGuard(s.readOnlyGate(s.appMount(s.taskProfileGate(s.credPushGate(s.routes())))))))))))
}

// readOnlyRetryAfter is the Retry-After a write gets while the hub is
// read-only: the runbook's write stop is under a minute, so a client that
// waits this long and retries lands on the moved database or one more 503.
const readOnlyRetryAfter = 15

// readOnlyGate answers every write request 503 + Retry-After while the hub is
// read-only. A write is any method but GET / HEAD / OPTIONS — a WebSocket
// upgrade is a GET and stays up — except /mcp, whose POSTs are JSON-RPC reads
// (a tool that writes fails at the read-only store instead). Off, it is not in
// the chain at all.
func (s *Server) readOnlyGate(next http.Handler) http.Handler {
	if !s.ReadOnly {
		return next
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Method == http.MethodGet, r.Method == http.MethodHead, r.Method == http.MethodOptions,
			r.URL.Path == "/mcp":
			next.ServeHTTP(w, r)
			return
		}
		w.Header().Set("Retry-After", strconv.Itoa(readOnlyRetryAfter))
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"error":       "read_only",
			"message":     "the hub is read-only while its database is moved; retry shortly",
			"retry_after": readOnlyRetryAfter,
		})
	})
}

// routes mounts every route; roles.go's routeAccess names each one
// (claude-fleet#1985).
func (s *Server) routes() *routeMux {
	mux := &routeMux{ServeMux: http.NewServeMux()}

	// Every snapshot that leaves the hub carries the counter and each
	// session's os_user, including the ones broadcast from inside Live.
	// Enrich holds one hook, so the two are chained rather than one silently
	// replacing the other.
	if s.LiveStore != nil {
		s.LiveStore.Enrich(func(snap *Snapshot) {
			s.attachCounter(snap)
			s.attachOSUsers(snap)
		})
	}

	// Ingest authenticates per endpoint, so it is deliberately outside the
	// viewer-token gate.
	mux.HandleFunc("/v1/ingest", s.handleIngest)
	// Live reports authenticate per endpoint, like ingest.
	mux.HandleFunc("/v1/live/report", s.handleLiveReport)
	if s.Replica != nil {
		// A report another replica received (claude-fleet#2190).
		mux.HandleFunc(LiveFanoutPath, s.handleLiveFanout)
		// A credential push another replica made (fleet_creds_push.go).
		mux.HandleFunc(CredsFanoutPath, s.handleCredsFanout)
	}
	mux.HandleFunc("/v1/collectors/quota-lease", s.handleQuotaLease)
	// The way out (claude-fleet#1467): POST clears the cookies this hub
	// minted, GET is the signed-out page. Outside the gate on purpose -- a
	// signed-out browser must be able to reach it.
	mux.HandleFunc("/logout", s.handleLogout)
	// Sign in with GitHub (claude-fleet#1984): the page, the hop to GitHub
	// and the way back. Outside the gate, mounted unconditionally and 404
	// when not configured, so whether the route exists never leaks whether
	// the feature is on.
	mux.HandleFunc("/signin", s.handleSignin)
	mux.HandleFunc("/auth/github/start", s.handleGitHubStart)
	mux.HandleFunc("/auth/github/callback", s.handleGitHubCallback)
	// The ways in that need no GitHub (claude-fleet#3604): each 404s when off.
	mux.HandleFunc("/auth/wechat/start", s.handleWeChatStart)
	mux.HandleFunc("/auth/wechat/callback", s.handleWeChatCallback)
	mux.HandleFunc("/auth/wechat/bind", s.handleWeChatBind)
	mux.HandleFunc(wxRelayCBPath, s.handleWxRelayCB)
	// Follow the service account to sign in (claude-fleet#4054): 404 when off.
	mux.HandleFunc(wxQRPath, s.handleWxQR)
	mux.HandleFunc(wxPollPath, s.handleWxPoll)
	// A 试用二维码's scan, handed over by workbench (claude-fleet MRGB).
	mux.HandleFunc(WxTrialScanPath, s.handleWxTrialScan)
	// The 企微客服 panel's 「客户档案」 read: 404 unless KF_PROFILE_TOKEN is set.
	mux.HandleFunc(KfProfilePath, s.handleKfProfile)
	mux.HandleFunc("/auth/email/start", s.handleEmailStart)
	mux.HandleFunc("/auth/email/link", s.handleEmailLink)
	mux.HandleFunc("/auth/email/code", s.handleEmailCode)
	mux.HandleFunc(ReviewLoginPath, s.handleReviewLogin)
	// A read-only console ticket's link (task T844): 404 when off.
	mux.HandleFunc(ConsoleTicketPath, s.handleConsoleTicket)
	// 申请 (claude-fleet#4051): a person the list does not name asks to be
	// let in; 404 when no way in is configured.
	mux.HandleFunc(ApplyPath, s.handleApply)
	mux.HandleFunc(applySubscribePath, s.handleApplySubscribe)
	mux.HandleFunc(applySubscribeJSPath, s.handleApplySubscribeJS)
	// The front page asks who the applicant inside WeChat is (T794).
	mux.HandleFunc(ApplicantPath, s.handleApplicant)
	mux.HandleFunc(ApplyEditPath, s.handleApplyEdit)
	mux.HandleFunc(ApplyWithdrawPath, s.handleApplyWithdraw)
	// Who may sign in with GitHub (claude-fleet#1986): the admin's, with or
	// without the fleet module.
	mux.Handle("/v1/fleet/users", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetUsers))))
	mux.Handle("/v1/fleet/users/sessions", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetUserSessions))))
	// Invites (claude-fleet#2261): an admin mints one; the newcomer's
	// install command fetches /i/<code>, public — the code is the credential.
	mux.Handle("/v1/fleet/invites", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetInvites))))
	mux.HandleFunc(InvitePath, s.handleInviteInstall)

	if s.Fleet {
		// The control channel authenticates per endpoint, like ingest.
		mux.HandleFunc(control.Path, s.handleNodeConnect)
		if s.Replica != nil {
			// A node call another replica hands over (claude-fleet#2124);
			// in-cluster, behind the replicas' shared token.
			mux.HandleFunc(NodeRoutePath, s.handleNodeRoute)
			// The client leases' read for another replica (claude-fleet#2190).
			mux.HandleFunc(StateLeasePath, s.handleStateLease)
		}
		// Issue leases (claude-fleet#1422) authenticate the same way.
		mux.HandleFunc("/v1/node/lease", s.handleNodeLease)
		// Placement for a node's own spawn (claude-fleet#1425), the same way.
		mux.HandleFunc("/v1/node/place", s.handleNodePlace)
		// Moving a session between machines (claude-fleet#1426), the same way.
		mux.HandleFunc("/v1/node/move", s.handleNodeMove)
		mux.HandleFunc("/v1/node/move/bundle", s.handleNodeMoveBundle)
		mux.HandleFunc("/v1/node/move/bundle/", s.handleNodeMoveBundle)
		// A person's home base, one git bundle (claude-fleet#5715), the same way.
		mux.HandleFunc("/v1/node/home-base", s.handleNodeHomeBase)
		// A writing area's attachments, for the start's node (claude-fleet#2393).
		mux.HandleFunc("/v1/node/attachment/", s.handleNodeAttachment)
		// Adding a machine in one command (claude-fleet#1418): join trades a
		// one-time code for an enrollment token; dist and self authenticate
		// with that token.
		mux.HandleFunc("/v1/node/join", s.handleNodeJoin)
		mux.HandleFunc("/v1/node/dist/", s.handleNodeDist)
		mux.HandleFunc("/v1/node/self", s.handleNodeSelf)
		// the start models this login's person may choose (task J7BN)
		mux.HandleFunc(NodeModelsPath, s.handleNodeModels)
		mux.HandleFunc(nodeCapacityPath, s.handleNodeCapacity)
		// The public gate (claude-fleet#3574): the hub's own items for a
		// machine's doctor; the operator reads every item and machine.
		mux.HandleFunc("/v1/node/gate", s.handleNodeGate)
		mux.Handle("/v1/fleet/gate", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetGate))))
		mux.Handle("/v1/fleet/join-codes", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetJoinCodes))))
		// A managed machine (claude-fleet#2214): trusted join codes and each
		// machine's desired state are the operator's; the node reads its own.
		// The exact /v1/fleet/nodes/revoke and /retire routes still win.
		mux.Handle(FleetNodesPrefix, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetNodes))))
		// Every machine's test runner (claude-fleet#3144): the machine links'
		// word, an admin's (the train's macOS job holds the viewer token).
		mux.Handle(CIRunnersPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleCIRunners))))
		mux.HandleFunc("/v1/node/desired", s.handleNodeDesired)
		// 维护中 (claude-fleet#1427): a machine flags itself before a planned
		// outage, with its own token; the operator flags any machine through
		// /v1/fleet/settings.
		mux.HandleFunc("/v1/node/maintenance", s.handleNodeMaintenance)
		// A person's task authority (claude-fleet#4896): a node's token or a
		// person's sign-in, each scoped to its own by the handler.
		mux.HandleFunc(FleetAuthorityPath, s.handleFleetAuthority)
		mux.HandleFunc(FleetAuthorityPath+"/", s.handleFleetAuthority)
		// The direct door (claude-fleet#3068): a home machine reads its list
		// and sends its record with the machine's token.
		mux.HandleFunc(control.EntryKeysNodePath, s.handleNodeEntryKeys)
		mux.HandleFunc(control.EntryAuditNodePath, s.handleNodeEntryAudit)
		// A machine's trial guard (claude-fleet WACK C4): its trial logins and
		// limits, and the alert it raises when one runs away or mines.
		mux.HandleFunc(TrialLimitsNodePath, s.handleNodeTrialLimits)
		mux.HandleFunc(TrialAlertNodePath, s.handleNodeTrialAlert)
		// …and says how the outside could reach its entry port (claude-fleet#3072).
		mux.HandleFunc(control.EntryReachNodePath, s.handleNodeEntryReach)
		// …and the cluster's one door reads its table (claude-fleet#3549).
		mux.HandleFunc(control.EntryRoutesNodePath, s.handleNodeEntryRoutes)
		// …and the trial logins' way out (WACK C3): mode + logins, machine token.
		mux.HandleFunc(control.TrialEgressNodePath, s.handleNodeTrialEgress)
		// …and a trial person's 活页 key, asked by its credential proxy (task XA4R).
		mux.HandleFunc(LivePageTokenNodePath, s.handleNodeLivePageToken)
		// one address, routed by username (A5SQ): the door's own token — its
		// stream to a person's home (a websocket) and that hop's certificate
		mux.HandleFunc(control.DoorHomePath, s.handleDoorHome)
		mux.HandleFunc(control.DoorSessionPath, s.handleDoorSession)
		// Machine-to-machine access (claude-fleet#1626): a node asks, with its
		// own token, for a five-minute certificate to one other machine of
		// the same owner; the operator reads every issuance.
		mux.HandleFunc("/v1/node/peer-cert", s.handleNodePeerCert)
		// A read-only console ticket (task T844): a session of the person's
		// own login asks, as itself, for a one-time link into /app.
		mux.HandleFunc(ConsoleTicketNodePath, s.handleNodeConsoleTicket)
		// The admin role account's own token (claude-fleet#3724): the
		// machine asks for _fleetadmin on itself, once per install.
		mux.HandleFunc(AdminTokenNodePath, s.handleNodeAdminToken)
		// A trusted machine's own login's token (a hub switch): the login's
		// device road cannot serve a hub that never saw it.
		mux.HandleFunc(LoginTokenNodePath, s.handleNodeLoginToken)
		mux.HandleFunc(RetirePreviousNodePath, s.handleNodeRetirePrevious)
		// A node's own signing key (claude-fleet#3699): registered once, then
		// its requests are signed instead of showing its token.
		mux.HandleFunc(NodeKeyPath, s.handleNodeKey)
		// …and the same person's other logins with every way in, for the
		// standing connections (claude-fleet#3482).
		mux.HandleFunc("/v1/node/peers", s.handleNodePeers)
		// Where the owner is (claude-fleet#1716): the client they are
		// connected through right now, read by a node with its own token.
		mux.Handle("/v1/node/client", s.stateRouteFunc(s.handleNodeClient))
		// Open it on the owner's device (claude-fleet#1717): a node sends
		// an action to that client; the client polls for its lease's.
		mux.Handle("/v1/node/client/actions", s.stateRouteFunc(s.handleNodeClientActions))
		// A worker's evidence and history, uploaded by the machine that
		// reaped it and read back by its owner's others (claude-fleet#1609).
		mux.HandleFunc("/v1/node/worker-records", s.handleNodeWorkerRecords)
		mux.HandleFunc("/v1/node/progress", s.handleNodeProgress)
		// The task record's node road (claude-fleet#3330): a coordinator's
		// record, a question or a park on one, an EPIC member's.
		mux.HandleFunc(NodeSchedulesPath, s.handleNodeSchedules)
		mux.HandleFunc(NodeSchedulesPath+"/", s.handleNodeSchedules)
		mux.Handle(SchedulesPath, s.viewerOnly(http.HandlerFunc(s.handleSchedules)))
		mux.HandleFunc(NodeTasksPath, s.handleNodeTasks)
		mux.HandleFunc(NodeTasksPath+"/", s.handleNodeTasks)
		// The hub's mirror of every window's ID (EPIC T497 C2).
		mux.HandleFunc(NodeIDsPath, s.handleNodeIDs)
		mux.HandleFunc(NodeIDsPath+"/", s.handleNodeIDs)
		mux.HandleFunc(NodeWorkerRoutePath, s.handleNodeWorkerRoute)
		mux.HandleFunc(NodeNativeHandoffPath, s.handleNodeNativeHandoff)
		// A throwaway Job for a session in a person's pod (claude-fleet#3552).
		mux.HandleFunc(NodeJobsPath, s.handleNodeJobs)
		mux.HandleFunc(NodeJobsPath+"/", s.handleNodeJobs)
		// A service run's Job (claude-fleet#4005): with its own one-time key,
		// its run's spec once and its result once — never a node token.
		mux.HandleFunc(NodeSvcRunsPath+"/", s.handleNodeSvcRuns)
		mux.Handle("/v1/fleet/peer-certs", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetPeerCerts))))
		mux.Handle("/v1/nodes", s.viewerOnly(http.HandlerFunc(s.handleNodes)))
		// One machine's page (claude-fleet#2796): its five blocks, the same cut.
		mux.Handle(NodeDetailPrefix, s.viewerOnly(http.HandlerFunc(s.handleNodeDetail)))
		// 任务's reads (claude-fleet#3325): the viewer's task records, T<n>.
		mux.Handle("/v1/fleet/history-hide", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleHistoryHide))))
		mux.Handle(FleetTasksPath, s.viewerOnly(http.HandlerFunc(s.handleFleetTasks)))
		mux.Handle(FleetTasksPath+"/", s.viewerOnly(http.HandlerFunc(s.handleFleetTasks)))
		mux.Handle("/v1/fleet/me", s.viewerOnly(http.HandlerFunc(s.handleFleetMe)))
		mux.Handle("/v1/fleet/accounts", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetAccounts))))
		// Per-person node caps (claude-fleet#1410), the operator's.
		mux.Handle("/v1/fleet/settings", s.viewerOnly(s.adminOnly(s.credGateAuthed(http.HandlerFunc(s.handleFleetSettings)))))
		mux.Handle(NativeSetupPath, s.viewerOr(s.adminOnly(s.credGateAuthed(http.HandlerFunc(s.handleNativeSetup))), rememberNativeReturn))
		// The team configuration layer (claude-fleet#1726): read by every
		// door — a node's token and a client's certificate included — so it
		// authenticates itself; a PUT is the operator's alone.
		mux.HandleFunc(control.TeamBundlePath, s.handleFleetTeamBundle)
		// Each person's own layer (claude-fleet#1856): the same doors, each
		// reading and writing its own; the operator reads and restores.
		mux.HandleFunc(control.PersonBundlePath, s.handleFleetPersonBundle)
		// Each person's keys, address name and home for the direct door
		// (claude-fleet#3068): authenticated by the handler, off by default.
		mux.HandleFunc(control.EntryKeysPath, s.handleEntryKeys)
		mux.HandleFunc(control.EntryKeysPath+"/", s.handleEntryKeys)
		mux.HandleFunc(control.EntryNamePath, s.handleEntryName)
		mux.HandleFunc(control.EntryHomePath, s.handleEntryHome)
		// The web chat (claude-fleet#3645): a signed-in person's own
		// conversation, relayed to their home login's service.
		mux.Handle(ChatPathPrefix, s.viewerOnly(http.HandlerFunc(s.handleChat)))
		// The browser terminal (claude-fleet#3838): a signed-in person's own,
		// on their home login.
		mux.Handle(TermConnectPath, s.viewerOnly(http.HandlerFunc(s.handleTermConnect)))
		mux.Handle(AttachmentPath, s.viewerOnly(http.HandlerFunc(s.handleAttachment)))
		mux.Handle(TermHomePath, s.viewerOnly(http.HandlerFunc(s.handleTermHome)))
		mux.Handle(TermClientPath, s.stateRouteFunc(s.handleFleetClient))
		mux.Handle(TermClientPath+"/actions", s.stateRouteFunc(s.handleFleetClientActions))
		// The 60-second trial (claude-fleet#3590): each 404s while fleet.trial is off.
		mux.HandleFunc(TryStartPath, s.handleTryStart)
		mux.Handle(TryClaimPath, s.viewerOnly(http.HandlerFunc(s.handleTryClaim)))
		mux.Handle(TryStatePath, s.viewerOnly(http.HandlerFunc(s.handleTryState)))
		mux.Handle(TryTimingPath, s.viewerOnly(http.HandlerFunc(s.handleTryTiming)))
		mux.Handle(TryBeatPath, s.viewerOnly(http.HandlerFunc(s.handleTryBeat)))
		mux.Handle(TryPausePath, s.viewerOnly(http.HandlerFunc(s.handleTryPause)))
		mux.Handle(TryStatsPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleTryStats))))
		// A home link's latency and drops (task PNWW): the admin's read.
		mux.Handle(LinkStatsPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleLinkStats))))
		// A new web session's wait, press to first reply (task PNWW): the admin's read.
		mux.Handle(HealthPath, s.viewerOnly(http.HandlerFunc(s.handleHealth)))
		mux.Handle(ChatTimingStatsPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleChatTimingStats))))
		// 管理侧「申请」(claude-fleet#4052): a member gets the 404, as for a page.
		mux.Handle(AdminRequestsPath, s.viewerOnly(http.HandlerFunc(s.handleAdminRequests)))
		mux.Handle(adminRequestsPrefix, s.viewerOnly(http.HandlerFunc(s.handleAdminRequests)))
		// 管理侧「发通知」(claude-fleet#4063): the same 404 to a member.
		mux.Handle(AdminNoticesPath, s.viewerOnly(http.HandlerFunc(s.handleAdminNotices)))
		// 管理侧「试用二维码」(claude-fleet MRGB): the same 404 to a member.
		mux.Handle(AdminTrialCodesPath, s.viewerOnly(http.HandlerFunc(s.handleAdminTrialCodes)))
		mux.Handle(adminTrialCodesPrefix, s.viewerOnly(http.HandlerFunc(s.handleAdminTrialCodes)))
		// 紧急开关 (WACK C5): an admin's only, 403 to anyone else.
		mux.Handle(AdminEmergencyPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminEmergency))))
		// existing tasks' push mode (task result page P1): an admin's only.
		mux.Handle(AdminSchedulePushPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminSchedulePush))))
		// The Fleet Hub's read tools (claude-fleet#1409), the same ones
		// /mcp lists when the module is on.
		mux.Handle("/v1/fleet/", s.viewerOnly(http.HandlerFunc(s.handleFleet)))
		// An admin vouching for a start the hub cannot check (claude-fleet#4945).
		mux.Handle(OperationSettlePath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleOperationSettle))))
		// The app's push channel (claude-fleet#2794): nodes, sessions and
		// usage over one SSE connection, each cut like its own route.
		mux.Handle(FleetStreamPath, s.viewerOnly(http.HandlerFunc(s.handleFleetStream)))
		// 我的会话, the new console's (claude-fleet#3927): live and ended, the viewer's own.
		mux.Handle(FleetSessionListPath, s.viewerOnly(http.HandlerFunc(s.handleFleetSessionList)))
		mux.Handle(NativeHandoffPath, s.viewerOr(http.HandlerFunc(s.handleNativeHandoff), rememberNativeReturn))
		// The sidebar's session list (claude-fleet#1475): the same doors,
		// plus a connection certificate proven by a signed timestamp — so
		// it authenticates itself, outside the viewer gate, like the routes.
		mux.HandleFunc(control.SessionsPath, s.handleFleetSessions)
		// The status bar's machine + account summaries (claude-fleet#1502):
		// the shapes of /v1/nodes and /v1/limits?account=all, by the same
		// doors as the session list — a colleague's certificate included.
		mux.HandleFunc(control.SummaryPath, s.handleFleetSummary)
		// A client's connection events (claude-fleet T689): the client sends
		// them by its certificate; the doctor reads the 24-hour statistics.
		mux.HandleFunc(control.ClientEventsPath, s.handleFleetClientEvents)
		// What the views see of reaching their sessions and links (task FQAR):
		// hourly counts by the same doors; /v1/status publishes the aggregate.
		mux.HandleFunc(ReachStatsPath, s.handleReachStats)
		// A write by connection certificate (claude-fleet#1487): the other
		// machines' sidebars and the `fleet` shell act on their person's
		// workers with the one credential they hold, signed per write.
		mux.HandleFunc(control.WritePath, s.handleFleetWrite)
		// The client lease (claude-fleet#1715): one person, one connected
		// client — a certificate proven by a signed timestamp, like the
		// session list, so it authenticates itself outside the viewer gate.
		mux.Handle(control.ClientPath, s.stateRouteFunc(s.handleFleetClient))
		mux.Handle(ClientTestPath, s.stateRouteFunc(s.handleFleetClient)) // #1931
		mux.Handle(control.ClientPath+"/actions", s.stateRouteFunc(s.handleFleetClientActions))
		// Open a session from the client (claude-fleet#1777): the current
		// lease, proven by its action key, asks the hub to open it.
		mux.Handle(control.ClientPath+"/place", s.stateRouteFunc(s.handleFleetClientPlace))
		// Connection certificates (claude-fleet#1412). start/poll carry no
		// credential — they are what a person runs before having one, and
		// grant nothing until a signed-in person confirms the code.
		mux.Handle("/v1/fleet/connect", s.viewerOnly(http.HandlerFunc(s.handleFleetConnect)))
		// a person's pod asleep while nobody works there (claude-fleet#5794)
		mux.Handle(UserPodsWakePath, s.viewerOnly(http.HandlerFunc(s.handleUserPodsWake)))
		mux.Handle(UserPodsSleepPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleUserPodsSleep))))
		// people's pods onto a new release in waves (fleet_pod_channel.go)
		mux.Handle(PodChannelPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handlePodChannel))))
		mux.Handle("/v1/fleet/cert", s.viewerOnly(http.HandlerFunc(s.handleFleetCert)))
		mux.HandleFunc("/v1/fleet/ssh-ca.pub", s.handleSSHCAPub)
		mux.Handle("/v1/fleet/login/start", s.stateRouteFunc(s.handleDeviceStart))
		mux.Handle("/v1/fleet/login/poll", s.stateRouteFunc(s.handleDevicePoll))
		mux.Handle("/fleet/login", s.stateRoute(s.rememberLoginCode(s.viewerOnly(http.HandlerFunc(s.handleFleetLoginPage)))))
		// A sign-in refused while a `fleet login` waits (claude-fleet#2261):
		// a signed note, so the terminal hears why — public, like start/poll.
		mux.Handle(LoginRefusedPath, s.stateRouteFunc(s.handleLoginRefused))
		// Registered devices (claude-fleet#1470): a renewal is proven by the
		// device's own key, so it authenticates itself, outside the viewer
		// gate — like start/poll, it is what `fleet` runs before it holds a
		// live certificate. The device list and revocation are a person's
		// own (or the operator's), behind the gate.
		mux.HandleFunc(control.RenewPath, s.handleDeviceRenew)
		// 登录即登记 (claude-fleet#2212): the same device signature buys the
		// device's node pass — untrusted, coordinate-only — with no second scan.
		mux.HandleFunc(control.LoginNodePath, s.handleLoginNode)
		// Devices shows an admin their own too (claude-fleet#2515); everyone's
		// is AdminDevicesPath. Revoke stays where it was: an admin revokes any.
		mux.Handle("/v1/fleet/devices", s.viewerOnly(ownView(http.HandlerFunc(s.handleFleetDevices))))
		mux.Handle(AdminDevicesPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetDevices))))
		mux.Handle(AdminSessionsPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminSessions))))
		mux.Handle("/v1/fleet/devices/revoke", s.viewerOnly(http.HandlerFunc(s.handleFleetDeviceRevoke)))
		// Connected agents and their OAuth (task T4DN, agent_grants.go · oauth.go).
		for _, path := range []string{runtimePath, runtimeOpen, runtimeCallback} {
			mux.Handle(path, s.viewerOnly(http.HandlerFunc(s.handleRuntime)))
		}
		mux.Handle(runtimeStats, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleRuntimeStats))))
		mux.Handle(MeAgentsPath, s.viewerOnly(http.HandlerFunc(s.handleMeAgents)))
		mux.Handle(MeAgentsRevokePath, s.viewerOnly(http.HandlerFunc(s.handleMeAgentsRevoke)))
		mux.Handle(MeOAuthRequestPath, s.viewerOnly(http.HandlerFunc(s.handleMeOAuthRequest)))
		mux.Handle(MeOAuthApprovePath, s.viewerOnly(http.HandlerFunc(s.handleMeOAuthApprove)))
		mux.HandleFunc(protectedResourcePath, s.handleProtectedResource)
		mux.HandleFunc(protectedResourcePath+"/mcp", s.handleProtectedResource)
		mux.HandleFunc(authServerMetaPath, s.handleAuthServerMeta)
		mux.HandleFunc(OAuthRegisterPath, s.handleOAuthRegister)
		mux.HandleFunc(OAuthAuthorizePath, s.handleOAuthAuthorize)
		mux.HandleFunc(OAuthTokenPath, s.handleOAuthToken)
		// Which machine to enter (claude-fleet#1470): admits a certificate by a
		// signed timestamp like the route list, so it authenticates itself.
		mux.HandleFunc(control.HomePath, s.handleFleetHome)
		// The one-line install (claude-fleet#1470): a script and three
		// programs carrying no credential, public like the CA's public key;
		// 503 with the reason until the hub can sign someone in with nothing in
		// hand (claude-fleet#4009).
		mux.HandleFunc("/install", s.handleInstall)
		mux.HandleFunc("/install/", s.handleInstallFile)
		// Node releases (claude-fleet#2335): stable's files, binaries and
		// installers, signed — public like /install; the signature is the trust.
		mux.HandleFunc("/v1/fleet/release/", s.handleRelease)
		// The account-op public key an admin seat's scripts pin
		// (claude-fleet#3557): public like the release key.
		mux.HandleFunc(control.AccountKeyPath, s.handleAccountKey)
		// The release ledger's numbers (claude-fleet#3140): the operator's.
		mux.Handle(ReleaseStatsPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleReleaseStats))))
		mux.Handle(TermHealthPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleTermHealth))))
		// The signing keys' state (claude-fleet#3937): an admin's; anyone
		// else gets the 404 an unknown release path gets.
		mux.Handle(ReleaseKeysPath, s.viewerOnly(http.HandlerFunc(s.handleReleaseKeys)))
		// A client's team defaults (claude-fleet#1722): whitelisted, never
		// a credential, read by every client's start — public like /install.
		mux.HandleFunc("/v1/fleet/client-settings", s.handleClientSettings)
		// Credentials (claude-fleet#1415): the lease authenticates with the
		// node's enrollment token, like the control channel; everything else
		// is the operator's.
		mux.HandleFunc("/v1/node/credentials", s.handleNodeCredentials)
		// Which agents a login may start (claude-fleet#3826): the pickers grey
		// one the allowlists leave nothing for — any enrollment token.
		mux.HandleFunc(NodeAgentsPath, s.handleNodeAgents)
		// The repos the person's machines host between them (claude-fleet
		// T673): a managed node adds what it lacks — any enrollment token.
		mux.HandleFunc(NodeReposPath, s.handleNodeRepos)
		// The shared pool's manifest (claude-fleet#2850): fingerprint +
		// expiry per pool token, never a secret — any enrollment token.
		mux.HandleFunc(NodePoolPath, s.handleNodePool)
		// The Singapore relay (claude-fleet#1974): a trusted node mints its
		// own relay credential with its token; the forwarder's forward_auth
		// asks the check, which authenticates the pass it carries.
		mux.HandleFunc("/v1/node/relay-credential", s.handleNodeRelayCredential)
		mux.HandleFunc(RelayCheckPath, s.handleRelayCheck)
		// The revocation list the relay and the doors refuse by themselves
		// (claude-fleet#3560): 404 while CCQUOTA_FLEET_REVOCATIONS_TOKEN is unset.
		mux.HandleFunc(RelayRevocationsPath, s.handleRelayRevocations)
		mux.HandleFunc(NodeRevocationsPath, s.handleNodeRevocations)
		mux.Handle("/v1/fleet/revocations", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetRevocations))))
		// The service door (claude-fleet#4003): /v1/svc/ answers only a
		// service principal's fcs_ token, scope by scope; the principals and
		// their tokens are an admin's.
		mux.Handle(SvcPrefix, s.svcMux())
		mux.Handle(SvcAdminPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleSvcAdmin))))
		mux.Handle(planCapacitiesPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handlePlanCapacities))))
		mux.Handle(codexPreviewPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleCodexPreview))))
		mux.Handle("/v1/fleet/credentials", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetCredentials))))
		// Take a machine's enrollment back (claude-fleet#1403): the token,
		// its open link, its session passes and relay credential at once.
		mux.Handle(NodeRevokePath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleNodeRevoke))))
		// A node's type, client or managed (claude-fleet#4886): the backfill
		// proposal and the operator's word.
		mux.Handle(NodeRolePath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleNodeRole))))
		// Take a machine off the hub (claude-fleet#1928): the revoke plus its
		// roster row — an admin any machine, a person their own; a node itself
		// with its own token (`fleet node leave`).
		mux.Handle(NodeRetirePath, s.viewerOnly(http.HandlerFunc(s.handleNodeRetire)))
		mux.HandleFunc(NodeLeavePath, s.handleNodeLeave)
		mux.Handle("/v1/fleet/credentials/revoke", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetRevoke))))
		mux.Handle("/v1/fleet/credentials/audit", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleFleetCredAudit))))
		// Subscription allowlists (claude-fleet#3043): a machine's and a
		// person's; the effective intersection and why one is denied.
		mux.Handle(CredPolicyPath, s.viewerOnly(s.adminOnly(s.credGateAuthed(http.HandlerFunc(s.handleCredPolicy)))))
		mux.Handle(MachinePolicyPath, s.viewerOnly(s.adminOnly(s.credGateAuthed(http.HandlerFunc(s.handleMachinePolicy)))))
		// Session passes for untrusted machines (claude-fleet#1969): issue /
		// renew / revoke by the node's token, verify by the verifiers' token,
		// the list by the operator — each route checks its own.
		mux.HandleFunc("/v1/fleet/session-cred", s.handleSessionCred)
		mux.HandleFunc("/v1/fleet/session-cred/", s.handleSessionCred)
		// The cluster credential proxy's one question (claude-fleet#1973):
		// its own token, checked by the handler.
		mux.HandleFunc(CredProxyResolvePath, s.handleCredProxyResolve)
		// …and its quota 429s (claude-fleet#2115): the hub moves the
		// session to an account with room, once.
		mux.HandleFunc(CredProxyRebindPath, s.handleCredProxyRebind)
		// …and, past that, whether Bedrock may take it (task PNWW; off
		// unless fleet.fallback.bedrock is on).
		mux.HandleFunc(CredProxyFallbackPath, s.handleCredProxyFallback)
		// Per-person budgets (claude-fleet#1977): what a person used,
		// reported by both proxies, each with its own token; the list is
		// the operator's.
		mux.HandleFunc(CredProxyUsagePath, s.handleCredProxyUsage)
		mux.HandleFunc("/v1/node/usage", s.handleNodeUsage)
		mux.Handle("/v1/fleet/person-usage", s.viewerOnly(http.HandlerFunc(s.handleFleetPersonUsage)))
		// Organizations, membership, pools and an organization's budget and
		// usage (task PNWW): a member reads their own, an organization's
		// admin manages theirs, an admin everything — each handler decides.
		mux.Handle(OrgsPath, s.viewerOnly(http.HandlerFunc(s.handleOrgs)))
		mux.Handle(OrgMembersPath, s.viewerOnly(http.HandlerFunc(s.handleOrgMembers)))
		mux.Handle(OrgBudgetPath, s.viewerOnly(http.HandlerFunc(s.handleOrgBudget)))
		mux.Handle(OrgUsagePath, s.viewerOnly(http.HandlerFunc(s.handleOrgUsage)))
		mux.Handle(PoolsPath, s.viewerOnly(http.HandlerFunc(s.handlePools)))
		mux.Handle(PoolMovePath, s.viewerOnly(http.HandlerFunc(s.handlePoolMove)))
		// 我的用量 in one answer (claude-fleet#3227): the viewer's own limit,
		// days, models and where it went — off pool_usage, never the pool.
		mux.Handle("/v1/me/usage", s.viewerOnly(http.HandlerFunc(s.handleMeUsage)))
		// 物料台 (materials.go): one organization's members only, each
		// handler re-checking the gate; everyone else 403.
		mux.Handle(MaterialsPathPrefix, s.viewerOnly(http.HandlerFunc(s.handleMaterials)))
		// 申请转正 (claude-fleet T796): a trial member asks; the admin's 成员 list shows it.
		mux.Handle(MeTrialUpgradePath, s.viewerOnly(http.HandlerFunc(s.handleMeTrialUpgrade)))
		// Tokenman plans (tm_plan.go): the buyer's own; WeChat Pay's notify
		// proves itself (signed); the admin's list and grants.
		mux.Handle(TmPlanPath, s.viewerOnly(http.HandlerFunc(s.handleTmPlan)))
		mux.Handle(TmOrdersPath, s.viewerOnly(http.HandlerFunc(s.handleTmOrders)))
		mux.HandleFunc(TmNotifyPath, s.handleTmNotify)
		mux.Handle(TmAdminPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleTmAdmin))))
		// The relay (claude-fleet#1413). Both halves authenticate
		// themselves: the client by session, token or certificate (the
		// last proven in-band, so outside the viewer gate), the agent by
		// its enrollment token.
		mux.HandleFunc(control.SSHRelayPath, s.handleSSHRelayConnect)
		mux.HandleFunc("/v1/node/peer-relay", s.handleSSHRelayConnect)
		// The status page's relay canary (task FQAR): an echo beside the peer
		// relay that the hub's own probe opens through its public address.
		mux.HandleFunc(ReachCanaryPath, s.handleReachCanary)
		mux.HandleFunc(control.SSHRelayDataPath, s.handleSSHRelayData)
		// The data half of a chat relay (claude-fleet#3644): the agent, by
		// its own signature or token, as for the SSH relay.
		mux.HandleFunc(control.ChatRelayDataPath, s.handleChatRelayData)
		// …and of a terminal (claude-fleet#3838), the same way.
		mux.HandleFunc(control.TermDataPath, s.handleTermRelayData)
		mux.HandleFunc(control.AttachmentDataPath, s.handleTermRelayData)
		mux.HandleFunc(control.ChatAttachmentDataPath, s.handleChatRelayData)
		// The route list `fleet connect` measures (claude-fleet#1414): it
		// admits a certificate by a signed timestamp, so it authenticates
		// itself, outside the viewer gate.
		mux.HandleFunc(control.RoutesPath, s.handleFleetRoutes)
		mux.Handle("/v1/fleet/ssh-relays", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleSSHRelayAudit))))
	}

	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		body := map[string]string{"status": "ok"}
		if s.ReadOnly {
			body["mode"] = "read-only"
		}
		s.credPushHealth(body, time.Now()) // remote only
		writeJSON(w, http.StatusOK, body)
	})
	// What a rolling release asks (claude-fleet#2125, deploy_probe.go): may
	// this replica take traffic, and does a write go through.
	mux.HandleFunc("/readyz", s.handleReadyz)
	mux.HandleFunc("/v1/deploy-probe", s.handleDeployProbe)
	// Which commit this image was built from (claude-fleet#1696): public like
	// /healthz, so `fleet-doctor`'s hub-image row can compare it with
	// refs/tags/stable from any machine, with no cluster access and no token.
	mux.HandleFunc("/version", s.handleVersion)

	mux.Handle("/v1/accounts", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAccounts))))
	// Who the gate admitted, for the shared page header (claude-fleet#1467).
	// Unconditional: the header is on every hub's dashboard, fleet module or not.
	mux.Handle("/v1/me", s.viewerOnly(http.HandlerFunc(s.handleMe)))
	mux.Handle("/v1/me/identities", s.viewerOnly(http.HandlerFunc(s.handleMeIdentities)))
	// Bind the service account's WeChat to the signed-in person
	// (claude-fleet#4057): 404 when its road is off.
	mux.Handle(meWxBindQRPath, s.viewerOnly(http.HandlerFunc(s.handleMeWxBindQR)))
	mux.Handle(meWxBindPollPath, s.viewerOnly(http.HandlerFunc(s.handleMeWxBindPoll)))
	// 我的额度 (claude-fleet#2517): the API and its page. The subscriptions'
	// windows are the pool's, an admin's only since claude-fleet#3227 — a
	// person reads their own limit on /v1/me/usage.
	mux.Handle("/v1/me/quota", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleMeQuota))))
	// 我自己的订阅 (claude-fleet#4035): a member's own subscriptions — connect
	// one in their own browser, read, pause, disconnect; their rows only.
	mux.Handle(AdminSubsLoginPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminSubsLogin))))
	mux.Handle(AdminSubsFinishPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminSubsFinish))))
	mux.Handle(AdminSubsTokenPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminSubsToken))))
	mux.Handle(AdminSubsRefreshPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminSubsRefresh))))
	mux.Handle(AdminSubsReauthPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminSubsReauth))))
	mux.Handle(MeSubsPath, s.viewerOnly(http.HandlerFunc(s.handleMeSubs)))
	mux.Handle(MeSubsLoginPath, s.viewerOnly(http.HandlerFunc(s.handleMeSubsLogin)))
	mux.Handle(MeSubsFinishPath, s.viewerOnly(http.HandlerFunc(s.handleMeSubsFinish)))
	mux.Handle(MeSubsPausePath, s.viewerOnly(http.HandlerFunc(s.handleMeSubsPause)))
	mux.Handle(MeSubsDeletePath, s.viewerOnly(http.HandlerFunc(s.handleMeSubsDelete)))
	mux.Handle("/v1/collectors", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleCollectors))))
	mux.Handle("/v1/account-usage", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAccountUsage))))
	mux.Handle("/v1/limits", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleLimits))))
	mux.Handle("/v1/endpoints", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleEndpoints))))
	// Overview's reads: an admin's own there too (claude-fleet#2515); the hub
	// by login is AdminOverviewPath.
	mux.Handle("/v1/usage", s.viewerOnly(ownView(http.HandlerFunc(s.handleUsage))))
	mux.Handle("/v1/history", s.viewerOnly(ownView(http.HandlerFunc(s.handleHistory))))
	mux.Handle("/v1/account-switches", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleSwitches))))
	mux.Handle("/v1/endpoint-accounts", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleEndpointAccounts))))
	mux.Handle("/v1/accounts/label", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAccountLabel))))
	mux.Handle("/v1/live", s.viewerOnly(http.HandlerFunc(s.handleLiveSnapshot)))
	mux.Handle("/v1/live/stream", s.viewerOnly(http.HandlerFunc(s.handleLiveStream)))
	mux.Handle("/v1/summary", s.viewerOnly(ownView(http.HandlerFunc(s.handleSummary))))
	mux.Handle("/v1/sessions", s.viewerOnly(http.HandlerFunc(s.handleSessions)))
	mux.Handle("/v1/sessions/", s.viewerOnly(http.HandlerFunc(s.handleSession)))
	mux.Handle("/v1/limits/history", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleLimitsHistory))))
	// The quota windows on their own. /v1/limits/history still folds a copy in
	// for the dashboard, which draws both series on one axis; this is for a
	// caller that wants only the windows -- see handleQuotaHistory.
	mux.Handle("/v1/quota/history", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleQuotaHistory))))

	if s.MCP != nil {
		mux.Handle("/mcp", s.viewerOnly(s.MCP))
	}

	mux.Handle("/v1/user", s.viewerOnly(http.HandlerFunc(s.handleUserData)))

	// The door map: every way into this hub, what each costs in credentials,
	// and what is actually turned on here. Behind the viewer gate like every
	// other human surface -- it describes the configuration, and /signin's
	// unconditional 404 exists precisely so an uncredentialled prober cannot
	// learn that. Its page retired with claude-fleet#1990; Settings reads it.
	// See access.go.
	mux.Handle("/v1/access", s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAccess))))

	mux.Handle(AuditPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminAudit))))
	mux.Handle(AdminOverviewPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminOverview))))
	mux.Handle(AdminUsagePath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleAdminUsage))))
	mux.Handle(TrialSpendPath, s.viewerOnly(s.adminOnly(http.HandlerFunc(s.handleTrialSpend))))

	// The public counter (claude-fleet#1988): the hub's one lifetime total,
	// readable by anyone while hub.public_meter is on, so example.com's
	// homepage takes it straight from here instead of through a token.
	mux.HandleFunc("/meter.json", s.handleMeter)
	// Also intercepted before auth/trial gates: public snapshots never inspect identity.
	// A vantage's report proves itself with its agent key (health_vantage.go).
	mux.HandleFunc(HealthVantagePath, s.handleHealthVantage)
	mux.Handle(PublicHealthPath, s.publicHealthRoutes(http.NotFoundHandler()))

	// The tab icon (claude-fleet#3946): the site's own logo, copied into
	// web/dist, for everyone -- the sign-in page and a self-hoster's hub with
	// the site off show it too. With the site on, appMount answers these
	// paths from the built site first (site_serve.go), the same bytes.
	for _, p := range appIconPaths {
		mux.HandleFunc(p, s.serveAppIcon)
	}

	// "/" here is /app with no console build (appMount answers the public
	// "/" itself): past the gate — a stranger asked to sign in, a ?token=
	// link moved into its cookie, the page's language settled — a 404, the
	// old console that answered here gone (claude-fleet#3939). Every other
	// path is a 404 for everyone, before the gate: its addresses only move on.
	noConsole := s.withPageLang(s.viewerOnly(http.HandlerFunc(http.NotFound)))
	mux.Handle("/", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/" {
			noConsole.ServeHTTP(w, r)
			return
		}
		http.NotFound(w, r)
	}))
	// 我的 (claude-fleet#3926): a page of the new console only — appMount
	// serves it at /app/me; here is where it lands with no console build (404).
	mux.Handle(mePagePath, s.appSide())
	// 设备 (claude-fleet#3930): the same, at /app/devices
	mux.Handle(devicesPagePath, s.appSide())
	// 设置 (claude-fleet#3931): the same — the page that took over /config.
	mux.Handle(settingsPagePath, s.appSide())
	// The new console's admin side (claude-fleet#3925): an admin's, and to
	// anyone else what an unknown address answers (app_mount.go).
	mux.Handle(AdminPrefix, s.adminSide())
	mux.Handle(AdminPrefix+"/", s.adminSide())

	mux.HandleFunc(previewAuthorize, s.handlePreviewAuthorize)
	mux.HandleFunc(previewAPI, s.handlePreviewAPI)
	mux.HandleFunc(nodePreviewAPI, s.handleNodePreview)
	mux.HandleFunc(control.PreviewDataPath, func(w http.ResponseWriter, r *http.Request) { s.attachRelayData(w, r, &s.previewRelays) })
	return mux
}

// viewerOnly gates a handler behind the viewer token.
//
// The token may arrive as a bearer header (API and MCP clients) or as a
// `ccquota_token` cookie, which is what lets a browser follow ?token=... once
// and then navigate normally.
func (s *Server) viewerOnly(next http.Handler) http.Handler {
	return s.viewerOr(next, nil)
}

// viewerOr is viewerOnly with a say in what a request holding NO credential
// gets: signedOut answers it when it returns true, else the gate's usual
// sign-in redirect or 401 follows. Only the front page uses it
// (claude-fleet#1988): a stranger opening "/" reads what claudefleet is
// instead of a refusal, while everyone the gate admits still gets the app.
func (s *Server) viewerOr(next http.Handler, signedOut func(http.ResponseWriter, *http.Request) bool) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Every admitting branch below records WHICH door let the request in
		// (withDoor), so /v1/me can say so and the page header can show it
		// (claude-fleet#1467). A branch that redirects records nothing: the
		// request it redirects to is admitted again, by one of these.
		if s.ViewerToken == "" {
			// An unset viewer token means the operator explicitly opted out
			// (see the hub's --no-auth flag, which refuses a public bind).
			next.ServeHTTP(w, r.WithContext(withDoor(r.Context(), doorOpen)))
			return
		}

		if tok := r.URL.Query().Get("token"); tok != "" && constantTimeEqual(tok, s.ViewerToken) {
			// Move the secret out of the URL bar and into a cookie so it stops
			// appearing in browser history, referrers and screenshots.
			http.SetCookie(w, &http.Cookie{
				Name: viewerCookie, Value: tok, Path: "/",
				HttpOnly: true, SameSite: http.SameSiteLaxMode,
				Secure: r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https"),
				MaxAge: 30 * 24 * 3600,
			})
			http.Redirect(w, r, stripToken(r), http.StatusFound)
			return
		}
		if constantTimeEqual(bearer(r), s.ViewerToken) {
			next.ServeHTTP(w, r.WithContext(withDoor(r.Context(), doorToken)))
			return
		}
		if c, err := r.Cookie(viewerCookie); err == nil && constantTimeEqual(c.Value, s.ViewerToken) {
			next.ServeHTTP(w, r.WithContext(withDoor(r.Context(), doorToken)))
			return
		}
		// A GitHub session (claude-fleet#1984), re-checked against the list
		// on every request: someone taken off it is refused here, now.
		if ctx, ok, handled := s.personAdmit(w, r); handled {
			return
		} else if ok {
			next.ServeHTTP(w, r.WithContext(ctx))
			return
		}
		// A connected agent (task T4DN), on /mcp only.
		agentRefused := false
		if ctx, ok, refused := s.agentAdmit(r); ok {
			next.ServeHTTP(w, r.WithContext(ctx))
			return
		} else {
			agentRefused = refused
		}
		if signedOut != nil && signedOut(w, r) {
			return
		}
		// A browser with no credential is someone who has not signed in yet;
		// send them to GitHub's page when it is wired up. Everything else gets
		// the honest 401.
		if s.signinOn() && wantsHTML(r) {
			rememberAppReturn(w, r)
			http.Redirect(w, r, appURL("/signin"), http.StatusFound)
			return
		}

		if r.URL.Path == "/mcp" {
			s.agentUnauthorized(w, r, agentRefused)
			return
		}
		w.Header().Set("WWW-Authenticate", `Bearer realm="ccquota"`)
		httpError(w, http.StatusUnauthorized, "a viewer token is required")
	})
}

func stripToken(r *http.Request) string {
	u := *r.URL
	q := u.Query()
	q.Del("token")
	u.RawQuery = q.Encode()
	if u.Path == "" {
		u.Path = "/"
	}
	// Under /app the browser's address carries the prefix (claude-fleet#3583).
	u.Path, u.RawPath = appPath(r, u.Path), ""
	return u.RequestURI()
}

// logRequests logs method, path, status and duration, plus who it was when a
// signed-in identity let the request in, and how long a long poll held it. Query strings are omitted: they can
// carry the viewer token. So is an invite's code (claude-fleet#2261): the
// path /i/<code> is logged as /i/….
func (s *Server) logRequests(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		sw := &statusWriter{ResponseWriter: w, status: http.StatusOK, gzipOK: acceptsGzip(r)}
		// The gate fills this in if it grants by identity; the pointer is
		// how a value set downstream reaches this outer layer.
		var viewer string
		var held time.Duration
		ctx := context.WithValue(r.Context(), viewerKey{}, &viewer)
		r = r.WithContext(context.WithValue(ctx, heldKey{}, &held))
		next.ServeHTTP(sw, r)
		// the post-release watch's 5xx count (claude-fleet#4915)
		s.httpStats.add(sw.status, time.Now())
		// who calls the agent door, by kind of network (caller_net.go)
		s.noteCaller(r, sw.status, time.Since(start)-held, time.Now())
		path := r.URL.Path
		if strings.HasPrefix(path, InvitePath) {
			path = InvitePath + "…"
		}
		took := time.Since(start).Round(time.Millisecond)
		line := fmt.Sprintf("%s %s %d %s", r.Method, path, sw.status, took)
		if sw.bytes > 0 {
			// what went out on the wire, after any compression
			// (claude-fleet#5749): the egress, attributed per route
			line += " bytes=" + strconv.FormatInt(sw.bytes, 10)
		}
		if sw.status == http.StatusUnauthorized || sw.status == http.StatusForbidden {
			// A refusal names its source, once a window per source (T906).
			if line = s.rejectedLine(r, path, sw.status, took, time.Now()); line == "" {
				return
			}
		}
		if viewer != "" {
			line += " viewer=" + viewer
		}
		if held > 0 {
			// a long poll's wait for a change is not work: took − held is
			// what the request cost.
			line += " held=" + held.Round(time.Millisecond).String()
		}
		if s.LogWriter != nil {
			s.LogWriter(line)
			return
		}
		log.Print(line)
	})
}

type statusWriter struct {
	http.ResponseWriter
	status int
	// bytes is the body written, as sent (compressed when it was).
	bytes int64
	// gzipOK: the request takes gzip, so writeJSON may compress (json_gzip.go).
	gzipOK bool
}

func (w *statusWriter) WriteHeader(code int) {
	w.status = code
	w.ResponseWriter.WriteHeader(code)
}

func (w *statusWriter) Write(b []byte) (int, error) {
	n, err := w.ResponseWriter.Write(b)
	w.bytes += int64(n)
	return n, err
}

func (w *statusWriter) gzipJSON() bool { return w.gzipOK }

// Unwrap lets http.ResponseController (and the websocket upgrade on the node
// control channel) reach the connection underneath.
func (w *statusWriter) Unwrap() http.ResponseWriter { return w.ResponseWriter }

// Flush lets streaming handlers (MCP) work through the wrapper.
func (w *statusWriter) Flush() {
	if f, ok := w.ResponseWriter.(http.Flusher); ok {
		f.Flush()
	}
}
