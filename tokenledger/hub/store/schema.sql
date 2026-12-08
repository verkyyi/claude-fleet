-- ccquota schema.
-- Provider-specific observations are additive: old raw and rollup history is
-- retained, and account-wide observations never enter usage_events.

CREATE TABLE IF NOT EXISTS quota_snapshots (
  account_uuid TEXT NOT NULL,
  source TEXT NOT NULL,
  profile_id TEXT NOT NULL,
  endpoint_id TEXT NOT NULL,
  observed_at TEXT NOT NULL,
  observation TEXT NOT NULL,
  data_json TEXT NOT NULL,
  PRIMARY KEY(account_uuid, source, profile_id, endpoint_id, observed_at, observation)
);
CREATE INDEX IF NOT EXISTS idx_quotas_time ON quota_snapshots(account_uuid, observed_at);

CREATE TABLE IF NOT EXISTS source_collectors (
  endpoint_id TEXT NOT NULL,
  source TEXT NOT NULL,
  profile_id TEXT NOT NULL,
  account_uuid TEXT NOT NULL,
  observed_at TEXT NOT NULL,
  data_json TEXT NOT NULL,
  PRIMARY KEY(endpoint_id, source, profile_id)
);

CREATE TABLE IF NOT EXISTS source_account_switches (
  endpoint_id TEXT NOT NULL,
  source TEXT NOT NULL,
  profile_id TEXT NOT NULL,
  from_account TEXT NOT NULL,
  to_account TEXT NOT NULL,
  observed_at TEXT NOT NULL,
  PRIMARY KEY(endpoint_id, source, profile_id, observed_at)
);

-- Which subscription a source's UNASSIGNED pool belongs to.
--
-- Codex transcripts do not attest to an OpenAI account, so usage whose session
-- no logged-in profile can claim is parked under "<source>:local" rather than
-- guessed at. On a hub that holds exactly one subscription for that source,
-- the guess is not a guess and the pool is just that account under another
-- name -- but only the operator can say so, which is what this records.
-- Keyed by source: one pool per source, and re-binding replaces it.
CREATE TABLE IF NOT EXISTS source_pool_bindings (
  source       TEXT PRIMARY KEY,
  account_uuid TEXT NOT NULL,
  bound_at     TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS account_usage_observations (
  account_uuid TEXT NOT NULL,
  source TEXT NOT NULL,
  endpoint_id TEXT NOT NULL,
  observed_at TEXT NOT NULL,
  data_json TEXT NOT NULL,
  PRIMARY KEY(account_uuid, source, endpoint_id, observed_at)
);
--
-- One hub may hold several subscriptions. account_uuid is therefore on every
-- fact table and on every index, and every query path filters by it: an
-- isolation bug here would show one team's spend to another.

CREATE TABLE IF NOT EXISTS accounts (
  account_uuid      TEXT PRIMARY KEY,
  source            TEXT NOT NULL DEFAULT 'claude',
  email             TEXT NOT NULL DEFAULT '',
  org_uuid          TEXT NOT NULL DEFAULT '',
  org_name          TEXT NOT NULL DEFAULT '',
  subscription_type TEXT NOT NULL DEFAULT '',
  rate_limit_tier   TEXT NOT NULL DEFAULT '',
  display_name      TEXT NOT NULL DEFAULT '',
  -- Turns older than this cannot belong to this subscription. The agent uses
  -- it as a hard attribution floor; the UI uses it to explain a gap.
  account_created_at TEXT,
  first_seen        TEXT NOT NULL,
  last_seen         TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS endpoints (
  endpoint_id   TEXT PRIMARY KEY,
  -- Nullable on purpose: an enrollment token is minted before the agent ever
  -- runs, so an endpoint exists for a while before it can say which
  -- subscription it belongs to. NULL means "enrolled, never reported".
  account_uuid  TEXT REFERENCES accounts(account_uuid),
  hostname      TEXT NOT NULL DEFAULT '',
  os            TEXT NOT NULL DEFAULT '',
  arch          TEXT NOT NULL DEFAULT '',
  machine_id    TEXT NOT NULL DEFAULT '',
  cc_version    TEXT NOT NULL DEFAULT '',
  agent_version TEXT NOT NULL DEFAULT '',
  token_hash    TEXT NOT NULL,          -- enrollment token, hashed; never the plaintext
  label         TEXT NOT NULL DEFAULT '',

  -- The OS login the agent runs as. An endpoint is a (machine, user) pair:
  -- every OS account has its own ~/.claude, its own transcripts and its own
  -- credentials, and on a shared box the other homes are unreadable.
  os_user       TEXT NOT NULL DEFAULT '',

  -- This login's claude-fleet install, as reported by the agent from
  -- fleet-install-version.sh (issue #157). An endpoint is the right row for it
  -- for the same reason os_user is: the install lives in that login's
  -- ~/.claude/fleet, and the machine you never log into is precisely the one
  -- whose install falls behind unnoticed.
  --
  -- fleet_behind is NULLABLE ON PURPOSE. The script emits null when the count
  -- could not be read (no upstream, fetch refused, not a checkout) and NULL is
  -- the only honest storage for it: a 0 here would say "current" about an
  -- install nobody could measure, which is claude-fleet#635 all over again.
  -- fleet_fetched says whether that count was read against a freshly fetched
  -- remote or the remote-tracking ref the install already had. fleet_seen_at
  -- is when the AGENT ran the script, so a login that stopped reporting the
  -- install (Claude logged out; agent downgraded) shows as stale rather than
  -- presenting the last reading as current. Every column keeps its last value
  -- across batches that do not carry the reading; see Store.TouchEndpoint.
  fleet_head        TEXT NOT NULL DEFAULT '',
  fleet_behind      INTEGER,
  fleet_verdict     TEXT NOT NULL DEFAULT '',
  fleet_follow      TEXT NOT NULL DEFAULT '',
  fleet_follow_text TEXT NOT NULL DEFAULT '',
  fleet_error       TEXT NOT NULL DEFAULT '',
  fleet_fetched     INTEGER NOT NULL DEFAULT 0,
  fleet_seen_at     TEXT,

  -- What this enrollment is FOR. 'agent' is a machine collecting usage. The
  -- shipper kinds ('repo_shipper', 'growth_shipper', 'growth_reader') pushed
  -- data this hub no longer takes; migration 1 retired every one of them.
  --
  -- The distinction is not cosmetic. Every fleet surface reads "enrolled but
  -- silent" as a collection failure -- the roster, and the stale-agent
  -- finding, which fires "<label> has never reported ... its share of every
  -- total is under-counted until it returns". A shipper never reported usage
  -- BY DESIGN, so without this column it was a permanent false alarm.
  kind          TEXT NOT NULL DEFAULT 'agent',

  -- The team this endpoint's spend is allocated to.
  --
  -- Assigned by the operator, never reported by the endpoint. An endpoint that
  -- could name its own team could move its spend onto another team's budget,
  -- for the same reason a public submission may not name its own handle.
  team          TEXT NOT NULL DEFAULT '',
  enrolled_at   TEXT NOT NULL,
  last_seen     TEXT,

  -- Why this endpoint could not read its account's limits, in its own words
  -- ("the local OAuth token has expired", "no readable credentials", ...).
  -- Without this the UI can only say "nobody managed to read them", which
  -- tells an operator nothing about which machine to go fix.
  limits_unavailable TEXT NOT NULL DEFAULT '',
  limits_checked_at  TEXT,

  -- What this endpoint refused to attribute, and why. Excluded history is
  -- reported rather than silently missing from the totals.
  dropped_pre_account     INTEGER NOT NULL DEFAULT 0,
  earliest_dropped        TEXT,
  dropped_beyond_backfill INTEGER NOT NULL DEFAULT 0,
  backfill_limit          TEXT NOT NULL DEFAULT '',

  -- When this endpoint was retired. NULL = active; a timestamp means the
  -- operator is done with it.
  --
  -- Retiring KEEPS the row and every usage row pointing at it. That is the
  -- whole point: an endpoint's spend is already in the ledger, and deleting it
  -- would silently change historical totals -- last month's report would come
  -- back smaller with no record of why. So retire is the default and the only
  -- thing offered for an endpoint that has ever reported; DeleteEndpoint
  -- exists for the mint-then-abandon case and refuses everything else.
  --
  -- It is also a real revocation, not a label: EndpointByTokenHash filters on
  -- it, and that is the one query every enrollment-token path goes through, so
  -- the token stops being accepted everywhere at once. There is deliberately
  -- no un-retire -- the token hash is still on this row, so restoring the row
  -- would restore the credential the operator just killed. Re-enroll instead:
  -- a new id, a new token, and the old spend stays where it was.
  retired_at              TEXT
);

CREATE INDEX IF NOT EXISTS idx_endpoints_account ON endpoints(account_uuid);
CREATE UNIQUE INDEX IF NOT EXISTS idx_endpoints_token ON endpoints(token_hash);

CREATE TABLE IF NOT EXISTS usage_events (
  id                     INTEGER PRIMARY KEY AUTOINCREMENT,
  source                 TEXT NOT NULL DEFAULT 'claude',
  account_uuid           TEXT NOT NULL,
  endpoint_id            TEXT NOT NULL,
  session_id             TEXT NOT NULL DEFAULT '',
  message_uuid           TEXT NOT NULL,
  request_id             TEXT NOT NULL DEFAULT '',
  ts                     TEXT NOT NULL,          -- RFC3339 UTC
  model                  TEXT NOT NULL DEFAULT '',
  -- The upstream that actually served the request. Empty means the reporting
  -- side declared none, which is the honest state for a Claude transcript --
  -- never a vendor called "unknown".
  provider               TEXT NOT NULL DEFAULT '',

  input_tokens           INTEGER NOT NULL DEFAULT 0,
  output_tokens          INTEGER NOT NULL DEFAULT 0,
  cache_create_5m_tokens INTEGER NOT NULL DEFAULT 0,
  cache_create_1h_tokens INTEGER NOT NULL DEFAULT 0,
  cache_read_tokens      INTEGER NOT NULL DEFAULT 0,
  thinking_tokens        INTEGER NOT NULL DEFAULT 0,
  web_search_requests    INTEGER NOT NULL DEFAULT 0,
  web_fetch_requests     INTEGER NOT NULL DEFAULT 0,

  -- NULL means the model is not in the pricing table. Never 0 — that would
  -- claim the work was free.
  cost_usd               REAL,

  cwd                    TEXT NOT NULL DEFAULT '',
  os_user                TEXT NOT NULL DEFAULT '',
  git_branch             TEXT NOT NULL DEFAULT '',
  -- The issue this turn was worked under, read from git_branch by one anchored
  -- rule (store.IssueFromBranch). NULL means the branch did not say -- never 0,
  -- which would be a real issue number, and never a guess: on 420k measured
  -- events a looser rule would file 15.6% of them under a scratch-session
  -- ordinal that collides with real issues. It carries NO repository, on
  -- purpose: binding a number to a repository is the reader's job, through
  -- git_repo below.
  issue_number           INTEGER,
  -- The repository the turn was spent in, as `owner/name`. DECLARED by the
  -- endpoint, which runs inside the checkout and resolved it once per cwd from
  -- `git remote get-url origin` — never derived here: the hub still shells out
  -- to nothing and stores only what the reporter recorded.
  --
  -- '' means NOT DECLARED (an older agent, a cwd that is not a checkout, a
  -- remote that names no host). It is the third state beside "this repo" and
  -- "another repo", and a read has to disclose it rather than fold it into
  -- either — see §6 of the design above, and internal/agent/gitrepo.go.
  git_repo               TEXT NOT NULL DEFAULT '',
  entrypoint             TEXT NOT NULL DEFAULT '',
  effort                 TEXT NOT NULL DEFAULT '',
  is_sidechain           INTEGER NOT NULL DEFAULT 0
);

-- The dedup key. A resumed session re-reads lines it already shipped and a
-- forked conversation copies entries into a new file; both replay the same
-- uuid for the same API call, so collapsing them is correct.
-- The source-aware dedup index is created by migrateSources, after older
-- databases have acquired their source column.

CREATE INDEX IF NOT EXISTS idx_events_account_ts ON usage_events(account_uuid, ts);
CREATE INDEX IF NOT EXISTS idx_events_endpoint_ts ON usage_events(account_uuid, endpoint_id, ts);
CREATE INDEX IF NOT EXISTS idx_events_session ON usage_events(account_uuid, session_id);

CREATE TABLE IF NOT EXISTS limit_snapshots (
  id                  INTEGER PRIMARY KEY AUTOINCREMENT,
  account_uuid        TEXT NOT NULL,
  endpoint_id         TEXT NOT NULL DEFAULT '',
  observed_at         TEXT NOT NULL,
  five_hour_pct       REAL NOT NULL DEFAULT 0,
  five_hour_resets_at TEXT,
  seven_day_pct       REAL NOT NULL DEFAULT 0,
  seven_day_resets_at TEXT,
  scoped_json         TEXT NOT NULL DEFAULT '[]',
  extra_usage_json    TEXT NOT NULL DEFAULT '',
  spend_json          TEXT NOT NULL DEFAULT '',
  raw_json            TEXT NOT NULL DEFAULT '',
  source              TEXT NOT NULL DEFAULT 'hub'
);

CREATE INDEX IF NOT EXISTS idx_snapshots_account_time
  ON limit_snapshots(account_uuid, observed_at DESC);

-- The newest reading of an account from ONE endpoint (LatestLimitsFrom with an
-- endpoint: the hub's own reading, asked for on every limits view) and the
-- newest reading that carries a seven-day reset (ResolveFingerprint on every
-- fingerprinted ingest, DuplicateAccountsBySchedule, PruneObservations). On
-- idx_snapshots_account_time alone each walked the account's readings newest
-- first until one matched -- the whole history when none was recent: 7.1
-- billion rows fetched in 33 days on a 283k-row table (claude-fleet#5749).
CREATE INDEX IF NOT EXISTS idx_snapshots_account_endpoint_time
  ON limit_snapshots(account_uuid, endpoint_id, observed_at DESC);
CREATE INDEX IF NOT EXISTS idx_snapshots_account_reset_time
  ON limit_snapshots(account_uuid, observed_at DESC) WHERE seven_day_resets_at IS NOT NULL;

-- The latest reading of each per-model cap (the weekly Fable cap: claim
-- "7d_oi"), per account. A table of its own, not a column on the snapshot, and
-- latest-only: most snapshots come from a session's statusLine, which never sees
-- these, so "the freshest snapshot" would hide a cap read five minutes earlier
-- behind one that could not have seen it.
CREATE TABLE IF NOT EXISTS model_claims (
  account_uuid        TEXT NOT NULL,
  model               TEXT NOT NULL,
  claim               TEXT NOT NULL,
  utilization         REAL NOT NULL DEFAULT 0,
  status              TEXT NOT NULL DEFAULT '',
  resets_at           TEXT,
  surpassed_threshold REAL,
  observed_at         TEXT NOT NULL,
  PRIMARY KEY (account_uuid, model, claim)
);

-- Which subscriptions an endpoint has been seen running, and when.
--
-- This is many-to-many on purpose. Claude Code takes its account from the
-- environment per process, so one machine+user runs several subscriptions AT
-- THE SAME TIME -- measured here: three. endpoints.account_uuid holds only the
-- machine's own login; every subscription observed in a session lands here
-- instead, and neither displaces the other.
CREATE TABLE IF NOT EXISTS endpoint_accounts (
  endpoint_id  TEXT NOT NULL,
  account_uuid TEXT NOT NULL,
  origin       TEXT NOT NULL DEFAULT 'session',  -- 'login' | 'session'
  first_seen   TEXT NOT NULL,
  last_seen    TEXT NOT NULL,
  PRIMARY KEY (endpoint_id, account_uuid)
);

CREATE INDEX IF NOT EXISTS idx_endpoint_accounts_account
  ON endpoint_accounts(account_uuid, last_seen DESC);

-- A machine that logs out and into a different account creates a seam: rows
-- already ingested keep the old attribution and cannot be corrected. Recording
-- the transition makes the seam visible in the UI instead of silent.
--
-- Only a change of the endpoint's OWN login is a switch. Writing a row every
-- time the reported account differed from the last one turned concurrency into
-- history: 83 "switches" in four hours on one laptop, in exactly balanced
-- A->B/B->A pairs 0.003s apart, none of which happened.
CREATE TABLE IF NOT EXISTS account_switches (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  endpoint_id  TEXT NOT NULL,
  from_account TEXT NOT NULL,
  to_account   TEXT NOT NULL,
  observed_at  TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_switches_endpoint ON account_switches(endpoint_id, observed_at DESC);

-- Hourly rollup of usage_events, keyed by every dimension the dashboard can
-- drill down on plus the session. One row here stands for every turn in that
-- hour with the same (account, endpoint, session, login, project, model,
-- branch, effort, entrypoint, sidechain). The mini's 290k events collapse to a
-- few thousand rows, which is what makes brushing a 90-day timeline cheap.
--
-- Maintained in the same transaction as the event insert, so it can never
-- drift from usage_events. Pruning raw events leaves it alone on purpose:
-- totals and sessions keep working past the retention window, only per-turn
-- detail is lost -- which is exactly why a version bump does NOT rebuild it
-- from scratch: RebuildRollup only ever touches hours at or after the
-- earliest surviving raw event, since those are the only ones usage_events
-- can still attest to. Once anything has been pruned, the rows below that
-- line are the sole surviving record of that history, and RebuildRollup
-- refuses to run over them unless told --rebuild-rollup-force, rather than
-- silently truncating the rollup to the retention window with no way back.
CREATE TABLE IF NOT EXISTS usage_hourly (
  hour          TEXT NOT NULL,   -- 'YYYY-MM-DDTHH:00:00Z', the bucket start
  account_uuid  TEXT NOT NULL,
  endpoint_id   TEXT NOT NULL,
  session_id    TEXT NOT NULL DEFAULT '',
  os_user       TEXT NOT NULL DEFAULT '',
  cwd           TEXT NOT NULL DEFAULT '',
  model         TEXT NOT NULL DEFAULT '',
  provider      TEXT NOT NULL DEFAULT '',
  git_branch    TEXT NOT NULL DEFAULT '',
  -- Derived from git_branch, exactly as on usage_events above, and NOT part of
  -- the key below: it is a pure function of a column that already is, so it
  -- adds no grain -- and it can be re-derived in place when the rule changes,
  -- without the rebuild from usage_events that pruned history would refuse.
  issue_number  INTEGER,
  -- Declared by the endpoint, exactly as on usage_events above, and NOT part of
  -- the key below: it is a function of cwd, which already is, so it adds no
  -- grain. Unlike issue_number it CANNOT be re-derived here -- the hub does not
  -- read git -- so the write paths never let '' overwrite a declared value: an
  -- endpoint upgrading mid-hour would otherwise erase its own declaration.
  git_repo      TEXT NOT NULL DEFAULT '',
  effort        TEXT NOT NULL DEFAULT '',
  entrypoint    TEXT NOT NULL DEFAULT '',
  is_sidechain  INTEGER NOT NULL DEFAULT 0,

  events                 INTEGER NOT NULL DEFAULT 0,
  input_tokens           INTEGER NOT NULL DEFAULT 0,
  output_tokens          INTEGER NOT NULL DEFAULT 0,
  cache_create_5m_tokens INTEGER NOT NULL DEFAULT 0,
  cache_create_1h_tokens INTEGER NOT NULL DEFAULT 0,
  cache_read_tokens      INTEGER NOT NULL DEFAULT 0,
  thinking_tokens        INTEGER NOT NULL DEFAULT 0,
  cost_usd               REAL    NOT NULL DEFAULT 0,   -- priced turns only
  unpriced_events        INTEGER NOT NULL DEFAULT 0,   -- turns with NULL cost
  min_ts                 TEXT NOT NULL,
  max_ts                 TEXT NOT NULL,
  source                 TEXT NOT NULL DEFAULT 'claude',
  cache_write_tokens       INTEGER NOT NULL DEFAULT 0,
  cache_write_known_events INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (hour, account_uuid, endpoint_id, session_id, os_user, cwd,
               model, provider, git_branch, effort, entrypoint, is_sidechain, source)
);
CREATE INDEX IF NOT EXISTS idx_hourly_account_hour ON usage_hourly(account_uuid, hour);
CREATE INDEX IF NOT EXISTS idx_hourly_session ON usage_hourly(account_uuid, session_id);
-- EventUsageSince's unscoped `hour >= ?` (everyone's usage since an hour).
CREATE INDEX IF NOT EXISTS idx_hourly_hour ON usage_hourly(hour);

CREATE TABLE IF NOT EXISTS rollup_meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
);

-- What the subscriptions ACTUALLY cost.
--
-- A table rather than a column on accounts, because prices change. One column
-- would rewrite history on every price change: last month's figures would
-- silently be recomputed at this month's price. Effective-dated rows keep each
-- period priced at what it actually cost then.
--
-- Seats are deliberately NOT stored. How many accounts were on a plan in a
-- period is derivable from accounts; a stored count drifts out of date the
-- moment somebody is added or removed, and a drifted count is worse than no
-- count because it still looks authoritative.
--
-- THIS IS REAL MONEY, and it is a different kind of money from
-- usage_events.cost_usd. A subscription is billed whether or not a single
-- token is spent; cost_usd is notional -- "what this would have cost at API
-- rates" -- and is not an invoice. Subscription spend may be added to a
-- metered gateway bill. It must NEVER be added to the notional figure.
--
-- An unpriced plan is ABSENT here rather than present at 0, for the same
-- reason usage_events.cost_usd is NULL rather than 0: zero is a claim that the
-- plan was free, absent is an admission that nobody has said what it costs.
CREATE TABLE IF NOT EXISTS subscription_plans (
  plan           TEXT NOT NULL,           -- matches accounts.subscription_type
  source         TEXT NOT NULL,           -- 'claude' | 'codex' | ... — same plan name, different vendors
  monthly_cost   REAL NOT NULL,
  currency       TEXT NOT NULL DEFAULT 'USD',
  effective_from TEXT NOT NULL,           -- RFC3339 UTC, inclusive
  effective_to   TEXT,                    -- RFC3339 UTC, exclusive; NULL = still current
  PRIMARY KEY (plan, source, effective_from)
);

CREATE INDEX IF NOT EXISTS idx_plans_period
  ON subscription_plans(source, plan, effective_from DESC);

-- The one piece of state a PERSON creates about a finding: "I know, be quiet
-- until X".
--
-- Findings themselves are not stored. They are recomputed by internal/findings
-- on every read, from the rollups, and that is deliberate -- a findings table
-- would be a second copy of numbers that already exist and would go stale the
-- moment a rule or a threshold changed. What cannot be recomputed is the
-- operator's judgement, so that is the only thing here: a row per silenced
-- finding, keyed by the stable id internal/findings/identity.go derives.
--
-- expires_at is NOT NULL, and there is no sentinel for "never". A permanently
-- muted alert is a deleted alert that nobody remembers deleting: the condition
-- stays true, the card stays quiet, and months later no one can say why that
-- rule never fires. Forcing every silence to end makes it self-correcting --
-- the worst case is being told again about something already handled.
--
-- Rows outlive their expiry until something writes: reads filter on the clock
-- (store.ActiveFindingMutes) so an unpruned row can never silence anything,
-- and the pruning rides along on the next mute/unmute rather than needing a
-- daemon of its own.
CREATE TABLE IF NOT EXISTS finding_mutes (
  finding_id TEXT PRIMARY KEY,
  -- The finding's kind at mute time, for the roster view only: an id is a
  -- hash and says nothing a human can read. Never matched on -- the id is the
  -- identity -- so a rule renaming its kind cannot orphan a live mute.
  kind       TEXT NOT NULL DEFAULT '',
  -- Why, in the operator's own words. Optional; a mute with no note is still
  -- a decision, just an undocumented one.
  note       TEXT NOT NULL DEFAULT '',
  -- Who silenced it, when the hub knows (a tailnet or SSO identity). Empty
  -- for a request carrying the shared viewer token, which names nobody --
  -- and empty is the honest answer there rather than a guess at who holds it.
  muted_by   TEXT NOT NULL DEFAULT '',
  muted_at   TEXT NOT NULL,
  expires_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_finding_mutes_expiry ON finding_mutes(expires_at);

-- The people on the hub (claude-fleet#1984, #3603). A person is their
-- principal_id, never a username or one way of signing in: gh:<GitHub ID> for
-- everyone who came in through GitHub before #3603 (kept as it was -- the key
-- never changes), p:<uuid> for anyone since who came in another way. github_id
-- is the GitHub numeric ID behind a gh: person (NULL for a person with none);
-- how a person may sign in is hub_identities. role is 'admin' (copied from the
-- deploy -- the row records them, the deploy decides) or 'user' (added on the
-- web). machine_login is the OS login that is theirs on every machine, '' when
-- none yet. Removing a row signs them out on their next request: the gate
-- reads this table on every request. An older database's table (keyed on
-- github_id) is rebuilt into this shape by numbered migration 2.
CREATE TABLE IF NOT EXISTS hub_users (
  principal_id  TEXT PRIMARY KEY,
  github_id     INTEGER,
  login         TEXT NOT NULL,
  role          TEXT NOT NULL,
  machine_login TEXT NOT NULL DEFAULT '',
  added_by      TEXT NOT NULL DEFAULT '',
  added_at      TEXT NOT NULL,
  last_seen     TEXT
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_hub_users_github ON hub_users(github_id);

-- The ways a person signs in (claude-fleet#3603): one row per (kind, subject)
-- -- kind github (subject: the numeric GitHub ID), email (the address,
-- lower-cased), wechat (the unionid), ... -- each naming the ONE person it
-- lets in. A person keeps at least one. verified_at is when the hub last saw
-- them prove it (a sign-in through it, or an admin vouching for it).
CREATE TABLE IF NOT EXISTS hub_identities (
  kind         TEXT NOT NULL,
  subject      TEXT NOT NULL,
  principal_id TEXT NOT NULL,
  verified_at  TEXT NOT NULL,
  added_by     TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (kind, subject)
);
CREATE INDEX IF NOT EXISTS idx_hub_identities_principal ON hub_identities(principal_id);

-- A person's web sessions cut off at once (claude-fleet#3701): every session
-- value signed before not_before (Unix seconds) is refused, whichever browser
-- or CLI holds it. One row per person; a later cut-off replaces it. The
-- session itself stays a signed cookie -- this is the only thing the gate
-- reads besides hub_users.
CREATE TABLE IF NOT EXISTS hub_session_cutoffs (
  principal_id TEXT PRIMARY KEY,
  not_before   INTEGER NOT NULL,
  by_principal TEXT NOT NULL DEFAULT '',
  at           TEXT NOT NULL
);

-- One browser's sign-in ended by 退出 (task J091): every session value
-- carrying this sid is refused until expires_at, when the value would have
-- lapsed anyway and the row goes.
CREATE TABLE IF NOT EXISTS hub_session_revoked (
  sid          TEXT PRIMARY KEY,
  principal_id TEXT NOT NULL,
  expires_at   INTEGER NOT NULL,
  at           TEXT NOT NULL
);

-- Sign-in by mail (claude-fleet#3604, EPIC #3570 C11): one row per mail
-- asked for — sent or not, so a known address and an unknown one leave the
-- same trace and hit the same limits. Only hashes: the link's token, the
-- six-digit code (salted with id), and the starting browser's nonce. A row
-- lives 15 minutes and is used once; five wrong codes void it.
CREATE TABLE IF NOT EXISTS hub_signin_codes (
  id           TEXT PRIMARY KEY,
  kind         TEXT NOT NULL,
  subject      TEXT NOT NULL,
  browser_hash TEXT NOT NULL,
  link_hash    TEXT NOT NULL,
  code_hash    TEXT NOT NULL,
  tries        INTEGER NOT NULL DEFAULT 0,
  created_at   INTEGER NOT NULL,
  expires_at   INTEGER NOT NULL,
  used_at      INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_hub_signin_codes_subject ON hub_signin_codes(kind, subject, created_at);
CREATE INDEX IF NOT EXISTS idx_hub_signin_codes_browser ON hub_signin_codes(browser_hash);
CREATE INDEX IF NOT EXISTS idx_hub_signin_codes_link ON hub_signin_codes(link_hash);

-- Spent one-use values of a sign-in (claude-fleet#3604): a WeChat state, a
-- first-scan binding. Two replicas share it, so a replayed callback is
-- refused on either. A row is kept until it would have expired anyway.
CREATE TABLE IF NOT EXISTS hub_signin_spent (
  hash       TEXT PRIMARY KEY,
  expires_at INTEGER NOT NULL
);

-- The service account's QR codes this hub handed out (claude-fleet#4054,
-- EPIC #4048 共同约定 4): scene is a scene_id in ClaudeFleet's own range
-- [3000000, 4000000), never another product's. browser_hash is the nonce of
-- the browser it was drawn for — only that browser may finish it; purpose is
-- login | bind | reach, owner who a bind / reach code was drawn for. A code
-- trades for a session once (consumed_at); rows go an hour after they expire.
CREATE TABLE IF NOT EXISTS hub_wx_scenes (
  scene        INTEGER PRIMARY KEY,
  browser_hash TEXT NOT NULL,
  purpose      TEXT NOT NULL,
  owner        TEXT NOT NULL DEFAULT '',
  qr_url       TEXT NOT NULL,
  created_at   INTEGER NOT NULL,
  expires_at   INTEGER NOT NULL,
  consumed_at  INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_hub_wx_scenes_browser ON hub_wx_scenes(browser_hash, purpose);
CREATE INDEX IF NOT EXISTS idx_hub_wx_scenes_created ON hub_wx_scenes(created_at);

-- Where a person (or an applicant) can be reached (claude-fleet#4054, EPIC
-- #4048 共同约定 5): the service account's openid, whether they follow it, and
-- later a mail. owner is a principal, or "applicant:<kind>:<subject>" for one
-- not on the list yet. One row per owner and channel.
CREATE TABLE IF NOT EXISTS hub_reach (
  owner      TEXT NOT NULL,
  channel    TEXT NOT NULL,
  addr       TEXT NOT NULL,
  followed   INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (owner, channel)
);
CREATE INDEX IF NOT EXISTS idx_hub_reach_addr ON hub_reach(channel, addr);

-- The pin (claude-fleet#1984): the first time the hub learns which GitHub ID
-- holds a username, it keeps the pair, and from then on the name means that ID
-- only. A sign-in under a pinned name with another ID is refused and audited.
-- login is stored lower-cased: GitHub usernames are case-insensitive.
CREATE TABLE IF NOT EXISTS hub_user_names (
  login     TEXT PRIMARY KEY,
  github_id INTEGER NOT NULL,
  pinned_at TEXT NOT NULL
);

-- The hub's own audit trail for sign-in and the people list
-- (claude-fleet#1984): every refusal, every pin, every change. actor is a
-- principal (gh:<id>), 'deploy' or 'operator'; target names who it was about.
CREATE TABLE IF NOT EXISTS hub_audit (
  id      INTEGER PRIMARY KEY,
  created TEXT NOT NULL,
  actor   TEXT NOT NULL DEFAULT '',
  action  TEXT NOT NULL,
  target  TEXT NOT NULL DEFAULT '',
  outcome TEXT NOT NULL,
  detail  TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_hub_audit_created ON hub_audit(created);

-- Invites (claude-fleet#2261): one code lets one new person onto the list at
-- their GitHub sign-in. Only the code's SHA-256 is kept; id names it on the
-- admin's list. github_login, when set, is the only username it admits;
-- email, when set, the only address (claude-fleet#3603) -- at most one of them.
-- Times are unix seconds; 0 = not yet.
CREATE TABLE IF NOT EXISTS fleet_invites (
  id           TEXT PRIMARY KEY,
  code_hash    TEXT NOT NULL UNIQUE,
  github_login TEXT NOT NULL DEFAULT '',
  email        TEXT NOT NULL DEFAULT '',
  created_by   TEXT NOT NULL DEFAULT '',
  created_at   INTEGER NOT NULL,
  expires_at   INTEGER NOT NULL,
  used_at      INTEGER NOT NULL DEFAULT 0,
  used_by      TEXT NOT NULL DEFAULT '',
  revoked_at   INTEGER NOT NULL DEFAULT 0
);

-- Access requests (claude-fleet#4051, EPIC #4048 C3): a person the list does
-- not name asks to be let in, from /apply. Keyed by the way they signed in
-- (kind, subject) — an applicant has no principal until an admin approves.
-- At most one pending request per (kind, subject): the partial unique index
-- below, so a double submit on two replicas still leaves one. A rejection
-- carries the reason and cooldown_until (unix seconds; 0 = none); ip_hash is
-- the submitting address hashed, what the per-address limit counts; lang the
-- language they asked in, which their result is told in (C5). Times
-- are unix seconds; 0 = not yet.
CREATE TABLE IF NOT EXISTS hub_access_requests (
  id             TEXT PRIMARY KEY,
  kind           TEXT NOT NULL,
  subject        TEXT NOT NULL,
  display        TEXT NOT NULL DEFAULT '',
  use_text       TEXT NOT NULL DEFAULT '',
  team           TEXT NOT NULL DEFAULT '',
  referrer       TEXT NOT NULL DEFAULT '',
  notify_channel TEXT NOT NULL DEFAULT '',
  notify_addr    TEXT NOT NULL DEFAULT '',
  state          TEXT NOT NULL DEFAULT 'pending',
  reason         TEXT NOT NULL DEFAULT '',
  cooldown_until INTEGER NOT NULL DEFAULT 0,
  decided_by     TEXT NOT NULL DEFAULT '',
  created_at     INTEGER NOT NULL,
  decided_at     INTEGER NOT NULL DEFAULT 0,
  ip_hash        TEXT NOT NULL DEFAULT '',
  lang           TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_hub_access_requests_who ON hub_access_requests(kind, subject, created_at);
CREATE INDEX IF NOT EXISTS idx_hub_access_requests_state ON hub_access_requests(state, created_at);
CREATE INDEX IF NOT EXISTS idx_hub_access_requests_ip ON hub_access_requests(ip_hash, created_at);
CREATE UNIQUE INDEX IF NOT EXISTS idx_hub_access_requests_pending ON hub_access_requests(kind, subject) WHERE state = 'pending';

-- The notices the hub owes someone (claude-fleet#4053, EPIC #4048 C5 · 共同约定
-- 9): a request's result to its person (kind review), new requests to an admin
-- (kind newreq). owner is a principal or "applicant:<kind>:<subject>" — whose
-- hub_reach rows say where; email / prefer are what the request asked for
-- (prefer wechat | email | page, '' = WeChat first). refs are the requests it
-- is about, comma-joined: an admin's notice gathers every request that comes
-- in while it waits out the ten-minute window. state pending → sent |
-- undelivered; due_at is the next try, lease_until keeps a second sender off a
-- row being sent, attempts counts the failed tries (three retries, backing
-- off). first_at is the first event the notice is about (what the latency
-- metric measures from). No error text is kept: a failure is an audit row with
-- an errcode at most (BREAK-IT notify-leaks-secret). Times are unix seconds.
CREATE TABLE IF NOT EXISTS hub_notify_outbox (
  id          TEXT PRIMARY KEY,
  kind        TEXT NOT NULL,
  owner       TEXT NOT NULL,
  email       TEXT NOT NULL DEFAULT '',
  prefer      TEXT NOT NULL DEFAULT '',
  lang        TEXT NOT NULL DEFAULT '',
  refs        TEXT NOT NULL DEFAULT '',
  state       TEXT NOT NULL DEFAULT 'pending',
  attempts    INTEGER NOT NULL DEFAULT 0,
  due_at      INTEGER NOT NULL,
  lease_until INTEGER NOT NULL DEFAULT 0,
  channel     TEXT NOT NULL DEFAULT '',
  first_at    INTEGER NOT NULL,
  created_at  INTEGER NOT NULL,
  done_at     INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_hub_notify_outbox_due ON hub_notify_outbox(state, due_at);
CREATE INDEX IF NOT EXISTS idx_hub_notify_outbox_owner ON hub_notify_outbox(owner, kind, state);

-- An admin's service notices to members (claude-fleet#4063, EPIC #4048 R1):
-- one row per notice an admin sent — the words, at most one link, who it was
-- for ('all' = every member at the moment it went, else the principals
-- comma-joined, recipients the expanded list). Each recipient's copy is a
-- hub_notify_outbox row of kind notice whose refs is this id, so how it went
-- is read there. At most three a day (the API's rule, counted here).
CREATE TABLE IF NOT EXISTS hub_notices (
  id          TEXT PRIMARY KEY,
  body        TEXT NOT NULL,
  link        TEXT NOT NULL DEFAULT '',
  audience    TEXT NOT NULL DEFAULT 'all',
  recipients  TEXT NOT NULL DEFAULT '',
  created_by  TEXT NOT NULL DEFAULT '',
  created_at  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_hub_notices_created ON hub_notices(created_at);

-- 试用二维码 (claude-fleet MRGB): an admin's channel code on the service
-- account — scan and follow, and the trial starts with no request to approve.
-- scene is the code's number in workbench's fleet-trial range (a numeric
-- scene_str); terms the trial's limits ('' = fleet.apply.trial); cap how many
-- people it gives a trial (0 = no cap); until_at when it stops giving (0 =
-- never); approval 1 = a scan only files a pending request. kind limit (a
-- permanent code) | temp (a temporary one, at most 30 days); state live |
-- stopped | paused (paused = stopped by the burst alarm, paused_why says it).
-- Times are unix seconds.
CREATE TABLE IF NOT EXISTS fleet_trial_codes (
  id          TEXT PRIMARY KEY,
  scene       INTEGER NOT NULL,
  channel     TEXT NOT NULL,
  terms       TEXT NOT NULL DEFAULT '',
  cap         INTEGER NOT NULL DEFAULT 0,
  until_at    INTEGER NOT NULL DEFAULT 0,
  approval    INTEGER NOT NULL DEFAULT 0,
  kind        TEXT NOT NULL DEFAULT 'limit',
  state       TEXT NOT NULL DEFAULT 'live',
  paused_why  TEXT NOT NULL DEFAULT '',
  qr_url      TEXT NOT NULL DEFAULT '',
  ticket      TEXT NOT NULL DEFAULT '',
  created_by  TEXT NOT NULL DEFAULT '',
  created_at  INTEGER NOT NULL,
  updated_at  INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_fleet_trial_codes_scene ON fleet_trial_codes(scene);
-- One row per WeChat that a trial code reached (who = wx:<unionid> else
-- mp:<openid>): the one trial a WeChat ever gets. state granted | queued (the
-- machines were full; released in order) | pending (an approval code's
-- request). scanned_at is the scan that gave it, first_at the person's first
-- line in the chat (0 = none yet) — the two the 60-second metric measures.
CREATE TABLE IF NOT EXISTS fleet_trial_grants (
  who         TEXT PRIMARY KEY,
  code_id     TEXT NOT NULL,
  principal   TEXT NOT NULL DEFAULT '',
  openid      TEXT NOT NULL,
  state       TEXT NOT NULL,
  lang        TEXT NOT NULL DEFAULT '',
  scanned_at  INTEGER NOT NULL,
  granted_at  INTEGER NOT NULL DEFAULT 0,
  first_at    INTEGER NOT NULL DEFAULT 0,
  next_day_at INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_fleet_trial_grants_code ON fleet_trial_grants(code_id, state);
CREATE INDEX IF NOT EXISTS idx_fleet_trial_grants_principal ON fleet_trial_grants(principal);
CREATE INDEX IF NOT EXISTS idx_fleet_trial_grants_granted ON fleet_trial_grants(state, granted_at);
-- Every scan of a trial code: event subscribe (a new follow) | SCAN (already
-- following); outcome what the scanner was answered (granted · queued ·
-- pending · tried · member · stopped · full · expired · daily · refused ·
-- again). The funnel's scans and follows are counted here.
CREATE TABLE IF NOT EXISTS fleet_trial_scans (
  id       TEXT PRIMARY KEY,
  code_id  TEXT NOT NULL,
  openid   TEXT NOT NULL,
  event    TEXT NOT NULL,
  outcome  TEXT NOT NULL,
  at       INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_fleet_trial_scans_code ON fleet_trial_scans(code_id, at);
CREATE INDEX IF NOT EXISTS idx_fleet_trial_scans_who ON fleet_trial_scans(openid, code_id, at);

-- Subscription plan capacity evidence, independent of subscription prices.
CREATE TABLE IF NOT EXISTS subscription_capacity_head (
  id INTEGER PRIMARY KEY,
  revision BIGINT NOT NULL
);
CREATE TABLE IF NOT EXISTS subscription_capacity_revisions (
  revision BIGINT PRIMARY KEY,
  document TEXT NOT NULL,
  actor TEXT NOT NULL,
  at TEXT NOT NULL
);

-- T1121: desired installation and query projection, not a scheduling clock.
CREATE TABLE IF NOT EXISTS fleet_schedule_owners (owner TEXT PRIMARY KEY, revision BIGINT NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS fleet_schedules (
 id TEXT PRIMARY KEY, owner TEXT NOT NULL, endpoint TEXT NOT NULL DEFAULT '',
 hostname TEXT NOT NULL DEFAULT '', login TEXT NOT NULL DEFAULT '',
 revision BIGINT NOT NULL, spec TEXT NOT NULL, slots INTEGER NOT NULL,
 deleted INTEGER NOT NULL DEFAULT 0, sync_state TEXT NOT NULL DEFAULT 'pending',
 sync_note TEXT NOT NULL DEFAULT '', observed TEXT NOT NULL DEFAULT '{}',
 last_install BIGINT NOT NULL DEFAULT 0,
 updated BIGINT NOT NULL, created BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS fleet_schedules_owner ON fleet_schedules(owner, deleted);
CREATE TABLE IF NOT EXISTS fleet_schedule_changes (
 owner TEXT NOT NULL, idem TEXT NOT NULL, request TEXT NOT NULL, schedule_id TEXT NOT NULL,
 PRIMARY KEY(owner, idem)
);
CREATE TABLE IF NOT EXISTS fleet_schedule_runs (
 id TEXT PRIMARY KEY, schedule_id TEXT NOT NULL, owner TEXT NOT NULL, endpoint TEXT NOT NULL,
 revision BIGINT NOT NULL, slot TEXT NOT NULL, attempt INTEGER NOT NULL,
 day TEXT NOT NULL, state TEXT NOT NULL, started BIGINT NOT NULL, ended BIGINT NOT NULL DEFAULT 0,
 summary TEXT NOT NULL DEFAULT '', error TEXT NOT NULL DEFAULT '', session_id TEXT NOT NULL DEFAULT '',
 delivery TEXT NOT NULL DEFAULT '{}', notified INTEGER NOT NULL DEFAULT 0, delivery_queued INTEGER NOT NULL DEFAULT 0,
 UNIQUE(schedule_id, slot, attempt)
);
CREATE INDEX IF NOT EXISTS fleet_schedule_runs_owner ON fleet_schedule_runs(owner, day, state);
CREATE INDEX IF NOT EXISTS fleet_schedule_runs_task ON fleet_schedule_runs(schedule_id, started);
CREATE TABLE IF NOT EXISTS fleet_schedule_manual (
 id TEXT PRIMARY KEY, schedule_id TEXT NOT NULL, owner TEXT NOT NULL, created BIGINT NOT NULL
);
CREATE TABLE IF NOT EXISTS fleet_schedule_pages (
 schedule_id TEXT PRIMARY KEY, owner TEXT NOT NULL, proposal_id TEXT NOT NULL, url TEXT NOT NULL
);
-- One acceptance hint per application, consumed before the external send.
CREATE TABLE IF NOT EXISTS hub_request_subscribe (
    request_id TEXT PRIMARY KEY,
    openid TEXT NOT NULL,
    template_id TEXT NOT NULL,
    consumed INTEGER NOT NULL DEFAULT 0
);
-- claude-fleet#5795: a person's line for a working slot (fleet.working_limits).
-- A ticket per (principal, ref); the caller re-asks with the same ref to keep
-- its place. fleet_work_line_owners only serializes one person's admissions.
CREATE TABLE IF NOT EXISTS fleet_work_line_owners (principal TEXT PRIMARY KEY, revision BIGINT NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS fleet_work_line (
 principal TEXT NOT NULL, ref TEXT NOT NULL, road TEXT NOT NULL DEFAULT '', label TEXT NOT NULL DEFAULT '',
 enqueued BIGINT NOT NULL, seen BIGINT NOT NULL, admitted BIGINT NOT NULL DEFAULT 0,
 PRIMARY KEY(principal, ref)
);
