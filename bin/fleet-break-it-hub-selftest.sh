#!/bin/bash
# selftest-parts: 3 BREAK_PART
# fleet-break-it-hub-selftest.sh — the BREAK-IT rows whose drill needs none of
# bin/fleet-break-it-selftest.sh's tmux sandbox: a release, the hub's shape and
# its Go-tested halves (placement, leases, invites, trust, the machine agent), a
# refused hub read, admission, and the node's sessions riding a tmux restart / a
# node update (issue #2699). Split out because that script crept past the gate's 240 s
# per-test cap on CI (212–241 s); it sources the cred half's runner
# (BREAK_CRED_LIB=1), and bin/fleet-break-it-selftest.sh's lockstep lint still
# reads the drill_* names here, so a row with no drill (or a drill with no row)
# reds there.
#
#   release-key-outside-train                       bin/fleet-release-key.sh scan (fleet-release-sign.py scan),
#                                                   fleet-doctor.sh (releasekey), release-train.yml; the hub
#                                                   half is fleet_release_sign.go (go test, when a toolchain is)
#   release-key-revoked                             bin/fleet-release-verify.py (trust), fleet-release-fetch.py;
#                                                   tokenledger/shared/release trust.go (go test, when a toolchain is)
#   node-tmux-restart                               bin/fleet-sessions-snapshot.sh → fleet-restore.sh
#   empty-fleet-not-restored                        bin/fleet-sessions-snapshot.sh, fleet-restore.sh --auto
#   empty-fleet-disk-floor                          bin/fleet-restore.sh home_floor_gb, fleet-sessions-snapshot-selftest.sh H2
#   switch-no-session-save                          bin/fleet-node-update.py (one switch, no login entered), conf/home-inputs.list
#   release-unverified                              bin/fleet-release.sh (fleet-release-selftest.sh's sandbox)
#   hub-release-downtime                            .github/actions/hub-release/probe.sh (downtime_seconds),
#                                                   release.sh shape, deploy/k8s/base (2 replicas, rolling,
#                                                   /readyz, preStop, PDB), tokenledger /readyz + /v1/deploy-probe
#                                                   (go test, when a toolchain is here); the kind drill is
#                                                   .github/workflows/hub-rolling.yml
#   hub-release-drops-links                         tokenledger/hub/api link_drain.go (DrainLinks, the 503 while
#                                                   draining), hub/cmd/ccquota hub.go (waits for it); go test, when a
#                                                   toolchain is here; deploy/aws/k3s-box/rollout-drill.sh on a box
#   hub-disk-attach-stuck                           deploy/k8s/base (no PVC), components/sqlite-single,
#                                                   overlays/prod (only RWX OSS claims) when FLEET_DEPLOY_K8S lays it here
#   hub-shape-extra-volume                          .github/actions/hub-release/release.sh shape (the data disk is
#                                                   the claim mounted at /data, not any PVC)
#   box-pressure-evicts-hub                         deploy/k8s/overlays/aws-k3s (priorityclasses.yaml, the hub's,
#                                                   the credential proxy's and the provisioner's priorityClassName),
#                                                   extras/managed-node/render.py (--ops / --door --priority-class;
#                                                   a person's pod names none), deploy/aws/README.md
#   hub-release-store-fills-disk                    tokenledger/hub/api fleet_release.go (prune: Keep, InUse,
#                                                   ReleaseRollbackWindow) + fleet_release_canary.go (ReleasesInUse),
#                                                   hub/cmd/ccquota hub.go (CCQUOTA_FLEET_RELEASE_KEEP); go test
#   hub-mirror-disk-full-loop                       tokenledger/hub/api fleet_release_room.go (makeRoom before
#                                                   MirrorStable downloads, mirrorCache), fleet_upstream.go
#                                                   (upstreamBackoff, ReleaseMirrorTick), fleet_release.go (prune:
#                                                   stale .partial/.dl), version.go (stable_mirror);
#                                                   go test
#   box-disk-near-eviction                          tokenledger/hub/api box_disk_alerts.go (BoxDiskTick, go test),
#                                                   deploy/k8s/overlays/aws-k3s/hub/deployment-env.yaml
#                                                   (CCQUOTA_BOX_DISK_PATH), deploy/aws/README.md («Box disk»)
#   cluster-ops-oom                                 extras/managed-node/render.py (ops_resources: fleet-ops' ceiling)
#   hub-read-refused-silent                         bin/fleet-account.sh (quota_budget_json), fleet-lib.sh
#   report-expired-unseen                           bin/fleet-peer-queue.sh (note · stale · drain), fleet-peer-hand.py,
#                                                   fleet-report-parent.sh (the QUEUED row's `report`)
#                                                   (fleet_hub_auth_note), fleet-doctor.sh (hubauth)
#   node-person-cert-expired                        bin/fleet-hub-write.sh (the node-token door), fleet-lib.sh
#                                                   (fleet_node_pair, fleet_hub_reap), fleet-doctor.sh (personcert);
#                                                   tokenledger/hub/api fleet_write_signed.go (go test)
#   node-paused-still-placed                        bin/fleet-control-read.sh capacity (admit / admit_why / room),
#                                                   fleet_machine_admit, fleet_machine_headroom; the hub half is
#                                                   tokenledger/hub/api judge() (go test, when a toolchain is here)
#   dispatch-wrong-replica                          tokenledger/hub/api node_route.go (fleet_node_conns +
#                                                   /internal/v1/node-write; go test, when a toolchain is here)
#   cred-push-wrong-replica                         tokenledger/hub/api fleet_creds_push.go (BroadcastCreds →
#                                                   /internal/v1/creds-push; go test, when a toolchain is here)
#   cred-user-pod-unlisted                          tokenledger/hub/api fleet_cred_policy.go
#                                                   (userPodNodeAllow; go test, when a toolchain is here)
#   two-hubs-double-refresh                         tokenledger/hub/leader (Leader / Lock), credvault Lease's
#                                                   CrossLock, the three gated loops (go test, when a toolchain is here)
#   github-signin-unreachable                       tokenledger/hub/api github_auth.go (githubExchange) +
#                                                   fleet_relay_cred.go (the /github-oauth/ gate); go test, when a
#                                                   toolchain is here; extras/cred-relay/Caddyfile, overlays/prod
#   entry-dns-follows                               tokenledger/hub/api fleet_entry_dns.go + hub/dns
#                                                   (DNSPod; go test, when a toolchain is here), deploy/k8s/overlays/prod
#   entry-name-unclaimed                            tokenledger/hub/api fleet_entry.go (entryEnsureName) +
#                                                   fleet_entry_dns.go (the *.cf guard); go test, when a toolchain is here
#   account-gh-only-check                           tokenledger/hub/api person.go (isPerson, personRow,
#                                                   personRole, admitPerson) + hub/store hub_users.go
#                                                   (hub_identities, migration 2); go test, when a toolchain is here
#   wechat-first-scan-autocreate                    tokenledger/hub/api wechat_auth.go (handleWeChatCallback,
#                                                   handleWeChatBind) + signin_ways.go; go test, when a toolchain is here
#   fleet-scene-cross                               tokenledger/hub/api wx_scan.go (wxScene, wxScenePoll,
#                                                   wxFinishLogin) + wxgw.go (wxSceneInRange) + hub/store
#                                                   hub_wx_scenes.go; go test, when a toolchain is here
#   wx-relay-forged                                 tokenledger/hub/api wx_relay.go (wxRelayStart,
#                                                   handleWxRelayCB, wxRelaySig) + wx_scan.go (wxLand); go test,
#                                                   when a toolchain is here
#   email-link-replay                               tokenledger/hub/api email_auth.go (handleEmailLink /
#                                                   handleEmailCode) + hub/store hub_signin.go; go test, when here
#   node-token-replayed                             tokenledger/hub/api node_sig.go (nodeAuth) + store,
#                                                   shared/nodesig (Ensure), every door's nodeAuth (#3710)
#                                                   fleet_node_keys.go; bin/fleet_node_sig.py; go test, when here
#   invite-expired                                  tokenledger/hub/api fleet_invites.go + github_auth.go
#                                                   (admitInvite, denyText; go test, when a toolchain is here)
#   remove-pending-machine-gone                     tokenledger/hub/api fleet_account_gone.go (forget
#                                                   machine_gone) + hub/store fleet_accounts.go
#                                                   (CloseAccountMachineGone); bin/fleet-hub-admin.py --machine-gone;
#                                                   go test, when a toolchain is here
#   spare-login-empty                               tokenledger/hub/api fleet_spare.go + fleet_accounts.go
#   spare-stall-silent                              tokenledger/hub/api fleet_spare_alerts.go (SpareAlertTick)
#   spare-refill-session-gate                       tokenledger/hub/api fleet_spare.go (spareMachines; go test, when here)
#                                                   (claimSpare, replenishSpares; go test, when a toolchain is here)
#   lease-unseparated-user                          tokenledger/hub/api fleet_creds.go (credsepGated) + fleet_join.go
#                                                   (/v1/node/self credsep_gate), tokenledger/agent node_credsep.go,
#                                                   bin/fleet-cred-proxy.py (Router.refresh); go test, when a toolchain is here
#   trust-name-borrowed                             tokenledger/hub/api fleet_trust.go (nodeTrust) + fleet_node_desired.go
#                                                   (go test, when a toolchain is here)
#   release-tampered                                tokenledger/hub/api fleet_release.go (ReleaseStore) +
#                                                   shared/release (Build, Fetch, Unpack; go test, when a toolchain is here)
#   node-identity-report-differs                    tokenledger/hub/api node_identity.go (nodeSelf, nodeAdminOK,
#                                                   memberDevice) + hub/store enrolled_user (go test, when a toolchain is here)
#   hub-forwarded-untrusted-peer                    tokenledger/hub/api edge.go (forwardedTrust, proxyPeer,
#                                                   CCQUOTA_TRUSTED_PROXIES; go test, when a toolchain is here)
#   node-identity-machine-report                    tokenledger/hub/api node_identity.go (nodeSelfFrom,
#                                                   machineNameTaken, machineLoginOpen, podEndpoint)
#                                                   (go test, when a toolchain is here)
#   node-identity-device-road                       tokenledger/hub/api fleet_login_node.go (enrollDeviceNode),
#                                                   node_identity.go (operatorEndpoint, ownerlessOperator),
#                                                   fleet.go (recordFleets) + hub/store fleet.go (machineHolderOK)
#                                                   (go test, when a toolchain is here)
#   machine-agent-wrong-login                       tokenledger/hub/api node_machine.go (loginEndpoint, serveMachine)
#                                                   + tokenledger/agent node_machine.go / runas.go (go test, when a toolchain is here)
#   usage-unattributed                              tokenledger/agent (the claude:local pool) + hub/api
#                                                   fleet_usage_silent.go (usage_silent; go test, when a toolchain is here)
#   pool-usage-unattributed                         tokenledger/hub/api fleet_person_budget.go (handleCredProxyUsage,
#                                                   poolUsagePass) + hub/store pool_usage.go + shared/credproxy
#                                                   usage.go (go test, when a toolchain is here)
#   pool-usage-silent                               tokenledger/hub/api fleet_pool_usage_silent.go (notePoolResolve,
#                                                   PoolUsageSilentTick) + hub/credgate resolve.go (resolve) + hub/store
#                                                   pool_usage.go (PoolUsageLastAt; go test, when a toolchain is here)
#   pool-usage-node-dropped                         tokenledger/hub/api fleet_person_budget.go (handleNodeUsage,
#                                                   recordUsage, unownedUsage) + bin/fleet-cred-proxy.py (Budget,
#                                                   Meter.split) + bin/fleet-session-cred.sh (--worker; go test, when a toolchain is here)
#   place-server-down                               fleet_server_down (fleet-lib.sh), fleet-control-read.sh start
#                                                   (exit 8), fleet_control.py (UNAVAILABLE); the hub half is
#                                                   tokenledger/hub/api pickNodeAfter (go test, when here)
#   pool-admit-phantoms                             fleet_session_cap_ok / fleet_admit_reserve / fleet_admit_confirm /
#                                                   fleet_admit_release / fleet_admit_holders (fleet-lib.sh)
#   guide-admission-room                            fleet_machine_admit / _fleet_admit_guide_pass / fleet_guide_tick
#                                                   (fleet-lib.sh), dash-raw-session.sh, fleet-alerts.sh event
#   admit-room-advice                               fleet_machine_admit / _fleet_admit_room_advice /
#                                                   fleet_admit_room_advised (fleet-lib.sh), fleet-control-read.sh
#                                                   capacity; the hub half is fleet_client_place.go pinnedFull (go test)
#   admit-open-window-twice                         fleet_machine_admit / fleet_admit_pending / _fleet_admit_advice_left
#                                                   (fleet-lib.sh), dash-raw-session.sh (the hub's worker_start)
#   linux-admit-host-load                           fleet_machine_admit / _fleet_admit_cpu / _fleet_cgroup_cpu
#                                                   (fleet-lib.sh) on a sandbox cgroup + machine reading
#   linux-admit-burst                               fleet_machine_admit / _fleet_admit_cpu / _fleet_cgroup_cpu_window
#   linux-admit-pod-start                           fleet_machine_admit / fleet_session_cap_ok / _fleet_admit_cpu_advice_note
#                                                   (fleet-lib.sh) on a sandbox cgroup whose counters move
#   mac-admit-load-not-busy                         fleet_machine_admit / _fleet_cpu_busy (fleet-lib.sh),
#                                                   fleet-machine-tasks.py probe (cpu_busy), fleet-control-read.sh capacity
#   pod-disk-node-tmp                               fleet_disk_target (fleet-lib.sh), fleet-diskguard.sh --free /
#                                                   --gate, fleet-alerts.sh (a df shim)
#   hubsess-daemon-nohup                            bin/fleet-hub-sessions.sh (ensure: no nohup; the lock)
#   dist-no-github                                  bin/dist-no-github-selftest.sh (GitHub a black hole: install-sync,
#                                                   client stage, login bootstrap, the updater's follow → the new version)
#   dist-bad-signature                              bin/dist-no-github-selftest.sh bad-signature (the hub's release
#                                                   refused by ccquota → fetch-failed, still the old version, no GitHub)
#   bootstrap-reaches-github                        bin/dist-no-github-selftest.sh --strict bootstrap bootstrap-hub
#                                                   (a new login on a managed machine / with only a hub: no GitHub, #2775)
#   hub-stream-silent                               extras/web-console/src/shared/sessions.ts (watchdog, backoff, poll
#                                                   fallback, by name) + hub/api fleet_stream.go (ping, scope;
#                                                   go test, when a toolchain is here)
#   service-log-cross-login                         tokenledger/hub/api fleet_service_log.go (FleetScope before any
#                                                   node read, one follow per service, masking; go test, when a toolchain
#                                                   is here) + tokenledger/agent node_service_log.go (the register's path only)
#                                                   + the console's ServiceSheet.tsx (403 is a word, by name)
#   dist-publish-tampered                           tokenledger/hub/api fleet_publish.go (POST …/publish: the archive
#                                                   hashed into the commit's tree, OIDC, forward only; go test, when a
#                                                   toolchain is here) + bin/fleet-release-publish.sh (what CI sends)
#   cred-policy-empties-machine                     tokenledger/hub/api fleet_cred_policy.go (credPolicyEmptied,
#                                                   force) + fleet_credproxy.go (noBindWhy); go test, when a toolchain
#                                                   is here; bin/fleet-cred-policy.sh (exit 5, --force), the web editor
#   machine-policy-bypass                           tokenledger/hub/api fleet_machine_policy.go (machineDenied at
#                                                   every door: certs/routes/relay/home, entry keys, placement, lease,
#                                                   session pass, relay cred, fleet_sessions; go test, when a toolchain
#                                                   is here); bin/fleet-machine-policy.sh, fleet-hub-sessions.sh (the
#                                                   disabled row), fleet-connect.py (disabled_die)
#   svc-token-escalate                              tokenledger/hub/api svc.go (svcGate / svcOnly on /v1/svc/,
#                                                   fcs_ tokens hash-only, revoke 401 at the next call; go test, when a
#                                                   toolchain is here), cmd/ccquota/svc.go
#   apply-flood                                     tokenledger/hub/store access_requests.go (the one-pending
#                                                   partial unique index) + hub/api access_requests.go (409, the
#                                                   per-address limit); go test, when a toolchain is here
#   apply-reaches-app                               tokenledger/hub/api not_listed.go + applicant.go (the not-listed
#                                                   sign-ins mint ccq_applicant, Path /apply, read only by
#                                                   applicantFrom); go test, when a toolchain is here
#   notify-leaks-secret                             tokenledger/hub/api wxgw.go (the gate read in one place, errcode
#                                                   only) + notify.go (the one way out: audit / outbox / mail / template
#                                                   carry no secret); go test, when a toolchain is here
#   svc-usage-crosses-tenant                        tokenledger/hub/api svc_usage.go (tenant on the run's pass and
#                                                   pool_usage, fleet.svc_budget / svc_tenant_budget, svcYield,
#                                                   GET /v1/svc/usage; go test, when a toolchain is here)
#   svc-standing-pass-escapes                       tokenledger/hub/api svc_pass.go (POST /v1/svc/pass[/renew] behind
#                                                   pass:issue, codex only, the minting token on the row and re-read at
#                                                   verify, hub/credgate pass.go) + hub/credgate (sessionBind: a standing pass yields at
#                                                   every request); go test, when a toolchain is here
#   svc-standing-claude-unasked                     tokenledger/hub/credgate svcproviders.go (fleet.svc.<n>.providers,
#                                                   codex by default, claude only when opened and asked) + api svc_pass.go
#                                                   + credgate selfpass.go; go test, when a toolchain is here
#   svc-standing-deepseek-unasked                   tokenledger/hub/credgate svcproviders.go (deepseek opened per
#                                                   service, never given unasked beside codex / claude) + api fleet_write.go
#                                                   (a budget to open it) + credgate pass.go (ProviderClosed: usage still
#                                                   filed); go test, when a toolchain is here
#   svc-standing-claude-sticks                      tokenledger/hub/credgate resolve.go (a standing pass's claude
#                                                   resolve is a request boundary: yield re-judged); go test
#   svc-standing-pass-rate                          tokenledger/hub/credgate svcproviders.go svcPassLimit (a standing
#                                                   pass's resolve carries fleet.svc.<n>.pass_rate, default 30/120)
#                                                   + shared/credproxy passrate.go takeAt; go test
#   codex-borrow-double-refresh                     tokenledger/hub/api svc_creds.go (POST /v1/svc/credentials behind
#                                                   creds:lease: codex pool rows the service's allowlist names, access
#                                                   only) + credvault/upstream.go (a borrowed row holds no token, asks
#                                                   the upstream, never refreshes); go test, when a toolchain is here
#   task-runner-crosses-people                      tokenledger/hub/api task_runner.go (/v1/svc/tasks/* behind
#                                                   tasks:run, a pass per turn for the task's own person and agent,
#                                                   revoked at its end; the off switch) + store/runner_tasks.go
#                                                   (claim under the person's and the global limit); go test
#   task-runner-claude-in-ack                       tokenledger/hub/api task_runner_sites.go (a runner's pool from its
#                                                   word OR fleet.task_runner.ack_runners, ack ⇒ codex only, cn
#                                                   fallback to aws) + store/runner_sites.go / runner_tasks.go (no
#                                                   Claude row on ack, the claim's UPDATE guard); go test
#   task-runner-light-escapes                       tokenledger/hub/api task_runner_engine.go (the engine switch,
#                                                   escalate once, light→full fallback) + extras/task-runner
#                                                   src/light.ts (no shell, no files) / src/ssrf.ts (web_fetch's
#                                                   gate); go test + node --test, when they are here
#   preview-blocks-cluster-hub                      tokenledger/hub/api preview.go (previewClusterHost: in-cluster
#                                                   Service names served as the hub with previews on); go test, when a
#                                                   toolchain is here
#   trial-transcript-cross                          tokenledger/hub/api fleet_try_slot.go (trialKeepConvo /
#                                                   trialSeed: sealed per principal, opened only as the session's own)
#                                                   + credvault SealPerson + extras/web-chat server.mjs (/api/export,
#                                                   /api/import); go test when a toolchain is here, node for the webchat
#   trial-dirty-handout                             tokenledger/hub/api fleet_try_budget.go (endTrial → remove →
#                                                   #3504's reset, trialGiveBack → store.HandOffWash) + fleet_recycle.go
#                                                   applyReset; go test
#   trial-pause-not-recycled                        tokenledger/hub/api fleet_try_budget.go (trialWashable: a failed
#                                                   / unknown seat goes back too; SweepTrialStragglers off the patrol)
#                                                   + hub/store fleet_trials.go (ReclaimedTrialsHolding); go test
#   trial-slot-held                                 tokenledger/hub/api fleet_try_slot.go (SweepTrialSlots on the
#                                                   15 s alerts tick: hidden 120 · idle 240, + #4059's budget); go test
#   trial-idle-while-opening                        tokenledger/hub/api fleet_try_slot.go (trialSlotVerdict: idle
#                                                   from ready_at, open_slow 300 → store.RequeueTrial); go test
#   spare-ready-unverified                          bin/fleet-login-ready.sh (cred · home · reply, as the login) ←
#                                                   fleet-login-new.sh 8c / fleet-login-reset.sh → the agent's readyResult →
#                                                   tokenledger fleet_spare.go (recordAccountCheck / spareChecked) + store
#                                                   ClaimSpare's spareCheckedSQL; the script for real, go test
#   spare-ready-lease-inflight                      tokenledger/hub/api fleet_login_node.go (principalForLease /
#                                                   leaseInFlight on the lease · session-pass · relay roads) + store
#                                                   AccountOpInFlight; go test
#   spare-check-cred-denied                         tokenledger/hub/api fleet_spare_cred.go (spareUserAllow in
#                                                   credPolicyFor: fleet.spare.cred_allow, only while the spare's
#                                                   own op is in flight) + store SpareOpInFlight; go test
#   spare-cutoff-held                               tokenledger/hub/api fleet_spare_cutoff.go (spareCutOffRetry /
#                                                   healCutOffSpares in replenishSpares) + control.AccountCutOffMark
#                                                   in the agent's cutOffResult; go test
#   trial-no-subscription                           tokenledger/hub/api fleet_trial_cred.go (trialUserAllow in
#                                                   credPolicyFor: fleet.trial.cred_allow; [] ⇒ trialHold nosub;
#                                                   convertTrial writes the member's own list); go test
#   cluster-pod-claude-leak                         tokenledger/hub/api fleet_cred_pod.go (podProvidersOf in
#                                                   credPolicyOf: fleet.cred_pod_providers, default codex, on u-* /
#                                                   fleet-linux-*); go test, when a toolchain is here
#   trial-host-no-spare                             tokenledger/hub/api fleet_accounts.go (trialMachine: only
#                                                   machines with a ready spare) + fleet_try.go (no_spare,
#                                                   trial_no_spare); go test, when a toolchain is here
#   trial-scan-forged                               tokenledger/hub/api wx_trial_scan.go (handleWxTrialScan: the
#                                                   internal token, the fleet-trial range); go test
#   trial-code-burst                                tokenledger/hub/api wx_trial_scan.go (trialBurstCheck:
#                                                   fleet.qr.burst pauses the code, trial_code_burst); go test
#   credgate-down                                   tokenledger/hub/credgate remote.go (Unavailable), the hub's
#                                                   cred_remote.go; a core process + a hub (api TestCredgateE2E)
#   credgate-claim-replay                           tokenledger/hub/credgate/server server.go (gate: key → scope →
#                                                   claims → replay), claims.go (Replay, RequestHash); go test
#   credgate-resolve-body-cap                       tokenledger/hub/credgate/server server.go (proxyBodyMax,
#                                                   readJSONMax), hub/api fleet_credproxy.go (readOptionalJSONMax),
#                                                   shared/credproxy continuation.go (ResolveBodyMax,
#                                                   MaxCodexReferences); go test
#   credgate-key-revoked                            tokenledger/hub/credgate caller.go (KeyAuth, CallerKeyTTL),
#                                                   remote.go (a refusal is Unavailable); go test
#   credgate-refresh-via-node-remote                tokenledger/hub/cmd/ccquota credgate.go (credgateRefreshCheck,
#                                                   in `credgate serve` and the hub's switch); go test
#   credgate-remote-hub-pass                        tokenledger/hub/api task_runner.go (runnerPassRemote), svc_runner.go,
#                                                   cred_remote.go (hubPassEndRemote); credgate pass.go (MintPass's
#                                                   svc / tenant / run); go test
#   credgate-proxy-key-leaked                       tokenledger/hub/credgate/server server.go (proxy: the four gates),
#                                                   shared/credproxy coreclaims.go (the proxy's signer); go test
#   credgate-narrow-reads-other                     tokenledger/hub/credgate/server subjects.go (ownBudgetDocs),
#                                                   credgate callerbudget.go, cmd/ccquota credgate.go (key mint,
#                                                   --another-full-range); go test
#   credgate-replay-restart                         tokenledger/hub/credgate/server server.go (spend: credgate_seen),
#                                                   hub/store credgate_seen.go; go test
#   credgate-error-text-wire                        tokenledger/hub/credgate wire.go (EncodeError),
#                                                   credgate/server scrub.go, scrubstore_gen.go; go test
#   credgate-usage-callback-abuse                   tokenledger/hub/credgate/server usage.go, server.go
#                                                   (proxyUsage); go test
#   credgate-usage-mark-unstored                    tokenledger/hub/credgate/server usage.go (markKey),
#                                                   hub/store credgate_seen.go (credgateSeenKey); go test
#   credgate-unknown-key-flood                      tokenledger/hub/credgate/server keylimit.go, server.go
#                                                   (key → body → claims); go test
#   credgate-remote-renew                           tokenledger/hub/api fleet_session_cred.go (nodePassClaims:
#                                                   renew / inspect carry Sub); credgate pushed.go; go test
#   credgate-push-lag                               tokenledger/hub/api cred_push.go (RunCredPush's wake, backoff,
#                                                   credPushHealth), cred_ensure.go (ensuringCore); store
#                                                   cred_docs_gen.go; go test
#   credgate-cutover-hub-sealed                     tokenledger/hub api hub_reseal.go (ResealHub), store
#                                                   hub_sealed.go, cmd/ccquota credgate_reseal.go; go test
#   credgate-push-replicas                          tokenledger/hub/api cred_push.go (pushPass: credgate_push_seq,
#                                                   uncached read, stale ⇒ re-read); store cred_docs_gen.go; go test
#   credgate-counter-back                           tokenledger/hub/api cred_push.go (floorAt, wentBack),
#                                                   cred_ensure.go (credSeqBehind); credgate/server server.go
#                                                   (floor near the table: FloorAhead); go test
#   credgate-floor-slow-core                        tokenledger/hub/api cred_ensure.go (floorAt: the caller's
#                                                   wait, credFloorReadMin; the bump's estimate); go test
#   credgate-remote-svc-mint                        tokenledger/hub/api svc_runner.go (svcRemoteMintFailed,
#                                                   svcCoreUnavailable), store ReturnSvcRun; go test
#   credgate-remote-svc-door                        tokenledger/hub/api svc_pass.go, svc_creds.go, svc_check.go,
#                                                   cred_push.go (svcStandingDoc); credgate pushed.go
#                                                   (svcTokenRevoked); store svc.go; go test
#   credgate-cutover-unmoved                        tokenledger/hub store credmove.go (CredMove), cmd/ccquota
#                                                   credgate_migrate.go; go test
#   hub-move-task-number-collision                  tokenledger/hub store hubmove.go (HubMove: renumber, counter,
#                                                   endpoint mapping, short bounded lock, newer wins),
#                                                   cmd/ccquota db_move_principals.go,
#                                                   api fleet_accounts.go (fleet.auto_assign.<principal>); go test
#   credgate-remote-quota-unread                    tokenledger/hub/credgate quotaread.go (QuotaReader); api
#                                                   cred_quota_remote.go (fileCoreQuotaRead); go test
#
# Each prints `PASS <id> <secs>s ≤<cap>s <what came back>` like its parent.
# BREAK_KEEP=1 keeps the work dir; BREAK_ONLY narrows to those ids.
# shellcheck disable=SC2034  # CAP / SECS / WHY / WHAT are read by the sourced runner
set -uo pipefail
BIN="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=fleet-break-it-cred-selftest.sh
BREAK_CRED_LIB=1 . "$BIN/fleet-break-it-cred-selftest.sh"
# The deployment's own prod overlay (claude-fleet#3630): ours lives in a private
# deploy repo that hub-deploy lays over deploy/k8s. FLEET_DEPLOY_K8S names such a
# laid-over k8s/ tree; with none here the drills' prod clauses are skipped
# (hub-deploy's render-check.sh --need-prod renders it on every release).
PROD_K8S=${FLEET_DEPLOY_K8S:-$ROOT/deploy/k8s}
PROD_OVL="$PROD_K8S/overlays/prod"
PROD_GONE='生产覆盖层在私有部署仓库（#3630），这台没有：那一半由 hub-deploy 叠上后核对'

# ---- release-unverified (#2483, EPIC #2482 C3): `fleet release` runs the whole
# road — CI, the move, the hub, every machine, this machine — and stops at the
# first step that fails. The sandbox is bin/fleet-release-selftest.sh's (a real
# bare repo + the real fleet-stable.sh; fake gh, hub, roster, machines, local
# install-sync and doctor): a red check refuses and is named, a release logs every
# machine's arrival, a machine that never follows is named, this machine's
# rejection moves stable back by itself.
drill_release_unverified() {
  CAP=60; local t0 out
  t0=$(now)
  out=$(bash "$BIN/fleet-release-selftest.sh" 2>&1) || { WHY="$(printf '%s\n' "$out" | grep -m 3 '^FAIL' | tr '\n' '|')"; return 1; }
  SECS=$(since "$t0")
  WHAT="fleet release：CI 红拒发并点名；发布逐台记到位时间；没跟上的机器点名；本机体检拒了自动退回 stable"
}

# ---- hub-release-downtime (#2125, EPIC #2119 C6): a hub release used to be
# 30–60 s of the whole site down (Recreate on one SQLite disk), and nobody
# measured it. Now every release is measured — probe.sh, once a second, /healthz
# + a write; a fake hub that goes down for ~3 s must read downtime_seconds ≥ 2,
# one that stays up must read 0 — and the base is the rolling shape that makes
# it 0 (two replicas, maxUnavailable 0, /readyz, preStop, a PDB), whose hub half
# is go-tested here when a toolchain is. The real thing (kind, two replicas +
# Postgres, three releases, a deleted pod, a broken release + rollback) is CI's
# hub-rolling.yml; this checks it is there and runs drill.sh.
drill_hub_release_downtime() {
  CAP=60; local t0 sc="$WORK/hrd" probe="$ROOT/.github/actions/hub-release/probe.sh" port='' hpid out out2 down1 rc f
  f="$ROOT/deploy/k8s/base/deployment.yaml"
  [ -f "$probe" ] || { WHY="no availability probe (${probe#$ROOT/})"; return 1; }
  grep -q '^  replicas: 2$' "$f" || { WHY="the base is not two replicas"; return 1; }
  grep -q '^    type: RollingUpdate$' "$f" && grep -q '^      maxUnavailable: 0$' "$f" || { WHY="the base does not roll with maxUnavailable 0"; return 1; }
  grep -q 'path: /readyz' "$f" || { WHY="the base's readiness is not /readyz"; return 1; }
  grep -q 'preStop:' "$f" || { WHY="the base has no preStop"; return 1; }
  grep -q 'minAvailable: 1' "$ROOT/deploy/k8s/base/pdb.yaml" 2>/dev/null || { WHY="the base has no PodDisruptionBudget"; return 1; }
  grep -q 'downtime_seconds' "$ROOT/.github/workflows/hub-deploy.yml" || { WHY="hub-deploy's summary has no downtime_seconds"; return 1; }
  grep -q 'overlays/kind/drill.sh' "$ROOT/.github/workflows/hub-rolling.yml" 2>/dev/null || { WHY="no kind drill in CI (hub-rolling.yml → drill.sh)"; return 1; }
  mkdir -p "$sc"
  cat > "$sc/hub.py" <<'PY2'
import os, signal, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
signal.alarm(int(sys.argv[2]))
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self):
        up = open(sys.argv[3]).read().strip() == "up"
        self.send_response(200 if up else 503); self.send_header("Content-Length", "0"); self.end_headers()
    def do_GET(self): self.reply()
    def do_POST(self): self.reply()
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1] + ".tmp", "w").write(str(srv.server_address[1])); os.replace(sys.argv[1] + ".tmp", sys.argv[1])
srv.serve_forever()
PY2
  echo up > "$sc/mode"
  python3 "$sc/hub.py" "$sc/port" "$((CAP + 30))" "$sc/mode" 2>"$sc/hub.err" & hpid=$!
  for _ in $(seq 1 300); do [ -s "$sc/port" ] && break; sleep 0.1; done
  { read -r port < "$sc/port"; } 2>/dev/null
  [ -n "$port" ] || { kill "$hpid" 2>/dev/null; WHY="the fake hub did not start: $(tail -2 "$sc/hub.err" | tr '\n' ' ')"; return 1; }
  t0=$(now)
  # a Recreate release: up, ~3 s of 503, up again
  sh "$probe" "http://127.0.0.1:$port" "$sc/stop1" 30 > "$sc/p1.log" 2>&1 &
  sleep 2; echo down > "$sc/mode"; sleep 3; echo up > "$sc/mode"; sleep 2; touch "$sc/stop1"
  for _ in $(seq 1 50); do tail -1 "$sc/p1.log" | grep -q '^probes=' && break; sleep 0.1; done
  out=$(tail -1 "$sc/p1.log")
  case "$out" in "probes="*" downtime_seconds="[2-6]" write_unsupported=0") ;; *)
    kill "$hpid" 2>/dev/null; WHY="~3 s of 503 read as [$out], want downtime_seconds 2–6"; return 1 ;; esac
  down1=${out#*downtime_seconds=}; down1=${down1%% *}
  grep -q '^DOWN .* healthz=503 write=503' "$sc/p1.log" || { kill "$hpid" 2>/dev/null; WHY="the probe named no DOWN second"; return 1; }
  # a rolling release: up throughout
  sh "$probe" "http://127.0.0.1:$port" "$sc/stop2" 30 > "$sc/p2.log" 2>&1 &
  sleep 3; touch "$sc/stop2"
  for _ in $(seq 1 50); do tail -1 "$sc/p2.log" | grep -q '^probes=' && break; sleep 0.1; done
  kill "$hpid" 2>/dev/null; wait "$hpid" 2>/dev/null
  out2=$(tail -1 "$sc/p2.log")
  case "$out2" in "probes="[1-9]*" downtime_seconds=0 write_unsupported=0") ;; *) WHY="a hub up throughout read as [$out2]"; return 1 ;; esac
  go_half '^(TestReadyzAndDeployProbe|TestReadyFollowsTheMigrations|TestShutdownGrace)$' ./hub/api ./hub/store ./hub/cmd/ccquota; case $? in
    0) WHAT="停 ~3 秒的发布读出 downtime_seconds=${down1}；一直在的读 0；base 两份滚动 + /readyz + preStop + PDB；/readyz 与写探测、关停宽限 go test 绿；真两份 + Postgres 的三次发布 / 删 pod / 回退在 CI hub-rolling" ;;
    1) return 1 ;;
    2) WHAT='探测读数对（停 ~3 秒 ≥2、一直在 0）；base 是滚动形态；入口的 Go 测试在这台没有模块缓存——Go 门跑它们' ;;
    3) WHAT='探测读数对（停 ~3 秒 ≥2、一直在 0）；base 是滚动形态；没有 go：Go 门跑 /readyz 测试' ;;
  esac
  SECS=$(since "$t0")
}

# ---- hub-release-drops-links (task PNWW): a node link is a hijacked
# websocket, so http.Server.Shutdown neither waits for nor closes it — a rolling
# release exited the replica under every link it held (EOF), its cleanup never
# ran, and the process even returned the moment Serve did, before the grace.
# A draining replica now closes its links with 1012, waits for their sessions'
# own end, refuses new connects with 503, and the hub waits for its Shutdown;
# a single hub (the sqlite shape) is untouched.
drill_hub_release_drops_links() {
  CAP=120; local t0 d="$ROOT/tokenledger/hub"
  t0=$(now)
  grep -q 'func (s \*Server) DrainLinks(' "$d/api/link_drain.go" 2>/dev/null || { WHY="the hub has no DrainLinks (api/link_drain.go)"; return 1; }
  grep -q 'StatusServiceRestart' "$d/api/link_drain.go" || { WHY="a drained link is not closed with 1012"; return 1; }
  grep -q 'refuseWhileDraining(w)' "$d/api/nodes.go" || { WHY="a draining replica still takes new node links"; return 1; }
  grep -q 'srv.DrainLinks(shutdownCtx)' "$d/cmd/ccquota/hub.go" || { WHY="the hub's stop does not drain its links"; return 1; }
  grep -q '<-stopped' "$d/cmd/ccquota/hub.go" || { WHY="the hub returns before its Shutdown is done"; return 1; }
  WHAT='排空的副本：链接 1012 关、等每个会话自己收尾、新连接 503；进程等 Shutdown 完再退；单份入口不变（Go 门跑 TestDrainLinks*）'
  go_half '^TestDrainLinks' ./hub/api; case $? in
    0) WHAT='两份副本：排空的一份把两条链接 1012 关掉、等会话收尾（名册摘掉、记 hub_shutdown）、新连接 503 + Retry-After，下一次拨号落在另一份；单份入口照常接（go test）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- hub-disk-attach-stuck (#2125): a release or a rebuilt pod stuck in
# ContainerCreating on the cloud disk's detach/attach (RUNBOOK, 2026-09-13).
# The rolling shape mounts no disk at all; the disk lives only in the single
# SQLite shape's component, which production dropped at the switch (#2215).
drill_hub_disk_attach_stuck() {
  CAP=30; local t0 b="$ROOT/deploy/k8s/base" c="$ROOT/deploy/k8s/components/sqlite-single" r
  t0=$(now)
  if grep -l 'persistentVolumeClaim\|kind: PersistentVolumeClaim' "$b"/*.yaml >/dev/null 2>&1; then
    WHY="the base still has a disk: $(grep -l 'persistentVolumeClaim\|kind: PersistentVolumeClaim' "$b"/*.yaml | tr '\n' ' ')"; return 1
  fi
  grep -q 'kind: PersistentVolumeClaim' "$c/pvc.yaml" 2>/dev/null || { WHY="the single SQLite shape lost its disk (${c#$ROOT/}/pvc.yaml)"; return 1; }
  if command -v kubectl >/dev/null 2>&1 && r=$(kubectl kustomize "$b" 2>/dev/null); then
    case "$r" in *PersistentVolumeClaim*|*claimName*) WHY="the base render mounts a disk"; return 1 ;; esac
    if [ ! -f "$PROD_OVL/kustomization.yaml" ]; then
      WHAT="base 的渲染没有盘（库在 Postgres），盘只在单份形态的组件里（回滚用）；$PROD_GONE"; SECS=$(since "$t0"); return 0
    fi
    r=$(kubectl kustomize "$PROD_OVL" 2>/dev/null) || { WHY="the prod overlay does not render"; return 1; }
    case "$r" in *"kind: PersistentVolumeClaim"*) WHY="prod still mounts a disk after the switch (the render creates a claim)"; return 1 ;; esac
    # A claim prod mounts is no cloud disk only when the overlay declares it as
    # an RWX OSS volume (ossfs: a network mount, nothing to detach/attach) — the
    # /releases volume of #2366; any other claim is a disk that can stick.
    local cl pv nr=0
    for cl in $(printf '%s\n' "$r" | sed -n 's/^[[:space:]]*claimName:[[:space:]]*//p'); do
      pv=$(grep -l "^  name: $cl\$" "$PROD_OVL"/*.yaml 2>/dev/null | head -1)
      if [ -z "$pv" ] || ! grep -q 'ReadWriteMany' "$pv" || ! grep -q 'driver: ossplugin.csi.alibabacloud.com' "$pv" \
         || grep -q 'diskplugin' "$pv"; then
        WHY="prod still mounts a disk after the switch (claim $cl is not a declared RWX OSS volume)"; return 1
      fi
      nr=$((nr + 1))
    done
    WHAT="base 与生产的渲染都没有盘（库在 Postgres），盘只在单份形态的组件里（回滚用）；生产挂的 $nr 个卷是 OSS（RWX，无挂盘）"
  else
    WHAT='base 没有盘（按文件核对；没有 kubectl 不渲染），盘只在单份形态的组件里'
  fi
  SECS=$(since "$t0")
}

# ---- hub-shape-extra-volume (#2384): the release's shape check counted ANY
# persistentVolumeClaim as the SQLite data disk, so the rolling (Postgres) prod
# with its RWX /releases volume (#2366) read as a broken sqlite shape and every
# hub-deploy went red. The data disk is the claim mounted at /data; another
# claim (an RWX shared volume) is no disk — and every refusal still holds.
drill_hub_shape_extra_volume() {
  CAP=20; local t0 rel="$ROOT/.github/actions/hub-release/release.sh" d="$WORK/hsv" k got want
  t0=$(now); mkdir -p "$d"
  python3 - "$d" <<'PY2' || { WHY="could not write the renders"; return 1; }
import json, os, sys
out = sys.argv[1]
def render(kind, extra=False, replicas=None, strat=None, dburl=None, pdb=None):
    pg = kind == 'postgres'
    c = {'name': 'ccquota', 'env': [], 'volumeMounts': []}
    vols = []
    if pg if dburl is None else dburl: c['env'].append({'name': 'CCQUOTA_DB_URL', 'value': 'x'})
    if pg:
        c['readinessProbe'] = {'httpGet': {'path': '/readyz'}}
        c['lifecycle'] = {'preStop': {'exec': {'command': ['sleep', '5']}}}
    else:
        c['volumeMounts'].append({'name': 'data', 'mountPath': '/data'})
        vols.append({'name': 'data', 'persistentVolumeClaim': {'claimName': 'ccquota-data'}})
    if extra:
        c['volumeMounts'].append({'name': 'releases', 'mountPath': '/releases'})
        vols.append({'name': 'releases', 'persistentVolumeClaim': {'claimName': 'ccquota-releases'}})
    spec = {'replicas': replicas if replicas is not None else (2 if pg else 1),
            'strategy': strat or ({'type': 'RollingUpdate', 'rollingUpdate': {'maxUnavailable': 0}} if pg else {'type': 'Recreate'}),
            'template': {'spec': {'containers': [c], 'volumes': vols}}}
    docs = [{'kind': 'Deployment', 'metadata': {'name': 'ccquota-hub'}, 'spec': spec}]
    if pg if pdb is None else pdb: docs.append({'kind': 'PodDisruptionBudget', 'metadata': {'name': 'ccquota-hub'}})
    return docs
cases = {
    'pg-extra': render('postgres', extra=True),
    'pg': render('postgres'),
    'sqlite': render('sqlite'),
    'sqlite-extra': render('sqlite', extra=True),
    'sqlite-2': render('sqlite', replicas=2),
    'sqlite-roll': render('sqlite', strat={'type': 'RollingUpdate'}),
    'sqlite-dburl': render('sqlite', dburl=True),
    'sqlite-pdb': render('sqlite', pdb=True),
    'pg-1': render('postgres', extra=True, replicas=1),
    'pg-nodb': render('postgres', extra=True, dburl=False),
}
for k, docs in cases.items():
    with open(os.path.join(out, k + '.json'), 'w') as f:
        for x in docs: f.write(json.dumps(x) + '\n')
PY2
  for k in 'pg-extra:mode=postgres' 'pg:mode=postgres' 'sqlite:mode=sqlite' 'sqlite-extra:mode=sqlite' \
           'sqlite-2:replicas 2' 'sqlite-roll:strategy RollingUpdate' 'sqlite-dburl:CCQUOTA_DB_URL (half' \
           'sqlite-pdb:PodDisruptionBudget on one' 'pg-1:replicas 1 (want' 'pg-nodb:no CCQUOTA_DB_URL'; do
    want=${k#*:}; k=${k%%:*}
    got=$(bash "$rel" shape "$d/$k.json" 2>&1)
    case "$want" in
      mode=*) [ "$got" = "$want" ] || { WHY="$k read as [$(printf '%s' "$got" | tr '\n' ' ')], want $want"; return 1; } ;;
      *) case "$got" in *"$want"*) ;; *) WHY="$k was not refused for '$want': [$(printf '%s' "$got" | tr '\n' ' ')]"; return 1 ;; esac ;;
    esac
  done
  WHAT='滚动形态 + 一块 RWX 额外卷读作 mode=postgres；挂 /data 的那块才是数据盘；单份形态的四条拒绝、滚动形态的拒绝照旧'
  SECS=$(since "$t0")
}

# ---- box-pressure-evicts-hub (2026-11-26): the one-node k3s box ran short of
# disk and the kubelet evicted every pod, the hub with the people's pods — no
# pod named a PriorityClass, so nothing ranked the hub above them. The box's
# render must rank them: every Deployment it applies names a class of the same
# render, above 0, never the global default (a person's pod would take it),
# preempting (a hub pod that must be placed again on a full node does not wait
# behind people's pods), the hub's above the control services'; render.py's
# fleet-ops and door take the class by flag, the README's commands pass it (a
# re-render must not drop it), and a person's pod never names one.
drill_box_pressure_evicts_hub() {
  CAP=30; local t0 o="$ROOT/deploy/k8s/overlays/aws-k3s" rp="$ROOT/extras/managed-node/render.py" r out k
  local img="example/image@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  t0=$(now)
  if command -v kubectl >/dev/null 2>&1 && r=$(kubectl kustomize "$o" 2>/dev/null); then
    out=$(printf '%s\n' "$r" | python3 -c '
import re, sys
docs = [d for d in re.split(r"(?m)^---\s*$", sys.stdin.read()) if d.strip()]
def one(rx, d):
    m = re.search(rx, d, re.M)
    return m.group(1) if m else ""
classes, deps = {}, {}
for d in docs:
    kind, name = one(r"^kind: (\S+)", d), one(r"^  name: (\S+)", d)
    if kind == "PriorityClass":
        classes[name] = (int(one(r"^value: (\d+)", d) or 0), one(r"^preemptionPolicy: (\S+)", d), one(r"^globalDefault: (\S+)", d))
    elif kind == "Deployment":
        deps[name] = one(r"^      priorityClassName: (\S+)", d)
want = ("ccquota-hub", "fleet-credproxy", "fleet-provisioner")
for n in want:
    if n not in deps:
        sys.exit("the render has no Deployment %s" % n)
for n, c in sorted(deps.items()):
    if not c:
        sys.exit("Deployment %s names no PriorityClass: under node pressure it is evicted with the people\x27s pods" % n)
    if c not in classes:
        sys.exit("Deployment %s names PriorityClass %s, which the render does not make (the pod would be refused)" % (n, c))
    v, pre, glob = classes[c]
    if v <= 0:
        sys.exit("PriorityClass %s is %d: not above a person\x27s pod (0)" % (c, v))
    if glob == "true":
        sys.exit("PriorityClass %s is the global default: every person\x27s pod would take it" % c)
    if pre == "Never":
        sys.exit("PriorityClass %s never preempts: on a full node its pod waits behind the people\x27s pods" % c)
hub = classes[deps["ccquota-hub"]][0]
for n in want[1:]:
    if classes[deps[n]][0] >= hub:
        sys.exit("%s is not below the hub (%d >= %d)" % (n, classes[deps[n]][0], hub))
print(deps["fleet-credproxy"])
' 2>&1) || { WHY="$out"; return 1; }
  else
    # no kubectl here: the sources say the same (the PR check renders them)
    grep -q '^  - priorityclasses.yaml$' "$o/kustomization.yaml" 2>/dev/null \
      && grep -q '^      priorityClassName: fleet-hub$' "$o/hub/deployment-env.yaml" \
      && grep -q '^      priorityClassName: fleet-control$' "$o/workers/credproxy/deployment-env.yaml" \
      && grep -q 'path: /spec/template/spec/priorityClassName' "$o/workers/kustomization.yaml" \
      || { WHY="the box's overlay ranks nothing above the people's pods (no PriorityClass on the hub / credential proxy / provisioner)"; return 1; }
    out=fleet-control
  fi
  for k in "--ops drill-cluster" "--door"; do
    # shellcheck disable=SC2086  # two words on purpose
    r=$(python3 "$rp" $k --image "$img" --hub https://hub.example.com --priority-class "$out" 2>&1) \
      || { WHY="render.py $k --priority-class $out failed: $(printf '%s' "$r" | tail -1)"; return 1; }
    case "$r" in *"\"priorityClassName\": \"$out\""*) ;; *) WHY="render.py $k drops --priority-class"; return 1 ;; esac
    # shellcheck disable=SC2086
    r=$(python3 "$rp" $k --image "$img" --hub https://hub.example.com 2>&1) || { WHY="render.py $k failed"; return 1; }
    case "$r" in *priorityClassName*) WHY="render.py $k names a PriorityClass a cluster without one would refuse"; return 1 ;; esac
  done
  local up="--image $img --hub https://hub.example.com --storage-class local-path --user-pod u-drill1 --login fleetu7 --uid 10002 --cred-central http://fleet-credproxy.fleet-workers.svc.cluster.local"
  # shellcheck disable=SC2086  # the words on purpose
  python3 "$rp" $up --priority-class "$out" >/dev/null 2>&1 \
    && { WHY="a person's pod takes the control services' PriorityClass $out: nothing is ranked above it any more"; return 1; }
  # shellcheck disable=SC2086
  r=$(python3 "$rp" $up 2>&1) || { WHY="render.py --user-pod failed: $(printf '%s' "$r" | tail -1)"; return 1; }
  case "$r" in *priorityClassName*) WHY="a person's pod names a PriorityClass unasked"; return 1 ;; esac
  # a person's own class (claude-fleet#5794) sits below the hub's and evicts nobody
  python3 - "$ROOT/deploy/k8s/overlays/aws-k3s/priorityclasses.yaml" <<'PY2' || { WHY="fleet-user-keep is not below every control class, or may preempt"; return 1; }
import re, sys
docs = open(sys.argv[1]).read().split("\n---")
v = {}
for d in docs:
    m = re.search(r"name: *([\w-]+)", d); n = re.search(r"^value: *(\d+)", d, re.M)
    if m and n:
        v[m.group(1)] = (int(n.group(1)), "preemptionPolicy: Never" in d)
k = v.get("fleet-user-keep")
sys.exit(0 if k and k[1] and all(k[0] < x[0] for n, x in v.items() if n != "fleet-user-keep") else 1)
PY2
  [ "$(grep -c -- "--priority-class $out" "$ROOT/deploy/aws/README.md")" -ge 2 ] \
    || { WHY="deploy/aws/README.md's fleet-ops / door commands do not pass --priority-class $out: the next re-render drops it"; return 1; }
  WHAT="盒子的渲染：入口、凭据代理、provisioner 各带优先级类（入口最高、不是全局默认、可抢占），render.py 的 fleet-ops / 门按参数带上、README 的命令带着；个人 pod 不带（默认 0），带控制服务的优先级类直接拒；它自己的 fleet-user-keep 低于所有控制服务、不抢占"
  SECS=$(since "$t0")
}

# ---- hub-release-store-fills-disk (2026-11-26): the release store kept the
# newest 10 releases, 8–9 G each, on a local-path claim the box does not bound
# — it filled the root disk and the kubelet evicted the hub. The store keeps
# CCQUOTA_FLEET_RELEASE_KEEP (default 3) and, whatever that says, never the
# stable, a release being built, the one the canary's hold keeps the rest on,
# one a live machine or pod runs, or one replaced inside the rollback window.
# The Go half is the prune itself; the shell half: the key is in the one list.
drill_hub_release_store_fills_disk() {
  CAP=120; local t0
  t0=$(now)
  grep -q '^#   CCQUOTA_FLEET_RELEASE_KEEP ' "$ROOT/conf/fleet.conf.reference" \
    || { WHY="conf/fleet.conf.reference does not list CCQUOTA_FLEET_RELEASE_KEEP"; return 1; }
  WHAT='发布包仓库默认留 3 个（CCQUOTA_FLEET_RELEASE_KEEP）；stable、在建、金丝雀留住的上一版、在线机器 / pod 在跑的、回退窗口内的永不删（Go 门验证）'
  go_half '^(TestReleaseKeepFromEnv|TestReleasePruneDefaultKeepsThree|TestReleasePruneKeepsInUse|TestReleasePruneKeepsRollbackWindow|TestReleasesInUse)$' ./hub/api ./hub/cmd/ccquota; case $? in
    0) WHAT='go test：默认留 3 个、坏值按 3；stable、金丝雀留住的上一版、在线机器 / pod 在跑的、回退窗口内的都留，窗口外的照删' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- hub-mirror-disk-full-loop (2026-12-08, issue #5882): the home hub's
# release store (it follows core.tokenman.io) had no room for the next ~6 GB
# release; it prunes only after a release lands, so it downloaded the same
# bundle every ~7 minutes, died on ENOSPC and started over — 1.24 TB in a day.
# Before a mirror downloads, the store makes room (the releases prune may
# remove, oldest first, past Keep) or, when nothing may go, downloads nothing.
drill_hub_mirror_disk_full_loop() {
  CAP=120; local t0 f="$ROOT/tokenledger/hub/api/fleet_upstream.go"
  t0=$(now)
  grep -q 'rs.makeRoom(rs.mirrorNeed(m), m.SHA)' "$f" \
    || { WHY="MirrorStable no longer makes room before it downloads: a full store loops again"; return 1; }
  WHAT='跟随上游的入口下载前先腾地方：装不下就删能删的旧包，还不够就不下（Go 门验证）'
  go_half '^(TestUpstreamMirrorMakesRoomFirst|TestUpstreamMirrorNoRoomDownloadsNothing|TestUpstreamMirrorRoomUnreadGoesAhead|TestUpstreamMirrorBacksOff|TestUpstreamMirrorResumesFromCache|TestReleasePruneDropsStaleMirrorLeftovers|TestUpstreamMirrorFailingAlert|TestUpstreamMirrorAlertOffAddsNothing|TestUpstreamMirrorSharesArtifacts)$' ./hub/api; case $? in
    0) WHAT='go test：盘满时先删最老的可删旧包（越过 Keep）再下；全在用就一个产物都不下、不留空目录、stable_problem 说差多少 G；读不了盘照旧下；失败后退避（5 分钟起翻倍、封顶 2 小时），每次失败一行日志带原因；下了一半的从缓存续传（完成的不再下、半个按 Range 接着下），被杀掉留下的 .partial / .dl 过期即删；连续失败 /version 的 stable_mirror 可见、第 3 次起开 release_mirror_failing 推给管理员、落地即关；已有的产物硬链接共用、不再下载' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- box-disk-near-eviction (2026-11-26): the box's one root filesystem
# filled and nothing said so before the kubelet evicted every pod (imagefs
# < 15% free = 85% used on one disk). The hub reads that filesystem through
# CCQUOTA_BOX_DISK_PATH — the box's overlay points it at the local-path release
# claim — and raises box_disk_high (75%) / box_disk_full (80%) once per
# episode; the README says the lines and how to make room.
drill_box_disk_near_eviction() {
  CAP=120; local t0 env="$ROOT/deploy/k8s/overlays/aws-k3s/hub/deployment-env.yaml" rd="$ROOT/deploy/aws/README.md" w
  t0=$(now)
  python3 - "$env" <<'PY' || { WHY="the box's hub does not read its root disk: CCQUOTA_BOX_DISK_PATH must be /releases, the local-path claim's mount"; return 1; }
import re, sys
d = open(sys.argv[1]).read()
m = re.search(r'- name: CCQUOTA_BOX_DISK_PATH\s*\n\s*value: "?([^"\n]+)"?', d)
sys.exit(0 if m and m.group(1) == "/releases" and re.search(r'mountPath: /releases\b', d) and "claimName: ccquota-releases" in d else 1)
PY
  grep -q '^#   CCQUOTA_BOX_DISK_PATH ' "$ROOT/conf/fleet.conf.reference" \
    || { WHY="conf/fleet.conf.reference does not list CCQUOTA_BOX_DISK_PATH"; return 1; }
  for w in '### Box disk' 'box_disk_high' 'box_disk_full' '75%' '80%' '85%' 'crictl rmi --prune' 'CCQUOTA_FLEET_RELEASE_KEEP' 'get pvc -A'; do
    grep -qF -- "$w" "$rd" || { WHY="deploy/aws/README.md «Box disk» lacks [$w]: the person paged has no runbook"; return 1; }
  done
  WHAT='盒子入口读根盘（/releases 的 local-path 卷）；README 写清 75/80/85 与腾盘步骤（Go 门验证告警）'
  go_half '^(TestBoxDiskAlarmEpisodes|TestBoxDiskAlarmOffAddsNothing)$' ./hub/api; case $? in
    0) WHAT='go test：75% 开 box_disk_high、80% 开 box_disk_full，一次跨线一条、回落 2 点才关；不设路径什么都不读；覆盖层与 README 齐' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- cluster-ops-oom (2026-11-26..28): fleet-ops — the one link every
# provisioning ticket rides — was OOM-killed at its 256Mi ceiling three days
# running while sitting near 196 Mi when healthy. Its ceiling leaves room over
# that; its request (what the node is charged) stays small.
drill_cluster_ops_oom() {
  CAP=20; local t0 r out
  t0=$(now)
  r=$(python3 "$ROOT/extras/managed-node/render.py" --ops drill-cluster --hub https://hub.example.com \
        --image "example/image@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" 2>&1) \
    || { WHY="render.py --ops failed: $(printf '%s' "$r" | tail -1)"; return 1; }
  out=$(printf '%s' "$r" | python3 -c '
import json, sys
res = json.load(sys.stdin)["items"][0]["spec"]["template"]["spec"]["containers"][0]["resources"]
def mi(q):
    return int(q[:-2]) * (1024 if q.endswith("Gi") else 1)
lim, req = mi(res["limits"]["memory"]), mi(res["requests"]["memory"])
if lim < 392:
    sys.exit("fleet-ops is capped at %d Mi: under twice the ~196 Mi it uses when healthy (it was OOM-killed at 256)" % lim)
if req > 128:
    sys.exit("fleet-ops requests %d Mi: the node is charged for more than an idle one uses" % req)
print("%d %d" % (req, lim))
' 2>&1) || { WHY="$out"; return 1; }
  WHAT="fleet-ops 的内存上限 ${out#* }Mi（健康时约 196 Mi 的两倍以上），请求 ${out% *}Mi 不变"
  SECS=$(since "$t0")
}

# The node's sessions ride through a tmux restart and a node update (issue #2484):
# each drill runs the selftest that does it for real on an isolated socket / a
# sandboxed updater, so the row and the code it names cannot drift apart.
drill_node_tmux_restart() {
  CAP=90; local t0
  t0=$(now)
  suite_holds fleet-sessions-snapshot-selftest.sh 'kill-server' || return 1
  SECS=$(since "$t0")
  WHAT="save → kill-server → restore：同名同目录同对话回来，已关单 / 已删目录 / fleet-down 的不开（fleet-sessions-snapshot-selftest.sh 真跑，这里按名守住）"
}

# A login with no session open (a China pod can run none, issue #4199): its fleet —
# the home the person views — comes back after a tmux restart all the same.
drill_empty_fleet_not_restored() {
  CAP=60; local t0 out
  sed -n '/^auto_restore()/,/^}/p' "$BIN/fleet-restore.sh" | grep -qF "grep -q '^WIN' \"\$mf\" || continue" \
    && { WHY="fleet-restore.sh --auto still skips a map with no WIN row"; return 1; }
  t0=$(now)
  out=$(FSS_ONLY=H bash "$BIN/fleet-sessions-snapshot-selftest.sh" 2>&1) \
    || { WHY="fleet-sessions-snapshot-selftest H: $(printf '%s' "$out" | grep -m1 FAIL)"; return 1; }
  SECS=$(since "$t0")
  WHAT="没会话的 fleet：save 留下 FLEET 行，kill-server → restore 拉回 home；fleet-down 的不拉；--auto 不跳过无 WIN 的图"
}

# A pod roll dips free disk under the load floor for minutes (issue #4266): an empty
# fleet's home — no load — passes only the ENOSPC floor on its way back.
drill_empty_fleet_disk_floor() {
  CAP=60; local t0 out
  grep -q '^home_floor_gb()' "$BIN/fleet-restore.sh" \
    || { WHY="fleet-restore.sh has no home_floor_gb — an empty fleet's home waits on the load floor"; return 1; }
  t0=$(now)
  out=$(FSS_ONLY=H bash "$BIN/fleet-sessions-snapshot-selftest.sh" 2>&1) \
    || { WHY="fleet-sessions-snapshot-selftest H2: $(printf '%s' "$out" | grep -m1 FAIL)"; return 1; }
  SECS=$(since "$t0")
  WHAT="空闲盘低于负载线（5 GB < 12）：没会话的 fleet 照样拉回 home，restore 和 --auto 都是；0 GB 不拉；有会话的仍挡"
}

drill_switch_no_session_save() {
  CAP=90; local t0 out
  t0=$(now)
  out=$(python3 -W ignore::ResourceWarning "$BIN/fleet-node-update-selftest.py" --drill-one-switch 2>&1) \
    || { WHY="fleet-node-update J_OneSwitch: $(printf '%s' "$out" | grep -m1 -E 'Error|FAIL')"; return 1; }
  SECS=$(since "$t0")
  WHAT="换版只切 current：会话不存不开，只改 bin/ 的一版不进任何登录，登录的 ~/.claude/fleet 已是新版"
}

# hub-read-refused-silent (issue #2630): a node login with no viewer token read
# "HTTP 401: a viewer token is required" on every quota tick for a day, and
# nothing said so in its own words — the doctor said 「盲」. Now ccquota runs with
# the node token (the summary door), a refused read is recorded once per reader
# in global/hub_auth_fail, and the doctor's hubauth row FAILs with the fix.
drill_hub_read_refused_silent() {
  CAP=30; local t0 d="$WORK/hrr" l
  mkdir -p "$d/fake" "$d/tmp/.claude-dash/global" "$d/conf/fleets/s1" "$d/accounts"
  printf 'tok-a\n' > "$d/accounts/a"; chmod 600 "$d/accounts/a"
  printf 'FLEET_REPO="acme/widgets"\n' > "$d/conf/fleets/s1/conf"
  printf 'CCQUOTA_HUB_URL=http://hub.test:8787\nCCQUOTA_TOKEN=node-tok\n' > "$d/conf/node.env"; chmod 600 "$d/conf/node.env"
  printf '#!/bin/sh\nprintf "%%s\\n" "${CCQUOTA_TOKEN:-none}" > "%s/token"\nprintf %s\n' "$d" \
    "'{\"verdict\":\"unknown\",\"reason\":\"hub unreachable: HTTP 401: {\\\\\"error\\\\\":\\\\\"a viewer token is required\\\\\"}\",\"accounts\":null}\\n'" > "$d/fake/ccquota"
  chmod +x "$d/fake/ccquota"
  hrr() { env HOME="$d" PATH="$d/fake:$PATH" TMPDIR="$d/tmp" FLEET_CONF_DIR="$d/conf" FLEET_SKIP_GLOBAL_CONF=1 \
            FLEET_ACCOUNTS_DIR="$d/accounts" CCQUOTA_HUB_URL=http://hub.test:8787 FLEET_HUB_AUTH_FAIL_SECS=0 "$@"; }
  t0=$(now)
  hrr bash "$BIN/fleet-account.sh" quota-verdict a --refresh >/dev/null 2>&1
  [ "$(cat "$d/token" 2>/dev/null)" = node-tok ] || { WHY="ccquota did not get the node token: [$(cat "$d/token" 2>/dev/null)]"; return 1; }
  grep -q '^quota	.*HTTP 401' "$d/tmp/.claude-dash/global/hub_auth_fail" 2>/dev/null \
    || { WHY="the refused read left no hub_auth_fail record"; return 1; }
  sleep 1
  l=$(hrr bash "$BIN/fleet-doctor.sh" 2>/dev/null | grep -E '^ *FAIL +hubauth ')
  case "$l" in *"quota refused"*"node token is here"*) ;; *) WHY="the doctor's hubauth row is not a FAIL naming the fix: [$l]"; return 1 ;; esac
  SECS=$(since "$t0"); WHAT="401 的额度读：ccquota 拿到节点 token，hub_auth_fail 记一行，doctor hubauth FAIL 并给出修法"
}

# A cross-machine report whose parent never comes back (T887): the hub's relay TTL
# ran out, its EXPIRED receipt reached the sender's book — and that was the end of
# it, nobody told (2026-10-19..21: 7 on one managed Mac, more QUEUED on another). The drill
# queues a report with its words, lets the hub's receipt say EXPIRED, and passes
# when the person holds it: a reminder row with the words, a note on its task
# record, one notice, the book's last word HANDED, no EXPIRED.
drill_report_expired_unseen() {
  CAP=10; local t0 d="$WORK/rex" rid="c7d372cf-903b-5229-8e55-3e286e9c026d/scratch-56#1792622849.1"
  mkdir -p "$d/conf/fleets/rx"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/task.log"\n' "$d" > "$d/task.sh"
  printf 'import sys\nopen(%s, "a").write(" ".join(sys.argv[1:]) + "\\n")\n' "'$d/notice.log'" > "$d/notice.py"
  rex() { env FLEET_CONF_DIR="$d/conf" FLEET_SKIP_GLOBAL_CONF=1 FLEET_PEER_HAND_TASK_CMD="$d/task.sh" \
            FLEET_PEER_HAND_NOTICE_CMD="$d/notice.py" bash "$BIN/fleet-peer-queue.sh" "$@" -L rx; }
  t0=$(now)
  rex note --rid "$rid" --state QUEUED --to "x/598b0309-961d-4fde-b7d4-5440a0228155" --kind report --via hub \
    --detail 'its machine is not in a fresh hub map' \
    --report '{"child":"scratch-56","state":"MERGED","summary":"合了 PR #5150","task":"T761"}' >/dev/null 2>&1
  rex note --rid "$rid" --state EXPIRED --kind child_report --via hub --detail 'no node took it within the relay TTL' >/dev/null 2>&1
  SECS=$(since "$t0")
  tail -1 "$d/conf/fleets/rx/delivery.ndjson" | grep -q '"state": "FAILED"' || { WHY='retired report not failed'; return 1; }
  grep -q '合了 PR #5150' "$d/conf/fleets/rx/delivery.ndjson" || { WHY='original words lost'; return 1; }
  [ "$(wc -l < "$d/conf/fleets/rx/delivery.ndjson" | tr -d ' ')" = 1 ] || { WHY='late receipt appended a second terminal record'; return 1; }
  [ ! -e "$d/conf/global/orphan-reports.ndjson" ] && [ ! -e "$d/task.log" ] && [ ! -e "$d/notice.log" ] || {
    WHY='retired report generated an orphan, task write or notice'; return 1;
  }
  WHAT='旧report及迟到EXPIRED只结算一次FAILED，原话保留，不转提醒、不改任务、不叫醒任何会话'

}

# A separated node's where (issue #2665): node.env is the role account's, the
# credential proxy hands out its broker URL + an fcpn1. token — and the read sent
# that token to FLEET_HUB_URL, the hub itself, which had never seen it: 401
# 「unrecognised enrollment token」, where said nobody is connected while the
# person sat at an iTerm2. The pair goes together now (node_pair), and a node
# token the hub refuses falls back to the other credential.
drill_node_token_wrong_door() {
  CAP=10; local t0 sc="$WORK/ntwd" sb port wj conf
  mkdir -p "$sc/sbin" "$sc/conf"; sb="$sc/sbin"; conf="$sc/conf"
  cat > "$sc/hub.py" <<'PY'
import http.server, json, os, sys
D = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        open(D + "/hub.log", "a").write("%s %s\n" % (self.path, self.headers.get("Authorization")))
        if (self.path, self.headers.get("Authorization")) == ("/hub/v1/node/client", "Bearer fcpn1.BROKER"):
            b = json.dumps({"state": "active", "lease": {"id": "L1", "device": "MacBook", "terminal": "iTerm2 3.7",
                                                         "caps": ["show_file", "iterm2"]}}).encode()
            self.send_response(200)
        else:
            b = json.dumps({"error": "unrecognised enrollment token"}).encode()
            self.send_response(401)
        self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(b)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(D + "/port.tmp", "w").write(str(s.server_address[1])); os.replace(D + "/port.tmp", D + "/port")
s.serve_forever()
PY
  python3 "$sc/hub.py" "$sc" 2>"$sc/hub.err" & local hp=$!
  for _ in $(seq 1 100); do [ -s "$sc/port" ] && break; sleep 0.1; done
  port=$(cat "$sc/port" 2>/dev/null); [ -n "$port" ] || { kill "$hp" 2>/dev/null; WHY="the fake hub did not start: $(tail -2 "$sc/hub.err")"; return 1; }
  cp "$BIN/fleet-client-lease.py" "$BIN/fleet-connect.py" "$BIN/fleet-client-where.sh" "$sb/"
  printf '#!/bin/bash\n[ "$1" = node-token ] && printf "http://127.0.0.1:%s/hub\\tfcpn1.BROKER\\n"\n' "$port" > "$sb/fleet-cred-proxy.sh"
  ln -sf "$sc/role-only/node.env" "$conf/node.env"            # the role account's: unreadable here
  printf 'CCQUOTA_HUB_URL=http://127.0.0.1:%s\n' "$port" > "$conf/node.pub.env"
  printf '{}\n' > "$conf/credsep.json"
  t0=$(now)
  wj=$( unset CCQUOTA_TOKEN CCQUOTA_HUB_URL FLEET_HUB_TOKEN FLEET_CLIENT_WHERE_CMD
        export FLEET_CONF_DIR="$conf" HOME="$sc" FLEET_HUB_URL="http://127.0.0.1:$port" NO_PROXY='*' no_proxy='*' \
               FLEET_SHELL_SESSION=nosuch-ntwd
        bash "$sb/fleet-client-where.sh" --json 2>&1 )
  SECS=$(since "$t0")
  kill "$hp" 2>/dev/null; wait "$hp" 2>/dev/null
  case "$wj" in *'"device": "MacBook"'*) ;; *) WHY="where did not answer the client off the broker: [$wj]"; return 1 ;; esac
  case "$wj" in *'"hub": "up"'*) ;; *) WHY="where does not say hub up: [$wj]"; return 1 ;; esac
  grep -q '^/hub/v1/node/client Bearer fcpn1.BROKER$' "$sc/hub.log" 2>/dev/null \
    || { WHY="the broker was never asked: $(tr '\n' '|' < "$sc/hub.log" 2>/dev/null)"; return 1; }
  ! grep -v '^/hub/' "$sc/hub.log" | grep -q 'fcpn1\.' \
    || { WHY="the broker's token still went to the hub: $(tr '\n' '|' < "$sc/hub.log")"; return 1; }
  WHAT="分离节点的 where 拿 broker 令牌问 broker（不再送去入口被 401）：答出 MacBook · iTerm2，hub up"
}

# A node's own hub writes with the person's certificate lapsed (issue #3106):
# the steward on mac-c could not reap three finished workers on mac-d — the
# write door took only a viewer token or the person's 12-hour `fleet login`
# certificate, and nothing on a node renews that. Here a sandbox login holds an
# EXPIRED certificate and no viewer token; fleet_hub_reap must still land, by the
# login's node token — node.env's at its hub, and on a separated login the
# credential proxy's broker pair — and never send the certificate. The hub half
# (the node token acts as the login's owner, another person's worker is 404, the
# worker tools only) is TestFleetWriteByNodeToken, run when a toolchain is here.
drill_node_person_cert_expired() {
  CAP=30; local t0 d="$WORK/npce" port hp out leg sb tests='TestFleetWriteByNodeToken' rc gout
  mkdir -p "$d/.ssh" "$d/conf" "$d/sep/conf" "$d/sb"
  ssh-keygen -q -t ed25519 -N '' -f "$d/ca" >/dev/null 2>&1 && ssh-keygen -q -t ed25519 -N '' -f "$d/.ssh/fleet-cert" >/dev/null 2>&1 \
    && ssh-keygen -q -s "$d/ca" -I npce -n "$(id -un)" -V 20200101:20200102 "$d/.ssh/fleet-cert.pub" >/dev/null 2>&1 \
    || { WHY="ssh-keygen could not make the expired certificate"; return 1; }
  cat > "$d/hub.py" <<'PY2'
import http.server, json, os, sys
D = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
        auth = self.headers.get("Authorization") or ""
        try:
            req = json.loads(body)
        except ValueError:
            req = {}
        open(D + "/hub.log", "a").write("%s %s %s cert=%s\n" % (self.path, auth, req.get("tool"), bool(req.get("cert"))))
        if (self.path, auth) in (("/v1/fleet/write", "Bearer node-tok"), ("/hub/v1/fleet/write", "Bearer fcpn1.BROKER")) \
                and req.get("tool") == "worker_reap":
            b = {"operation_id": "op1", "status": "succeeded", "result": {"token": "reaped:full"}}
            self.send_response(200)
        else:
            b = {"error": "a session, a viewer token or a connection certificate is required"}
            self.send_response(401)
        b = json.dumps(b).encode()
        self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(b)
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(D + "/port.tmp", "w").write(str(s.server_address[1])); os.replace(D + "/port.tmp", D + "/port")
s.serve_forever()
PY2
  python3 "$d/hub.py" "$d" 2>"$d/hub.err" & hp=$!
  for _ in $(seq 1 100); do [ -s "$d/port" ] && break; sleep 0.1; done
  port=$(cat "$d/port" 2>/dev/null); [ -n "$port" ] || { kill "$hp" 2>/dev/null; WHY="the fake hub did not start: $(tail -2 "$d/hub.err")"; return 1; }
  printf 'CCQUOTA_HUB_URL=http://127.0.0.1:%s\nCCQUOTA_TOKEN=node-tok\n' "$port" > "$d/conf/node.env"; chmod 600 "$d/conf/node.env"
  # separated: node.env is the role account's (unreadable), the proxy hands out its broker pair
  ln -s "$BIN/fleet-lib.sh" "$d/sb/fleet-lib.sh"; ln -s "$BIN/fleet-client-core.sh" "$d/sb/fleet-client-core.sh"; ln -s "$BIN/fleet-hub-write.sh" "$d/sb/fleet-hub-write.sh"
  printf '#!/bin/bash\n[ "$1" = node-token ] && printf "http://127.0.0.1:%s/hub\\tfcpn1.BROKER\\n"\n' "$port" > "$d/sb/fleet-cred-proxy.sh"
  ln -sf "$d/role-only/node.env" "$d/sep/conf/node.env"
  printf 'CCQUOTA_HUB_URL=http://127.0.0.1:%s\n' "$port" > "$d/sep/conf/node.pub.env"; printf '{}\n' > "$d/sep/conf/credsep.json"
  t0=$(now)
  for leg in "node.env:$d/conf:$BIN" "separated:$d/sep/conf:$d/sb"; do
    IFS=: read -r leg conf sb <<<"$leg"
    out=$( unset CCQUOTA_VIEWER_TOKEN CCQUOTA_TOKEN FLEET_SHELL FLEET_HUB_WRITE_CMD FLEET_HUB_WRITE_NODE_TOKEN FLEET_CERT
           export HOME="$d" XDG_CONFIG_HOME="$d/.config" FLEET_CONF_DIR="$conf" CCQUOTA_HUB_URL="http://127.0.0.1:$port" \
                  NO_PROXY='*' no_proxy='*'
           bash -c '. "$1/fleet-lib.sh" && fleet_hub_reap "U/fleet:issue-3049" 5' npce "$sb" 2>&1 )
    case "$out" in *reaped:full*) ;; *) kill "$hp" 2>/dev/null; WHY="$leg: the reap did not land with the certificate expired: [$(printf '%s' "$out" | tr '\n' ' ')]"; return 1 ;; esac
  done
  SECS=$(since "$t0")
  kill "$hp" 2>/dev/null; wait "$hp" 2>/dev/null
  grep -q '^/v1/fleet/write Bearer node-tok worker_reap cert=False$' "$d/hub.log" \
    || { WHY="node.env's token never reached the write door: $(tr '\n' '|' < "$d/hub.log")"; return 1; }
  grep -q '^/hub/v1/fleet/write Bearer fcpn1.BROKER worker_reap cert=False$' "$d/hub.log" \
    || { WHY="the separated login never asked the broker: $(tr '\n' '|' < "$d/hub.log")"; return 1; }
  ! grep -q 'cert=True' "$d/hub.log" || { WHY="a node still sent the person's certificate: $(tr '\n' '|' < "$d/hub.log")"; return 1; }
  grep -q 'personcert' "$BIN/fleet-doctor.sh" || { WHY="the doctor has no personcert row"; return 1; }
  WHAT='证书过期、没有 viewer 令牌：节点凭自己的节点令牌回收（node.env 直连入口 / 分离登录走凭据代理 broker），证书一次没发'
  go_half "^($tests)\$" ./hub/api; case $? in
    0) WHAT="${WHAT}；入口只认同一主人的会话、别人的 404、只放 worker 工具（go test）" ;;
    1) return 1 ;;
    3) grep -q "^func $tests(" "$ROOT/tokenledger/hub/api/fleet_write_tools_test.go" 2>/dev/null \
       || { WHY="the hub half's test $tests is not in fleet_write_tools_test.go"; return 1; } ;;
  esac
}

# A machine whose own gate is holding new sessions (fleet_machine_admit: memory
# tight / load high) while its heartbeat says nothing of it (issue #1836, EPIC
# #2074 C5). Since #1831 FLEET_GLOBAL_MAX_SESSIONS defaults to 0, so the beat's
# capacity read `max_sessions:0` = never full, and the hub kept placing starts
# on a machine that refused each one on arrival (RC_CAP). Node half, for real:
# `fleet-control-read.sh capacity` under stubbed readings — critical memory
# pressure, then a load over the bound, then a healthy machine, then the gate
# switched off — must say admit:false + the reason + room, admit:true + room,
# and with FLEET_ADMIT=0 admit:true and no room (nothing for the hub to hold
# on). Hub half: the Go tests that pin judge() (`TestNodePlace{SkipsPausedNode,
# AllPausedRefuses,WithoutCapFieldsFiltersNothing}`), run here when a toolchain
# and the module cache are present — GOPROXY=off, a drill never downloads;
# otherwise the Go gate (tokenledger.yml) is where they run and WHAT says so.
drill_node_paused_still_placed() {
  CAP=120; local t0 d="$WORK/np" out gohalf rc
  mkdir -p "$d/conf" "$d/tmp"
  # cap <mem-stub> <load-stub> [VAR=val …] → the capacity object. 16000 MB of RAM,
  # one agent of 400 MB (×3 growth ⇒ 1200 MB a session) — never this box's own ps.
  # The gate is switched ON here explicitly: run-selftests.sh exports FLEET_ADMIT=0
  # for the whole gate (so no selftest's spawn is held by the runner's memory),
  # and with it off capacity says admit:true and no room — the drill's last leg,
  # which passes its own FLEET_ADMIT=0 after the 1.
  cap() {
    local m="$1" l="$2"; shift 2
    env FLEET_ADMIT=1 "$@" FLEET_CONF_DIR="$d/conf" TMPDIR="$d/tmp" HOME="$d" FLEET_MEM_TOTAL_MB=16000 \
      FLEET_MEM_PS_CMD="printf '101 1 $(id -u) 409600 01:00 claude\\n'" \
      FLEET_MEM_PROBE_CMD="$m" FLEET_LOAD_PROBE_CMD="$l" \
      bash "$BIN/fleet-control-read.sh" capacity 2>&1
  }
  t0=$(now)
  out=$(cap 'echo 4 5 97 0' 'echo 0.5')
  case "$out" in *'"admit":false'*'"admit_why":"内存紧张"'*'"room":0'*) ;; *)
    WHY="capacity under critical memory pressure does not say admit:false, admit_why 内存紧张, room 0: $out"; return 1 ;; esac
  out=$(cap 'echo 1 66 5 6' 'echo 1.9')
  case "$out" in *'"admit":false'*'"admit_why":"负载过高（负载 1.9/核）"'*'"room":'[1-9]*) ;; *)
    WHY="capacity under load 1.9/core does not say admit:false, admit_why 负载过高（负载 1.9/核） with its room: $out"; return 1 ;; esac
  out=$(cap 'echo 1 66 5 6' 'echo 0.5')
  case "$out" in *'"max_sessions":0'*'"admit":true'*'"room":'[1-9]*) ;; *)
    WHY="a healthy machine's capacity does not say admit:true with room ≥ 1: $out"; return 1 ;; esac
  case "$out" in *admit_why*) WHY="a healthy machine carries an admit_why: $out"; return 1 ;; esac
  out=$(cap 'echo 4 5 97 0' 'echo 9' FLEET_ADMIT=0)
  case "$out" in *'"admit":true'*) ;; *) WHY="FLEET_ADMIT=0 (the gate off) must say admit:true: $out"; return 1 ;; esac
  case "$out" in *'"room"'*) WHY="with FLEET_ADMIT=0 the beat still carries room — the hub would hold on it: $out"; return 1 ;; esac
  gohalf='hub half: the Go gate (tokenledger.yml) runs judge()'"'"'s tests'
  go_half 'TestNodePlace(SkipsPausedNode|AllPausedRefuses|WithoutCapFieldsFiltersNothing)$' ./hub/api; case $? in
    0) gohalf='hub half: go test TestNodePlace{SkipsPausedNode,AllPausedRefuses,WithoutCapFieldsFiltersNothing} ok' ;;
    1) return 1 ;;
    2) gohalf='hub half: no go module cache / toolchain here — the Go gate (tokenledger.yml) runs judge()'"'"'s tests' ;;
  esac
  SECS=$(since "$t0")
  WHAT="机器暂停接新时心跳带 admit:false（内存紧张 / 负载过高）+ room，健康时 admit:true + room，FLEET_ADMIT=0 不带 room；$gohalf"
}

# ---- burst-lands-on-one (#2077, EPIC #2074 C6): the hub counts the starts it just
# sent and spreads a burst. The whole change is the hub's (judge + the journal), so
# the drill is its Go tests, run for real where a toolchain is: four starts at two
# machines reading the same land two and two; a noted start ages out at 90 s; the
# node's beat showing the sessions clears them once; a reported room is theirs
# first; a refused start is forgotten. Without go the tests must at least exist by
# name, so the row cannot stay green on a deleted test.
drill_burst_lands_on_one() {
  CAP=120; local t0 out rc tests f
  tests='TestPlacementBurstSpreads TestPlacementRecentExpires TestPlacementRecentReflectedByBeat TestPlacementRecentScoredUntilTheBeatShowsIt TestPlacementRecentTakesTheRoom TestPlacementRecentForgottenOnRefusal TestRecentScore'
  f="$ROOT/tokenledger/hub/api/fleet_recent_test.go"
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q 'recent' "$ROOT/tokenledger/hub/api/fleet_write.go" || { WHY="judge() does not read the recent table"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='入口连续派 4 个 → 两台各 2（go test 七条：分摊、90 秒过期、心跳抵消一次、room 先扣、拒掉即忘）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；十二条测试按名核对在' ;;
    3) WHAT='没有 go：十二条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- dispatch-wrong-replica (#2124, EPIC #2119 C5): with two hub replicas a node's
# link ends in one of them; a write that lands on the other is handed across
# (fleet_node_conns + /internal/v1/node-write). The whole change is the hub's, so
# the drill is its Go tests, run for real where a toolchain is: two replicas × two
# nodes × 100 starts all delivered, a reconnect to the other replica keeps them
# coming, a dead holder is failed (not unknown), the route admits only the
# replicas' token, a single hub never forwards. Without go the tests must at
# least exist by name.
drill_dispatch_wrong_replica() {
  CAP=120; local t0 out rc tests f
  tests='TestNodeRouteTwoReplicas TestNodeRouteHolderGone TestNodeRouteNeedsReplicaToken TestNodeRouteSingleNeverForwards TestParseReplica'
  f="$ROOT/tokenledger/hub/api/node_route_test.go"
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q 'peerOf' "$ROOT/tokenledger/hub/api/fleet_write.go" || { WHY="the write path does not look for the replica holding the link"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='两份入口 × 两台机器 × 100 次派活全送达，重连到另一份照样送达（go test 五条：转发、持有方不在、令牌、单份不转发、配置）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；六条测试按名核对在' ;;
    3) WHAT='没有 go：六条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- cred-push-wrong-replica: with two hub replicas a change to what a node
# may lease (a fleet.cred_route.<machine> write, a pool pause, a credential
# stored or deleted) woke only the links held by the replica that took the
# write; a machine linked to the other one heard it only when it reconnected or
# rechecked. The fix is the hub's: BroadcastCreds hands the push to every other
# replica up (/internal/v1/creds-push), which wakes its own links. The drill is
# its Go tests, run for real where a toolchain is: a write on either replica
# reaches a machine on the other within the bound, once; the route admits only
# the replicas' token; a single hub hands nothing on. Without go the tests must
# at least exist by name.
drill_cred_push_wrong_replica() {
  CAP=120; local t0 out tests f
  tests='TestCredsPushTwoReplicas TestCredsFanoutNeedsReplicaToken TestCredsPushSingleHub'
  f="$ROOT/tokenledger/hub/api/fleet_creds_push_replica_test.go"
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q 's.fanoutCreds(why)' "$ROOT/tokenledger/hub/api/fleet_creds_push.go" || { WHY="a credential push is not handed to the other replicas"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='两份入口：在任一份改 cred_route / 暂停订阅，连在另一份上的机器也在时限内收到一次凭据推送（go test 三条：两份互推、令牌、单份不转）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；三条测试按名核对在' ;;
    3) WHAT='没有 go：三条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- cred-user-pod-unlisted (#4290): in strict mode a person's pod (u-<nonce>) the
# hub made or rebuilt had no machine allowlist, so every subscription was denied —
# every Codex turn 403 until someone listed the pod by hand. The fix is the hub's:
# with no list of its own the pod takes its owner's person list (a drill owner,
# its creator's). The drill is its Go test where a toolchain is, else by name.
drill_cred_user_pod_unlisted() {
  CAP=120; local t0 out rc f=$ROOT/tokenledger/hub/api/fleet_cred_policy_test.go
  t0=$(now)
  grep -q '^func TestCredPolicyStrictUserPodUsesOwnersList(' "$f" 2>/dev/null \
    || { WHY="the hub half's test TestCredPolicyStrictUserPodUsesOwnersList is not in ${f#$ROOT/}"; return 1; }
  grep -q 'userPodNodeAllow(settings' "$ROOT/tokenledger/hub/api/fleet_cred_policy.go" \
    || { WHY="credPolicyFor does not give a person's pod its owner's list"; return 1; }
  go_half '^(TestCredPolicyStrictUserPodUsesOwnersList)$' ./hub/api; case $? in
    0) WHAT='严格模式下没单独列的个人 pod 用主人的个人白名单，pod 自己的列表优先，普通机器不变（go test）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它；测试按名核对在' ;;
    3) WHAT='没有 go：测试按名核对在，Go 门（tokenledger.yml）跑它' ;;
  esac
  SECS=$(since "$t0")
}

# ---- two-hubs-double-refresh (#2123, EPIC #2119 C4): two hub replicas on one
# Postgres run every background loop once and refresh an account once. The change
# is the hub's, so the drill is its Go tests where a toolchain is: two vaults on one
# database refresh one account once with CrossLock (and twice without — the
# hazard, shown); a single hub leads everything. The two-process Postgres legs
# (one runner per job for an hour of ticks, handover ≤ 15 s) run in the Go gate's
# tokenledger-pg job. Without go the tests and the loop gates must exist by name.
drill_two_hubs_double_refresh() {
  CAP=120; local t0 out rc f tl
  t0=$(now)
  f="$ROOT/tokenledger/hub/leader/leader_test.go"
  for tl in TestSingleHubAlwaysLeads TestTwoReplicasOneRunner TestCloseHandsOver TestLockAcrossReplicas; do
    grep -q "^func $tl(" "$f" 2>/dev/null || { WHY="the leader test $tl is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q '^func TestTwoReplicasRefreshOnce(' "$ROOT/tokenledger/hub/credvault/credvault_test.go" 2>/dev/null \
    || { WHY="credvault has no TestTwoReplicasRefreshOnce"; return 1; }
  grep -q 'v.CrossLock(' "$ROOT/tokenledger/hub/credvault/credvault.go" || { WHY="Lease takes no cross-replica lock"; return 1; }
  grep -q 'Leader(ctx, "alerts")' "$ROOT/tokenledger/hub/api/fleet_alerts.go" || { WHY="node alerts are not gated on the leader"; return 1; }
  grep -q 'Leader(ctx, "prune")' "$ROOT/tokenledger/hub/cmd/ccquota/hub.go" || { WHY="the daily prune is not gated on the leader"; return 1; }
  go_half '^(TestTwoReplicasRefreshOnce|TestSingleHubAlwaysLeads)$' ./hub/credvault ./hub/leader; case $? in
    0) WHAT='两份保险箱同时租一个账号 → 只刷新一次（无跨副本锁时两次）；单份恒为 leader（go test）；两进程 Postgres 一小时只一份在干、交接 ≤15 s 在 Go 门 tokenledger-pg' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；测试与三处 Leader 门按名核对在' ;;
    3) WHAT='没有 go：测试与三处 Leader 门按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- github-signin-unreachable (#3392): github.com times out from the hub's
# cluster, so the sign-in's token exchange goes through the Singapore relay's
# /github-oauth/ route with the hub's own pass — through the relay with github.com
# dead; relay down / refusing / hanging ⇒ github.com directly once; both dead ⇒
# the usual page, bounded; only frh1. opens the route, and only its one path. The
# relay's Caddyfile carries that one path, the prod overlay switches it on.
# Without go the tests must exist by name.
drill_github_signin_unreachable() {
  CAP=120; local t0 out rc f tl
  local tests='TestGitHubSignIn_ThroughRelay TestGitHubSignIn_RelayDownFallsBackDirect TestGitHubSignIn_RelayAndGitHubDownIsBounded TestGitHubRelayRouteCheck'
  t0=$(now)
  f="$ROOT/tokenledger/hub/api/github_oauth_relay_test.go"
  for tl in $tests; do
    grep -q "^func $tl(" "$f" 2>/dev/null || { WHY="the hub test $tl is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q '^	handle /github-oauth/login/oauth/access_token {' "$ROOT/extras/cred-relay/Caddyfile" \
    || { WHY="the relay's Caddyfile has no /github-oauth/login/oauth/access_token route"; return 1; }
  grep -q '"/github-oauth/"' "$ROOT/extras/cred-relay/fleet-relay-check.py" \
    || { WHY="the relay's checker does not know the /github-oauth/ prefix"; return 1; }
  WHAT='github.com 不通 ⇒ 换令牌经转发机成功、日志写经中转；转发机连不上 / 拒通行证 / 不答 ⇒ 直连再试一次；两条都不通 ⇒ 原来那句提示、有上限；/github-oauth/ 只开那一条路径、只认 frh1.'
  if [ -f "$PROD_OVL/deployment-env.yaml" ]; then
    grep -A1 'name: CCQUOTA_GITHUB_OAUTH_VIA' "$PROD_OVL/deployment-env.yaml" | grep -q 'value: "relay"' \
      || { WHY="the prod overlay does not set CCQUOTA_GITHUB_OAUTH_VIA=relay"; return 1; }
  else
    WHAT="${WHAT}；$PROD_GONE"
  fi
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT="${WHAT}（go test 四条）" ;;
    1) return 1 ;;
    2) WHAT="${WHAT}；Go 测试这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们" ;;
    3) WHAT="${WHAT}；没有 go：四条测试按名核对在，Go 门（tokenledger.yml）跑它们" ;;
  esac
  SECS=$(since "$t0")
}

# ---- entry-dns-follows (#3073, EPIC #3067 C7): the hub's address-record loop on a
# fake zone — the address moves ⇒ the next tick changes it; the home unreachable ⇒
# nothing changes; a hand edit is put back and said so; a failed call writes nothing
# and is retried; no token ⇒ no call — and the DNSPod provider against a fake
# dnsapi.cn (only marked records under cf, an unmarkable record removed again, the
# token never in a URL or an error). Without go the tests must exist by name.
drill_entry_dns_follows() {
  CAP=120; local t0 out rc tests f tl
  tests='TestEntryDNSFollowsTheHome TestEntryDNSRetriesAFailedWrite TestEntryDNSOffMakesNoCall TestEntryDNSPortIsTheHomes TestDNSPodProvider'
  t0=$(now)
  for tl in TestEntryDNSFollowsTheHome TestEntryDNSRetriesAFailedWrite TestEntryDNSOffMakesNoCall TestEntryDNSPortIsTheHomes; do
    f="$ROOT/tokenledger/hub/api/fleet_entry_dns_test.go"
    grep -q "^func $tl(" "$f" 2>/dev/null || { WHY="the hub test $tl is not in ${f#$ROOT/}"; return 1; }
  done
  f="$ROOT/tokenledger/hub/dns/dnspod_test.go"
  grep -q '^func TestDNSPodProvider(' "$f" 2>/dev/null || { WHY="the provider test is not in ${f#$ROOT/}"; return 1; }
  grep -q 'Leader(ctx, "entry-dns")' "$ROOT/tokenledger/hub/api/fleet_entry_dns.go" \
    || { WHY="the address-record loop is not gated on the leader"; return 1; }
  if [ -f "$PROD_OVL/deployment-env.yaml" ]; then
    grep -q 'acme-dnspod' "$PROD_OVL/deployment-env.yaml" \
      || { WHY="the hub's deployment no longer reads the DNSPod token from new-deploy/acme-dnspod"; return 1; }
  fi
  WHAT='地址变 ⇒ 下一拍改（同一条记录）；家连不上 ⇒ 一条不改；手动换家 ⇒ 指新家；手改 ⇒ 改回 + 「有人手改」；调用失败 ⇒ 不算写过、下一拍再试；没 token ⇒ 0 次调用；DNSPod 只认带 fleet 备注的 cf 记录，token 不进 URL / 错误；同一路由器后两个家：钥匙页端口 = 家的转发端口，换家说端口要改，别的端口上的 IPv6 不写 AAAA'
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api ./hub/dns; case $? in
    0) WHAT="${WHAT}（go test 五条）" ;;
    1) return 1 ;;
    2) WHAT="${WHAT}；Go 测试这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们" ;;
    3) WHAT="${WHAT}；没有 go：五条测试按名核对在，Go 门（tokenledger.yml）跑它们" ;;
  esac
  SECS=$(since "$t0")
}

# ---- entry-name-unclaimed (#3337): a person homed with no address name, and the
# name they were offered resolving through the zone's wildcard to the hub's own
# address — Termius reached the hub's port, EOF. Now the suggested name is claimed
# with the home (and on the next tick for one homed before), and the loop keeps a
# TXT-only *.cf so an unclaimed name has no address at all. Without go the tests
# must exist by name.
drill_entry_name_unclaimed() {
  CAP=120; local t0 out rc tests='TestEntryAutoNameWithHome TestEntryDNSUnclaimedNameResolvesNowhere'
  local f="$ROOT/tokenledger/hub/api/fleet_entry_autoname_test.go" tl
  t0=$(now)
  for tl in $tests; do
    grep -q "^func $tl(" "$f" 2>/dev/null || { WHY="the hub test $tl is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q 's.entryEnsureNames(now)' "$ROOT/tokenledger/hub/api/fleet_entry_dns.go" \
    || { WHY="the address-record loop no longer claims the names of people homed before #3337"; return 1; }
  grep -q 'entryDNSGuard(sub)' "$ROOT/tokenledger/hub/api/fleet_entry_dns.go" \
    || { WHY="the address-record loop no longer keeps the *.cf guard"; return 1; }
  WHAT='有家没名 ⇒ 设家（自动或手动）时领下建议名、审计一行，老的下一拍补上；名已在不动、建议名被占不强领；运维仍不能替人起任意名；没领的名不在计划里，*.cf 只有一条 TXT、没有 A/AAAA，被手删下一拍补回'
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT="${WHAT}（go test 两条）" ;;
    1) return 1 ;;
    2) WHAT="${WHAT}；Go 测试这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们" ;;
    3) WHAT="${WHAT}；没有 go：两条测试按名核对在，Go 门（tokenledger.yml）跑它们" ;;
  esac
  SECS=$(since "$t0")
}

# ---- invite-expired (#2261, EPIC #2259 C2): a newcomer signs in with an invite
# that cannot be used — expired, used, revoked, someone else's, never minted. The
# whole change is the hub's, so the drill is its Go tests, run for real where a
# toolchain is: each bad code is refused with its own reason and puts nobody on
# the list; a good one lets the person in once and audits 「邀请已使用」; no code
# is the list as before, saying the line to send an admin; the waiting
# `fleet login` hears the refusal instead of waiting ten minutes. Without go the
# tests must at least exist by name.
drill_invite_expired() {
  CAP=120; local t0 out rc tests f
  tests='TestInviteRefusals TestInviteLetsANewcomerIn TestInviteNoCodeIsTheListAsBefore TestInviteRefusalReachesTheTerminal TestInviteOpensTheLoginWithAutoAssignOff'
  f="$ROOT/tokenledger/hub/api/fleet_invites_test.go"
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q 'denyInvitePrefix + reason' "$ROOT/tokenledger/hub/api/fleet_invites.go" \
    || { WHY="admitInvite no longer refuses a bad invite with its reason"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='过期 / 已用 / 撤销 / 别人的 / 没发过的码各被拒且说清原因、名单不变；好码进名单一次、审计「邀请已使用」；终端立刻听到拒绝（go test 五条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；六条测试按名核对在' ;;
    3) WHAT='没有 go：六条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- opened-login-no-fleet (#2652): a login the hub opened for a person (a
# drill, an invited newcomer, a spare) went active with no node and no fleet —
# nobody ever logs in to it, and the hub sees a login's fleet only through that
# login's own agent — so the person's first session found 「No fleet on any of
# your machines」; and a drill's teardown archived the whole home first. The
# create now carries a one-time join code (env, never argv) that
# fleet-login-new.sh spends to join the login as its own node and bring its
# fleet up; a drill's remove drops the home.
drill_opened_login_no_fleet() {
  CAP=120; local t0 out rc s="$ROOT/bin/fleet-login-new.sh"
  local agent='TestAdminAgentHandsJoinCodeInEnv|TestAdminAgentDropHomeDeletesHome'
  t0=$(now)
  grep -q 'op.JoinCode = s.loginJoinCode(a' "$ROOT/tokenledger/hub/api/fleet_accounts.go" \
    || { WHY="the hub's create op no longer carries the login's join code"; return 1; }
  grep -q '"FLEET_LOGIN_JOIN_CODE="' "$ROOT/tokenledger/agent/node_accounts.go" \
    || { WHY="the admin agent no longer hands the join code to fleet-login-new.sh in its environment"; return 1; }
  grep -q '^  node_join_step$' "$s" && grep -q 'fleet_up_step$' "$s" \
    || { WHY="fleet-login-new.sh no longer joins an opened login / brings its fleet up"; return 1; }
  go_half "^($agent)\$" github.com/verkyyi/claude-fleet/tokenledger/agent; case $? in
    0) WHAT='入口开号带一次性加入码、管理节点只经环境交给 fleet-login-new.sh；收号带 --delete-home 时删家目录（go test 两条；脚本一半是 fleet-login-new-selftest O）' ;;
    1) return 1 ;;
    2) WHAT='Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；脚本一半是 fleet-login-new-selftest O' ;;
    3) WHAT='没有 go：标记按名核对在，Go 门（tokenledger.yml）跑两条测试；脚本一半是 fleet-login-new-selftest O' ;;
  esac
  SECS=$(since "$t0")
}

# ---- remove-pending-machine-gone (#3957): a remove queued for a machine that is
# scaled away before the hub sends it. The row stays remove_pending (only a
# connected admin is sent a remove) and a plain forget refuses it; the operator's
# forget --machine-gone closes it as removed — refused while any link of that
# machine is open, for a pod the hub made, and for a row whose op landed or is
# running — the row and the audit saying the home was NOT archived there.
drill_remove_pending_machine_gone() {
  CAP=120; local t0 out rc tests f g="$ROOT/tokenledger/hub/api/fleet_account_gone.go"
  tests='TestForgetMachineGoneClosesRemovePending TestForgetMachineGoneUnknownRemove'
  f="$ROOT/tokenledger/hub/api/fleet_account_gone_test.go"
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q 'if live := s.liveLinksOn(req.Hostname); len(live) > 0 {' "$g" 2>/dev/null \
    || { WHY="forget --machine-gone no longer refuses a machine that is still connected"; return 1; }
  grep -q '家目录未在源机归档' "$g" \
    || { WHY="a row closed by hand no longer says the home was not archived on the source machine"; return 1; }
  grep -q 'case AccountPending, AccountFailed, AccountRemoved:' "$ROOT/tokenledger/hub/store/fleet_accounts.go" \
    || { WHY="a plain forget no longer keeps to rows that never reached a machine"; return 1; }
  grep -q 'body\["machine_gone"\] = True' "$BIN/fleet-hub-admin.py" \
    || { WHY="fleet hub accounts forget has no --machine-gone"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='删除没下发、机器没了：普通 forget 照旧拒；--machine-gone 在机器还连着时拒，回不来时标 removed、行里和审计写「家目录未在源机归档」，之后 forget 删得掉（go test 两条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；两条测试按名核对在' ;;
    3) WHAT='没有 go：两条测试与 --machine-gone 的拒 / 记按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- spare-login-empty (#2263, EPIC #2259 C4): a newcomer signs in while no
# spare login is ready (all taken, still being made, or one failed). Only an
# active spare is ever handed over; otherwise the person's own login is opened
# as before and every door says 「正在开」 with its ETA; the taken one is
# refilled, a spare not credential-separated is never handed out, and a
# failed spare is not retried on every beat.
drill_spare_login_empty() {
  CAP=120; local t0 out rc tests f
  tests='TestSpareEmptyFallsBackToOpening TestSpareHandedToANewcomerAndRefilled TestSpareUnseparatedIsNeverHandedOut TestSpareCountFollowsTheMachinesRoom TestSpareIsInNoPeopleView TestSpareOffAddsNothing'
  f="$ROOT/tokenledger/hub/api/fleet_spare_test.go"
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q 'state = ? AND op = .create.' "$ROOT/tokenledger/hub/store/fleet_spare.go" \
    || { WHY="ClaimSpare no longer takes only a ready (active) spare"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='没有现成备用时照旧现开、入口说「正在开」带 ETA；有隔离好的备用时 3 秒内拿到、用掉即补；没隔离的不发不补；按上限−已用备足、多了就缩；备用不进人员视图；关着时一字不变（go test 六条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；六条测试按名核对在' ;;
    3) WHAT='没有 go：六条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- spare-stall-silent (#3509, EPIC #3500 R3): a place's spare failed (its
# refill stops) or none has been ready for half an hour, and nobody is told.
# The alert sweep raises spare_empty / spare_failed (fleet_alerts) with one
# hub_audit spare.alert line, once a day per place and reason.
drill_spare_stall_silent() {
  CAP=120; local t0 out rc tests f
  tests='TestSpareEmptyAlertsOnceAfterThirtyMinutes TestSpareFailedAlertsAtOnceAndOncePerDay TestSpareFailedWashIsAlerted TestSpareFailedPodAlertsTheCluster TestSpareAlertsOffAddsNothing'
  f="$ROOT/tokenledger/hub/api/fleet_spare_alerts_test.go"
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q 's.SpareAlertTick(since, now)' "$ROOT/tokenledger/hub/api/fleet_alerts.go" \
    || { WHY="the alert sweep no longer looks at the spares (SpareAlertTick)"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='备用 0 就绪满 30 分钟记一次 spare_empty、有就绪就清；建坏的备用、洗坏的登录、集群里坏的预备 pod 立刻记 spare_failed、forget 完就清；一天内同地同因不再记；每次一行 spare.alert 审计；备用关着什么都不记（go test 五条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；十二条测试按名核对在' ;;
    3) WHAT='没有 go：十二条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- spare-refill-session-gate (#4076): a busy machine whose logins say
# admit=false / room=0 (the session gate), or a lost login whose last beat said
# so, must still get its spares — a spare runs no session. The refill's fit is
# "can a login be opened": CPU via cpuVerdict (cpu_busy first) and memory.
drill_spare_refill_session_gate() {
  CAP=120; local t0 out rc tests f
  tests='TestSpareRefillIgnoresTheSessionGate'
  f="$ROOT/tokenledger/hub/api/fleet_spare_test.go"
  t0=$(now)
  grep -q "^func $tests(" "$f" 2>/dev/null || { WHY="the hub half's test $tests is not in ${f#$ROOT/}"; return 1; }
  if awk '/^func \(s \*Server\) spareMachines\(/,/^}/' "$ROOT/tokenledger/hub/api/fleet_spare.go" | grep -q '\.Admit\|\.Room'; then
    WHY="spareMachines reads a login's admit / room again — the session gate holds the spares"; return 1
  fi
  go_half "^($tests)\$" ./hub/api; case $? in
    0) WHAT='admit=false / room=0、负载均值高但 cpu_busy 低的机器照样补到目标；失联登录的旧 admit=false 不挡；CPU 真忙才停补（go test 一条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它；测试按名核对在、spareMachines 不读 admit / room' ;;
    3) WHAT='没有 go：测试按名核对在、spareMachines 不读 admit / room，Go 门（tokenledger.yml）跑它' ;;
  esac
  SECS=$(since "$t0")
}

# ---- lease-unseparated-user (#2295, EPIC #2293 C2): a user's login whose
# credential separation did not happen (or an agent too old to say) must not be
# leased a real token — the hub refuses 「拒发：未隔离」 and tells the node's
# proxy to route every session central, so they still work. Since #4607 every
# login is held to it — an admin's too — and since #4675 no hub may opt out.
drill_lease_unseparated_user() {
  CAP=120; local t0 out rc api agent fa fg
  api='TestLeaseCredsepGate TestNodeSelfCarriesCredsepGate TestLeaseCredsepMandatory'
  agent='TestCredsepJudge TestCredsepProbeCaches'
  fa="$ROOT/tokenledger/hub/api/fleet_credsep_test.go"
  fg="$ROOT/tokenledger/agent/node_credsep_test.go"
  t0=$(now)
  for out in $api; do
    grep -q "^func $out(" "$fa" 2>/dev/null || { WHY="the hub half's test $out is not in ${fa#$ROOT/}"; return 1; }
  done
  for out in $agent; do
    grep -q "^func $out(" "$fg" 2>/dev/null || { WHY="the node half's test $out is not in ${fg#$ROOT/}"; return 1; }
  done
  grep -q 'credsep_gate' "$BIN/fleet-cred-proxy.py" \
    || { WHY="fleet-cred-proxy.py no longer routes a credsep-gated login central"; return 1; }
  go_half "^($(printf '%s %s' "$api" "$agent" | tr ' ' '|'))\$" ./hub/api github.com/verkyyi/claude-fleet/tokenledger/agent; case $? in
    0) WHAT='未隔离 / 不报字段 → 403「拒发：未隔离」、/self 带 credsep_gate（代理走 central），管理员也一样；隔离后 200；节点按 status+check 判定并 5 分钟缓存（go test 五条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；十二条测试按名核对在' ;;
    3) WHAT='没有 go：十二条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- trust-name-borrowed (#2214, EPIC #2329 C2; #3300): an untrusted node
# reports a trusted machine's hostname. Trust is the machine's, and the machine
# is the one the endpoint ENROLLED as (a login the hub opened: the code's
# machine), so the impostor's lease and relay credential are refused and its
# hello is audited; a managed join code trusts its machine, once, for an hour;
# a login opened on a trusted machine holds that trust.
drill_trust_name_borrowed() {
  CAP=120; local t0 out rc tests f
  tests='TestTrustBorrowedNameGetsNothing TestTrustIsTheEnrolledMachines TestManagedJoinCodeTrustsTheMachine TestOpenedLoginHoldsItsMachinesTrust TestTrustMigratesOntoMachines TestDesiredStateOperatorWrites TestDesiredAbsentAddsNothing'
  f="$ROOT/tokenledger/hub/api/fleet_node_identity_test.go"
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q 'machine := enrolledMachine(et)' "$ROOT/tokenledger/hub/api/fleet_trust.go" \
    || { WHY="nodeTrust no longer judges the machine the endpoint enrolled as"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='冒名节点领凭据 / 中继凭据被拒、名册读 name_borrowed、hello 记审计；真机照领；信任在机器上：托管加入码一次、一小时、写机器；入口开的登录随机器；旧的按登录信任迁到机器；期望状态只有操作者能写（go test 七条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；十二条测试按名核对在' ;;
    3) WHAT='没有 go：十二条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- release-tampered (#2335, EPIC #2329 C7): a machine takes a release from
# the hub only, and a tampered byte anywhere — a tree file, an artifact, the
# manifest, the signature, a different key — installs nothing; GitHub out of
# reach (and a restarted hub) still hands out what it stored. The hub half is
# Go; this drill pins its tests by name and runs them when go is here.
drill_release_tampered() {
  CAP=120; local t0 out rc tests f
  tests='TestReleaseBuiltOnStableAndFetched TestReleaseFetchWithGitHubDown TestReleaseTamperRefused TestReleaseVerifyDirCatchesEdit TestReleaseOffIs404'
  f="$ROOT/tokenledger/hub/api/fleet_release_test.go"
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  grep -q 'digest does not match the manifest' "$ROOT/tokenledger/shared/release/release.go" \
    || { WHY="Unpack no longer checks each file against the signed manifest"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='stable 一动入口就打包签名；机器从入口取到全部文件与二进制；GitHub 断了、入口重启也照样取；树 / 二进制 / 清单 / 签名 / 钥匙任一处被改都整个不换、不留半成品（go test 五条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；十二条测试按名核对在' ;;
    3) WHAT='没有 go：十二条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- node-identity-report-differs (task MPCX): a node's hostname / os_user are
# its own word; whose login it is, whether it is an admin and which machine it
# speaks for are read from the identity it enrolled with (enrolled_host +
# enrolled_user), and a member's device road never enrolls an admin node or a
# machine's program.
drill_node_identity_report_differs() {
  CAP=120; local t0 out tests f
  tests='TestNodeIdentityReReportGetsNoPeerCert TestNodeIdentityAdminIsTheEnrollments TestNodeIdentityMachineIsTheEnrollments TestNodeIdentityLoginCodeNamesItsLogin TestNodeIdentityReReportIsNotRoutedTo TestNodeIdentityOperatorJoinKeepsItsHostname TestPeerCertOwnerOnlyShortAndAudited TestPeerCertLoginBoundOnBothEnds TestNodeAdminToken'
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$ROOT"/tokenledger/hub/api/*_test.go 2>/dev/null || { WHY="the hub half's test $out is gone"; return 1; }
  done
  grep -q 'admin: hp.Admin && s.nodeAdminOK(ep)' "$ROOT/tokenledger/hub/api/nodes.go" \
    || { WHY="a node's admin role no longer reads the login it enrolled as"; return 1; }
  grep -q '"endpoints", "enrolled_user"' "$ROOT/tokenledger/hub/store/store.go" \
    || { WHY="endpoints.enrolled_user is gone"; return 1; }
  grep -q 'routeHost, routeUser := s.routeSelf(ep, self)' "$ROOT/tokenledger/hub/api/nodes.go" \
    || { WHY="a link is no longer routed to by the identity nodeSelf holds it to"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='成员设备改报别人的登录 / 机器（用量上报或心跳）领不到对等证书与中继，也不被挑来承载那个人的中继、聊天、终端、服务日志、svc、预览；报管理员登录名不是管理员节点、不当刷新中继、不收开号；报 root 与别的机器名不替那台机器写入口、不领管理员座位令牌；开号加入码只认它的登录；真机器、真座位、本人两个登录、运营者入册后改了名的机器照旧（go test 九条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；九条测试按名核对在' ;;
    3) WHAT='没有 go：九条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- hub-forwarded-untrusted-peer (task MPCX): X-Forwarded-For / -Host /
# -Proto are read only from a peer CCQUOTA_TRUSTED_PROXIES lists (or another
# replica's hand-over); anyone else's are removed before any reader sees them.
drill_hub_forwarded_untrusted_peer() {
  CAP=120; local t0 out tests
  tests='TestTrustedProxies TestForwardedTrust'
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$ROOT"/tokenledger/hub/api/*_test.go 2>/dev/null || { WHY="the hub half's test $out is gone"; return 1; }
  done
  grep -q 'CCQUOTA_TRUSTED_PROXIES' "$ROOT/tokenledger/hub/cmd/ccquota/hub.go" \
    || { WHY="the hub no longer reads CCQUOTA_TRUSTED_PROXIES"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='列出的代理与副本转交照旧带来来源地址、主机与 https；别的对端带的 X-Forwarded-* 读之前删掉并计数；log 模式照旧读、只计数；不设与以前一样（go test 两条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；两条测试按名核对在' ;;
    3) WHAT='没有 go：两条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- node-identity-machine-report (task MPCX): a machine's own node program
# keeps a renamed host nothing else holds, its service seat and the logins the
# hub opened on its machine; anything else it reports is held to its
# enrollment. A user pod's program is held to its pod.
drill_node_identity_machine_report() {
  CAP=120; local t0 out tests
  tests='TestNodeIdentityMachineReportIsHeld TestNodeIdentityPodProgramStaysInItsPod TestNodeIdentityMachineIsTheEnrollments TestMachineLinkCarriesEveryLogin TestMachineLinkSessionLandsOnItsLogin TestNodeIdentityHostHeldWhenBothTrusted TestNodeAdminTokenReusesOnlyItsOwnSeat TestNodeIdentityCacheFollowsTrust TestNodeIdentityNamesMatchLiterally TestNodeIdentityCountedCost TestNodeIdentityCacheBounded TestNodeIdentityCacheFollowsAccountsAndRoles'
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$ROOT"/tokenledger/hub/api/*_test.go 2>/dev/null || { WHY="the hub half's test $out is gone"; return 1; }
  done
  grep -q 'case id.Member || enr.Pinned || pod:' "$ROOT/tokenledger/hub/api/node_identity.go" \
    || { WHY="a login the hub opened on a machine is no longer held to that machine"; return 1; }
  grep -q 'case id.Machine && !s.machineLoginOpen(id.EnrolledHost, user, pod):' "$ROOT/tokenledger/hub/api/node_identity.go" \
    || { WHY="a machine program's reported login is no longer held to the logins opened on its machine"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='机器程序报别的机器程序的名字、没入册的可信名、个人 pod 名、那台没开过的登录，都按入册身份算；改名的 Mac、服务座位、那台开过的登录照旧；个人 pod 的程序只代表它自己的 pod：机器名不动、只认 pod 的登录、不领座位、不是运营者、入口名单只是自己的；多登录机器的通道照旧；入册机器与上报机器都可信时照样按入册算，开出来的登录、pod 里的登录机器名永远是入册那台，座位只复用自己入册那台的（不分大小写），名字里的 % _ 按字面匹配；身份缓存有界、账号与角色变化即时生效，热心跳语句数有上限（go test 十二条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；十二条测试按名核对在' ;;
    3) WHAT='没有 go：十二条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- node-identity-device-road (task MPCX): a device road's node is its
# person's login or no node; the registry row, "operator", an ownerless node,
# a machine name's trust, a forced lease and usage all read the identity the
# hub holds a node to, never its report.
drill_node_identity_device_road() {
  CAP=120; local t0 out tests
  tests='TestNodeIdentityDeviceRoadNeedsALogin TestNodeIdentityRegistryRowIsHeld TestNodeIdentityDeviceIsNeverOperator TestNodeIdentityOwnerlessNodeActsForNoOne TestNodeIdentityDeviceTakesNoMachineTrust TestNodeLeaseForceStaysInTheFamily TestNodeIdentityUsageUnderTheEnrolledLogin TestLoginNodeCannotSelfTrust TestRelayOwnerBoundary TestNodeIdentityLinkedEndpointIsTheDevices TestNodeIdentityWorkerMapIsTheHeldLogins TestNodeIdentitySpareLoginIsNotTheOperators TestNodeIdentityMachineIDTakeover TestNodeIdentityDeviceLoginsAsTheyAre TestNodeIdentityDevicesSharingANameEachTheirOwn TestNodeIdentityDeviceLoginEntryNote TestNodeIdentityServiceShipperIsQuiet TestNodeIdentityGroundSuffixBuysNothing TestNodeIdentityConcurrentDeviceNames TestNodeIdentityReplayCodeAndFullSeatName'
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$ROOT"/tokenledger/hub/api/*_test.go 2>/dev/null || { WHY="the hub half's test $out is gone"; return 1; }
  done
  grep -q 'host, user = s.routeSelf(&ep, s.nodeSelfFrom(&ep, host, user))' "$ROOT/tokenledger/hub/api/fleet.go" \
    || { WHY="the registry row no longer names the identity the hub holds the node to"; return 1; }
  grep -q 'machineHolderOK(tx, machineID, endpointID, at)' "$ROOT/tokenledger/hub/store/fleet.go" \
    || { WHY="a snapshot's machine id is no longer bound to the node that holds it"; return 1; }
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='设备路按原样记登录（大小写、_ - .、32 位内），root 与无登录记成本人的别名、永不是机器程序；同名同登录的两台设备各有自己的节点、绑各自的人，谁也不被拒；签过的请求只答一次、按来源与设备限速；登录不在 SSH 入口范围的节点通行证上写明；只上报用量的服务不动身份缓存；后来绑到设备的端点也算设备；老的未记登录的设备端点不当机器程序、首报不记成 root；登记行按入册身份写、machine_id 不被活着的别的节点改指（久未出声、同机未记登录可接手，花名册上写明）；设备、开出来还没人认的登录都不是运营者；运营者绑过设备的电脑照旧；名字另有端点入册时设备不继承信任；--force 只收自家租约；用量与 worker 图按入册登录；带后缀的名字同样复查、不够就加长、入库时原子地防重名，算出同一后缀也拿不到别人的名字；中继与会话列表只给设备自己那个人（go test 二十条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；二十条测试按名核对在' ;;
    3) WHAT='没有 go：二十条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# ---- machine-agent-wrong-login (#2333, EPIC #2329 C5): the machine's one node
# program speaks for every login over one link; a login hello proven with the
# wrong token, or a message for a login the link does not carry, must be
# refused on both halves — never run as the wrong login, never as root.
drill_machine_agent_wrong_login() {
  CAP=180; local t0 out rc api e2e agt f e g
  api='TestMachineLinkRefusesWrongLogin TestMachineLinkCarriesEveryLogin TestMachineLinkSessionLandsOnItsLogin TestMachineLinkAccountCreateGoesToTheAdminLogin TestMachineLinkMoveLandsOnItsLogin'
  e2e='TestMachineLinkAndPlainAgents TestMachineAgentRunsEachLoginAsItself'
  agt='TestMachineLinkDemuxByLogin TestPrepCmdRunsAsTheLogin TestPrepCmdStrictOnlyForARootMachine'
  f="$ROOT/tokenledger/hub/api/node_machine_test.go"
  e="$ROOT/tokenledger/e2e/node_machine_test.go"
  g="$ROOT/tokenledger/agent/node_machine_test.go"
  t0=$(now)
  for out in $api; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  for out in $e2e; do
    grep -q "^func $out(" "$e" 2>/dev/null || { WHY="the联调 test $out is not in ${e#$ROOT/}"; return 1; }
  done
  for out in $agt; do
    grep -q "^func $out(" "$g" 2>/dev/null || { WHY="the node half's test $out is not in ${g#$ROOT/}"; return 1; }
  done
  grep -q 'ep.OSUser != login' "$ROOT/tokenledger/hub/api/node_machine.go" \
    || { WHY="loginEndpoint no longer holds a login hello to its own token's login"; return 1; }
  grep -q 'CodeWrongLogin' "$ROOT/tokenledger/agent/node_machine.go" \
    || { WHY="the node's demux no longer refuses a login it does not serve"; return 1; }
  go_half "^($(printf '%s %s %s' "$api" "$e2e" "$agt" | tr ' ' '|'))\$" ./hub/api ./e2e github.com/verkyyi/claude-fleet/tokenledger/agent; case $? in
    0) WHAT='整机连接上账号 hello 拿别人的 / 机器的 / 别的机器的令牌都答 WRONG_LOGIN、不上线、记审计；不认识的账号两端都拒；会话、开号、迁移各落在自己的账号；真的 RunMachine 以各账号身份跑控制器（go test 十条）' ;;
    1) return 1 ;;
    2) WHAT='入口的 Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；十条测试按名核对在' ;;
    3) WHAT='没有 go：十条测试按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
  SECS=$(since "$t0")
}

# A fleet whose tmux server is gone — an old login's per-repo fleet still
# reported to the hub (2026-10-08 mac-b, fleet-globex-monorepo) — took a home
# start, answered UNKNOWN and never tried the next candidate (issue #2477).
drill_place_server_down() {
  CAP=120; local t0 lbl out rc gohalf
  t0=$(now)
  lbl="bk2477-$$"
  # node half: no server on the label ⇒ the helper says so, rc 0; a server
  # without the fleet's session ⇒ says that; the fleet's session there ⇒ rc 1
  out=$(bash -c '. "$1/fleet-lib.sh"; fleet_server_down "$2"' _ "$BIN" "$lbl"); rc=$?
  [ "$rc" = 0 ] && [ "$out" = "fleet $lbl has no running tmux server" ] \
    || { WHY="fleet_server_down missed a fleet with no server (rc=$rc): $out"; return 1; }
  tmux -L "$lbl" -f /dev/null new-session -d -s "$lbl" 2>/dev/null
  out=$(bash -c '. "$1/fleet-lib.sh"; fleet_server_down "$2"' _ "$BIN" "$lbl"); rc=$?
  tmux -L "$lbl" kill-server 2>/dev/null
  [ "$rc" = 1 ] && [ -z "$out" ] || { WHY="fleet_server_down called a live fleet down (rc=$rc): $out"; return 1; }
  # the adapter's start asks before any spawn and exits 8; the controller files 8 as not attempted
  grep -q 'fleet_server_down "$sess"' "$BIN/fleet-control-read.sh" \
    || { WHY="fleet-control-read.sh start no longer asks fleet_server_down before a spawn"; return 1; }
  grep -q '8: "UNAVAILABLE"' "$BIN/fleet_control.py" \
    || { WHY="fleet_control.py no longer files exit 8 as UNAVAILABLE (not attempted)"; return 1; }
  gohalf='hub half: the Go gate (tokenledger.yml) runs the down-fleet tests'
  go_half 'TestPlacement(SkipsDownFleet|SameLoginPrefersLiveFleet)$|TestClientPlaceServerDownTriesNextMachine$' ./hub/api; case $? in
    0) gohalf='hub half: go test 不选 down / 同登录选活的 / 退 8 换下一台 ok' ;;
    1) return 1 ;;
    2) gohalf='hub half: no go module cache / toolchain here — the Go gate (tokenledger.yml) runs the down-fleet tests' ;;
  esac
  SECS=$(since "$t0")
  WHAT="服务不在的 fleet：节点 start 先问、退 8（没试过）；入口不选 down 的 fleet；$gohalf"
}

# A file dropped into the writing area on one computer, the session opened on
# another (2026-10-07 #2392: a MacBook screenshot, the session on mac-d): the
# issue named the MacBook's path, the worker could not read it (issue #2393).
drill_attach_cross_machine() {
  CAP=120; local t0 d="$WORK/attach" out rc gohalf
  mkdir -p "$d/conf/attachments/$(printf 'a%.0s' $(seq 32))" "$d/qb"
  t0=$(now)
  # client half: compose hands the file itself to the place script (--attach)
  for f in "$BIN"/*; do ln -sf "$f" "$d/qb/"; done
  rm -f "$d/qb/fleet-client-place.sh"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*"\n' > "$d/qb/fleet-client-place.sh"; chmod +x "$d/qb/fleet-client-place.sh"
  printf 'PNG' > "$d/shot.png"
  printf '{"title":"看图","body":"看图 %s","repo":"acme/web","attachments":["%s"]}\n' "$d/shot.png" "$d/shot.png" > "$d/q.json"
  out=$(FLEET_SWITCH_STATE="$d" FLEET_COMPOSE_LOG="$d/q.ndjson" python3 "$d/qb/fleet-compose.py" --send "$d/q.json" 2>&1)
  case "$out" in *"--attach $d/shot.png"*) ;; *) WHY="compose sends only the path, not the file: $out"; return 1 ;; esac
  grep -q 'req\["attachments"\]' "$BIN/fleet-client-place.sh" \
    || { WHY="fleet-client-place.sh does not send the attachments' bytes to the hub"; return 1; }
  # node half: claude-fleet names where the agent lands them (CapAttach) …
  out=$(FLEET_CONF_DIR="$d/conf" bash "$BIN/fleet-hub-node.sh" paths 2>/dev/null)
  case "$out" in *"attach	$d/conf/attachments"*) ;; *) WHY="fleet-hub-node.sh paths names no attachment directory: $out"; return 1 ;; esac
  # … and the start's text names THIS machine's path where the client's stood
  printf 'PNG' > "$d/conf/attachments/$(printf 'a%.0s' $(seq 32))/shot.png"
  out=$(cd "$BIN" && python3 -c '
import sys, fleet_control
c = fleet_control.Control.__new__(fleet_control.Control); c.conf_dir = __import__("pathlib").Path(sys.argv[1])
print(c.attached_body({"body": "看图 /Users/me/shot.png", "attachments": [{"id": "a" * 32, "name": "shot.png",
      "sha256": "0" * 64, "size": 3, "from": "/Users/me/shot.png"}]}))' "$d/conf" 2>&1)
  [ "$out" = "看图 $d/conf/attachments/$(printf 'a%.0s' $(seq 32))/shot.png" ] \
    || { WHY="the node's start text does not name the landed file: $out"; return 1; }
  gohalf='hub half: the Go gate (tokenledger.yml) runs the attachment tests'
  go_half 'TestClientPlace(CarriesAttachments|AttachmentsToAnOlderNode)$|TestFetchAttachments$' ./hub/api github.com/verkyyi/claude-fleet/tokenledger/agent; case $? in
    0) gohalf='hub half: go test 入口转交 / 旧节点照说 / 节点下载校验 ok' ;;
    1) return 1 ;;
    2) gohalf='hub half: no go module cache / toolchain here — the Go gate (tokenledger.yml) runs the attachment tests' ;;
  esac
  SECS=$(since "$t0")
  WHAT="附件随任务到会话机器：写作区交 --attach，节点名下 attachments/<id>/<名>，正文写那台的路径；$gohalf"
}

# The warm pool locks the machine (issue #2502): every ensure tick was admitted,
# its spawn opened nothing, and its reservation stayed the full settle time — so
# three slots kept "room for 0" on a machine half free. For real, on a sandbox
# state dir with stubbed readings (16000 MB, 50 % free, ~1200 MB a session ⇒ room
# for 4): five failed pool ticks (admitted, then gone without a window) and a
# real spawn must still be admitted with its full room; a spawn that IS running
# counts and the doctor's holders line names it; one that confirmed its window
# keeps its reservation after it exits.
drill_pool_admit_phantoms() {
  CAP=60; local t0 d="$WORK/pa" out sp
  mkdir -p "$d/tmp"
  adm() { env FLEET_ADMIT=1 TMPDIR="$d/tmp" HOME="$d" FLEET_MEM_TOTAL_MB=16000 \
            FLEET_MEM_PS_CMD="printf '101 1 $(id -u) 409600 01:00 claude\n'" \
            FLEET_MEM_PROBE_CMD='echo 1 50 0 0' FLEET_LOAD_PROBE_CMD='echo 0.5' \
            FLEET_GLOBAL_MAX_SESSIONS=0 FLEET_MAX_SESSIONS=0 FLEET_MACHINE_MAX_SESSIONS=0 \
            bash -c "source '$BIN/fleet-lib.sh'; $1" 2>&1; }
  t0=$(now)
  for _ in 1 2 3 4 5; do adm 'fleet_session_cap_ok fleet >/dev/null' >/dev/null; done
  out=$(adm 'fleet_admit_reserved; fleet_machine_headroom')
  case "$out" in 0$'\n'4\ *) ;; *) WHY="five failed pool ticks left phantoms (reserved; headroom): $out"; return 1 ;; esac
  sleep 30 & sp=$!
  : > "$d/tmp/.claude-dash/global/admit-reserve/fleet.$sp.1"
  out=$(adm 'fleet_admit_reserved; fleet_admit_holders')
  kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
  case "$out" in 1*"pid $sp sleep 30"*) ;; *) WHY="a running spawn's reservation must count and be named: $out"; return 1 ;; esac
  adm 'fleet_session_cap_ok fleet >/dev/null && fleet_admit_confirm >/dev/null' >/dev/null
  out=$(adm 'fleet_admit_reserved')
  [ "$out" = 1 ] || { WHY="a confirmed window's reservation must outlive its spawner (got $out)"; return 1; }
  SECS=$(since "$t0")
  WHAT="5 拍失败的预热不留预留、真放置照样有 4 个位置；在跑的 spawn 计入并列出 pid+命令；开出窗口的确认后独立计入"
}

# guide-admission-room (issue #3472): a newcomer's FIRST window — the onboarding
# guide — refused three times by the room estimate on mac-d (pressure normal, 28 %
# free, floor 15 %, «room for 0 more at ~960 MB»), and the stop sat in a file.
# For real on a sandbox state dir with stubbed readings (16000 MB, 18 % free,
# ~1200 MB a session ⇒ room 0, above the floor): an ordinary spawn is held, the
# guide's admission (FLEET_ADMIT_GUIDE=1, what dash-raw-session asks for the pinned
# /fleet-onboard window) passes, a warn pressure still holds it; and a guide tick
# that stops writes onboard.stuck AND says it (an onboard-stuck alert event).
drill_guide_admission_room() {
  CAP=30; local t0 d="$WORK/gar" out ev
  mkdir -p "$d/tmp" "$d/conf/global"
  adm() { env FLEET_ADMIT=1 TMPDIR="$d/tmp" HOME="$d" FLEET_CONF_DIR="$d/conf" FLEET_MEM_TOTAL_MB=16000 \
            FLEET_MEM_PS_CMD="printf '101 1 $(id -u) 409600 01:00 claude\n'" \
            FLEET_MEM_PROBE_CMD="echo ${P:-1} 18 0 0" FLEET_LOAD_PROBE_CMD='echo 0.5' \
            FLEET_GLOBAL_MAX_SESSIONS=0 FLEET_MAX_SESSIONS=0 FLEET_MACHINE_MAX_SESSIONS=0 \
            bash -c "source '$BIN/fleet-lib.sh'; $1" 2>&1; }
  t0=$(now)
  out=$(adm 'FLEET_ADMIT_ROOM=hold fleet_session_cap_ok fleet; echo "|rc=$?"')
  case "$out" in *'pressure normal'*'room for 0 more'*'|rc=1') ;; *) WHY="an ordinary spawn at room 0 must be held under the strict rule: $out"; return 1 ;; esac
  out=$(adm 'FLEET_ADMIT_GUIDE=1 fleet_session_cap_ok fleet; echo "|rc=$?"')
  [ "$out" = '|rc=0' ] || { WHY="the onboarding guide was refused at normal pressure above the floor: $out"; return 1; }
  out=$(P=2 adm 'FLEET_ADMIT_GUIDE=1 fleet_session_cap_ok fleet; echo "|rc=$?"')
  case "$out" in *'pressure warn'*'|rc=1') ;; *) WHY="a warn pressure must still hold the guide: $out"; return 1 ;; esac
  grep -q '\[ "\$NAME" = guide \] && \[ "\$PIN" = 1 \] && \[ "\$PROMPT" = /fleet-onboard \] && _admit_guide=1' "$BIN/dash-raw-session.sh" \
    || { WHY="dash-raw-session does not ask the waiver for the pinned /fleet-onboard guide"; return 1; }
  # the third try that never spoke: the stop is written and said
  : > "$d/conf/global/onboard.pending"; printf '3\n' > "$d/conf/global/onboard.tries"; printf '0\n' > "$d/conf/global/onboard.retry"
  printf 'drill\n' > "$d/conf/global/onboard.person"   # a person is here (issue #4852)
  printf '引导窗口没能打开：dash-raw-session: machine memory tight · x\n' > "$d/conf/global/onboard.openfail"
  adm "fleet_guide_tick gar-nosuch-$$" >/dev/null
  [ -s "$d/conf/global/onboard.stuck" ] || { WHY="three tries did not write onboard.stuck"; return 1; }
  ev=$(find "$d" -name alerts.events -type f 2>/dev/null | head -n 1)
  grep -q 'onboard-stuck.*新手引导没开：引导窗口没能打开' "${ev:-/nonexistent}" 2>/dev/null \
    || { WHY="the stop was filed but not said (no onboard-stuck event in ${ev:-alerts.events}): $(cat "$d/conf/global/onboard.stuck")"; return 1; }
  SECS=$(since "$t0")
  WHAT="room 0、压力正常、在保底线之上：普通会话照拦，新手引导放行，压力 warn 仍拦；三次没开口写 onboard.stuck 并发出 onboard-stuck 事件"
}

# admit-room-advice (issue #3479): the newcomer's SECOND ordinary session on mac-d
# (drill 35) — pressure normal, 25 % free, floor 15 %, «room for 0 more at ~882 MB
# each»: the hysteresis an earlier hold left and a just-opened window's reservation
# took the one-more estimate to 0 while 757 MB sat above the floor. For real, on a
# sandbox state dir with mac-d's numbers (16384 MB, agents of 294 MB × 3 = 882,
# admit-held + one confirmed reservation): the spawn gate admits and notes it, the
# capacity beat tells the hub room 1 (not «full»), a second reservation, warn
# pressure and the floor still hold, FLEET_ADMIT_ROOM=hold gives the old refusal.
drill_admit_room_advice() {
  CAP=30; local t0 d="$WORK/ara" out
  t0=$(now)
  local g="$d/tmp/.claude-dash/global"   # FLEET_C: the state dir under TMPDIR
  setup() { rm -rf "$d"; mkdir -p "$g/admit-reserve" "$d/conf"
    : > "$g/admit-held"; : > "$g/admit-reserve/guide.ok.1"; }
  adm() { env FLEET_ADMIT=1 TMPDIR="$d/tmp" HOME="$d" FLEET_CONF_DIR="$d/conf" FLEET_MEM_TOTAL_MB=16384 \
            FLEET_MEM_PS_CMD="printf '101 1 $(id -u) 301056 01:00 claude\n'" \
            FLEET_MEM_PROBE_CMD="echo ${P:-1} ${A:-25} 0 0" FLEET_LOAD_PROBE_CMD='echo 0.5' \
            FLEET_GLOBAL_MAX_SESSIONS=0 FLEET_MAX_SESSIONS=0 FLEET_MACHINE_MAX_SESSIONS=0 "$@" 2>&1; }
  setup
  out=$(adm FLEET_ADMIT_ROOM=hold bash -c "source '$BIN/fleet-lib.sh'; fleet_session_cap_ok fleet; echo \"|rc=\$?\"")
  case "$out" in *'pressure normal'*'room for 0 more at ~882 MB'*'|rc=1') ;; *) WHY="the strict rule does not reproduce mac-d's refusal: $out"; return 1 ;; esac
  setup   # admitted, and its window opened (confirmed) — so it stays reserved
  out=$(adm bash -c "source '$BIN/fleet-lib.sh'; fleet_session_cap_ok fleet; rc=\$?; [ \$rc = 0 ] && fleet_admit_confirm >/dev/null; echo \"|rc=\$rc\"")
  [ "$out" = '|rc=0' ] || { WHY="room 0 at normal pressure, 757 MB above the floor + reserved, refused the second session: $out"; return 1; }
  grep -q 'admitted at normal pressure (advice)' "$g/admit-advice.log" 2>/dev/null \
    || { WHY="the advice admission was not noted in global/admit-advice.log"; return 1; }
  # spawns still opening their window bind (an open one is in avail — #3487)
  local sa sb; sleep 30 & sa=$!; sleep 30 & sb=$!
  : > "$g/admit-reserve/x.$sa.1"; : > "$g/admit-reserve/y.$sb.2"
  out=$(adm bash -c "source '$BIN/fleet-lib.sh'; fleet_session_cap_ok fleet; echo \"|rc=\$?\"")
  kill "$sa" "$sb" 2>/dev/null; wait "$sa" "$sb" 2>/dev/null
  case "$out" in *'room for 0 more'*'(2 still opening)'*'|rc=1') ;; *) WHY="a session past the floor + 2 spawns still opening must still be held: $out"; return 1 ;; esac
  setup; out=$(P=2 adm bash -c "source '$BIN/fleet-lib.sh'; fleet_session_cap_ok fleet; echo \"|rc=\$?\"")
  case "$out" in *'pressure warn'*'|rc=1') ;; *) WHY="warn pressure must still hold: $out"; return 1 ;; esac
  setup; out=$(A=14 adm bash -c "source '$BIN/fleet-lib.sh'; fleet_session_cap_ok fleet; echo \"|rc=\$?\"")
  case "$out" in *'内存紧张'*'|rc=1') ;; *) WHY="below the kept-back floor must still hold: $out"; return 1 ;; esac
  setup; out=$(adm bash "$BIN/fleet-control-read.sh" capacity)
  case "$out" in *'"admit":true'*'"room":2}'*) ;; *) WHY="the capacity beat under mac-d's reading must say admit:true room 2 (the hub reads room < 1 as full): $out"; return 1 ;; esac
  grep -q '^func TestClientPlaceNamedFullSaysPinned(' "$ROOT/tokenledger/hub/api/fleet_place_fallback_test.go" 2>/dev/null \
    || { WHY="the hub half's test TestClientPlaceNamedFullSaysPinned is not in fleet_place_fallback_test.go"; return 1; }
  SECS=$(since "$t0")
  WHAT="mac-d 的数（25% 空闲、保底 15%、约 882 MB/会话、残留 hold + 1 个刚开的窗口）：普通第二个会话放行并记下；容量拍子报 room 2；两个还在开的 spawn、压力 warn、低于保底线仍拦；FLEET_ADMIT_ROOM=hold 复现原拒绝"
}

# admit-open-window-twice (issue #3487): after #3480 mac-d still refused a
# newcomer's FIRST ordinary session (drill 36, 2026-10-12T04:02:09Z): pressure
# normal, 29 % free, «room for 0 more at ~822 MB each: 4751 MB available, 2457 MB
# kept back, 3 admitted not yet counted» — 4751 − 2457 − 3 × 822 = −172. The three
# were the guide's and the warm pool's windows, open and confirmed, their agents
# already in `avail`: charged twice. For real on a sandbox state dir with those
# numbers (16384 MB, 3 agents of 274 MB × 3 = 822, 29 %, three .ok reservations):
# the spawn gate admits and notes «0 still opening»; three spawns still running
# unconfirmed hold, the message giving the sum it weighed; warn pressure holds.
drill_admit_open_window_twice() {
  CAP=30; local t0 d="$WORK/aow" out g sp1 sp2 sp3
  t0=$(now); g="$d/tmp/.claude-dash/global"
  setup() { rm -rf "$d"; mkdir -p "$g/admit-reserve" "$d/conf"
    for k in guide.ok.1 pool-a.ok.2 pool-b.ok.3; do : > "$g/admit-reserve/$k"; done; }
  adm() { env FLEET_ADMIT=1 TMPDIR="$d/tmp" HOME="$d" FLEET_CONF_DIR="$d/conf" FLEET_MEM_TOTAL_MB=16384 \
            FLEET_MEM_PS_CMD="printf '101 1 $(id -u) 280576 01:00 claude\n102 1 $(id -u) 280576 01:00 claude\n103 1 $(id -u) 280576 01:00 claude\n'" \
            FLEET_MEM_PROBE_CMD="echo ${P:-1} 29 0 0" FLEET_LOAD_PROBE_CMD='echo 0.5' \
            FLEET_GLOBAL_MAX_SESSIONS=0 FLEET_MAX_SESSIONS=0 FLEET_MACHINE_MAX_SESSIONS=0 "$@" 2>&1; }
  setup
  out=$(adm FLEET_ADMIT_ROOM=hold bash -c "source '$BIN/fleet-lib.sh'; fleet_session_cap_ok fleet; echo \"|rc=\$?\"")
  case "$out" in *'room for 0 more at ~822 MB each: 4751 MB available, 2457 MB kept back, 3 admitted not yet counted'*'|rc=1') ;;
    *) WHY="the strict rule does not reproduce drill 36's refusal: $out"; return 1 ;; esac
  setup
  out=$(adm bash -c "source '$BIN/fleet-lib.sh'; fleet_session_cap_ok fleet; echo \"|rc=\$?\"")
  [ "$out" = '|rc=0' ] || { WHY="three open windows charged again refused the first session at 29 % free: $out"; return 1; }
  grep -q '3 admitted not yet counted (0 still opening) — admitted at normal pressure (advice)' "$g/admit-advice.log" 2>/dev/null \
    || { WHY="the advice admission was not noted with what it weighed: $(cat "$g/admit-advice.log" 2>/dev/null)"; return 1; }
  rm -rf "$g/admit-reserve"; mkdir -p "$g/admit-reserve"
  sleep 30 & sp1=$!; sleep 30 & sp2=$!; sleep 30 & sp3=$!
  : > "$g/admit-reserve/a.$sp1.1"; : > "$g/admit-reserve/b.$sp2.2"; : > "$g/admit-reserve/c.$sp3.3"
  out=$(adm bash -c "source '$BIN/fleet-lib.sh'; fleet_session_cap_ok fleet; echo \"|rc=\$?\"")
  kill "$sp1" "$sp2" "$sp3" 2>/dev/null; wait "$sp1" "$sp2" "$sp3" 2>/dev/null
  case "$out" in *'(3 still opening)'*'4751 − 2457 − 3 × 822 > 0, and that is -172'*'|rc=1') ;;
    *) WHY="three spawns still opening must hold, naming the sum it weighed: $out"; return 1 ;; esac
  setup; out=$(P=2 adm bash -c "source '$BIN/fleet-lib.sh'; fleet_session_cap_ok fleet; echo \"|rc=\$?\"")
  case "$out" in *'pressure warn'*'|rc=1') ;; *) WHY="warn pressure must still hold: $out"; return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="drill 36 的数（29% 空闲、保底 2457 MB、约 822 MB/会话、3 个已开的窗口）：第一个普通会话放行并记「0 still opening」；3 个还在开的 spawn 仍拦且写出 4751 − 2457 − 3 × 822 = -172；压力 warn 仍拦"
}

# linux-admit-host-load (issue #3308): in an ACK pod /proc/loadavg is the whole ECS
# node's — 6.29/core on 2026-10-11 while the pod used a sliver of its 2-core
# cpu.max — so fleet_machine_admit held every new session there. For real: the
# host reading 6.29/core through the machine reading (no load stub), a sandbox
# cgroup (cpu.max 200000/100000, an idle cpu.stat): no cgroup holds as before; the
# idle pod admits however busy the host; a pod using 1.95 of 2 cores, or throttled
# 40 %, holds with the container's own numbers; FLEET_ADMIT_LOAD_PER_CORE=0 admits.
drill_linux_admit_host_load() {
  CAP=20; local t0 d="$WORK/lahl" out
  t0=$(now)
  rm -rf "$d"; mkdir -p "$d/conf/cluster" "$d/tmp" "$d/cg"
  printf '{\n"ts": %s,\n"load_per_core": "6.29"\n}\n' "$(date +%s)" > "$d/conf/cluster/machine.json"
  printf '200000 100000\n' > "$d/cg/cpu.max"
  printf 'usage_usec 5000000\nuser_usec 4000000\nsystem_usec 1000000\nnr_periods 900\nnr_throttled 0\nthrottled_usec 0\n' > "$d/cg/cpu.stat"
  adm() { env FLEET_ADMIT=1 TMPDIR="$d/tmp" HOME="$d" FLEET_CONF_DIR="$d/conf" FLEET_MACHINE_TASKS=off \
            FLEET_MEM_TOTAL_MB=16384 FLEET_MEM_PS_CMD="printf '101 1 $(id -u) 102400 01:00 claude\n'" \
            FLEET_MEM_PROBE_CMD='echo 1 66 0 0' FLEET_CPU_STAT_FILE="$d/cg/cpu.stat" \
            FLEET_ADMIT_CPU_SAMPLE_SECS=0.1 "$@" \
            bash -c "source '$BIN/fleet-lib.sh'; fleet_machine_admit; echo \"|rc=\$?\"" 2>&1; }
  out=$(adm FLEET_CPU_MAX_FILE="$d/cg/none")
  case "$out" in *'6.29/core'*'|rc=1') ;; *) WHY="with no cgroup limit the host's 6.29/core must still hold (the old rule): $out"; return 1 ;; esac
  out=$(adm FLEET_CPU_MAX_FILE="$d/cg/cpu.max")
  [ "$out" = '|rc=0' ] || { WHY="an idle pod (0 of 2 cores) was held by the host's 6.29/core: $out"; return 1; }
  out=$(adm FLEET_CPU_MAX_FILE="$d/cg/cpu.max" FLEET_ADMIT_CPU_READING='0 1.95 2.00')
  case "$out" in *'container cpu busy'*'1.95 of 2.00 cores'*'|rc=1') ;; *) WHY="a pod using 1.95 of 2 cores must hold with its own numbers: $out"; return 1 ;; esac
  out=$(adm FLEET_ADMIT_CPU_READING='40 1.00 2.00')
  case "$out" in *'40% throttled'*'|rc=1') ;; *) WHY="a pod throttled 40 % must hold: $out"; return 1 ;; esac
  out=$(adm FLEET_ADMIT_CPU_READING='40 1.95 2.00' FLEET_ADMIT_LOAD_PER_CORE=0)
  [ "$out" = '|rc=0' ] || { WHY="FLEET_ADMIT_LOAD_PER_CORE=0 must turn the cgroup reading off too: $out"; return 1; }
  SECS=$(since "$t0")
  WHAT="宿主 6.29/core（ACK 节点）、pod cpu.max 2 核：没有 cgroup 照旧拦；pod 闲时放行；pod 用 1.95/2 核或被限流 40% 时按容器自己的数拦；FLEET_ADMIT_LOAD_PER_CORE=0 一并关掉"
}

# linux-admit-burst (issue #4287): the gate read a 1-core pod's cgroup over 0.5 s,
# and on the domestic path's test pod (2026-10-15) that swung 0 → 50 % throttled
# within seconds while the pod averaged 0.25 cores — the probe's view step had
# just started two Claude sessions, so its `fleet codex --new` was refused
# 负载过高. For real: a sandbox cgroup (cpu.max 1 core) whose cpu.stat a writer
# moves at a full, throttled core while the gate samples, over a minute that
# averaged 0.2 cores / 5 % throttled: with the minute's note the gate admits; the
# old instant sample (FLEET_ADMIT_CPU_WINDOW_SECS=0) holds on the burst; with no
# note yet it samples (holds) and leaves one; a minute that really averaged 0.95
# cores holds, naming the window.
drill_linux_admit_burst() {
  CAP=20; local t0 d="$WORK/lab" out n wp
  t0=$(now)
  rm -rf "$d"; mkdir -p "$d/conf/global" "$d/tmp" "$d/cg"
  printf '100000 100000\n' > "$d/cg/cpu.max"
  n=$(date +%s)
  printf '%s 1000000000 10000 1000\n' "$((n - 60))" > "$d/conf/global/admit-cpu.window"
  # 0.2 cores and 5 % throttled since the note, then a full throttled core from now on
  # stopped by a flag, never a bare kill: a killed loop's in-flight `mv` lands after
  # the static reading written below and the last leg read 0.2 cores (#4380)
  ( u=1012000000 p=10600 t=1030
    while [ ! -e "$d/cg/stop" ]; do
      printf 'usage_usec %s\nnr_periods %s\nnr_throttled %s\n' "$u" "$p" "$t" > "$d/cg/cpu.stat.w"
      mv -f "$d/cg/cpu.stat.w" "$d/cg/cpu.stat"
      u=$((u + 100000)); p=$((p + 1)); t=$((t + 1)); sleep 0.1
    done ) &
  wp=$!
  sleep 0.3
  adm() { env FLEET_ADMIT=1 TMPDIR="$d/tmp" HOME="$d" FLEET_CONF_DIR="$d/conf" FLEET_MACHINE_TASKS=off \
            FLEET_MEM_TOTAL_MB=16384 FLEET_MEM_PS_CMD="printf '101 1 $(id -u) 102400 01:00 claude\n'" \
            FLEET_MEM_PROBE_CMD='echo 1 66 0 0' FLEET_CPU_STAT_FILE="$d/cg/cpu.stat" FLEET_CPU_MAX_FILE="$d/cg/cpu.max" \
            FLEET_ADMIT_CPU_SAMPLE_SECS=0.5 "$@" \
            bash -c "source '$BIN/fleet-lib.sh'; fleet_machine_admit; echo \"|rc=\$?\"" 2>&1; }
  out=$(adm)
  [ "$out" = '|rc=0' ] || { kill "$wp" 2>/dev/null; wait "$wp" 2>/dev/null; WHY="a pod that averaged 0.2 cores over the minute was held by its last half second: $out"; return 1; }
  out=$(adm FLEET_ADMIT_CPU_WINDOW_SECS=0)
  case "$out" in *'container cpu busy'*'|rc=1') ;; *) kill "$wp" 2>/dev/null; wait "$wp" 2>/dev/null; WHY="the old 0.5 s sample should still see the burst (FLEET_ADMIT_CPU_WINDOW_SECS=0): $out"; return 1 ;; esac
  rm -f "$d/conf/global/admit-cpu.window"
  out=$(adm)
  : > "$d/cg/stop"; wait "$wp" 2>/dev/null
  case "$out" in *'container cpu busy'*'|rc=1') ;; *) WHY="with no note yet the gate must sample and hold on a busy core: $out"; return 1 ;; esac
  [ -s "$d/conf/global/admit-cpu.window" ] || { WHY="the first reading left no note for the next one"; return 1; }
  # its own counters file: nothing the writer above ever wrote can land on it (#4520:
  # this leg once read the writer's 0.25 cores against the note — rc 0, no words)
  mkdir -p "$d/cg2"
  n=$(date +%s)
  printf 'usage_usec 1057000000\nnr_periods 10600\nnr_throttled 1300\n' > "$d/cg2/cpu.stat"
  printf '%s 1000000000 10000 1000\n' "$((n - 60))" > "$d/conf/global/admit-cpu.window"
  out=$(adm FLEET_CPU_STAT_FILE="$d/cg2/cpu.stat")
  case "$out" in *'0.9'?' of 1.00 cores used'*'over the last 6'?'s'*'|rc=1') ;; *) WHY="a minute at 0.95 of 1 core must hold, naming the window: $out"; return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="1 核 pod，最近一分钟均 0.2 核 / 限流 5%，采样那半秒满核被限流：放行；旧的 0.5 秒采样（WINDOW_SECS=0）照旧拦；还没有记录时照采样拦并留下记录；一分钟真用 0.95 核时拦，写明「over the last 60s」"
}

# admit-lock-live-holder: the admission's read + reserve lock (issue #1831) was
# broken by any waiter that had itself waited 10 s, whoever held it. Eight spawns at
# once on a slow runner queue longer than that behind LIVE holders, and the last
# walked in beside one: 4 admitted into room for 3 (fleet-admit-selftest F, red by
# luck). For real, on a lock dir with the waits shrunk (FLEET_ADMIT_LOCK_*_TICKS):
# a live holder keeps it past the silent-holder wait; a dead holder's is taken.
drill_admit_lock_live_holder() {
  CAP=20; local t0 d="$WORK/alk" hold dead w
  t0=$(now); rm -rf "$d"; mkdir -p "$d"
  grep -q '^_fleet_admit_lock()' "$BIN/fleet-lib.sh" || { WHY="fleet-lib.sh has no _fleet_admit_lock"; return 1; }
  take() { env FLEET_ADMIT_LOCK_UNKNOWN_TICKS=25 FLEET_ADMIT_LOCK_MAX_TICKS=150 bash -c '
    source "$1/fleet-lib.sh"; t0=$SECONDS; _fleet_admit_lock "$2"; echo $((SECONDS - t0)); _fleet_admit_unlock "$2"' _ "$BIN" "$d/lk"; }
  sleep 30 & hold=$!
  mkdir "$d/lk" && echo "$hold" > "$d/lk/pid"
  take > "$d/out" & w=$!
  sleep 3
  if [ -s "$d/out" ] || [ "$(cat "$d/lk/pid" 2>/dev/null)" != "$hold" ]; then
    kill "$hold" "$w" 2>/dev/null; wait "$hold" "$w" 2>/dev/null
    WHY="a live holder lost the admission lock to a waiter after ~1 s of waiting"; return 1
  fi
  rm -f "$d/lk/pid"; rmdir "$d/lk"; kill "$hold" 2>/dev/null; wait "$hold" 2>/dev/null; wait "$w"
  [ -s "$d/out" ] || { WHY="the waiter never took the lock its holder released"; return 1; }
  sh -c 'exit 0' & dead=$!; wait "$dead"
  mkdir "$d/lk" && echo "$dead" > "$d/lk/pid"
  w=$(take); [ "${w:-99}" -le 2 ] || { WHY="a dead holder's lock was not taken over within 2 s (${w}s)"; return 1; }
  SECS=$(since "$t0")
  WHAT="准入锁：活着的持有者超过旧的 10 秒也不被抢；持有者已死 1–2 秒内接手、没写 pid 的照旧等过再接手——八个并发开会话不再放进第四个"
}

# linux-admit-pod-start (issue #4290): a person's pod (FLEET_USER_POD=1) runs its
# fleet container at a 1-core limit and rolls to a new image on every release; in
# the minutes after a roll the gate read 1.51 of 1.00 cores / 59 % throttled over
# the minute and refused the person's own new session (and the guide). For real,
# through fleet_session_cap_ok on a sandbox cgroup reading: on a shared machine
# that reading holds; on a person's pod it admits and the admission notes it in
# admit-advice.log; the capacity beat says admit:true there; memory pressure still
# holds on the pod; FLEET_ADMIT_POD_CPU=hold restores the hold.
drill_linux_admit_pod_start() {
  CAP=20; local t0 d="$WORK/laps" out lg
  t0=$(now)
  rm -rf "$d"; mkdir -p "$d/conf/global" "$d/tmp"
  run() { env FLEET_ADMIT=1 TMPDIR="$d/tmp" HOME="$d" FLEET_CONF_DIR="$d/conf" FLEET_MACHINE_TASKS=off \
            FLEET_MEM_TOTAL_MB=16384 FLEET_MEM_PS_CMD="printf '101 1 $(id -u) 102400 01:00 claude\n'" \
            FLEET_MEM_PROBE_CMD='echo 1 66 0 0' FLEET_ADMIT_CPU_READING='59 1.51 1.00 51' "$@"; }
  cap() { run "$@" bash -c "source '$BIN/fleet-lib.sh'; fleet_session_cap_ok laps >/dev/null 2>&1; echo \"rc=\$?\"; fleet_machine_admit; echo \"|rc=\$?\"" 2>&1; }
  out=$(cap)
  case "$out" in *'rc=1'*'1.51 of 1.00 cores used'*'over the last 51s'*'|rc=1') ;; *) WHY="on a shared machine 1.51 of 1 core must still hold: $out"; return 1 ;; esac
  out=$(cap FLEET_USER_POD=1)
  case "$out" in 'rc=0'*'|rc=0') ;; *) WHY="a person's own pod was refused their own session over its CPU: $out"; return 1 ;; esac
  lg=$(find "$d/tmp" -name admit-advice.log 2>/dev/null | head -1)
  grep -q "1.51 of 1.00 cores used.*person's own pod (advice)" "${lg:-/nonexistent}" 2>/dev/null \
    || { WHY="the pod's admission over a busy CPU left no line in admit-advice.log: ${lg:-none} $(cat "${lg:-/nonexistent}" 2>&1)"; return 1; }
  out=$(run FLEET_USER_POD=1 bash "$BIN/fleet-control-read.sh" capacity 2>&1)
  case "$out" in *'"admit":true'*) ;; *) WHY="the pod's heartbeat must say admit:true over a busy CPU: $out"; return 1 ;; esac
  out=$(cap FLEET_USER_POD=1 FLEET_MEM_PROBE_CMD='echo 4 5 0 0')
  case "$out" in *'rc=1'*'内存紧张'*'|rc=1') ;; *) WHY="memory pressure must still hold on a person's pod: $out"; return 1 ;; esac
  out=$(cap FLEET_USER_POD=1 FLEET_ADMIT_POD_CPU=hold)
  case "$out" in *'rc=1'*'container cpu busy'*'|rc=1') ;; *) WHY="FLEET_ADMIT_POD_CPU=hold must restore the hold: $out"; return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="1 核 pod 一分钟读 1.51 核 / 限流 59%：共享机器照拦；个人 pod 放行并在 admit-advice.log 记一行，心跳 admit:true；个人 pod 内存紧张照拦；FLEET_ADMIT_POD_CPU=hold 回到拦"
}

drill_load_governance() {
  CAP=20; local out t0
  t0=$(now)
  out=$(python3 "$BIN/fleet-load-governance-selftest.py" 2>&1) || { WHY="$out"; return 1; }
  SECS=$(since "$t0")
  WHAT='CPU/load population, failed native turn, bounded test workers and pre-record title validation'
}

# mac-admit-load-not-busy (issue #4077): macOS counts waiting processes in its
# load average — a 15-core Mac read load 47.2 on 15 cores (3.1/core) with the CPU
# 40 % busy, and every login's gate answered admit=false 负载过高, so no new
# session and no pool refill anywhere. For real, through the daemon's machine
# reading (no load stub): that reading at 40 % busy admits and the heartbeat says
# admit:true; 92 % busy holds and admit_why names the CPU; past the 5/core hard
# cap it holds naming the load; a reading with no cpu_busy (an older daemon) and
# no live probe falls back to the old load rule; the task's own probe publishes
# a cpu_busy share.
drill_mac_admit_load_not_busy() {
  CAP=20; local t0 d="$WORK/malnb" out
  t0=$(now)
  rm -rf "$d"; mkdir -p "$d/conf/cluster" "$d/tmp"
  mr() { printf '{\n"ts": %s,\n"load_per_core": "%s"%s\n}\n' "$(date +%s)" "$1" "${2:+,
\"cpu_busy\": \"$2\"}" > "$d/conf/cluster/machine.json"; }
  run() { env FLEET_ADMIT=1 TMPDIR="$d/tmp" HOME="$d" FLEET_CONF_DIR="$d/conf" FLEET_MACHINE_TASKS=off \
            FLEET_MEM_TOTAL_MB=16384 FLEET_MEM_PS_CMD="printf '101 1 $(id -u) 102400 01:00 claude\n'" \
            FLEET_MEM_PROBE_CMD='echo 1 66 0 0' FLEET_CPU_MAX_FILE="$d/none" "$@"; }
  adm() { run "$@" bash -c "source '$BIN/fleet-lib.sh'; fleet_machine_admit; echo \"|rc=\$?\"" 2>&1; }
  mr 3.15 0.400
  out=$(adm)
  [ "$out" = '|rc=0' ] || { WHY="load 3.15/core at 40 % CPU must admit: $out"; return 1; }
  out=$(run bash "$BIN/fleet-control-read.sh" capacity 2>&1)
  case "$out" in *'"admit":true'*) ;; *) WHY="the heartbeat at 40 % CPU must say admit:true: $out"; return 1 ;; esac
  mr 3.15 0.920
  out=$(run bash "$BIN/fleet-control-read.sh" capacity 2>&1)
  case "$out" in *'"admit":false'*'"admit_why":"负载过高（CPU 92%）"'*) ;; *) WHY="92 % busy must hold and admit_why name the CPU: $out"; return 1 ;; esac
  mr 16.40 0.400
  out=$(adm)
  case "$out" in *'machine load extreme'*'16.40/core'*'|rc=1') ;; *) WHY="16.4/core is past even the maximum population correction and must hold: $out"; return 1 ;; esac
  mr 3.15
  out=$(adm FLEET_CPU_BUSY_PROBE_CMD=true)
  case "$out" in *'machine load high'*'3.15/core'*'no CPU-busy reading'*'|rc=1') ;; *) WHY="with no busy reading the old load rule must hold: $out"; return 1 ;; esac
  out=$(env -u FLEET_MACHINE_TASKS python3 "$BIN/fleet-machine-tasks.py" probe 2>&1)
  case "$out" in *'"cpu_busy": "'[01].[0-9][0-9][0-9]'"'*) ;; *) WHY="the machine-reading task must publish a cpu_busy share: $out"; return 1 ;; esac
  SECS=$(since "$t0")
  WHAT="15 核 Mac 3.1/核、CPU 40%：经机器读数放行、心跳 admit:true；CPU 92% 挡且 admit_why 写「负载过高（CPU 92%）」；过人口修正后的极端硬上限仍挡；没有 cpu_busy 读数回到老负载规则；守护的读数任务发布 cpu_busy"
}

# pod-disk-node-tmp (issue #3974): a Linux pod has no TMPDIR, and its /tmp is the
# NODE's shared root disk — 13 GB free of 61 on 2026-10-13 because of the other
# tenants, while the login's own home volume had 46 GB. Every disk rail measured
# /tmp: the warm pool held at `disk 13GB < 15GB` (every ⌘N cold-started Codex,
# 4.8 s to a prompt), diskguard wrote an incident every 5 minutes, and its gate
# was 1 GB from refusing every spawn. For real: a `df` shim answering per path
# (/tmp 13 GB, the sandbox home 46 GB) under diskguard's --free / --gate 15 with
# TMPDIR unset; TMPDIR set (a Mac) still measures TMPDIR; FLEET_DISK_TARGET wins;
# the pool and the bar's alert read the same target.
drill_pod_disk_node_tmp() {
  CAP=15; local t0 d="$WORK/pdnt" out
  t0=$(now)
  rm -rf "$d"; mkdir -p "$d/home" "$d/mac-tmp" "$d/shim"
  cat > "$d/shim/df" <<SH
#!/bin/sh
for a; do p=\$a; done
case "\$p" in
  $d/home*) k=48234496 ;;
  $d/mac-tmp*) k=104857600 ;;
  *) k=13631488 ;;
esac
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf 'fake 1 1 %s 1%% /x\n' "\$k"
SH
  # A Linux pod: fleet-lib.sh gives a Mac with no TMPDIR launchd's per-user one.
  printf '#!/bin/sh\necho Linux\n' > "$d/shim/uname"
  chmod +x "$d/shim/df" "$d/shim/uname"
  dg() { env -u TMPDIR -u FLEET_DISK_TARGET PATH="$d/shim:$PATH" HOME="$d/home" FLEET_CONF_DIR="$d/conf" "$@"; }
  out=$(dg bash "$BIN/fleet-diskguard.sh" --free 2>&1)
  [ "$out" = 46 ] || { WHY="a pod with no TMPDIR must measure its home (46 GB), not the node's /tmp (13): got $out"; return 1; }
  out=$(dg bash "$BIN/fleet-diskguard.sh" --gate 15 2>&1; echo "|rc=$?")
  [ "$out" = '|rc=0' ] || { WHY="the spawn gate refused on the node's /tmp: $out"; return 1; }
  out=$(dg TMPDIR="$d/mac-tmp" bash "$BIN/fleet-diskguard.sh" --free 2>&1)
  [ "$out" = 100 ] || { WHY="with TMPDIR set (a Mac) the TMPDIR volume must still be measured: got $out"; return 1; }
  out=$(dg TMPDIR="$d/mac-tmp" FLEET_DISK_TARGET=/tmp bash "$BIN/fleet-diskguard.sh" --free 2>&1)
  [ "$out" = 13 ] || { WHY="FLEET_DISK_TARGET must win: got $out"; return 1; }
  out=$(dg bash -c "source '$BIN/fleet-lib.sh'; fleet_disk_target")
  [ "$out" = "$d/home" ] || { WHY="fleet_disk_target with no TMPDIR: $out"; return 1; }
  grep -qF 'target="${FLEET_DISK_TARGET:-${TMPDIR:-${HOME:-/tmp}}}"' "$BIN/fleet-alerts.sh" \
    || { WHY="fleet-alerts.sh's inline copy of fleet_disk_target drifted"; return 1; }
  SECS=$(since "$t0")
  WHAT="pod 无 TMPDIR：/tmp（节点共享盘）13 GB、家 46 GB——diskguard --free 读 46、--gate 15 放行；有 TMPDIR（Mac）照读 TMPDIR；FLEET_DISK_TARGET 优先；侧栏告警读同一个目标"
}

# hubsess-daemon-nohup (issue #2630): the collector is a LaunchDaemon now, and
# macOS's nohup detaches from the console through launchd and EXITS when it
# cannot — every time under a daemon — so `--ensure` started no loop and the
# other machines' rows stood still for 5 hours ("loop none"); meanwhile two
# shells' --ensure raced past one pid file and two loops served one cache. The
# drill puts such a nohup first on PATH and fires two --ensure and a --loop at
# once: within 5s exactly ONE loop runs, it holds the lock, --status names it.
drill_hubsess_daemon_nohup() {
  CAP=5; local t0 d="$WORK/hsn" n p f
  mkdir -p "$d/bin" "$d/fake" "$d/tmp" "$d/conf"
  for f in "$BIN"/*; do ln -sf "$f" "$d/bin/"; done
  printf '#!/bin/sh\necho "nohup: can'"'"'t detach from console" >&2\nexit 127\n' > "$d/fake/nohup"
  printf '#!/bin/sh\nexit 1\n' > "$d/fake/tmux"
  chmod +x "$d/fake/nohup" "$d/fake/tmux"
  hsn() { env HOME="$d" PATH="$d/fake:$PATH" TMPDIR="$d/tmp" FLEET_CONF_DIR="$d/conf" FLEET_SKIP_GLOBAL_CONF=1 \
            CCQUOTA_FLEET=1 FLEET_HUB_SESSIONS_CMD='printf "{\"machines\":[],\"sessions\":[],\"nodes\":[]}\n"' \
            FLEET_HUB_SESSIONS_EVERY=1 FLEET_HUB_SESSIONS_LOOP_SECS=20 bash "$d/bin/fleet-hub-sessions.sh" "$@"; }
  t0=$(now)
  hsn --ensure & hsn --ensure & ( hsn --loop >/dev/null 2>&1 & )
  wait
  until_ok "$CAP" sh -c 'pgrep -f "^bash $1 --loop" >/dev/null' _ "$d/bin/fleet-hub-sessions.sh" \
    || { WHY="with a nohup that cannot detach, no loop started — the LaunchDaemon case"; return 1; }
  SECS=$(since "$t0")
  sleep 1
  n=$(pgrep -f "^bash $d/bin/fleet-hub-sessions.sh --loop" | wc -l | tr -d ' ')
  p=$(pgrep -f "^bash $d/bin/fleet-hub-sessions.sh --loop" | head -1)
  [ "$n" = 1 ] || { pkill -f "^bash $d/bin/fleet-hub-sessions.sh --loop"; WHY="$n loops serve one cache after two --ensure + a --loop at once"; return 1; }
  case "$(hsn --status 2>/dev/null)" in "loop $p "*) ;; *) kill "$p" 2>/dev/null; WHY="--status does not name the lock holder $p: [$(hsn --status 2>&1)]"; return 1 ;; esac
  kill "$p" 2>/dev/null
  WHAT="nohup 退出、两次 --ensure 加一个 --loop 同时起：${SECS}s 内恰好一个 loop，持锁，--status 看得见"
}

# ---- dist-no-github (#2776, EPIC #2770 C6): GitHub out of reach and stable moved —
# every install still reaches the new version from the hub alone. The sandbox is
# bin/dist-no-github-selftest.sh's (git insteadOf + a curl proxy into a recorder,
# a fake hub on 127.0.0.1, the real scripts). Every member is merged (EPIC #2770
# wave 4), so the drill runs --strict: DIST_AWAIT cannot hide a red leg again.
drill_dist_no_github() {
  CAP=120; local t0 out
  t0=$(now)
  out=$(bash "$BIN/dist-no-github-selftest.sh" --strict 2>&1) || { WHY="$(printf '%s\n' "$out" | grep -m 3 -E '^(RED|FAIL)' | cut -c1-220 | tr '\n' '|')"; return 1; }
  SECS=$(since "$t0")
  WHAT="GitHub 黑洞下（--strict）：$(printf '%s\n' "$out" | tail -1 | sed 's/^dist-no-github: //') — 每个安装都只从入口到了新版"
}

# ---- dist-publish-tampered (#2772, EPIC #2770 C2): the hub takes stable only from a
# publish, so a publish is the one door a wrong version could come in by — bytes
# changed on the way, a token from another repo / branch / workflow, a stable moved
# backwards. The hub hashes the archive into git's tree and the commit objects into
# their shas and refuses (400 / 401 / 409), leaving its stable where it was; the Go
# tests do it for real against a real `git archive`, GitHub a black hole. The CI
# half — what fleet-release-publish.sh sends, its token never on an argv — is its
# selftest against a loopback hub.
drill_dist_publish_tampered() {
  CAP=120; local t0 out rc tests f
  tests='TestPublishTamperedTreeRefused TestPublishIdentityRefused TestPublishOnlyForward TestPublishStoresAndServesWithGitHubGone'
  f="$ROOT/tokenledger/hub/api/fleet_publish_test.go"
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  t0=$(now)
  out=$(bash "$BIN/fleet-release-publish-selftest.sh" 2>&1) \
    || { WHY="the CI half: $(printf '%s' "$out" | grep -m 3 FAIL | cut -c1-200 | tr '\n' '|')"; return 1; }
  WHAT='CI 送的是整个提交 + 从入口 stable 起的提交链，令牌不上命令行'
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT="${WHAT}；入口：改一个字节 400、别的仓 / 分支 / 流程 401、回退 / 横跳 409、GitHub 黑洞零命中（go test 四条）" ;;
    1) return 1 ;;
    2) WHAT="${WHAT}；入口的 Go 测试这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们" ;;
    3) WHAT="${WHAT}；没有 go：五条测试按名核对在，Go 门（tokenledger.yml）跑它们" ;;
  esac
  SECS=$(since "$t0")
}

# ---- hub-stream-silent (#2794, EPIC #2792 C2): the push channel held open by a
# proxy that neither sends nor closes — the page must not believe it is live.
# The page half by name (the console's sessions.ts, since the old console's
# lib/stream.js went with claude-fleet#3939: a silent stream is dropped at 30 s
# and opened again with a backoff, the reconnect is the catch-up, twice silent
# or one that cannot be built polls every 10 s); the hub half's ping and scope
# by name (and go test with a toolchain).
drill_hub_stream_silent() {
  CAP=120; local t0 out rc js="$ROOT/extras/web-console/src/shared/sessions.ts" tests f
  tests='TestFleetStreamPing TestFleetStreamScoped TestFleetStreamOnlyOnChange'
  f="$ROOT/tokenledger/hub/api/fleet_stream_test.go"
  t0=$(now)
  grep -q 'export const WATCHDOG_MS = 30_000;' "$js" || { WHY="sessions.ts no longer gives up on a silent stream at 30 s"; return 1; }
  grep -q 'es.addEventListener("ping", alive);' "$js" || { WHY="sessions.ts no longer takes the hub's ping as a sign of life"; return 1; }
  grep -q 'if (++silent >= 2) { startPoll(); later(60_000); return; }' "$js" \
    || { WHY="sessions.ts no longer falls back to the 10 s poll on a stream silent twice"; return 1; }
  grep -q 'var fleetStreamPing = 20 \* time.Second' "$ROOT/tokenledger/hub/api/fleet_stream.go" \
    || { WHY="the hub no longer pings an idle stream every 20 s"; return 1; }
  for out in $tests; do
    grep -q "^func $out(" "$f" 2>/dev/null || { WHY="the hub half's test $out is not in ${f#$ROOT/}"; return 1; }
  done
  WHAT='页面：代理挂住的推送 30 s 断开重连（1→2→4→8→15 s）、重连即补一份；连着两次没声音或建不起来退回 10 s 轮询（按名核对）'
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in 0) WHAT="${WHAT}；入口每 20 s ping、只发本人的、没变不发（go test）" ;; 1) return 1 ;; esac
  SECS=$(since "$t0")
}

# ---- dist-bad-signature (#2773, EPIC #2770 C3): the hub's release does not
# verify against the key this login pinned — the install-sync tick takes nothing:
# fetch-failed, still the old version, nothing half-made in fleet.versions/, and
# GitHub not asked instead. Same sandbox as dist-no-github, one named leg.
drill_dist_bad_signature() {
  CAP=60; local t0 out
  t0=$(now)
  out=$(bash "$BIN/dist-no-github-selftest.sh" bad-signature 2>&1) || { WHY="$(printf '%s\n' "$out" | grep -m 2 -E '^(RED|FAIL)' | cut -c1-220 | tr '\n' '|')"; return 1; }
  SECS=$(since "$t0")
  WHAT="入口发来的包验不过章：install-sync 记 fetch-failed、不切、不留半成品、不找 GitHub"
}

# ---- bootstrap-reaches-github (#2775, EPIC #2770 C5): a new login's first install
# on a managed machine (FLEET_NODE_ROOT/current = the stable) and on a machine with
# only a hub that keeps releases — GitHub a black hole in both. GREEN = the login
# reads the new version and nothing asked GitHub, the starter repo included.
drill_bootstrap_reaches_github() {
  CAP=120; local t0 out
  t0=$(now)
  out=$(bash "$BIN/dist-no-github-selftest.sh" --strict bootstrap bootstrap-hub 2>&1) || { WHY="$(printf '%s\n' "$out" | grep -m 2 -E '^(RED|FAIL)' | cut -c1-220 | tr '\n' '|')"; return 1; }
  SECS=$(since "$t0")
  WHAT="新登录第一次装：托管机器链接运行时、只有入口时取验过章的 stable，种子仓从装好的那份做——GitHub 黑洞下两条路都没碰 GitHub"
}

# ---- service-log-cross-login (#2797, EPIC #2792 C5): a person spells another
# login (or a made-up one) into …/services/<login>/<name>/log, or the node is
# asked for a file the register does not name. The hub answers 403 before any
# node is asked, masks every credential-shaped line, asks the node once per
# service; the node opens only the register's <log>/logins/<login>/<name>.log,
# the lane's own login, never a link. Go tests by name (and run with a
# toolchain), the page's 403-is-a-word by name (the console's ServiceSheet).
drill_service_log_cross_login() {
  CAP=180; local t0 out rc api agt fa fg
  api='TestServiceLogCrossLoginIs403 TestServiceLogOneFollowForManyViewers TestRedactLogLine'
  agt='TestServiceLogOnlyTheRegisteredFile'
  fa="$ROOT/tokenledger/hub/api/fleet_service_log_test.go"
  fg="$ROOT/tokenledger/agent/node_service_log_test.go"
  t0=$(now)
  grep -q 'if visible != nil && !visible(host, login) {' "$ROOT/tokenledger/hub/api/fleet_service_log.go" \
    || { WHY="handleServiceLog no longer asks FleetScope before anything else"; return 1; }
  grep -q 'serviceLogPath(a.cfg.ServicesFile, login, req.Name)' "$ROOT/tokenledger/agent/node_service_log.go" \
    || { WHY="the node no longer takes the log path from the register for the lane's own login"; return 1; }
  for out in $api; do
    grep -q "^func $out(" "$fa" 2>/dev/null || { WHY="the hub half's test $out is not in ${fa#$ROOT/}"; return 1; }
  done
  grep -q "^func $agt(" "$fg" 2>/dev/null || { WHY="the node half's test $agt is not in ${fg#$ROOT/}"; return 1; }
  WHAT='别人的登录名拼进地址 → 403、节点一次都没被问；只读登记表里本登录的那个文件（测试按名核对在，Go 门跑它们）'
  grep -q 'if (s === 403) return setMode("denied");' "$ROOT/extras/web-console/src/admin/pages/ServiceSheet.tsx" \
    || { WHY="the console's ServiceSheet no longer takes a 403 as a word (it would retry)"; return 1; }
  WHAT="${WHAT}；页面：403 是一句话、不重试（按名核对）"
  go_half "^($(printf '%s %s' "$api" "$agt" | tr ' ' '|'))\$" ./hub/api github.com/verkyyi/claude-fleet/tokenledger/agent; case $? in
    0) WHAT="${WHAT}；go test：403、一份节点流、打码、只读登记的文件" ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- usage-unattributed (#3204): a login runs Claude with no /login (its
# sessions on the credential proxy's pool), so ~/.claude.json has no
# oauthAccount. The agent skipped every Claude scan there — silently, Codex
# being on — and the person's usage stopped on the hub. The agent now files
# such a login's turns under the claude:local pool, and the hub raises
# usage_silent on a (machine, login) working past the threshold with no usage.
# Go tests by name (run with a toolchain).
drill_usage_unattributed() {
  CAP=120; local t0 out rc t
  local agent_tests='TestAgent_NoLoginFilesClaudeUsageUnderThePool TestAgent_NoLoginNoTranscriptsFilesNothing'
  local hub_tests='TestUsageSilentRaisedWhenWorkingLoginSendsNothing TestUsageSilentQuietWhenUsageFlowsOrNothingWorks TestUsageSilentAfterFromEnv'
  t0=$(now)
  grep -q 'id, err = identity.ClaudePoolWith(a.cfg.Home, a.loginReader(claudeConfigMax)), nil' "$ROOT/tokenledger/agent/agent.go" 2>/dev/null \
    || { WHY="the agent no longer files a login with no oauthAccount under the claude:local pool"; return 1; }
  grep -q 's.UsageSilentTick(now, false)' "$ROOT/tokenledger/hub/api/fleet_alerts.go" \
    || { WHY="the alerts sweep no longer runs the usage_silent check"; return 1; }
  for t in $agent_tests; do
    grep -q "^func $t(" "$ROOT/tokenledger/agent/claude_pool_test.go" 2>/dev/null \
      || { WHY="the agent half's test $t is not in tokenledger/agent/claude_pool_test.go"; return 1; }
  done
  for t in $hub_tests; do
    grep -q "^func $t(" "$ROOT/tokenledger/hub/api/fleet_usage_silent_test.go" 2>/dev/null \
      || { WHY="the hub half's test $t is not in tokenledger/hub/api/fleet_usage_silent_test.go"; return 1; }
  done
  WHAT='没 /login 的登录：Claude 用量记进 claude:local 池、照常归到人；会话 working 超 30 分钟没用量 → usage_silent，用量一到就清（测试按名核对在，Go 门跑它们）'
  go_half "^($(printf '%s %s' "$agent_tests" "$hub_tests" | tr ' ' '|'))\$" github.com/verkyyi/claude-fleet/tokenledger/agent ./hub/api; case $? in
    0) WHAT='没 /login 的登录的 Claude 用量进 claude:local 池（来源 session、不动登录账号）；没对话目录不造池；working 超阈值没用量 → usage_silent，用量到 / 不工作即清（go test）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- pool-usage-unattributed (#3226, EPIC #3225 C1): a subscription-pool
# request whose usage lands under nobody, or under whoever the report names.
# The cluster proxy reported {principal, tokens} and the hub took the principal
# from the body: a wrong or empty one filed the tokens elsewhere, and nothing
# said which task they were for. Now the proxy reports each request with the
# pass it rode on; the hub files ONE pool_usage row under that pass's person and
# session (a report with no pass / a forged one / another principal is refused
# 403 pool_usage_refused, nothing written), repo / issue frozen from the
# session's lease, and an ownerless row is refused by the store itself.
# Go tests by name (run with a toolchain).
drill_pool_usage_unattributed() {
  CAP=120; local t0 out rc t
  local api_tests='TestPoolUsageRefusedWithoutItsPass TestPoolUsageOneRowPerRequestWithItsLease TestPoolUsageOrchestratorToLoginOwner TestPoolUsageNodeReportAndNoOwnerless'
  local store_tests='TestPersonUsageSinceMatchesTheOldBuckets TestPoolUsageForAndLease'
  local tl="$ROOT/tokenledger/hub"
  t0=$(now)
  grep -q 'c, why := s.poolUsagePass(rep.Cred, rep.Provider' "$tl/api/fleet_person_budget.go" 2>/dev/null \
    || { WHY="the hub no longer takes a usage report's person from the pass it rode on"; return 1; }
  grep -q 'u := store.PoolUsage{Principal: c.Principal, WorkerID: c.WorkerID' "$tl/api/fleet_person_budget.go" \
    || { WHY="the hub files a cluster report under something other than the pass's principal / session"; return 1; }
  grep -q 'return ErrPoolUsageNoPrincipal' "$tl/store/pool_usage.go" 2>/dev/null \
    || { WHY="the store no longer refuses an ownerless pool_usage row"; return 1; }
  grep -q 'u.Cred, u.Principal, u.WorkerID' "$ROOT/tokenledger/shared/credproxy/credproxy.go" \
    || { WHY="the cluster proxy no longer reports each request with its pass"; return 1; }
  for t in $api_tests; do
    grep -q "^func $t(" "$tl/api/pool_usage_test.go" 2>/dev/null \
      || { WHY="the hub half's test $t is not in tokenledger/hub/api/pool_usage_test.go"; return 1; }
  done
  for t in $store_tests; do
    grep -q "^func $t(" "$tl/store/pool_usage_test.go" 2>/dev/null \
      || { WHY="the store half's test $t is not in tokenledger/hub/store/pool_usage_test.go"; return 1; }
  done
  WHAT='池子用量一笔一行记在通行证的人名下：无通行证 / 伪造 / 自报别人的上报被拒且不写；repo/issue 取自租约；无主行存不进去（测试按名核对在，Go 门跑它们）'
  go_half "^($(printf '%s %s' "$api_tests" "$store_tests" | tr ' ' '|'))\$" ./hub/api ./hub/store; case $? in
    0) WHAT='池子用量一笔一行：只认通行证的人与会话（无 / 伪造 / 自报不符 → 403 不写），repo/issue 取自租约，编排记给登录主人，个人上限读同一张表且与旧桶口径相等（go test）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- pool-usage-silent (#3233, EPIC #3225): requests keep going out on the
# subscription pool and their usage stops landing — the proxy's report broke,
# or the hub refuses it. Nothing said so: a person's usage stood still for
# three days until someone looked. The hub sees both halves — every resolve the
# proxy asks before it forwards, every pool_usage row — and raises
# pool_usage_silent on a person whose passes kept resolving past
# FLEET_POOL_USAGE_SILENT_ALERT_SECS with no row in that time; a row, or the
# proxy going quiet, clears it. Go tests by name (run with a toolchain).
drill_pool_usage_silent() {
  CAP=120; local t0 out rc t
  local tests='TestPoolUsageSilentRaisedWhenResolvesGoUnbilled TestPoolUsageSilentQuietWhenBilledOrIdle TestPoolUsageSilentFromResolves TestPoolUsageSilentAfterFromEnv'
  local tl="$ROOT/tokenledger/hub"
  t0=$(now)
  # resolve is the credential gateway core's since P1 ③a: it tells the host,
  # and the host's answer is the hub's notePoolResolve (cred_core.go)
  grep -q 'e.d.Hub.NotePoolResolve(c.Principal, now)' "$tl/credgate/resolve.go" 2>/dev/null \
    && grep -q 'h.s.notePoolResolve(principal, now)' "$tl/api/cred_core.go" 2>/dev/null \
    || { WHY="the hub no longer counts a resolve the credential proxy was answered (credgate/resolve.go → api/cred_core.go)"; return 1; }
  grep -q 's.PoolUsageSilentTick(now, false)' "$tl/api/fleet_alerts.go" \
    || { WHY="the alerts sweep no longer runs the pool_usage_silent check"; return 1; }
  grep -q 'srv.PoolUsageSilentAfter = api.PoolUsageSilentAfterFromEnv()' "$ROOT/tokenledger/hub/cmd/ccquota/hub.go" \
    || { WHY="the hub no longer reads FLEET_POOL_USAGE_SILENT_ALERT_SECS"; return 1; }
  for t in $tests; do
    grep -q "^func $t(" "$tl/api/fleet_pool_usage_silent_test.go" 2>/dev/null \
      || { WHY="the hub half's test $t is not in tokenledger/hub/api/fleet_pool_usage_silent_test.go"; return 1; }
  done
  WHAT='代理一直在为某人放行、池子用量却没进账超 30 分钟 → pool_usage_silent；记账一到 / 代理不再放行即清（测试按名核对在，Go 门跑它们）'
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='某人的通行证在代理处连续解析超阈值、pool_usage 一行没有 → pool_usage_silent；伪造通行证不算；一笔记账 / 代理停问即清；正常记账、零散使用、关掉时不报（go test）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- pool-usage-node-dropped (#3376, EPIC #3225 C1's patch): a login's local
# proxy's usage. The hub dropped the whole report when no person was mapped to
# the login — nothing written, nothing said — and filed the rest as one row a
# provider: no session, no model, no cache split, all of it 「没挂在任务上」.
# Now the hub resolves the login's owner like every node read (principalOnNode:
# the machine's account, else the login row bound to this endpoint); with none,
# nothing is written (no ownerless rows) but pool_usage_unowned is raised, and
# cleared by the first report that files. The proxy reports one entry per
# (provider, session's worker_id, account, model) with the split, the session
# named by the worker_id its launcher minted it for; the hub freezes repo /
# issue from that session's lease. An old proxy's aggregate is filed as before.
drill_pool_usage_node_dropped() {
  CAP=120; local t0 out rc t
  local api_tests='TestPoolUsageNodeReportAndNoOwnerless TestPoolUsageNodeReportPerSession TestPersonBudgetNode'
  local tl="$ROOT/tokenledger/hub"
  t0=$(now)
  grep -q 's.unownedUsage(ep, host, user, rep, now)' "$tl/api/fleet_person_budget.go" 2>/dev/null \
    || { WHY="the hub drops a node report from a login with no person in silence again"; return 1; }
  grep -q 'principal, err := s.principalOnNode(ep.ID, host, user)' "$tl/api/fleet_person_budget.go" \
    || { WHY="the node usage report no longer finds the login's owner the way every node read does"; return 1; }
  grep -q 's.Store.LeaseForWorker(e.WorkerID, now)' "$tl/api/fleet_person_budget.go" \
    || { WHY="a node report's session row no longer takes its task from the session's lease"; return 1; }
  grep -q 'self.budget.add(provider, extra\["tokens"\], split, self.budget.worker(sid), acct, meter.model)' "$ROOT/bin/fleet-cred-proxy.py" \
    || { WHY="the local proxy no longer meters each answer under its session, account and model"; return 1; }
  grep -q 'wid=$(session_worker)' "$ROOT/bin/fleet-session-cred.sh" \
    || { WHY="the launcher no longer names the session's worker_id when the proxy mints its pass"; return 1; }
  for t in $api_tests; do
    grep -q "^func $t(" "$tl/api/pool_usage_test.go" "$tl/api/fleet_person_budget_test.go" 2>/dev/null \
      || { WHY="the hub half's test $t is not in tokenledger/hub/api"; return 1; }
  done
  WHAT='节点代理的用量：登录没对应到人 → 不写无主行、记 pool_usage_unowned 告警；按会话（worker_id · 订阅 · 模型 · 分项）上报，repo/issue 取自租约；旧代理的汇总照记（测试按名核对在，Go 门跑它们）'
  go_half "^($(printf '%s' "$api_tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='节点代理的用量：无主登录告警不丢、按会话分行且 repo/issue 取自租约、个人上限累计与旧汇总相等（go test）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- account-gh-only-check (#3603, EPIC #3570 C10): a person was a GitHub
# account — every "is this a person" asked `gh:`, so someone with only an
# address was nobody: no invite, no machine, no certificate. Now one isPerson,
# a principal any way of signing in leads to, and the old gh: people kept.
drill_account_gh_only_check() {
  CAP=120; local t0 out rc tests tl="$ROOT/tokenledger/hub"
  tests='TestNoGHPrefixOutsideIdentity TestPAccountInviteMachineCert TestMigrationKeepsGitHubPerson TestMeIdentities TestAdminsByPrincipalOrAddress'
  t0=$(now)
  for out in $tests; do
    grep -q "^func $out(" "$tl/api/person_test.go" 2>/dev/null || { WHY="the hub half's test $out is not in hub/api/person_test.go"; return 1; }
  done
  grep -q '^func isPerson(principal string) bool' "$tl/api/person.go" 2>/dev/null \
    || { WHY="there is no one isPerson any more"; return 1; }
  # "gh:" outside tests and comments
  out=$(grep -n '"gh:"' "$tl"/api/*.go | grep -v '_test.go:' | grep -v '^[^:]*:[0-9]*:[[:space:]]*//')
  [ -z "$out" ] || { WHY="a principal is judged by its gh: spelling again: $(printf '%s' "$out" | head -2 | sed "s|$tl/||" | tr '\n' ' ')"; return 1; }
  WHAT='没有 GitHub 的人：邀请（绑邮箱）→ 登录 → 绑机器 → 发证书 → 自己的 /v1/me；老 GitHub 人迁移前后快照一致；「是不是一个人」只问 isPerson（测试按名核对在，Go 门跑它们）'
  go_half "^($(printf '%s' "$tests" | tr ' ' '|'))\$" ./hub/api; case $? in
    0) WHAT='没有 GitHub 的人走完邀请 → 绑机器 → 发证书；老 GitHub 人迁移前后会话 / 机器 / 证书 / 单子快照一致；全仓 "gh:" 只剩 GitHub 身份一处（go test 五条）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# c11_go_tests <file> <tests…> — the shared half of the C11 drills: every
# named test is in <file>, and (with a toolchain) go test runs them green.
c11_go_tests() {
  local file="$1" t out rc tl="$ROOT/tokenledger/hub"; shift
  for t in "$@"; do
    grep -q "^func $t(" "$tl/api/$file" 2>/dev/null || { WHY="the hub half's test $t is not in hub/api/$file"; return 1; }
  done
  go_half "^($(printf '%s' "$*" | tr ' ' '|'))\$" ./hub/api; case $? in 0) GO_RAN=1 ;; 1) return 1 ;; esac
}

drill_wechat_first_scan_autocreate() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  # The first scan's branch hands off to the binding page and nothing else.
  grep -q 'http.Redirect(w, r, "/auth/wechat/bind", http.StatusFound)' "$tl/api/wechat_auth.go" 2>/dev/null \
    || { WHY="the first scan no longer goes to the binding page (wechat_auth.go)"; return 1; }
  c11_go_tests signin_ways_test.go TestWeChatFirstScanOpensNoAccount TestWeChatTwoRoadsOnePerson TestWeChatStateReplayRefused || return 1
  WHAT='第一次扫码进绑定页：不登录、不开号；按「挂上」或「按邀请进入」才动（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='第一次扫码不开号、只在按下时绑到已登录的人或邀请；两条路同一 unionid 同一人；state 重放被拒（go test 三条）'
  SECS=$(since "$t0")
}

# ClaudeFleet's QR code taken by another product, or another product's by us
# (claude-fleet#4054, EPIC #4048 共同约定 4/12): the company service account is
# shared with space / 拓客 / 灵声, each owning a scene_id range in workbench.
drill_fleet_scene_cross() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'wxSceneMin = 3000000' "$tl/api/wxgw.go" 2>/dev/null && grep -q 'wxSceneMax = 4000000' "$tl/api/wxgw.go" \
    || { WHY="ClaudeFleet's scene range [3000000, 4000000) is no longer the hub's (wxgw.go)"; return 1; }
  [ "$(grep -c 'if !wxSceneInRange(scene)' "$tl/api/wxgw.go")" -ge 2 ] \
    || { WHY="drawing or reading a code no longer refuses a scene outside the range (wxgw.go)"; return 1; }
  grep -q 'WHERE scene = ? AND browser_hash = ? AND consumed_at = 0' "$tl/store/hub_wx_scenes.go" 2>/dev/null \
    || { WHY="a code is no longer traded once, by the browser that drew it (ConsumeWxScene)"; return 1; }
  c11_go_tests wx_scan_test.go TestWxSceneCross TestWxScanNotListedApplies TestWxGatewayToken || return 1
  WHAT='入口只在 [3000000, 4000000) 出码、只问这一段；码只在出码的浏览器里换一次会话（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='40 个浏览器出的码全在本段；别的浏览器拿同一 scene 被拒且不问 workbench；段外 scene 不问；换过的码重放被拒；名单外的不建人（go test 三条）'
  SECS=$(since "$t0")
}

# A forged or replayed return from workbench's web-authorisation relay signs
# someone in inside WeChat (claude-fleet#4055, EPIC #4048 C7): the relay sends
# the openid back on the browser's URL, so a callback is only as good as its
# signature, its time, its nonce's binding to this browser and its one use.
drill_wx_relay_forged() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'hmac.Equal(\[\]byte(sig), \[\]byte(wxRelaySig(s.WxGW.Token' "$tl/api/wx_relay.go" 2>/dev/null \
    || { WHY="the relay callback no longer checks the signature with the gate token (wx_relay.go)"; return 1; }
  grep -q '!constantTimeEqual(nonce, flow.State)' "$tl/api/wx_relay.go" \
    || { WHY="the relay callback no longer ties the nonce to the browser that started the hop (wx_relay.go)"; return 1; }
  grep -q 'SpendSigninValue(spentHash("wx-relay", nonce)' "$tl/api/wx_relay.go" \
    || { WHY="a relay callback is no longer one use (wx_relay.go)"; return 1; }
  c11_go_tests wx_relay_test.go TestWxRelayRefused TestWxRelaySignsInListed TestWxRelayNotListedApplies || return 1
  WHAT='中转回跳只认：入口那把密钥的签名 · 5 分钟内的时间 · 本浏览器发起的 nonce · 只用一次（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='签名错 / 过期 / 来自未来 / 别的浏览器 / 没有发起 / 中转报错 / 重放全被拒且不发会话、不再自动跳；名单内的进、名单外的到 /apply（go test 三条）'
  SECS=$(since "$t0")
}

drill_email_link_replay() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'UseSigninCode(c.ID, now)' "$tl/api/email_auth.go" 2>/dev/null \
    || { WHY="the mail's link / code is no longer spent once (email_auth.go)"; return 1; }
  grep -q 'CREATE TABLE IF NOT EXISTS hub_signin_codes' "$tl/store/schema.sql" 2>/dev/null \
    || { WHY="the mail codes are not kept where both replicas see them (hub_signin_codes)"; return 1; }
  c11_go_tests signin_ways_test.go TestEmailSignIn TestEmailCode TestEmailInviteAndAdd || return 1
  WHAT='登录邮件的链接只在发起的浏览器里用一次；码猜 5 次即废；未知邮箱答复相同（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='链接重放被拒、另一台设备打不开、码猜 5 次即废、未知邮箱同答同限流、邀请与加邮箱（go test 三条）'
  SECS=$(since "$t0")
}

# ---- apply-flood (#4051, EPIC #4048 C3): one person refreshing /apply, double
# clicking or racing two replicas must leave ONE pending request — the table holds
# it (a partial unique index on (kind, subject) WHERE state = 'pending'), the page
# answers a second submit 409 with the first, and one address sends at most five
# an hour whoever it claims to be.
drill_apply_flood() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub" out rc; GO_RAN=0
  t0=$(now)
  grep -q "CREATE UNIQUE INDEX IF NOT EXISTS idx_hub_access_requests_pending ON hub_access_requests(kind, subject) WHERE state = 'pending'" \
    "$tl/store/schema.sql" 2>/dev/null || { WHY="nothing in the table holds one pending request per sign-in (schema.sql)"; return 1; }
  grep -q '^func TestAccessRequestsOnePending(' "$tl/store/access_requests_test.go" 2>/dev/null \
    || { WHY="the store's racing-submit test is gone (access_requests_test.go)"; return 1; }
  c11_go_tests access_requests_test.go TestApplySubmitEditWithdraw TestApplyPerAddressLimit TestApplyCooldown || return 1
  if [ "$GO_RAN" = 1 ]; then
    out=$(cd "$ROOT/tokenledger" && GOFLAGS='' GOPROXY=off GOTOOLCHAIN=local \
          go test -count=1 -run '^TestAccessRequestsOnePending$' ./hub/store 2>&1); rc=$?
    [ "$rc" = 0 ] || { WHY="eight racing submits did not leave one pending (go test): $(printf '%s' "$out" | head -4 | tr '\n' ' ')"; return 1; }
  fi
  WHAT='同一登录一条待审：表上的部分唯一索引兜底，第二次提交 409 并显示原来那条，同一地址一小时 5 条（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='8 个并发提交只留 1 条待审；页面第二次提交 409 显示原来那条；冷却期内交不了、撤回后能重交；同一地址第 6 条 429（go test）'
  SECS=$(since "$t0")
}

# ---- apply-reaches-app (#4050, EPIC #4048 C2): a person the list does not name
# signs in (GitHub, WeChat, a proven mail) and gets only the applicant note —
# no principal, no hub_users row, no session — and that note opens nothing but
# /apply: /app, /v1/me, /admin answer it as they answer nobody.
drill_apply_reaches_app() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'Name: applicantCookie, Value: v, Path: applicantPath,' "$tl/api/applicant.go" 2>/dev/null \
    || { WHY="the applicant note is no longer kept to /apply (applicant.go)"; return 1; }
  [ "$(grep -l 'r.Cookie(applicantCookie)' "$tl"/api/*.go 2>/dev/null | grep -v _test | wc -l | tr -d ' ')" = 1 ] \
    || { WHY="something besides applicantFrom reads ccq_applicant (hub/api)"; return 1; }
  c11_go_tests not_listed_test.go TestApplicantNoteReachesNothingElse TestNotListedEveryWayLandsOnApply TestRealRefusalsKeepTheDenyPage || return 1
  WHAT='申请者 cookie 只给 /apply：Path 限在 /apply，只有 applicantFrom 读它（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='名单外的 GitHub / 微信 / 邮箱登录都 302 /apply、不建人不发会话；那张 cookie 打 /app、/v1/me、/admin 和没登录一样；removed、坏邀请仍是拒绝页（go test 三条）'
  SECS=$(since "$t0")
}

# ---- notify-leaks-secret (#4053, EPIC #4048 C5 · 共同约定 9): the gate to
# workbench (CCQUOTA_WX_INTERNAL_TOKEN) mints the whole service account's
# access token, so neither it nor the token it mints may reach a log, an audit
# row, the outbox or a notice — whatever fails on the way.
drill_notify_leaks_secret() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub" f; GO_RAN=0
  t0=$(now)
  [ -f "$tl/api/notify.go" ] || { WHY="there is no one way out for a notice (hub/api/notify.go)"; return 1; }
  # the gate is read in wxgw.go alone
  for f in $(grep -l 'x-internal-token' "$tl"/api/*.go 2>/dev/null | grep -v '_test\.go$'); do
    [ "${f##*/}" = wxgw.go ] || { WHY="${f##*/} sends the workbench gate itself, not through wxgw.go"; return 1; }
  done
  grep -q 'errcode %d' "$tl/api/wxgw.go" 2>/dev/null \
    || { WHY="a WeChat failure no longer says only its errcode (wxgw.go)"; return 1; }
  c11_go_tests notify_test.go TestNotifyLeaksNoSecret || return 1
  WHAT='口令只在 wxgw.go 读，失败只带 errcode；通知出口不带原文（测试按名核对在，Go 门跑它）'
  [ "$GO_RAN" = 1 ] && WHAT='502/连不上/换 token/取关/回显口令的 errmsg/SMTP 拒收全走一遍，日志、审计、发件箱、信和模板里没有口令也没有 access_token（go test）'
  SECS=$(since "$t0")
}

# A copied node.env / machine.env token used from somewhere else (issue #3699):
# a node that registered its key and said bearer_off is refused its bare token,
# a signature is good once and for two minutes, and the node's signer and the
# hub's verifier agree on a fixed vector.
drill_node_token_replayed() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub" d out; GO_RAN=0
  t0=$(now)
  grep -q 'func (s \*Server) nodeAuth(' "$tl/api/node_sig.go" 2>/dev/null \
    || { WHY="there is no one nodeAuth that reads a FleetSig signature (node_sig.go)"; return 1; }
  for f in fleet_move.go:nodeEndpoint fleet_session_cred.go:sessionCredNode; do
    sed -n "/^func (s \*Server) ${f#*:}(/,/^}/p" "$tl/api/${f%%:*}" | grep -q 's.nodeAuth(r)' \
      || { WHY="${f#*:} does not authenticate through nodeAuth (${f%%:*})"; return 1; }
  done
  # every other door that reads a node token goes through it too (#3710): only
  # nodeAuth itself, a token just minted (join · login node), the machine link's
  # login hello and the revoke list may look a token hash up by hand
  for f in $(grep -l 'EndpointByTokenHash' "$tl"/api/*.go 2>/dev/null | grep -v '_test\.go$'); do
    case "${f##*/}" in node_sig.go|fleet_join.go|fleet_login_node.go|node_machine.go|fleet_node_revoke.go) ;;
      *) WHY="${f##*/} reads a node token by hand (EndpointByTokenHash), not through nodeAuth"; return 1 ;;
    esac
  done
  grep -q 'CREATE TABLE IF NOT EXISTS fleet_sig_nonces' "$tl/store/fleet_node_keys.go" 2>/dev/null \
    || { WHY="spent nonces are not kept where both replicas see them (fleet_sig_nonces)"; return 1; }
  # the node's half: a key made 600, a header the hub's format, a refused overwrite
  d="$(mktemp -d "${TMPDIR:-/tmp}/brk-sig.XXXXXX")"
  python3 -I "$ROOT/bin/fleet_node_sig.py" keygen "$d/k" >/dev/null 2>&1 \
    || { rm -rf "$d"; WHY="fleet_node_sig.py keygen failed"; return 1; }
  out="$(python3 -I "$ROOT/bin/fleet_node_sig.py" header "$d/k" GET /v1/node/self 2>&1)"
  case "$out" in
    'FleetSig keyid=nk_'*', ts='*', nonce='*', sig='*) ;;
    *) rm -rf "$d"; WHY="fleet_node_sig.py header printed: $out"; return 1 ;;
  esac
  if python3 -I "$ROOT/bin/fleet_node_sig.py" keygen "$d/k" >/dev/null 2>&1; then
    rm -rf "$d"; WHY="fleet_node_sig.py keygen overwrote a key"; return 1
  fi
  [ "$(python3 -c 'import os,sys; print("%o" % (os.stat(sys.argv[1]).st_mode & 0o777))' "$d/k")" = 600 ] \
    || { rm -rf "$d"; WHY="the node key is not 600"; return 1; }
  rm -rf "$d"
  c11_go_tests node_sig_test.go TestNodeSigOffAddsNothing TestNodeSigRegisterSignReplay TestNodeSigSessionCredNode TestNodeSigPythonVector || return 1
  c11_go_tests node_sig_callers_test.go TestNodeSigEnsureAndEveryDoor TestNodeSigEnsureOldHubMakesNothing TestNodeSigOneRequestTwoAsks || return 1
  WHAT='节点钥匙 600、不覆盖，签名头是入口的格式；入口一处 nodeAuth，nonce 两副本共用（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='节点自己 Ensure 出钥匙并登记、每扇门（ingest · live · lease · place · quota-lease · credentials）签名都过；bearer_off 之后抄走的令牌在每扇门 401、也登记不了自己的钥匙；同一签名第二次 401；过期 / 未来 / 换路径 / 换方法 / 别的钥匙都拒；没钥匙的节点原样；Python 签的向量 Go 验得过（go test 七条）'
  SECS=$(since "$t0")
}

# ---- cred-policy-empties-machine (#3713): an allowlist write narrowing one
# account took a Linux machine's only Claude subscription with it; its person's
# every session then failed «no claude account … that the allowlists permit»,
# naming no list. The hub now refuses (409) a set that leaves a machine / person
# none of a provider it had, unless forced; the CLI says so (exit 5) and the web
# editor asks first; the session error names the list that refused each account.
drill_cred_policy_empties_machine() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'func (s \*Server) credPolicyEmptied' "$tl/api/fleet_cred_policy.go" 2>/dev/null \
    || { WHY="the hub no longer judges a list that empties a provider (fleet_cred_policy.go)"; return 1; }
  grep -q '409) die 5' "$BIN/fleet-cred-policy.sh" && grep -q -- '--force' "$BIN/fleet-cred-policy.sh" \
    || { WHY="fleet-cred-policy.sh no longer answers the refusal (exit 5) or offers --force"; return 1; }
  grep -q 'would keep no' "$ROOT/extras/web-console/src/admin/pages/Pool.tsx" 2>/dev/null \
    || { WHY="the web editor no longer asks before forcing (the console's Pool.tsx)"; return 1; }
  c11_go_tests fleet_cred_policy_test.go TestCredPolicyRefusesEmptyingAProvider TestCredPolicyNoBindSaysWhy || return 1
  WHAT='收空一台机器 / 一个人某个 provider 的白名单写入 409、不变；--force 照写；deny / clear 不拦；会话报错点名拒它的那张白名单（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='收空 claude / codex 的写入 409 点名、列表不变；force 照写；deny / clear 不拦；会话报错点名「not in machine … allowlist」（go test 两条）'
  SECS=$(since "$t0")
}

# ---- machine-policy-bypass (#3824): an operator pausing one person on a few
# machines — logins kept — had only subscription lists; a person's machine list
# that one door honours and another does not is no list. Every door a person
# meets a machine through asks the ONE reader (machineDenied): the connect side
# (managedLoginsOf, the relay), the entry door's keys, placement (auto, named,
# a named fleet, a restore), the node's lease (all withdrawn), the session pass
# (mint refused, a live one refused at its next verify), the relay credential;
# the client dims such a session and titles it 已停用（管理员限制）.
drill_machine_policy_bypass() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub/api" f n out rc; GO_RAN=0
  t0=$(now)
  grep -q '^func machineDenied(' "$tl/fleet_machine_policy.go" 2>/dev/null     || { WHY="the hub has no machine allowlist reader (fleet_machine_policy.go machineDenied)"; return 1; }
  # every door: <file> <how many readers it must call>
  # the lease and the session pass are the credential gateway core's since
  # P1 ③a/③b: it asks its host (Hub.MachineDenied), whose answer is this reader
  grep -q 'return h.s.machineDeniedFor(endpointID, machine, principal)' "$tl/cred_core.go" 2>/dev/null \
    || { WHY="the core's host no longer answers its machine question with machineDeniedFor (cred_core.go)"; return 1; }
  [ "$(grep -c 'e.d.Hub.MachineDenied(' "$tl/../credgate/pass.go" 2>/dev/null)" -ge 2 ] \
    || { WHY="the session pass no longer asks the machine allowlist at mint and at verify (credgate/pass.go)"; return 1; }
  grep -q 'machineDeniedFor(' "$tl/fleet_creds.go" 2>/dev/null || grep -q 'e.d.Hub.MachineDenied(' "$tl/../credgate/sources.go" 2>/dev/null \
    || { WHY="the node's lease no longer asks the machine allowlist (fleet_creds.go / credgate/sources.go)"; return 1; }
  for f in fleet_certs.go:allow.deny fleet_relay_cred.go:machineDeniedFor fleet_relay_frl2.go:machineDenied fleet_entry.go:machineDenied            ssh_relay.go:machineDeniedFor fleet_write.go:denyEndpoint fleet_client_place.go:denyEndpoint fleet.go:denyEndpoint            fleet_routes.go:disabledMachinesOf fleet_home.go:disabledMachinesOf; do
    n=${f#*:}; f=${f%%:*}
    grep -q "$n(" "$tl/$f" 2>/dev/null || { WHY="$f no longer asks the machine allowlist ($n) — a door left open"; return 1; }
  done
  [ "$(grep -c 'denyEndpoint(' "$tl/fleet_write.go")" -ge 2 ]     || { WHY="fleet_write.go judges placement but not a start named at a fleet (worker_start fleet_id)"; return 1; }
  grep -q 'OFF_WORD = "已停用（管理员限制）"' "$BIN/fleet-hub-sessions.sh" && grep -q '"disabled" and not here' "$BIN/fleet-hub-sessions.sh" \
    || { WHY="the client's session cache no longer marks a disabled machine's rows (fleet-hub-sessions.sh)"; return 1; }
  grep -q '^def disabled_die' "$BIN/fleet-connect.py" && [ "$(grep -c 'disabled_die(info, want)' "$BIN/fleet-connect.py")" -ge 2 ] \
    || { WHY="fleet <machine> no longer names why a disabled machine is refused (fleet-connect.py)"; return 1; }
  out=$(bash "$BIN/fleet-machine-policy-selftest.sh" 2>&1); rc=$?
  [ "$rc" = 0 ] || { WHY="fleet-machine-policy.sh: $out"; return 1; }
  c11_go_tests fleet_machine_policy_test.go TestMachinePolicyGrammar TestMachinePolicyOffAddsNothing TestMachinePolicyPutGet \
    TestMachinePolicyLeaseWithdraws TestMachinePolicySessionPass TestMachinePolicyPlacement TestMachinePolicyHomeAndRoutes \
    TestMachinePolicyEntryKeys || return 1
  WHAT='每扇门都问同一张机器白名单：连接 / 中转 / 选家 / 入口钥匙 / 选机（自动、点名、指定 fleet、恢复）/ 租约 / 通行证 / 中转凭据；客户端把那台的会话标「已停用（管理员限制）」；CLI 自测过（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='名单外的机器：租约全部 withdrawn、另一个人照常；通行证不签、已签的下次校验就拒（不算吊销，解禁照用）；选机自动换一台、点名拒并说原因；连接 / 中转拒、disabled 说原因，全禁时不当成「没登录」；入口钥匙清空、解禁恢复；操作员不受限（go test 八条 + CLI 自测）'
  SECS=$(since "$t0")
}

# ---- svc-token-escalate (#4003, the SPACE EPIC C1): SPACE's back
# end holds a service token (fcs_<prefix8>_<secret>) that may dispatch, read and
# cancel runs on /v1/svc/ and nothing else. The break: that token, with every
# scope, against every /v1/fleet/* and /v1/node/* route the hub spells — and its
# own admin road — must get nothing more than no credential gets; a token
# without a route's scope is 403, a revoked one 401 at its very next call.
drill_svc_token_escalate() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub/api"; GO_RAN=0
  t0=$(now)
  grep -q '^func (s \*Server) svcGate(' "$tl/svc.go" 2>/dev/null \
    || { WHY="the hub has no service door (svc.go svcGate)"; return 1; }
  grep -q 'mux.Handle(SvcPrefix, s.svcMux())' "$tl/server.go" \
    || { WHY="/v1/svc/ is not mounted behind the service door (server.go)"; return 1; }
  grep -q 'mux.Handle(SvcAdminPath, s.viewerOnly(s.adminOnly(' "$tl/server.go" \
    || { WHY="the service admin road is not admin only (server.go)"; return 1; }
  c11_go_tests svc_test.go TestSvcTokenEscalate TestSvcScopeForbidden TestSvcRevokedIs401 TestSvcRotationTwoLive \
    TestSvcOnlyHashStored TestSvcDisable || return 1
  WHAT='服务令牌只开 /v1/svc/：管理与节点路由、它自己的管理口都拒；缺 scope 403，吊销 / 停用后下一次调用 401（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='全 scope 的服务令牌对每条 /v1/fleet/* /v1/node/* 路由拿到的不多于无凭据；/v1/fleet/svc 401；缺 scope 403；吊销 / 停用即 401；轮换两把并存、不许第三把；库里只有哈希（go test 六条）'
  SECS=$(since "$t0")
}

# ---- svc-run-boundaries (T1313): standing run tokens lose template writes,
# and an explicit tenant policy gates submission and idempotent replay.
drill_svc_run_boundaries() {
  CAP=120; local t0; GO_RAN=0
  t0=$(now)
  c11_go_tests svc_boundaries_test.go TestSvcScopesRewrite TestSvcRunTenantAllowlist || return 1
  WHAT='管理员改写 scope 后旧 token 下一次调用受限；runs 白名单外提交和重放均拒绝并审计，未配置保持兼容'
  SECS=$(since "$t0")
}

# ---- svc-unqualified-codex (T954): registration or self-attestation must
# never grant production Codex eligibility.
drill_svc_unqualified_codex() {
  CAP=120; local t0; GO_RAN=0
  t0=$(now)
  c11_go_tests svc_qualifications_test.go TestSvcQualificationRejectsRegisteredOnlyAndForgedEval TestSvcUnqualifiedDualSkipsWithoutCodexAttempt TestSvcTrustedEvaluationEvidenceAndRevocation || return 1
  WHAT='普通调用不能以登记、伪造评测或自报通过授资格；专用评测、管理员试卷和独立grader证据核验后才放行，改策略即撤销旧资格'
  SECS=$(since "$t0")
}

# ---- svc-usage-crosses-tenant (#4006, the SPACE EPIC C4): a service run's
# usage lands on another tenant or a person, or one tenant (or the whole
# service) uses up the pool for everyone. The break: two tenants' runs through
# the real credential proxy, one tenant's ceiling, then the service's, then a
# tight pool — each tenant is filed apart, a ceiling stops only what it names
# and never a person, the service yields a tight pool, and /v1/svc/usage
# agrees with what the callbacks carried.
drill_svc_usage_crosses_tenant() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub/api"; GO_RAN=0
  t0=$(now)
  grep -q 'u.Tenant = s.svcPassTenant(c)' "$tl/fleet_person_budget.go" 2>/dev/null \
    || { WHY="a proxy's usage row is no longer filed under its pass's tenant (fleet_person_budget.go)"; return 1; }
  grep -q 'e.d.Hub.BudgetVerdict(c)' "$tl/../credgate/resolve.go" 2>/dev/null \
    && grep -q 's.svcBudgetRefusal(c.Principal, s.svcPassTenant(c)' "$tl/cred_core.go" 2>/dev/null \
    || { WHY="the proxy's resolve no longer holds a service run to its budget (credgate/resolve.go → api/cred_core.go)"; return 1; }
  c11_go_tests svc_usage_test.go TestSvcProxyFilesByTenantAndStops TestSvcTenantLimitStopsOnlyThatTenant \
    TestSvcWholeBudgetStopsServiceNotPeople TestSvcOverBudgetFailureIsNotRetried TestSvcUsageMatchesCallbacks \
    TestSvcYieldsTightPool || return 1
  WHAT='服务运行的用量按通行证里的 tenant 记、人的行不带 tenant；单 tenant 到顶只挡它、整体到顶挡全部服务不挡人；池子紧时服务让；usage 接口与回调对得上（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='经真凭据代理：两 tenant 分开记（不混进人的）；ws:1 到顶 403、ws:2 与人照常；整体到顶两 tenant 都 403、人照常；派单 429 tenant_limit / quota_exceeded 不入队，队列里的派前结束，运行中超了不重试；池子紧时服务不选 ≥80% 的号、全紧就等、人照常；/v1/svc/usage 按 tenant 等于回调 usage 之和（go test 六条）'
  SECS=$(since "$t0")
}

# ---- svc-standing-pass-escapes: a long-running service (svc:xiaoerge, the WeCom
# agent) holds a standing pass on its own principal instead of a Job per
# request. The break: claude through it, usage off its service's books, past
# its budget or its yield, a pass that outlives a revoked token or a disabled
# principal, a token without pass:issue minting one.
drill_svc_standing_pass_escapes() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub/api"; GO_RAN=0
  t0=$(now)
  grep -q 's.svcOnly(store.SvcPassIssue' "$tl/svc_pass.go" 2>/dev/null \
    || { WHY="the standing pass is no longer behind pass:issue (svc_pass.go)"; return 1; }
  grep -qE 'var svcStandingProviders = \[\]string\{cred(vault|gate)\.Codex\}' "$tl/svc_pass.go" \
    || { WHY="a standing pass is no longer codex by default (svc_pass.go)"; return 1; }
  grep -q 'e.d.Hub.SvcStandingRevoked(row, now)' "$tl/../credgate/pass.go" 2>/dev/null \
    && grep -q 'return h.s.svcStandingRevoked(row, now)' "$tl/cred_core.go" 2>/dev/null \
    || { WHY="verify no longer re-reads a standing pass's token and principal (credgate/pass.go → api/cred_core.go)"; return 1; }
  c11_go_tests svc_pass_test.go TestSvcPassScopeAndShape TestSvcPassNeedsAllowlist TestSvcPassRenew \
    TestSvcPassRevokedWithTokenOrPrincipal TestSvcPassMeteredAndBudgeted TestSvcPassYieldsEveryRequest || return 1
  c11_go_tests svc_pass_tenant_test.go TestSvcPassTenantValidation TestSvcPassTenantSettings \
    TestSvcPassTenantRevokedMidLife TestSvcPassTenantUsageAndDistinctBudgets || return 1
  WHAT='常驻服务通行证只认 pass:issue、只给 codex；用量记在服务名下受服务额度与让路约束；令牌吊销 / 主体停用即失效（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='没有 pass:issue 403、claude 400、无白名单 403、通行证关 503；经真凭据代理 codex 记到 svc:<名> tenant 空、claude 拒；整体到顶 resolve 403 且不再签（429）、人照常；号过 80% 下一次请求就换、全紧等、人照常；续期同一张、别的服务 404、过期在宽限内可续；吊令牌只停它签的、停用主体全停、再启用恢复（go test 六条）'
  SECS=$(since "$t0")
}

# ---- svc-standing-claude-unasked: a standing pass opened to Claude per
# service (fleet.svc.<name>.providers). The break: Claude for a service nobody
# opened, for a caller that did not ask, on a misspelt setting, after it was
# closed, or with no Claude subscription on the service's allowlist.
drill_svc_standing_claude_unasked() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'return \[\]string{Codex}$' "$tl/credgate/svcproviders.go" 2>/dev/null \
    || { WHY="no setting no longer means codex alone (credgate/svcproviders.go SvcStandingProviders)"; return 1; }
  grep -q 'credgate.SvcStandingAsk(asked, open)' "$tl/api/svc_pass.go" 2>/dev/null \
    && grep -q 'SvcStandingAsk(r.Providers, open)' "$tl/credgate/selfpass.go" 2>/dev/null \
    || { WHY="the hub's mint or the core's pass:self mint no longer reads fleet.svc.<n>.providers (svc_pass.go / selfpass.go)"; return 1; }
  grep -q 'SvcStandingClaudeWhy(pol, c.Principal, listed)' "$tl/credgate/pass.go" 2>/dev/null \
    && grep -q 'SvcStandingNarrow(c.Providers, open)' "$tl/credgate/pass.go" 2>/dev/null \
    && grep -q 'credgate.SvcStandingNarrow(c.Providers, open)' "$tl/api/svc_pass.go" 2>/dev/null \
    || { WHY="verify no longer re-reads the service's providers / Claude allowlist, or a renewal keeps a closed provider (credgate/pass.go, api/svc_pass.go)"; return 1; }
  c11_go_tests svc_pass_claude_test.go TestSvcPassClaudeOnlyWhenOpened TestSvcPassClaudeNeedsAllowlist \
    TestSvcPassClaudeClosedMidLife TestSvcPassClaudeStarAllowlist TestSvcPassClaudeBothWirings || return 1
  WHAT='常驻通行证默认只 Codex；fleet.svc.<名>.providers 打开、且点名才给 Claude；写错 400、清空即停签；没有 Claude 号 403（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='没打开时 claude 400；设置 gemini 400、大小写空格规范成 codex,claude；不点名仍只 codex、codex 通行证打不到 claude；点名得 codex+claude，经真凭据代理 claude 记到服务名下、超服务额度 403 人照常；清空后 400；关掉后已签那张 ≤ 缓存打不到 Claude、续期只剩 codex、只 Claude 的续期 403；"*" 白名单打开设置 400、签发 403、改回 "*" 后 resolve 拒；白名单无 Claude 号 403；embedded 与独立核心两种接法一样（go test 六条）'
  SECS=$(since "$t0")
}

# ---- svc-standing-deepseek-unasked: a standing pass opened to DeepSeek (a paid
# API key) per service. The break: DeepSeek for a caller that did not ask, a
# service opened with no budget, "*" left unclear, a Codex + DeepSeek list read
# as naming Claude, a live pass that keeps it after the close — or the usage of
# a request already under way at the close dropped.
drill_svc_standing_deepseek_unasked() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'var SvcStandingProvidersAll = \[\]string{Codex, Claude, DeepSeek}' "$tl/credgate/svcproviders.go" 2>/dev/null \
    || { WHY="a standing pass can no longer be opened to deepseek (credgate/svcproviders.go SvcStandingProvidersAll)"; return 1; }
  grep -q 'for _, p := range \[\]string{Codex, Claude, DeepSeek} {' "$tl/credgate/svcproviders.go" 2>/dev/null \
    || { WHY="a mint that asks for nothing no longer takes deepseek last, after codex and claude (credgate/svcproviders.go SvcStandingAsk)"; return 1; }
  grep -q 'cannot open DeepSeek: it is a paid API key' "$tl/api/fleet_write.go" 2>/dev/null \
    && grep -q 'func SvcBudgetEffective(body string) bool' "$tl/credgate/svcproviders.go" 2>/dev/null \
    && grep -q 'return credgate.SvcBudgetEffective(settings\[SvcBudgetPrefix+name\])' "$tl/api/svc_usage.go" 2>/dev/null \
    || { WHY="deepseek can be opened on a service with no effective budget, or the two setting writes no longer share one budget rule (api/fleet_write.go, api/svc_usage.go svcBudgetEffective → credgate.SvcBudgetEffective)"; return 1; }
  grep -q 'its budget cannot be cleared or set to 0 — close DeepSeek first' "$tl/api/fleet_write.go" 2>/dev/null \
    || { WHY="a service's budget can be cleared or zeroed while deepseek is open (api/fleet_write.go svc_budget write)"; return 1; }
  grep -q 'return SvcStandingUsable(opened, budgeted), opened, nil' "$tl/credgate/svcproviders.go" 2>/dev/null \
    && grep -q 'credgate.SvcStandingUsable(opened, svcBudgetEffective(settings, svcName(principal)))' "$tl/api/svc_pass.go" 2>/dev/null \
    || { WHY="a mint / verify / renewal no longer drops deepseek when the service has no effective budget (credgate/svcproviders.go svcStandingOpen, api/svc_pass.go)"; return 1; }
  grep -q 'credgate.ProviderClosed(v.Reason)' "$tl/api/fleet_person_budget.go" 2>/dev/null \
    && grep -q 'credgate.ProviderClosed(v.Reason)' "$tl/credgate/server/server.go" 2>/dev/null \
    || { WHY="a usage report for a pass whose provider was closed since is refused (api/fleet_person_budget.go, credgate/server/server.go)"; return 1; }
  c11_go_tests svc_pass_deepseek_test.go TestSvcPassDeepSeekOnlyWhenOpened TestSvcPassDeepSeekAllowlist \
    TestSvcPassDeepSeekClosedMidLife TestSvcPassDeepSeekNeedsBudget TestSvcPassClaudeNotNamedByDeepSeekID \
    TestSvcPassDeepSeekBothWirings TestSvcPassDeepSeekBudgetHeld TestSvcPassDeepSeekBudgetGone \
    TestSvcPassDeepSeekBudgetGoneUsageFiled TestSvcPassDeepSeekLateUsageSeparateCore || return 1
  WHAT='常驻通行证打开 DeepSeek 要按服务点名、要有服务预算（开着时预算清不掉、改不成 0；预算被绕过路由删掉则签发、resolve、续期都不再给 DeepSeek）；不问不给（开着 Codex / Claude 时）；"*" 盖 DeepSeek key、点名清单要点到它；关掉后新请求拒、在路上的用量照记（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='没打开 400；设置 gemini 400、规范成 codex,deepseek；不点名只 codex、点名得 deepseek 经真凭据代理记到服务名下；只开 deepseek 时默认给它；白名单没点 DeepSeek key 403、"*" 可用、库里没 key 403；没有预算打开 400；Codex+DeepSeek 清单不算点到 Claude；关掉后 resolve provider_not_open、晚到的用量照记、续期只剩 codex、只 DeepSeek 的续期 403；开着 DeepSeek 时清空 / day=0 预算 400、day=0 预算打不开、关掉后可清；库里删掉预算后 DeepSeek 签发 400、已签那张 resolve provider_not_open 而晚到用量照记、续期只剩 codex、Codex 照常；独立核心对关掉时在路上的请求照记用量；embedded 与独立核心一样（go test 十条）'
  SECS=$(since "$t0")
}

# ---- svc-standing-claude-sticks: a standing pass opened to Claude never ends;
# the break: its Claude binding kept for good, past the yield threshold.
drill_svc_standing_claude_sticks() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'req.Provider == Claude && StandingSvcPass(c.Principal, c.WorkerID))' "$tl/credgate/resolve.go" 2>/dev/null \
    || { WHY="a standing pass's claude resolve is no longer a request boundary for the yield rule (credgate/resolve.go)"; return 1; }
  c11_go_tests svc_pass_claude_test.go TestSvcPassClaudeYieldsEveryResolve || return 1
  WHAT='常驻通行证的 Claude 每次 resolve 都按 yield 重判（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='经真凭据代理：Claude 号过 80% 下一次 resolve 就换号、全紧就等、人照常（go test 一条）'
  SECS=$(since "$t0")
}

# ---- svc-standing-pass-rate: a service's standing pass carries all of the
# service's traffic on one pass; the central proxy's per-pass limit is sized
# for one person's session. The break: the service shares that limit (429s at
# its ordinary peak), or with the replica limit off has none at all. The fix:
# the resolve answer carries the service's own limit (fleet.svc.<n>.pass_rate,
# default 30/s burst 120); a person's pass carries none (the replica's).
drill_svc_standing_pass_rate() {
  CAP=120; local t0 tl="$ROOT/tokenledger"; GO_RAN=0
  t0=$(now)
  grep -q 'out.PassRate, out.PassBurst = e.svcPassLimit(c.Principal, c.WorkerID)' "$tl/hub/credgate/resolve.go" 2>/dev/null \
    || { WHY="a standing pass's resolve no longer carries its service's limit (credgate/resolve.go)"; return 1; }
  grep -q 'if !StandingSvcPass(principal, workerID) {' "$tl/hub/credgate/svcproviders.go" 2>/dev/null \
    || { WHY="svcPassLimit no longer limits itself to a service's standing pass (svcproviders.go)"; return 1; }
  grep -q 'ok, wait = p.answered.takeAt(k, t0, rate, burst)' "$tl/shared/credproxy/credproxy.go" 2>/dev/null \
    || { WHY="the central proxy no longer runs a pass at its answer's own limit (credproxy.go)"; return 1; }
  c11_go_tests svc_pass_rate_test.go TestSvcPassRateBothWirings TestSvcPassRateAnswer || return 1
  WHAT='常驻服务通行证带自己的限速（默认 30/s、突发 120，按服务可调），人的通行证不带（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='两种接线：服务设 0.01/2 第 3 次 429、默认放行；答复默认 30/120、设值、off、人的通行证不带（go test 两条）'
  SECS=$(since "$t0")
}

# ---- codex-borrow-double-refresh: the internal hub needs the cloud hub's Codex
# pool accounts (claude-fleet#5846). The break: the same rotating refresh token
# on two hubs (each refresh logs the other out), or a lending door that hands
# out a person's own rows, Claude, a refresh token, or keeps lending after the
# service's allowlist dropped the account.
drill_codex_borrow_double_refresh() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 's.svcOnly(store.SvcCredsLease' "$tl/api/svc.go" 2>/dev/null \
    || { WHY="the lending door is no longer behind creds:lease (svc.go)"; return 1; }
  grep -qE 'c\.Provider != cred(vault|gate)\.Codex' "$tl/api/svc_creds.go" \
    || { WHY="the lending door no longer lends codex pool rows only (svc_creds.go)"; return 1; }
  grep -q 'an upstream account (upstream) holds no token of its own' "$tl/credvault/credvault.go" \
    || { WHY="a borrowed row may carry a refresh token again (credvault.go Validate)"; return 1; }
  c11_go_tests svc_creds_test.go TestSvcCredentialsLendsCodexPoolOnly || return 1
  WHAT='借出口只认 creds:lease、只借服务白名单点名的池子 Codex 号的 access；借方身上没有 token、不在本地刷新（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='没有 creds:lease 403；无白名单全部 withdrawn；点名的池子 Codex 号借出 access、不带 refresh token、带暂停；Claude 池子号不借；审计记 svc；借方报的被拒指纹在云端落 upstream_rejected（go test）'
  SECS=$(since "$t0")
}

# ---- preview-blocks-cluster-hub: with private previews on, the hub 421'd every
# Host that was not its public one or an alias — and the cluster credential
# proxy dials it as http://ccquota-hub, so every pass resolve failed (502 to
# the client). The break: the real proxy through a previews-on hub by its
# in-cluster names; a public-looking host still refused.
drill_preview_blocks_cluster_hub() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub/api"; GO_RAN=0
  t0=$(now)
  grep -q '(!previewHost && previewClusterHost(r.Host))' "$tl/preview.go" 2>/dev/null \
    || { WHY="previewHosts no longer serves in-cluster Service names as the hub (preview.go)"; return 1; }
  c11_go_tests preview_cluster_test.go TestPreviewClusterHost TestPreviewOnServesClusterNames \
    TestCredProxyResolvesThroughPreviewsOnHub || return 1
  WHAT='开着预览：集群内 Service 名照常进入口、公网样子与预览域下的未知 Host 仍 421（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='开着预览：真凭据代理经 http://ccquota-hub 与 …svc.cluster.local 解析成功、codex 200；经 evil.example.com 照旧 421→502；Host 判定逐条（单标签 / ns / svc / IP / 公网 / 预览域）（go test 三条）'
  SECS=$(since "$t0")
}

# ---- release-key-outside-train (#3559, EPIC #3500 C17): the release signing
# private key lives only in the release train. A seed of a key the pinned root
# vouches for, planted in a sandbox conf dir (as an env file line) or set in the
# signing variable, must be FOUND by fleet-release-key.sh scan (exit 1) and the
# doctor's releasekey row must FAIL; removed, both are quiet. The hub half — a
# keyless hub builds unsigned, takes only a signature the root's chain vouches
# for, keeps no private key on its volume — is go-tested.
drill_release_key_outside_train() {
  CAP=120; local t0 sc="$WORK/rkot" out rc sign="$BIN/fleet-release-sign.py" tests='TestReleaseTrainSigned'
  command -v python3 >/dev/null 2>&1 || { WHY="no python3"; return 1; }
  t0=$(now)
  mkdir -p "$sc/conf" "$sc/home/.ssh" "$sc/home/.config" "$sc/home/.claude/fleet/.release"
  python3 "$sign" keygen "$sc/root.key" >/dev/null && python3 "$sign" keygen "$sc/train.key" >/dev/null || { WHY="keygen failed"; return 1; }
  python3 "$sign" pub "$sc/root.key" > "$sc/conf/release.pub"
  python3 "$sign" cert --by "$sc/root.key" --key "$(python3 "$sign" pub "$sc/train.key")" --role sign --add "$sc/chain.json" >/dev/null
  printf '{"key_chain": %s}\n' "$(cat "$sc/chain.json")" > "$sc/home/.claude/fleet/.release/manifest.json"
  scan() { env -u CCQUOTA_FLEET_RELEASE_KEY -u CCQUOTA_FLEET_RELEASE_PREV_KEY -u FLEET_RELEASE_SIGN_KEY HOME="$sc/home" FLEET_CONF_DIR="$sc/conf" "$@" bash "$BIN/fleet-release-key.sh" scan "$sc/conf" "$sc/home/.ssh" "$sc/home/.config" 2>&1; }
  out=$(scan); rc=$?
  [ "$rc" = 0 ] || { WHY="a clean sandbox scanned as holding a key: $out"; return 1; }
  # the break: the train's seed copied into this login's secrets
  printf 'SOME_TOKEN=%s\n' "$(cat "$sc/train.key")" > "$sc/conf/secrets.env"
  out=$(scan); rc=$?
  [ "$rc" = 1 ] && case "$out" in *FOUND*secrets.env*) :;; *) false;; esac \
    || { WHY="the train's key in secrets.env was not found (rc $rc): $out"; return 1; }
  out=$(env -u CCQUOTA_FLEET_RELEASE_KEY -u CCQUOTA_FLEET_RELEASE_PREV_KEY -u FLEET_RELEASE_SIGN_KEY HOME="$sc/home" FLEET_CONF_DIR="$sc/conf" bash "$BIN/fleet-doctor.sh" 2>&1 | grep releasekey)
  case "$out" in *FAIL*releasekey*) :;; *) WHY="the doctor's releasekey row did not FAIL: $out"; return 1;; esac
  rm -f "$sc/conf/secrets.env"
  out=$(scan FLEET_RELEASE_SIGN_KEY="$(cat "$sc/train.key")"); rc=$?
  [ "$rc" = 1 ] || { WHY="the signing variable set in a session was not found: $out"; return 1; }
  out=$(scan); rc=$?
  [ "$rc" = 0 ] || { WHY="removed, still found: $out"; return 1; }
  grep -q 'return errTrainSigns' "$ROOT/tokenledger/hub/api/fleet_release.go" \
    || { WHY="a keyless hub builds releases on its own again"; return 1; }
  grep -q 'environment: release-sign' "$ROOT/.github/workflows/release-train.yml" \
    && grep -q 'secrets.RELEASE_SIGN_KEY' "$ROOT/.github/workflows/release-train.yml" \
    || { WHY="the release train no longer holds the key (release-sign / RELEASE_SIGN_KEY)"; return 1; }
  grep -q '^func TestReleaseTrainSigned(' "$ROOT/tokenledger/hub/api/fleet_release_sign_test.go" 2>/dev/null \
    || { WHY="the hub half's test TestReleaseTrainSigned is gone"; return 1; }
  WHAT='签名私钥抄进登录的 secrets.env、或会话里设了签名变量：scan 找到（exit 1）、体检 releasekey FAIL；删掉即干净；入口无私钥只建未签清单、列车握 release-sign（测试按名核对在，Go 门跑它）'
  go_half "^($tests)\$" ./hub/api; case $? in
    0) WHAT='签名私钥抄进登录的 secrets.env、或会话里设了签名变量：scan 找到、体检 releasekey FAIL，删掉即干净；入口无私钥：只建未签清单、只认根钥匙背书的签名、卷上没有私钥，旧钥匙的机器自动改认根钥匙（go test）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- release-key-status-chain (#3844): status agrees with the fetcher's trust.
drill_release_key_status_chain() {
  CAP=60; local t0 out
  t0=$(now)
  out=$(python3 "$BIN/fleet-release-key-selftest.py" 2>&1) \
    || { WHY="release-key status: $out"; return 1; }
  WHAT='旧 pin 担保根则 status 成功且只读；未知、伪造、吊销链仍拒；托管与跟随运行时的登录按机器 pin 判断'
  SECS=$(since "$t0")
}

# ---- release-key-revoked (#3559, EPIC #3500 C17): a manifest signed by a key
# the root vouched for, then revoked, must be refused by the Python check
# (fleet-release-verify.py, what fleet-release-fetch.py uses) — from the
# manifest's own list, and from the machine's memory (<pin>.revoked) once the
# list is gone — while a list forged by anyone but the root counts for nothing.
# The Go half (ccquota release fetch / verify, the hub's check) is go-tested.
drill_release_key_revoked() {
  CAP=120; local t0 sc="$WORK/rkr" out rc sign="$BIN/fleet-release-sign.py" ver="$BIN/fleet-release-verify.py"
  local tests='TestTrustRevoked TestTrustChain TestTrustPythonInterop' api='TestReleaseKeyRevoked'
  command -v python3 >/dev/null 2>&1 || { WHY="no python3"; return 1; }
  t0=$(now)
  mkdir -p "$sc"
  for k in root k1 mallory; do python3 "$sign" keygen "$sc/$k.key" >/dev/null || { WHY="keygen failed"; return 1; }; done
  python3 "$sign" pub "$sc/root.key" > "$sc/release.pub"
  python3 "$sign" cert --by "$sc/root.key" --key "$(python3 "$sign" pub "$sc/k1.key")" --role sign --add "$sc/chain.json" >/dev/null
  k1=$(python3 "$sign" show --anchor "$sc/release.pub" "$sc/chain.json" | awk '/^trusts/ { print $2; exit }')
  mk() { python3 - "$sc" "$1" "$k1" <<'PY'
import json, sys
sc, rev, k1 = sys.argv[1:4]
m = {"schema": 1, "sha": "a" * 40, "seq": 7, "key": k1, "key_chain": json.load(open(sc + "/chain.json")), "files": []}
if rev != "-":
    m["revoked"] = json.load(open(rev))
open(sc + "/manifest.json", "w").write(json.dumps(m))
PY
    python3 "$sign" manifest --key "$sc/k1.key" "$sc/manifest.json" | sed -n 1p > "$sc/sig"; }
  mk -
  out=$(python3 "$ver" "$sc/release.pub" "$sc/manifest.json" "@$sc/sig" 2>&1) || { WHY="k1's release refused before any revocation: $out"; return 1; }
  # a forged list — mallory in the root's name — counts for nothing
  python3 "$sign" revoke --by "$sc/mallory.key" --version 9 --out "$sc/forged.json" "$k1" >/dev/null
  mk "$sc/forged.json"
  out=$(python3 "$ver" "$sc/release.pub" "$sc/manifest.json" "@$sc/sig" 2>&1) || { WHY="a forged list revoked k1: $out"; return 1; }
  # the break: k1 leaks; the root signs a list and it rides in the release
  python3 "$sign" revoke --by "$sc/root.key" --version 1 --out "$sc/revoked.json" "$k1" >/dev/null
  mk "$sc/revoked.json"
  out=$(python3 "$ver" "$sc/release.pub" "$sc/manifest.json" "@$sc/sig" 2>&1); rc=$?
  [ "$rc" = 1 ] && case "$out" in *revoked*) :;; *) false;; esac || { WHY="k1's release taken with the root's list on board (rc $rc): $out"; return 1; }
  # the list gone from the next release: the machine's memory still refuses
  printf '{"version": 1, "keys": ["%s"]}\n' "$k1" > "$sc/release.pub.revoked"
  mk -
  out=$(python3 "$ver" "$sc/release.pub" "$sc/manifest.json" "@$sc/sig" 2>&1); rc=$?
  [ "$rc" = 1 ] || { WHY="the machine forgot k1 was revoked: $out"; return 1; }
  grep -q 'save_revoked(self.pubkey + ".revoked"' "$BIN/fleet-release-fetch.py" \
    || { WHY="fleet-release-fetch.py no longer keeps the revoked ids it saw"; return 1; }
  grep -q 'relverify.signer_of(pub, m' "$BIN/fleet-node-core.py" \
    || { WHY="the root core's switch no longer holds the signer to the chain and the revocations"; return 1; }
  grep -q 'f.Trust.Keep(\*pub)' "$ROOT/tokenledger/agent/cli/release.go" \
    || { WHY="ccquota release fetch no longer keeps the revoked ids it saw"; return 1; }
  WHAT='根钥匙作废 k1：清单带作废单即拒；下一版不带了，机器记下的作废 id 照拒；伪造的作废单（非根钥匙签）不认（Go 半边测试按名核对在，Go 门跑它们）'
  go_half "^($(printf '%s %s' "$tests" "$api" | tr ' ' '|'))\$" github.com/verkyyi/claude-fleet/tokenledger/shared/release ./hub/api; case $? in
    0) WHAT='根钥匙作废 k1：Python 与 Go（ccquota 取包 / 校验目录、入口验签）都拒；下一版不带作废单，机器记下的照拒；伪造的作废单不认；两种语言读同一格式（go test + python）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- trial-transcript-cross (#4060, EPIC #4048 C12): a trial's conversation
# outlives its washed machine — kept on the hub, sealed under a key derived for
# that one principal, opened only with the session's own principal and put only
# into that person's next login; the conversation service takes an import only
# on a login with no conversation of its own.
drill_trial_transcript_cross() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub" out; GO_RAN=0
  t0=$(now)
  grep -q 'func (v \*Vault) OpenPerson(' "$tl/credvault/credvault.go" 2>/dev/null \
    || { WHY="no per-person seal in the vault (credvault SealPerson / OpenPerson)"; return 1; }
  grep -q 'OpenPerson(c.Sealed, &bundle, pid, trialConvoPurpose)' "$tl/api/fleet_try_slot.go" 2>/dev/null \
    || { WHY="the seed no longer opens the conversation as the trial's own principal (fleet_try_slot.go)"; return 1; }
  if grep -q 'TrialConvo(r\.\|TrialConvo(id\|TrialConvo(req' "$tl"/api/*.go 2>/dev/null; then
    WHY="a kept conversation is read by an id the request carries"; return 1
  fi
  c11_go_tests fleet_try_slot_test.go TestTrialConvoNeverCrosses TestTrialPauseAndResumeCarriesTheConversation || return 1
  if command -v node >/dev/null 2>&1; then
    out=$(node "$BIN/fleet-webchat-selftest.mjs" --only=trial 2>&1)
    printf '%s\n' "$out" | grep -q '^PASS fleet-webchat-selftest' \
      || { WHY="the webchat's export / import is red: $(printf '%s\n' "$out" | grep '^FAIL' | head -3 | tr '\n' ' ')"; return 1; }
    printf '%s\n' "$out" | grep -qF 'ok   N an import onto a login that has a conversation of its own is refused 409' \
      || { WHY="the conversation service no longer refuses an import onto a login with its own"; return 1; }
  fi
  WHAT='甲的对话按甲派生的钥匙封存，换成乙打不开、种到乙的号上什么也没有；只认当前会话的 principal；对话服务只往空号里导入（测试按名核对在，Go 门跑它们；node 跑网页对话那半）'
  [ "$GO_RAN" = 1 ] && WHAT='甲的对话封存后乙打不开、贴到乙的行上也只认甲；乙的座位种不进甲的；甲暂停后继续，在一台干净的号上续上自己的对话（go test）；对话服务导出 / 导入、往已有对话的号上导入 409（node）'
  SECS=$(since "$t0")
}

# ---- trial-dirty-handout (#4060): a trial's machine given back goes through
# #3504's wash — reset, bin/fleet-login-reset-check.py, recycleLeftovers — and
# only a clean answer makes it a spare; the washing row is handed to a spare
# holder so the person is free at once, and a dirty wash stays failed
# (spare_failed), never handed to the next person.
drill_trial_dirty_handout() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'FleetAccountRequest{Action: "remove", PrincipalID: pid' "$tl/api/fleet_try_budget.go" 2>/dev/null \
    || { WHY="a trial's release no longer goes through the operator's remove (the #3504 wash)"; return 1; }
  grep -q 's.trialGiveBack(pid, a, now)' "$tl/api/fleet_try_budget.go" 2>/dev/null \
    || { WHY="a trial's release no longer hands the washing login off the person (trialGiveBack)"; return 1; }
  grep -q 'state IN (?, ?)`,' "$tl/store/fleet_trials.go" 2>/dev/null && grep -q 'AccountResetPending, AccountResetting)' "$tl/store/fleet_trials.go" \
    || { WHY="HandOffWash no longer takes only a login that is being washed"; return 1; }
  c11_go_tests fleet_try_slot_test.go TestTrialReleaseWashesBeforeTheNext || return 1
  c11_go_tests fleet_recycle_test.go TestRecycleNeverHandsOutAnUncleanWash || return 1
  WHAT='试用放回的号走洗号：dirty 的留 failed、不进预备池；洗净的才成备用；人立刻和这台脱钩（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='试用被巡检放回 → reset：说 dirty 的那台 failed、永不成备用；clean 的成备用；放回那刻人已不挂这个号、家也清了（go test）'
  SECS=$(since "$t0")
}

# ---- trial-pause-not-recycled (#4262): endTrial took back only an active
# seat — a trial whose login's last op had failed was released 「先暂停」 with
# its login never washed, left failed under the person, and the machine's
# spares ran out. Now every managed row the remove takes goes back (active ·
# failed · unknown), the trial.release audit names each login and what it
# became, and the patrol washes what an ended trial still holds (trial.regive).
drill_trial_pause_not_recycled() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'case store.AccountActive, store.AccountFailed, store.AccountUnknown:' "$tl/api/fleet_try_budget.go" 2>/dev/null \
    || { WHY="a trial's release no longer takes back a failed / unknown seat (trialWashable)"; return 1; }
  grep -q 'if s.SweepTrialStragglers(now) {' "$tl/api/fleet_try_slot.go" 2>/dev/null \
    || { WHY="the trial patrol no longer washes what an ended trial still holds (SweepTrialStragglers)"; return 1; }
  grep -q '^func (s \*Store) ReclaimedTrialsHolding(' "$tl/store/fleet_trials.go" 2>/dev/null \
    || { WHY="no store read for ended trials still holding a login (ReclaimedTrialsHolding)"; return 1; }
  c11_go_tests fleet_try_slot_test.go TestTrialPauseWashesAFailedSeat || return 1
  WHAT='暂停放回连 failed / unknown 的号一起洗；审计 logins= 写明每个号放回后成了什么；已结束还挂着号的试用由巡检补洗（测试按名核对在，Go 门跑它）'
  [ "$GO_RAN" = 1 ] && WHAT='一个 failed 的试用座位先暂停 → reset 发出、人立刻脱钩、洗净回到备用，trial.release 写 logins=…:failed→；已 reclaimed 还挂着 failed 号的试用 → 巡检发 reset、trial.regive（go test）'
  SECS=$(since "$t0")
}

# ---- spare-ready-unverified (#4673): a spare the hub held 「ready」 could not be
# used — no home, its proxy not serving it, no subscription — because only
# 「separated」 and 「fleet online」 were asked. Now the open / wash ends with
# fleet-login-ready.sh as the login (a session credential from the proxy, its
# home up, a first reply) and the hub hands only a spare whose op passed 3/3.
drill_spare_ready_unverified() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub" sb sess out f pubpid=''; GO_RAN=0
  t0=$(now)
  sb=$(mktemp -d "${TMPDIR:-/tmp}/spare-ready.XXXXXX"); sess="sparechk$$"
  mkdir -p "$sb/root/bin" "$sb/home/.config/claude-fleet/fleets/$sess"
  for f in "$ROOT"/bin/*; do ln -s "$f" "$sb/root/bin/"; done
  ln -s "$ROOT/conf" "$sb/root/conf"
  rm -f "$sb/root/bin/fleet-session-cred.sh"
  printf '#!/bin/bash\ncase "$1" in mint) printf "direct\\t18923\\tfcp1.test\\n" ;; esac\n' > "$sb/root/bin/fleet-session-cred.sh"
  # shellcheck disable=SC2016 # the stub's own variables
  printf '#!/bin/bash\n[ "${CLAUDE_CODE_OAUTH_TOKEN:-}" = fcp1.test ] && [ "${ANTHROPIC_BASE_URL:-}" = http://127.0.0.1:18923 ] || { echo "no session credential"; exit 1; }\n[ -f "$HOME/reply.fail" ] && { echo "API Error: 403 this login holds no claude account"; exit 1; }\necho ok\n' > "$sb/claude"
  chmod +x "$sb/root/bin/fleet-session-cred.sh" "$sb/claude"
  printf 'FLEET_SESSION=%s\n' "$sess" > "$sb/home/.config/claude-fleet/fleets/$sess/conf"
  printf 'FLEET_AGENT=claude\n' > "$sb/home/.config/claude-fleet/fleet.conf"
  chk() { CCQUOTA_HUB_URL='' FLEET_HUB_URL='' FLEET_AGENT='' FLEET_SKIP_GLOBAL_CONF='' FLEET_CLAUDE_BIN="$sb/claude" bash "$ROOT/bin/fleet-login-ready.sh" "$(id -un)" --home "$sb/home" --root "$sb/root" --wait "$1" 2>&1; }
  sr_down() { [ -z "$pubpid" ] || kill "$pubpid" 2>/dev/null; tmux -L "$sess" kill-server 2>/dev/null; rm -rf "${sb:?}"; }
  # no home: the credential passed, the home did not
  out=$(chk 0)
  case "$out" in "ready: FAIL home: "*" cred_ok="[0-9]*) ;; *) WHY="no home, check said: $out"; sr_down; return 1 ;; esac
  # the home up, the first reply refused
  tmux -L "$sess" -f /dev/null new-session -d -s "$sess" -n home || { WHY="cannot start a tmux server"; sr_down; return 1; }
  : > "$sb/home/reply.fail"
  out=$(chk 5)
  case "$out" in "ready: FAIL reply: "*"403"*" cred_ok="*" home_ok="[0-9]*) ;; *) WHY="no subscription, check said: $out"; sr_down; return 1 ;; esac
  # all three
  rm -f "$sb/home/reply.fail"
  out=$(chk 5)
  printf '%s' "$out" | grep -Eq '^ready: cred_ok=[0-9]+ home_ok=[0-9]+ first_reply_ok=[0-9]+$' \
    || { WHY="a working login, check said: $out"; sr_down; return 1; }
  # Codex default must not mint Claude or run it, including a fresh spare
  # that only has the team's public default. No tokens in argv / readiness output.
  cat > "$sb/root/bin/fleet-session-cred.sh" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" >> "$HOME/cred.calls"
case "$1" in
  mint) [ "$3" = codex ] || exit 1; printf 'direct\t18923\tfcp1.test\n' ;;
  codex-home) [ -f "$HOME/mirror.fail" ] && exit 1; mkdir -p "$HOME/safe-codex"; printf '%s\n' "$HOME/safe-codex" ;;
esac
STUB
  cat > "$sb/codex" <<'STUB'
#!/bin/bash
[ "${1:-}" != --version ] || { cat "$HOME/codex.version"; exit 0; }
[ "${FLEET_CODEX_SESSION_CRED:-}" = fcp1.test ] && [ "${CODEX_HOME:-}" = "$HOME/safe-codex" ] || exit 1
case "$*" in *fcp1.test*) echo 'token in argv'; exit 1 ;; esac
case "$*" in *'model_provider="fleet"'*'base_url="http://127.0.0.1:18923/codex"'*'exec --skip-git-repo-check --ephemeral --sandbox read-only'*) ;; *) echo 'wrong wiring'; exit 1 ;; esac
[ -f "$HOME/reply.fail" ] && { echo 'Codex unavailable'; exit 1; }
while [ "$#" -gt 0 ]; do
  if [ "$1" = --output-last-message ]; then
    [ -f "$HOME/reply.empty" ] || echo ok > "$2"
    break
  fi
  shift
done
echo 'Codex diagnostic, not a reply'
STUB
  chmod +x "$sb/codex"
  printf 'FLEET_AGENT=codex\n' > "$sb/home/.config/claude-fleet/hub-defaults.conf"
  rm "$sb/home/.config/claude-fleet/fleet.conf"
  # A first exec reply cannot certify the native queue API used after it.
  # Old/unknown CLI versions must fail before minting or spending any budget.
  for f in 'codex-cli 0.154.0' 'codex-cli 0.161.99' 'codex-cli unknown' ''; do
    printf '%s\n' "$f" > "$sb/home/codex.version"
    rm -f "$sb/home/cred.calls"
    out=$(FLEET_CODEX_BIN="$sb/codex" chk 5)
    case "$out" in "ready: FAIL reply: "*"Codex"*) ;; *) WHY="unsupported Codex runtime marked ready: $out"; sr_down; return 1 ;; esac
    [ ! -s "$sb/home/cred.calls" ] || { WHY="unsupported Codex runtime minted credentials"; sr_down; return 1; }
  done
  rm -f "$sb/home/cred.calls"
  out=$(FLEET_CODEX_BIN="$sb/missing-codex" chk 5)
  case "$out" in "ready: FAIL reply: "*) ;; *) WHY="missing Codex marked ready: $out"; sr_down; return 1 ;; esac
  [ ! -s "$sb/home/cred.calls" ] || { WHY="missing Codex minted credentials"; sr_down; return 1; }
  printf 'codex-cli 0.162.0\n' > "$sb/home/codex.version"
  out=$(FLEET_CODEX_BIN="$sb/codex" chk 5)
  printf '%s' "$out" | grep -Eq '^ready: cred_ok=[0-9]+ home_ok=[0-9]+ first_reply_ok=[0-9]+$' \
    || { WHY="Codex default with Claude unavailable: $out"; sr_down; return 1; }
  grep -q '^revoke --sid ready-' "$sb/home/cred.calls" \
    || { WHY="Codex probe credential not revoked"; sr_down; return 1; }
  # The managed release wins over a stale login PATH, just as at launch.
  # Conversely an old pinned release cannot borrow a newer ambient CLI's reply.
  mkdir -p "$sb/root/tools/bin" "$sb/home/.local/bin"
  ln -s "$sb/codex" "$sb/root/tools/bin/codex"
  printf '#!/bin/sh\necho "codex-cli 0.154.0"\n' > "$sb/home/.local/bin/codex"
  chmod +x "$sb/home/.local/bin/codex"
  out=$(FLEET_CODEX_BIN='' chk 5)
  printf '%s' "$out" | grep -Eq '^ready: cred_ok=[0-9]+ home_ok=[0-9]+ first_reply_ok=[0-9]+$' \
    || { WHY="readiness ignored the pinned release CLI: $out"; sr_down; return 1; }
  rm "$sb/root/tools/bin/codex" "$sb/home/.local/bin/codex"
  printf '#!/bin/sh\necho "codex-cli 0.154.0"\n' > "$sb/root/tools/bin/codex"
  chmod +x "$sb/root/tools/bin/codex"
  ln -s "$sb/codex" "$sb/home/.local/bin/codex"
  rm "$sb/home/cred.calls"
  out=$(FLEET_CODEX_BIN='' chk 5)
  case "$out" in "ready: FAIL reply: "*"0.154.0"*) ;; *) WHY="old pinned CLI borrowed ambient readiness: $out"; sr_down; return 1 ;; esac
  [ ! -s "$sb/home/cred.calls" ] || { WHY="old pinned CLI minted credentials"; sr_down; return 1; }
  rm -rf "$sb/root/tools" "$sb/home/.local"
  # Fresh spare: no cached default yet; resolve public hub setting without auth.
  rm "$sb/home/.config/claude-fleet/hub-defaults.conf"
  python3 - "$sb/public-url" <<'PYMOCK' &
import http.server,json,sys
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.path == "/v1/fleet/client-settings"
        assert not self.headers.get("Authorization")
        self.send_response(200); self.end_headers()
        self.wfile.write(json.dumps({"settings":{"FLEET_AGENT":"codex"}}).encode())
    def log_message(self,*args): pass
server=http.server.HTTPServer(("127.0.0.1",0),Handler)
with open(sys.argv[1],"w") as f: f.write("http://127.0.0.1:"+str(server.server_port))
server.timeout=15
server.handle_request()
server.server_close()
PYMOCK
  pubpid=$!
  for f in 1 2 3 4 5; do [ -s "$sb/public-url" ] && break; sleep 1; done
  printf 'CCQUOTA_HUB_URL=%s\n' "$(cat "$sb/public-url")" > "$sb/home/.config/claude-fleet/node.env"
  out=$(FLEET_CODEX_BIN="$sb/codex" chk 5)
  printf '%s' "$out" | grep -Eq '^ready: cred_ok=[0-9]+ home_ok=[0-9]+ first_reply_ok=[0-9]+$' \
    || { WHY="fresh spare ignored hub Codex default: $out"; sr_down; return 1; }
  wait "$pubpid"; pubpid=''
  printf 'FLEET_AGENT=codex\n' > "$sb/home/.config/claude-fleet/hub-defaults.conf"
  : > "$sb/home/reply.fail"
  out=$(FLEET_CODEX_BIN="$sb/codex" chk 5)
  case "$out" in "ready: FAIL reply: "*"Codex unavailable"*) ;; *) WHY="Codex unavailable accepted: $out"; sr_down; return 1 ;; esac
  rm "$sb/home/reply.fail"
  : > "$sb/home/reply.empty"
  out=$(FLEET_CODEX_BIN="$sb/codex" chk 5)
  case "$out" in "ready: FAIL reply: "*"Codex answered nothing"*) ;; *) WHY="Codex diagnostics counted as reply: $out"; sr_down; return 1 ;; esac
  : > "$sb/home/mirror.fail"
  out=$(FLEET_CODEX_BIN="$sb/codex" chk 5)
  case "$out" in "ready: FAIL reply: "*"credential-free"*) ;; *) WHY="unsafe Codex home accepted: $out"; sr_down; return 1 ;; esac
  sr_down
  grep -q 'bash "$BIN/fleet-login-ready.sh" "$LOGIN"' "$ROOT/bin/fleet-login-new.sh" 2>/dev/null \
    || { WHY="fleet-login-new.sh no longer checks the login it opened (fleet-login-ready.sh)"; return 1; }
  grep -q 'READY_LINE' "$ROOT/bin/fleet-login-reset.sh" 2>/dev/null \
    || { WHY="a wash no longer carries the opener's ready: line to the hub (fleet-login-reset.sh)"; return 1; }
  grep -q 'res.Ready = readyResult(out.String())' "$tl/../agent/node_accounts.go" 2>/dev/null \
    || { WHY="the agent no longer reads the ready: line (readyResult)"; return 1; }
  grep -q 'spareCheckedSQL("a.op_id", checked)' "$tl/store/fleet_spare.go" 2>/dev/null \
    || { WHY="a claim no longer asks for a spare that passed its check (store.ClaimSpare)"; return 1; }
  grep -q 's.recordAccountCheck(m.OpID, epID, res, time.Now())' "$tl/api/fleet_accounts.go" 2>/dev/null \
    || { WHY="the hub no longer keeps a create's check (applyAccountResult → recordAccountCheck)"; return 1; }
  c11_go_tests fleet_spare_test.go TestSpareHandedOnlyAfterThreeChecks TestSpareSettings || return 1
  WHAT='验收脚本当真跑：没家 → FAIL home（cred_ok 在）；家起来、首句 403 → FAIL reply（cred_ok · home_ok 在）；都好 → 三个时间戳；入口只领 3/3 的备用（测试按名核对在，Go 门跑它）'
  [ "$GO_RAN" = 1 ] && WHAT='Claude/Codex 按共用默认验收（含全新 spare 公共设置）；Codex 实际 CLI 按 release 优先、复用 gate 最低版本，旧版/未知/缺失在发凭证前拒绝；凭证隔离/撤销、mirror 失败拒绝；首句失败 / 旧节点没验的备用就绪 0、领号不给、名册没验过 2、审计 spare.unchecked；验过 3/3 才领得到；spare_max 只收 0–2（go test）'
  SECS=$(since "$t0")
}

# ---- spare-check-cred-denied (NKTP): D0JC let a spare's readiness check lease
# inside its own create / reset, but a spare is a principal the hub mints and
# strict mode denies a person with no fleet.cred_allow.user.<pid> everything —
# every credential came back withdrawn «has no allowlist», ready 0. Now the
# spare has fleet.spare.cred_allow ("*") ONLY while its op is in flight; ready,
# failed, unknown, past the window or claimed, it has nothing of it.
drill_spare_check_cred_denied() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 's.spareUserAllow(settings, &pol, time.Now())' "$tl/api/fleet_cred_policy.go" 2>/dev/null \
    || { WHY="credPolicyFor no longer gives a spare inside its op its allowance (fleet_cred_policy.go spareUserAllow)"; return 1; }
  c11_go_tests fleet_spare_cred_test.go TestSpareLeasesInsideItsOwnOpInStrictMode TestSpareAllowanceOnlyWhileItsOpIsInFlight || return 1
  WHAT='严格模式下备用在自己的开号 / 洗号里租得到池子订阅；[] / 列表 / 本人列表照设置；就绪、失败、断线、超窗、被领走后都不再有（测试按名核对在，Go 门跑它）'
  [ "$GO_RAN" = 1 ] && WHAT='严格模式备用 op 中租约拿到 pool（不再 has no allowlist）；[] 无、列表只列的、本人列表优先；ready / 领走 / 超 15 分钟 / unknown 均拒（go test 两条）'
  SECS=$(since "$t0")
}

# ---- spare-cutoff-held (NKTP): the node agent restarting mid-wash (a managed Mac
# fleetu12, a release switch at a hub deploy) is answered failed «stopped while
# this op ran», and a failed spare held its machine's refill for the operator —
# for a cause that was never the spare's. The hub now retries it (wash again /
# remove a cut-off create) at most twice, then holds it as before.
drill_spare_cutoff_held() {
  CAP=120; local t0 tl="$ROOT/tokenledger"; GO_RAN=0
  t0=$(now)
  grep -q 'control.AccountCutOffMark' "$tl/agent/node_accounts.go" 2>/dev/null \
    || { WHY="the agent's cut-off answer no longer carries control.AccountCutOffMark (node_accounts.go cutOffResult)"; return 1; }
  grep -q 'queued = s.healCutOffSpares(m, now) || queued' "$tl/hub/api/fleet_spare.go" 2>/dev/null \
    || { WHY="the refill no longer retries a cut-off spare (fleet_spare.go healCutOffSpares)"; return 1; }
  c11_go_tests fleet_spare_cred_test.go TestSpareCutOffIsRetriedNotHeld || return 1
  WHAT='agent 重启打断的洗号不再算失败挡补池：入口自己重洗（开号则移除重开），至多 2 次，之后照旧留给运维（测试按名核对在，Go 门跑它）'
  [ "$GO_RAN" = 1 ] && WHAT='打断的洗号两次都回 reset_pending、不挡补池；第三次照旧 failed 挡住；拒绝（ready FAIL）与人的号不当打断（go test）'
  SECS=$(since "$t0")
}

# ---- trial-no-subscription (#4260): a trial person is a fresh p: principal no
# administrator ever listed, and strict mode denies a person with no
# fleet.cred_allow.user.<pid> every subscription — the trial's first line was
# the proxy's 403 «this login holds no claude account». Now its person
# allowance is fleet.trial.cred_allow ("*" by default); [] makes the trial wait
# 「试用暂时没有可用订阅」 instead of placing it onto a 403.
# ---- spare-ready-lease-inflight (D0JC): the readiness check (#4673) leases
# INSIDE the create / reset that opens the login, while the hub's row is still
# creating / resetting; the lease knew only active rows, so every new login
# failed its own check (403 no_principal). The lease now answers that op's own
# login — fresh, on its machine, inside the op's window; a spare's wash only —
# and still refuses another login, another machine, an old token, the op's
# own node, a dropped op and one past its window.
drill_spare_ready_lease_inflight() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'principal, err := s.principalForLease(ep.ID, host, osUser, time.Now())' "$tl/api/fleet_creds.go" 2>/dev/null \
    || { WHY="the node lease no longer answers a login inside its own op (fleet_creds.go principalForLease)"; return 1; }
  grep -q 'principal, err := s.principalForLease(ep.ID, host, user, now)' "$tl/api/fleet_session_cred.go" 2>/dev/null \
    || { WHY="a session pass no longer answers a login inside its own op (fleet_session_cred.go)"; return 1; }
  c11_go_tests fleet_lease_inflight_test.go TestLeaseInsideCreateOp TestLeaseInsideCreateOpRefusesStaleOrOld TestLeaseInsideResetOnlyForSpare || return 1
  WHAT='开号 / 洗备用中的就绪检查能租到凭据；别的登录、别的机器、op 之前的令牌、op 自己的节点、断线或超窗的 op 仍拒（测试按名核对在，Go 门跑它）'
  [ "$GO_RAN" = 1 ] && WHAT='creating 中以 op 的 join 新入网的登录租到 200（principal = 该行）；admin 自己 / mac-d 同名 / carol / op 前的令牌 / 超 15 分钟 / unknown / failed 均 403 no_principal；洗备用 200、洗人 403（go test 三条）'
  SECS=$(since "$t0")
}

drill_trial_no_subscription() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 's.trialUserAllow(settings, &pol)' "$tl/api/fleet_cred_policy.go" 2>/dev/null \
    || { WHY="credPolicyFor no longer gives a trial person fleet.trial.cred_allow (trialUserAllow)"; return 1; }
  grep -q 'return trialWaitNoSub' "$tl/api/fleet_try_gate.go" 2>/dev/null \
    || { WHY="admission no longer holds a trial that has no subscription (trialHold nosub)"; return 1; }
  grep -q 's.trialCredOnConvert(pid, by, now)' "$tl/api/fleet_try_budget.go" 2>/dev/null \
    || { WHY="approval no longer writes the trial's allowance as the member's own (convertTrial)"; return 1; }
  c11_go_tests fleet_trial_cred_test.go TestTrialCredAllow TestCheckTrialCredAllow || return 1
  WHAT='试用者没有个人白名单 key 也按 fleet.trial.cred_allow（默认 "*"）拿订阅；[] 时排队说「试用暂时没有可用订阅」；转正写成本人的白名单（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='新试用 principal 无 user key ⇒ "*" 放行、列表只放列出的、[] 拒绝且领位回 nosub；本人的列表优先；转正后本人 key 为 "*"、不再是试用者（go test）'
  SECS=$(since "$t0")
}

# ---- cluster-pod-claude-leak (#4601): a person's pod read its owner's own
# allowance as the machine's, so an owner opened to "*" handed every new pod
# Claude too. Now credPolicyOf gates the provider on every cluster pod machine
# (fleet.cred_pod_providers, default codex) before any list is read.
drill_cluster_pod_claude_leak() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'p.PodProviders = podProvidersOf(settings, machine)' "$tl/api/fleet_cred_policy.go" 2>/dev/null \
    || { WHY="credPolicyOf no longer gates the provider on a cluster pod (podProvidersOf)"; return 1; }
  c11_go_tests fleet_cred_pod_test.go TestClusterPodCodexOnly TestClusterPodOwnListKept TestCheckCredPodProviders || return 1
  WHAT='集群 POD（u-* / fleet-linux-*）只放 fleet.cred_pod_providers（默认 codex）：owner 是 "*" 的新 POD 拿得到 Codex、拿不到 Claude（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='owner "*" 的新 POD：Codex 放、Claude 拒（cluster pods are Codex-only）；owner 列表只有 Codex 条目起作用；节点自己的名单照旧；普通机器不受影响；设置 * 关掉（go test）'
  SECS=$(since "$t0")
}

# ---- trial-slot-held (#4060): a trial left open, hidden or idle held its
# machine for 7 days. Now the 15 s patrol gives it back: no heartbeat 120 s,
# no input 240 s (warned at 180), 900 s of machine time across seats.
drill_trial_slot_held() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'go s.SweepTrialSlots(now)' "$tl/api/fleet_alerts.go" 2>/dev/null \
    || { WHY="nothing runs the trial patrol on the 15 s tick (fleet_alerts.go)"; return 1; }
  c11_go_tests fleet_try_slot_test.go TestTrialSlotReleasesOnTime TestTrialConvosPurgedAfterADay || return 1
  WHAT='关页 2 分钟、没输入 4 分钟（3 分钟先提示）、额度用完各自放回，审计 trial.release reason=…（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='119 s 不放、121 s 放（hidden）；182 s 心跳带「1 分钟后暂停」、241 s 放（idle）；用满 900 s 放（time）并指去申请；名额当场空出；对话 24 h 后删（go test）'
  SECS=$(since "$t0")
}

# ---- trial-idle-while-opening (#4235): a seat still opening (no home, nothing
# to type into) was idled out at 252 s and the trial counted as tried. Now the
# idle lines count from ready_at only; a seat not ready in open_slow_secs goes
# back uncharged and the person waits again in their place.
drill_trial_idle_while_opening() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'if t.ReadyAt.IsZero() {' "$tl/api/fleet_try_slot.go" 2>/dev/null \
    || { WHY="the trial patrol no longer holds the idle clock while a seat opens (fleet_try_slot.go)"; return 1; }
  grep -q 'release = s.Store.RequeueTrial' "$tl/api/fleet_try_budget.go" 2>/dev/null \
    || { WHY="a seat that did not open is no longer requeued uncharged (fleet_try_budget.go)"; return 1; }
  c11_go_tests fleet_try_slot_test.go TestTrialIdleNotWhileOpening TestTrialSlotReleasesOnTime || return 1
  WHAT='开位期间不计 idle；开好后 240 秒没输入才放；300 秒没开好放回重排、不扣用时、不算试过、告警 trial_open_slow（测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='开位 241 s 不放不提示；开好后 239 s 不放、241 s 放（idle）；没开好 301 s 放回重排、用时 0、原位排队、告警点名 mac-d、再领不是 tried；那台有位开好即清告警（go test）'
  SECS=$(since "$t0")
}

# ---- trial-host-no-spare (#4259): least-busy ranks room before a ready spare,
# so a trial picked a machine with room and no spare (its failed one stopping the
# refill) over one with a busy CPU and two ready, and waited «busy» for good. Now a
# trial's candidates are the machines holding a ready spare; none ⇒ no_spare
# and trial_no_spare.
drill_trial_host_no_spare() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'if spareOnly && !c.spare {' "$tl/api/fleet_accounts.go" 2>/dev/null \
    || { WHY="a trial's machine pick no longer skips machines without a ready spare (fleet_accounts.go pickMachine)"; return 1; }
  grep -q 's.trialMachine(now)' "$tl/api/fleet_try.go" 2>/dev/null \
    || { WHY="the trial claim no longer picks through trialMachine (fleet_try.go)"; return 1; }
  grep -q 'AlertTrialNoSpare = "trial_no_spare"' "$tl/store/fleet_alerts.go" 2>/dev/null \
    || { WHY="no trial_no_spare alert kind (store/fleet_alerts.go)"; return 1; }
  c11_go_tests fleet_try_spare_test.go TestTrialPicksAMachineWithASpare || return 1
  WHAT='试用只在有就绪备用的机器里挑；都没有 ⇒ reason=no_spare + 告警 trial_no_spare（测试按名核对在，Go 门跑它）'
  [ "$GO_RAN" = 1 ] && WHAT='A 有余量 0 备用、B 过 CPU 线 1 备用 ⇒ 领到 B；再来一人 ⇒ waiting no_spare、审计 trial.queued reason=no_spare、告警 trial_no_spare（go test）'
  SECS=$(since "$t0")
}

# ---- trial-scan-forged (MRGB): a scan handed to /internal/wx/trial-scan by anyone
# but workbench would start a trial for an openid nobody scanned with. Only the
# internal token passes; a scene off the fleet-trial range or a bad openid is 400.
drill_trial_scan_forged() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 's.WxGW.fromWorkbench(r)' "$tl/api/wx_trial_scan.go" 2>/dev/null \
    || { WHY="the trial-scan door no longer checks the internal token (wx_trial_scan.go handleWxTrialScan)"; return 1; }
  c11_go_tests wx_trial_scan_test.go TestTrialCodeGates || return 1
  WHAT='试用码扫码的门只认 workbench 的内部令牌；段外 scene / 坏 openid 拒（测试按名核对在，Go 门跑它）'
  [ "$GO_RAN" = 1 ] && WHAT='无令牌 / 错令牌 ⇒ 401，登录段 scene / 坏 openid ⇒ 400，码的开通数仍 0（go test）'
  SECS=$(since "$t0")
}

# ---- trial-code-burst (MRGB): a batch of WeChat accounts farming one trial code.
# One trial per WeChat, a cap per code, a day's cap; past fleet.qr.burst in ten
# minutes the code pauses itself, trial_code_burst is raised and the admins told.
drill_trial_code_burst() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q 'AlertTrialCodeBurst = "trial_code_burst"' "$tl/store/fleet_alerts.go" 2>/dev/null \
    || { WHY="no trial_code_burst alert kind (store/fleet_alerts.go)"; return 1; }
  grep -q 's.trialBurstCheck(code, now)' "$tl/api/wx_trial_scan.go" 2>/dev/null \
    || { WHY="a trial no longer checks its code's burst (wx_trial_scan.go)"; return 1; }
  c11_go_tests wx_trial_scan_test.go TestTrialCodeBurstPauses TestTrialCodeOncePerWeChat || return 1
  WHAT='试用码 10 分钟超告警线即自动暂停 + 告警 trial_code_burst + 通知管理员；每个微信号只发一次（测试按名核对在，Go 门跑它）'
  [ "$GO_RAN" = 1 ] && WHAT='告警线 2、3 个号连扫 ⇒ 码 paused、告警 1 条、管理员通知 1 条，第 4 个回「已停用」；同一微信换码再扫不再发（go test）'
  SECS=$(since "$t0")
}

drill_codex_quota_sticky() {
  CAP=120; local t0; GO_RAN=0
  t0=$(now)
  c11_go_tests fleet_credproxy_selection_test.go TestCodexQuotaSelection TestCodexQuotaInputs TestCodexQuotaIncomparableCapacity TestCodexQuotaSticky TestCodexQuotaAuthorizationAndHealth TestCodexQuotaResolveExistingSession || return 1
  go_half '^TestCodexSelection' ./shared/credproxy; case $? in 1) return 1 ;; esac
  WHAT='Codex 双窗口、读数失效、容量不可比及 sticky 请求边界由隔离 Go fixtures 验证'
  SECS=$(since "$t0")
}

drill_codex_continuation_account() {
  CAP=120; local t0; GO_RAN=0
  t0=$(now)
  c11_go_tests fleet_credproxy_affinity_test.go TestCodexContinuationAcrossReplicas TestCodexContinuationLegacyBoundaryCannotReselect || return 1
  go_half '^TestCodexContinuation' ./shared/credproxy ./hub/store; case $? in 1) return 1 ;; esac
  WHAT='Codex 续接只能回到来源账号；跨副本、冷缓存与故障改绑均不跨账号重放（隔离 Go fixtures）'
  SECS=$(since "$t0")
}

drill_credential_quota_unbound() {
  CAP=120; local t0; GO_RAN=0
  t0=$(now)
  c11_go_tests fleet_credential_quota_test.go TestCredentialQuotaUnbound TestCredentialQuotaIsolation || return 1
  WHAT='无 UUID 的 OAuth 凭据独立计量；重复 Token 去重、换 Token 不继承旧读数（Go 门验证）'
  SECS=$(since "$t0")
}

drill_browser_import_access_crossed() {
  CAP=120; local t0 out rc
  t0=$(now)
  grep -q '^func TestBrowserCacheRejectsReplacedSecret(' "$ROOT/tokenledger/hub/credvault/browser_import_test.go" \
    || { WHY="browser import has no credential replacement regression"; return 1; }
  WHAT='导入保存与缓存之间替换 / 刷新同名行，旧 access 被拒且新行不变；正常导入保留 MeterID（Go 门验证）'
  go_half '^TestBrowserCache(RejectsReplacedSecret|PreservesSavedIdentity)$' ./hub/credvault; case $? in
    0) WHAT='实际交错两份 Vault：替换和同身份刷新均拒旧 access；原行逐字节不变，正常导入保留配对与 MeterID（go test）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# task-record-never-closes (A4G2): a session reaped / exited / put away without
# a result closed its ID and left its record `accepted` for good — 「排着」 on the
# console beside the session's own row, cleaned by hand (20 on 2026-10-21). The
# hub now ends it with the ID (store.endTasksOnIDClose, `id_closed:`), puts it
# back when the ID goes on, lets a later result win, and sweeps what closed
# before or never started (ReconcileClosedTasks, every 5 min on the alerts
# leader); the console and ⌘P draw one list joined by identity (fleet_board.go).
drill_task_record_never_closes() {
  CAP=120; local t0 f
  t0=$(now)
  for f in "store/fleet_task_close_test.go:TestTaskEndsWhenItsSessionCloses" "store/fleet_task_close_test.go:TestSweepEndsWhatIsOver" \
           "api/fleet_board_test.go:TestBoardOneRowPerTask"; do
    grep -q "^func ${f#*:}(" "$ROOT/tokenledger/hub/${f%%:*}" 2>/dev/null || { WHY="the hub half's test ${f#*:} is gone"; return 1; }
  done
  grep -q 'TaskSweepTick' "$ROOT/tokenledger/hub/api/fleet_alerts.go" || { WHY="the alerts tick no longer runs the task sweep"; return 1; }
  WHAT='会话结束没交结果 ⇒ 记录同一事务收尾（结束·没交回结果），编号续上就恢复、之后的结果照样算数；5 分钟一次的对账收掉之前关的与 24 小时没起来的；一份清单按身份把记录和会话拼成一行（测试按名核对在，Go 门跑它）'
  go_half '^(TestTaskEndsWhenItsSessionCloses|TestSweepEndsWhatIsOver|TestBoardOneRowPerTask)$' ./hub/store ./hub/api; case $? in
    0) WHAT='关编号 ⇒ 记录 cancelled + id_closed、reopened ⇒ 回到 accepted、迟到的 merged 改成 succeeded；对账：早关的收、在跑的不动、24 h 没起来的收、二次跑不动；清单：一件事一行、退出的进已收起不计数（go test）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# A longer drain must keep waiting links reachable (T1110 / TV2X).
drill_hub_drain_waiting_links() {
  CAP=120; local t0
  t0=$(now)
  WHAT='readiness 先失败，等待交接的节点仍可由其他副本访问；游标续读不丢内容（Go 门验证）'
  go_half '^(TestDrainKeepsWaitingLinksReachable|TestDrainSpreadsClosesAcrossWindow|TestDrainHandoffIsNotCountedAsNetwork|TestChatViewResumesAcrossRollingDrain|TestAttachmentDrainCarriesTerminalPosition)$' ./hub/api ./e2e; case $? in
    0) WHAT='真实链接分散关闭、等待中的链接可达，真实 agent 换副本后网页用游标只读缺失尾部，终端收到 1012 和恢复位置（go test）' ;;
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# T1118: production-sized operation journal, unchanged hide and immediate list reads.
drill_hub_session_list_scan() {
  CAP=120; local t0
  t0=$(now)
  WHAT='7024 条操作仍走会话索引，旧数据回填、未审核操作原样保留；隐藏语义不变，动作与时钟变化即时可读'
  go_half '^(TestHiddenHistoryIndexedPlan|TestOperationSessionBackfillRequiresExpiryReview|TestOperationSessionCasefoldBackfill|TestHistoryOperationPredicateMatchesLegacy|TestHistoryHideIsReversibleAndConservative|TestSessionListImmediateChanges|TestSessionListHideUndoImmediate)$' ./hub/store ./hub/api; case $? in
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# FQAR: the view→machine road through the peer relay broke while /status stayed green.
drill_status_relay_blind() {
  CAP=240; local t0
  t0=$(now)
  WHAT='relay 组件经公网地址开回声，426 前门判失败、三分钟开事件；看台上报只收哈希与计数，公开汇总样本不足 20 显示「—」'
  go_half '^(TestReachCanaryProbeAndRelayComponent|TestReachStatsIngest|TestReachPublicFoldAndSuppression|TestPublicHealthReachShape)$' ./hub/api; case $? in
    1) return 1 ;;
  esac
  SECS=$(since "$t0")
}

# ---- task-runner-claude-in-ack: the runner's Codex-only pool in the Shenzhen ACK
# cluster (docs/dev/TASK-RUNNER.md «Sites»). The break: a Claude turn handed to an
# ack runner — one that says aws, says it runs claude, or a Claude task asking
# site cn — or a cn turn left queued forever with no ack runner up.
drill_task_runner_claude_in_ack() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub"; GO_RAN=0
  t0=$(now)
  grep -q "agent = 'codex' AND placed = 'ack'" "$tl/store/runner_tasks.go" 2>/dev/null \
    || { WHY="the claim's UPDATE no longer holds an ack claim to Codex rows (store/runner_tasks.go)"; return 1; }
  grep -q 'ErrRunnerClaudeInACK' "$tl/store/runner_sites.go" 2>/dev/null \
    || { WHY="the store no longer refuses a Claude row on ack (store/runner_sites.go)"; return 1; }
  grep -q 'TaskRunnerAckRunnersKey' "$tl/api/task_runner_sites.go" 2>/dev/null \
    || { WHY="a runner's pool no longer reads fleet.task_runner.ack_runners (task_runner_sites.go)"; return 1; }
  c11_go_tests task_runner_sites_test.go TestTaskRunnerClaudeNeverReachesACK TestTaskRunnerCNFallsBackToAWS TestTaskRunnerSiteAutoAndValidation TestTaskRunnerACKLightOnly || return 1
  WHAT='Claude 只放 aws 池：ack 执行器（自称或名单里）只领 codex，store 与领取的 UPDATE 都拒；cn 无人领 60 秒挪 aws 并写事件（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='ack 执行器自称 aws / 自称能跑 claude / 列在 ack_runners 都领不到 Claude；claude+cn 被拒；store 不收 ack 上的 Claude；cn 等 60 秒后挪 aws、事件写明；auto 只在 ack 执行器活着时去 ack（go test 三条）'
  SECS=$(since "$t0")
}

# ---- task-runner-crosses-people: the shared task runner (docs/dev/TASK-RUNNER.md)
# runs every opted-in person's turns in one Deployment. The break: a token without
# tasks:run claiming, a turn's pass that covers another person, another agent or
# outlives its turn, one person seeing or reading another's task, a person past
# their working limit or everyone past the global cap, the switch off still
# serving.
drill_task_runner_crosses_people() {
  CAP=120; local t0 tl="$ROOT/tokenledger/hub/api"; GO_RAN=0
  t0=$(now)
  grep -q 's.svcOnly(store.SvcTasksRun' "$tl/task_runner.go" 2>/dev/null \
    || { WHY="the runner's routes are no longer behind tasks:run (task_runner.go)"; return 1; }
  grep -q 'Providers: \[\]string{t.Agent}' "$tl/task_runner.go" \
    || { WHY="a turn's pass no longer covers exactly its own agent (task_runner.go)"; return 1; }
  c11_go_tests task_runner_test.go TestTaskRunnerOffAddsNothing TestTaskRunnerRoundTrip TestTaskRunnerLimits TestTaskRunnerSweep TestTaskRunnerCodexTurn || return 1
  c11_go_tests task_runner_outputs_test.go TestTaskRunnerOutputsInPostgres || return 1
  # one light Codex turn and one light Claude turn, end to end through the claim and the result
  c11_go_tests task_runner_engine_test.go TestTaskRunnerLightCodexTurn TestTaskRunnerLightClaudeNeverOnACK || return 1
  WHAT='执行器的路只认 tasks:run；每一轮的通行证只给任务本人、只含它的 agent、轮结束即吊销；人看不到别人的任务；按人与全局上限领（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='关时 503、shadow 不改 MCP、无 tasks:run 403；本人 claude 通行证不含 codex、交结果后失效；bob 列不出读不到 alice 的；另一个 runner 报进度 409；按人 1、全局 2 领；两次失联 failed（go test 四条）'
  SECS=$(since "$t0")
}

# ---- task-runner-light-escapes: the runner's light engine (docs/dev/TASK-RUNNER.md
# «Engines») runs a turn in-process with no shell and no sandbox. The break: a
# light run that gets a shell or files (Claude's Bash because the prompt asked,
# a Codex shell tool), its web_fetch reaching a private / metadata address (a
# literal, a redirect, a name that rebinds), a light Claude turn on an ack
# runner, a light turn escalating to full forever, the switch off still
# changing anything, or light wanted with no light runner left queued.
drill_task_runner_light_escapes() {
  CAP=180; local t0 tl="$ROOT/tokenledger/hub" tr="$ROOT/extras/task-runner"; GO_RAN=0
  t0=$(now)
  grep -q "engine = 'light' AND escalations < ?" "$tl/store/runner_tasks.go" 2>/dev/null \
    || { WHY="escalation is no longer held to a running light turn, once (store/runner_tasks.go)"; return 1; }
  grep -q 'disallowedTools: CLAUDE_LIGHT_DENY' "$tr/src/light.ts" 2>/dev/null \
    || { WHY="a light Claude run no longer disallows the shell and file tools (extras/task-runner/src/light.ts)"; return 1; }
  grep -q 'lookup: lookup as never' "$tr/src/ssrf.ts" 2>/dev/null \
    || { WHY="web_fetch no longer checks the address it connects to (extras/task-runner/src/ssrf.ts)"; return 1; }
  if command -v node >/dev/null 2>&1 && node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit(a>22||(a===22&&b>=18)?0:1)'; then
    ( cd "$tr" && node --test test/light.test.ts >/dev/null 2>&1 ) \
      || { WHY="extras/task-runner/test/light.test.ts is red (SSRF gate, no Bash, escalate)"; return 1; }
  fi
  c11_go_tests task_runner_engine_test.go TestTaskRunnerEngineOffAddsNothing TestTaskRunnerEscalate TestTaskRunnerLightClaudeNeverOnACK TestTaskRunnerLightFallsBackToFull || return 1
  WHAT='轻引擎：Claude 只有 WebSearch/WebFetch + 我们的两件工具、Bash 等一律拒；web_fetch 拒内网 / 元数据 / 跳转到内网 / 解析换成内网；轻 Claude 不进 ack；升级一轮一次；开关关时什么都不变；没有轻执行器就跑 full（Go 测试按名核对在，Go 门跑它们）'
  [ "$GO_RAN" = 1 ] && WHAT='关着：未指名 agent 仍是 claude、全走 full；升级一次后再升级 escalate_refused；ack 轻执行器领不到轻 Claude（升级后也留 aws）；开关撤回 / 轻执行器失联 → 排队的轻任务改 full 并写事件；node 测试：私网、跳转、DNS 换绑、提示要 Bash 都拒（go test 四条 + node）'
  SECS=$(since "$t0")
}

# ---- the credential gateway core as its own process (③c, docs/dev/CRED-GATEWAY.md).
# All four are the hub's Go: without go the tests and the code anchors must exist
# by name, the Go gate (tokenledger.yml) runs them.
credgate_go() {   # <what with go> <go -run> <pkgs…>
  local what=$1; shift
  go_half "$@"; case $? in
    0) WHAT=$what ;;
    1) return 1 ;;
    2) WHAT='Go 测试在这台没有模块缓存 / 工具链——Go 门（tokenledger.yml）跑它们；测试与代码锚点按名核对在' ;;
    3) WHAT='没有 go：测试与代码锚点按名核对在，Go 门（tokenledger.yml）跑它们' ;;
  esac
}

credgate_has() {   # <file under tokenledger/hub> <fixed text> <why>
  grep -qF -- "$2" "$ROOT/tokenledger/hub/$1" 2>/dev/null || { WHY=$3; return 1; }
}

# ---- credgate-down: the core process stops. The hub's node lease answers 503
# and takes nothing back, the central proxy rides on its cache, a pass is never
# read as revoked, Locked keeps its last word; the core back, the same pass works.
drill_credgate_down() {
  CAP=180; local t0
  t0=$(now)
  credgate_has credgate/wire.go 'type Unavailable struct' "credgate.Remote has no Unavailable error" || return 1
  credgate_has credgate/remote.go 'ErrRefreshUnavailable' "an unreachable core is not ErrRefreshUnavailable" || return 1
  grep -q '^func TestCredgateE2E(' "$ROOT/tokenledger/hub/api/cred_e2e_test.go" 2>/dev/null \
    || { WHY="no core-process e2e (api TestCredgateE2E)"; return 1; }
  credgate_has api/fleet_session_cred_target.go 'if s.CredRemote != nil && verdict == ""' "a preflight with the core down answers an empty verdict" || return 1
  credgate_go '核心进程被杀：节点租约 503 且不收回、中心代理凭缓存继续、通行证不被当吊销、预检和存来源答 503；核心起回来同一张通行证照常（核心进程 + 入口，go test）' \
    '^TestCredgateE2E$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-cutover-hub-sealed: a hub switched to a remote core (or back)
# with its own blobs — chat copies, LivePage keys, trial conversations — still
# under the other key. `ccquota credgate reseal-hub` moves them, either way.
drill_credgate_cutover_hub_sealed() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/hub_reseal.go 'func ResealHub(st *store.Store, from, to hubseal.Sealer, dry bool) ([]HubResealTable, error)' "no re-seal of the hub's own blobs" || return 1
  credgate_has store/hub_sealed.go 'AND sealed = ?' "the swap overwrites a blob written since the read" || return 1
  credgate_has cmd/ccquota/credgate.go 'return credgateReseal(args[1:])' "the credgate command has no reseal-hub" || return 1
  credgate_go '保险箱 key 封的聊天副本 / 活页 key / 试用对话：重封到 hub 自己的 key 后远程接法下打得开、--back 重封回来内嵌打得开；重跑不再写、两把都打不开的留着计数、读之后又写过的不覆盖、两把 key 一样拒绝（go test）' \
    '^(TestResealHub.*|TestHubSealed.*|TestHubReseal.*|TestOpenExisting|TestCredgateReseal.*)$' ./hub/api ./hub/store ./hub/cmd/ccquota || return 1
  SECS=$(since "$t0")
}

# ---- credgate-claim-replay: one request lifted off the wire and sent again,
# onto another route, with another body: refused 401 every time, nothing done twice.
drill_credgate_claim_replay() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/server/server.go 's.spend(cl, now)' "the core's gate spends no jti" || return 1
  credgate_has credgate/claims.go 'func RequestHash(' "claims are not bound to the request" || return 1
  grep -q '^func TestClaimReplay(' "$ROOT/tokenledger/hub/credgate/server/server_test.go" 2>/dev/null \
    || { WHY="no TestClaimReplay in the core's server tests"; return 1; }
  credgate_go '同一请求原样重放 → 401 claims_replay、只执行一次；挪到别的路由 / 换请求体 → 401；拒绝里不回显密钥与声明（go test）' \
    '^(TestClaimReplay|TestDenyMatrix)$' ./hub/credgate/server || return 1
  SECS=$(since "$t0")
}

# ---- credgate-resolve-body-cap: a long Codex session's resolve carries up to
# MaxCodexReferences continuation references (≈ 275 KiB); a resolve bound under
# that answers 413 code body on every request, the proxy says «misconfigured»
# and no retry helps (XK5S, 2026-12-17). Both readers take ResolveBodyMax.
drill_credgate_resolve_body_cap() {
  CAP=180; local t0
  t0=$(now)
  credgate_has credgate/server/server.go 'return credproxy.ResolveBodyMax' "the core's resolve callback is held to the 64 KiB proxy bound" || return 1
  credgate_has credgate/server/server.go 'readJSONMax(r, &req, credproxy.ResolveBodyMax)' "the core's resolve handler truncates its body at 64 KiB" || return 1
  credgate_has api/fleet_credproxy.go 'readOptionalJSONMax(r, &req, credproxy.ResolveBodyMax)' "the hub's embedded resolve truncates its body at 64 KiB" || return 1
  grep -q '^func TestProxyResolveFullCodexRoute(' "$ROOT/tokenledger/hub/credgate/server/affinity_body_test.go" 2>/dev/null \
    || { WHY="no TestProxyResolveFullCodexRoute in the core's server tests"; return 1; }
  credgate_go '4096 条引用的 Codex resolve / record：中心代理签名直打核心、经 hub 内嵌路由都收下、解析到同一订阅；别的回调仍 64 KiB，resolve 仍有上限（go test）' \
    '^(TestProxyResolveFullCodexRoute|TestCredProxyResolveFullCodexRoute|TestResolveBodyMaxHoldsFullRoute)$' ./hub/credgate/server ./hub/api ./shared/credproxy || return 1
  SECS=$(since "$t0")
}

# ---- credgate-key-revoked: the hub's key revoked (or its caller disabled) while
# the hub runs: the core refuses it within CallerKeyTTL; the hub reads the refusal
# as «core unavailable» — 503, nothing withdrawn, nothing revoked.
drill_credgate_key_revoked() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/caller.go 'CallerKeyTTL' "the core believes a key forever" || return 1
  grep -q '^func TestKeyRevoked(' "$ROOT/tokenledger/hub/credgate/server/remote_test.go" 2>/dev/null \
    || { WHY="no TestKeyRevoked in the core's remote tests"; return 1; }
  credgate_go '吊销 / 停用后 ≤ CallerKeyTTL 内 401 key_revoked / caller_disabled；入口读成核心不可用（503、不收回、不吊销），Locked 不变（go test）' \
    '^TestKeyRevoked$' ./hub/credgate/server || return 1
  SECS=$(since "$t0")
}

# ---- credgate-refresh-via-node-remote: REFRESH_VIA=node with a remote core —
# the core has no node link to carry a refresh: both the hub's switch and the
# core's serve refuse to start, naming why.
drill_credgate_refresh_via_node_remote() {
  CAP=120; local t0
  t0=$(now)
  credgate_has cmd/ccquota/credgate.go 'credgateRefreshCheck("credgate serve")' "credgate serve does not check REFRESH_VIA" || return 1
  credgate_has cmd/ccquota/credgate.go 'credgateRefreshCheck("CCQUOTA_FLEET_CREDGATE_URL")' "the hub's remote switch does not check REFRESH_VIA" && credgate_has cmd/ccquota/hub.go 'credgateRemote()' "the hub does not build its remote core through credgateRemote" || return 1
  credgate_go 'REFRESH_VIA=node/relay + 远程核心：入口与 credgate serve 都拒绝启动并说明；direct / 不设照常（go test）' \
    '^TestCredgateRefreshViaNodeRefused$' ./hub/cmd/ccquota || return 1
  SECS=$(since "$t0")
}

# ---- credgate-remote-hub-pass: with a remote core, the task runner's turn pass
# and a service run's pass are minted by the core (its row, its clock, its
# longest life), revoked through it — never an empty token, never the hub's row.
drill_credgate_remote_hub_pass() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/task_runner.go 'return s.runnerPassRemote(t, now)' "the runner pass does not go to the remote core" || return 1
  credgate_has api/svc_runner.go 's.cred().MintPass(credgate.Claims{Sub: run.Principal' "a service run's pass does not go to the remote core" || return 1
  credgate_has api/cred_remote.go 's.cred().RevokePass(passID, "", actor, why, now)' "a remote hub pass is not revoked through the core" || return 1
  grep -q '^func TestRemoteHubPass(' "$ROOT/tokenledger/hub/api/cred_remote_hubpass_test.go" 2>/dev/null \
    || { WHY="no TestRemoteHubPass in the hub's tests"; return 1; }
  credgate_go '远程核心：执行器轮次与服务运行的通行证由核心签（行在核心库、带租户与运行、寿命有上限、截止已过只给 1 秒），结束经核心吊销；核心拒绝时明说，不交空串（go test）' \
    '^(TestRemoteHubPass|TestRemoteHubPassRefused|TestCredgateBothWays)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-proxy-key-leaked: the central proxy's key, lifted, opens nothing
# on /v1/gw/, a callback only with claims its own key signed, and with one
# session pass only that pass's person and session.
drill_credgate_proxy_key_leaked() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/server/server.go 'ck, ok := s.keyGate(w, r, rt)' "the proxy's callbacks skip the key gate" || return 1
  credgate_has credgate/server/server.go 's.claimsGate(w, r, rt, ck, body)' "the proxy's callbacks skip the claims gates" || return 1
  credgate_has credgate/wire.go 'scVerify = []string{ScopePassMint, ScopePassSelf}' "the proxy scope reaches /v1/gw/ routes" || return 1
  grep -q 'h.Signer.Sign(req.Method, req.URL.Path, body)' "$ROOT/tokenledger/shared/credproxy/coreclaims.go" 2>/dev/null \
    || { WHY="the proxy does not sign its callbacks to a core"; return 1; }
  grep -q '^func TestProxyKeyAndOnePass(' "$ROOT/tokenledger/hub/credgate/server/proxy_test.go" 2>/dev/null \
    || { WHY="no TestProxyKeyAndOnePass in the core's server tests"; return 1; }
  credgate_go '代理密钥：/v1/gw/ 全 403；回调无声明 / 换回调 / 换体 / 重放都 401；一张通行证答的是那个人那个会话，报别人 403（例外见 CRED-GATEWAY.md §5.4）（go test）' \
    '^(TestProxyCallbackGates|TestProxyKeyAndOnePass|TestProxySignerInterop|TestNarrowCallerRefused)$' ./hub/credgate/server || return 1
  SECS=$(since "$t0")
}

# ---- credgate-narrow-reads-other: a narrow caller's key reads only its own
# service's budget standing; a pass:self key needs a ceiling or --no-budget.
drill_credgate_narrow_reads_other() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/server/server.go 'if why := ownBudgetDocs(caller, docs); why != ""' "a narrow EvalBudgets is not checked" || return 1
  credgate_has credgate/pushed.go 'own, err := h.ownCap(c.Principal)' "a caller's own ceiling is not held" || return 1
  credgate_has cmd/ccquota/credgate.go 'credgateKeyBudgetCheck(st, *cid, *noBudget)' "key mint does not ask a pass:self caller's ceiling" || return 1
  grep -q '^func TestNarrowEvalBudgets(' "$ROOT/tokenledger/hub/credgate/server/budgetself_test.go" 2>/dev/null \
    || { WHY="no TestNarrowEvalBudgets in the core's server tests"; return 1; }
  credgate_go '窄调用方只读自己的预算（别人、空主体、c:自己、混读都 403 not_own，时钟用核心的）；自有上限与推来的取更严；pass:self 没上限不签密钥（go test）' \
    '^(TestNarrowEvalBudgets|TestCallerOwnCeiling)$' ./hub/credgate/server || return 1
  SECS=$(since "$t0")
}

# ---- credgate-replay-restart: a claim spent on one core process is refused by
# the next one on the same database and by another replica; one caller filling
# its share of the replay table is refused alone; a table it cannot read refuses.
drill_credgate_replay_restart() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/server/server.go 's.cfg.Store.SpendCredgateSeen(ns, cl.JTI' "the replay cache is not the core's own table" || return 1
  credgate_has credgate/server/server.go 'status, code := s.reserve(ns, max, now)' "a caller's share is counted by the table on every request" || return 1
  credgate_has store/credgate_seen.go 'CREATE TABLE IF NOT EXISTS credgate_seen' "no credgate_seen table" || return 1
  if grep -q 'type Replay struct' "$ROOT/tokenledger/hub/credgate/claims.go" 2>/dev/null; then
    WHY="an in-memory replay cache is back in credgate/claims.go"; return 1
  fi
  grep -q '^func TestReplayAcrossRestart(' "$ROOT/tokenledger/hub/credgate/server/replay_test.go" 2>/dev/null \
    || { WHY="no TestReplayAcrossRestart in the core's server tests"; return 1; }
  credgate_go '重启后 / 另一个副本上重放 → 401 claims_replay、不再执行；一个调用方塞满自己的份额 → 429 claims_replay_full、别人照常、库只数过一次；同一个 jti 同时花 16 次只成功一次；库读不了 → 503 replay_unavailable（go test）' \
    '^(TestReplayAcrossRestart|TestReplayAcrossReplicas|TestReplayConcurrent|TestReplayShareFull|TestReplayShareRestart|TestReplayShareReplicaPrune|TestReplayTableDown|TestCredgateSeenMigration|TestCredgateSeenSpend|TestCredgateSeenConcurrentSpend)$' ./hub/credgate/server ./hub/store || return 1
  SECS=$(since "$t0")
}

# ---- credgate-error-text-wire: the core's storage, a provider's token endpoint
# and the KMS fail with a marker; no answer, no hub log line and no error the hub
# reads carries it — only the core's own log, beside the answer's reference.
drill_credgate_error_text_wire() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/server/server.go 's.deps = &scrubbedStore{in: cfg.Store, s: s}' "the core's storage is not wrapped" || return 1
  credgate_has credgate/server/server.go 'credgate.EncodeError(err, s.keep)' "an error crosses without its text kept on the core" || return 1
  credgate_has credgate/server/server.go 's.lockWord(core.Locked())' "the KMS's words cross as the lock's reason" || return 1
  if grep -n 'err\.Error()' "$ROOT/tokenledger/hub/credgate/server/server.go" "$ROOT/tokenledger/hub/credgate/server/subjects.go" >/dev/null 2>&1; then
    WHY="an error's own text is written into an answer in credgate/server"; return 1
  fi
  credgate_go '存储、上游令牌端点、KMS 各带记号失败：所有回答、hub 的日志、hub 读到的错误里都没有记号，只在核心自己的日志里、和回答带的 ref 对得上（go test）' \
    '^(TestErrorTextStaysOnCore|TestScrubbedStoreGenerated|TestLockedReasonNarrow|TestWireErrors)$' ./hub/credgate/server ./hub/credgate || return 1
  SECS=$(since "$t0")
}

# ---- credgate-usage-callback-abuse: the proxy's key and an old, revoked or
# unrelated pass file usage onto a person's budget or the Bedrock cap.
drill_credgate_usage_callback_abuse() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/server/usage.go 'const UsageGrace = 90 * time.Minute' "no bound on how long an expired pass files usage" || return 1
  credgate_has credgate/server/server.go 'refuseJSON(w, http.StatusForbidden, UsageNotFallback' "source=bedrock is filed without the pass's fallback" || return 1
  credgate_has credgate/server/server.go 'refuseJSON(w, http.StatusForbidden, UsageAccountNotBound' "a report may name any account" || return 1
  credgate_has credgate/server/server.go 'refuseJSON(w, http.StatusForbidden, UsagePassRevoked' "a revoked pass files usage" || return 1
  credgate_has credgate/server/server.go 'past := revoked && now.After(revokedAt.Add(UsageGrace))' "a pass revoked mid-request has its usage dropped" || return 1
  credgate_go '过期超过宽限 → 403 usage_pass_expired；撤销超过宽限 → 403 usage_pass_revoked，请求中途撤销的照收、照计预算；不是这张通行证在这个 provider 下绑过的账号 → 403 usage_account_not_bound；没走过回退的 source=bedrock → 403 usage_not_fallback；超上限 → 400 usage_out_of_range；拒的都不入账（go test）' \
    '^(TestUsageAccountBound|TestUsageOldPassFillsBudget|TestUsageRevokedMidRequest|TestUsageRevokedEarliest|TestUsageRevokedUnstamped|TestUsageBedrockWithoutFallback|TestUsageFieldCaps)$' ./hub/credgate/server || return 1
  SECS=$(since "$t0")
}

# ---- credgate-usage-mark-unstored: a pass's marks (the account it resolved
# to, the Bedrock fallback it was granted) on a Postgres core — no NUL in a
# key, refused on both databases, an old NUL-joined mark still read on SQLite.
drill_credgate_usage_mark_unstored() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/server/usage.go 'return markKey("acct", provider, owner, account)' "an account mark is not spelled through markKey" || return 1
  credgate_has credgate/server/usage.go 'func bedrockMark(account string) string { return markKey("bedrock", account) }' "the Bedrock mark is not spelled through markKey" || return 1
  credgate_has store/credgate_seen.go 'if err := credgateSeenKey(ns, k); err != nil {' "credgate_seen writes a key holding NUL" || return 1
  grep -q '^func TestCredgateUsageMarksStored(' "$ROOT/tokenledger/hub/api/cred_usage_marks_test.go" 2>/dev/null \
    || { WHY="no TestCredgateUsageMarksStored (the core on the package's database, the Postgres leg)"; return 1; }
  credgate_go '标记的键没有 NUL、两份不同的词不同键；带 NUL 的键两种库都拒写；旧拼法的标记在 SQLite 上过期前照读；真核心上换账号、请求中途撤销后的用量和 Bedrock 用量照收（tokenledger-pg 腿在 Postgres 上跑同一个测试，go test）' \
    '^(TestUsageMarkKeys|TestUsageLegacyMarks|TestCredgateSeenNUL|TestCredgateUsageMarksStored)$' ./hub/credgate/server ./hub/store ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-remote-login-retry: with a remote core, the admin's pasted
# token, the Codex web sign-in and a member's own sign-in all go through the
# core (§2.16); a bad token is refused on the spot, a checked put too; a core
# without the routes answers «远程接法不支持», never «稍后重试».
drill_credgate_remote_login_retry() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_login_remote.go 'errRemoteLoginUnsupported' "no explicit unsupported answer for the remote login roads" || return 1
  credgate_has credgate/login.go 'func (e embedded) ImportToken(' "the core has no token import" || return 1
  credgate_go '远程接法：粘贴令牌经核心探测（坏的 422 不保存）、Codex 网页登录与个人订阅由核心交换、put 先问上游（坏的 400）、旧核心答 501「远程接法不支持」（真核心，go test）' \
    '^TestCredgateRemote(AdminToken|AdminWebLogin|MeLogin|PutChecked|LoginOldCore|LoginCoreDown)$' ./hub/api || return 1
  credgate_has credvault/putrefreshed.go 'func (v *Vault) PutRefreshed(' "a checked put refreshes outside the vault's lock" || return 1
  credgate_go '核心：put 的续期走保险箱带锁的路，已存的令牌不再续、已轮换的令牌答 token_spent、打不开的行在续期前就失败、锁有上限、存失败重试不丢轮换后的令牌；存储失败答 503；探测的 403 判「无法验证」（go test）' \
    '^(TestPutRefreshed(StoresRotated|StoreFails|BesideLease|UnopenableRowSpendsNothing|LockBudget)|TestPutCheckedStoreAnswers|TestClaudeSetupProbeStatuses)$' ./hub/credvault ./hub/credgate || return 1
  SECS=$(since "$t0")
}

# ---- credgate-unknown-key-flood: made-up caller keys sent as fast as one can,
# each with a large body — no body read before the key, made-up keys limited
# per address and remembered, a key the core has never shut out.
drill_credgate_unknown_key_flood() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/server/keylimit.go 'return nil, http.StatusTooManyRequests, KeyLimited' "made-up keys are not limited per address" || return 1
  credgate_has credgate/server/keylimit.go 'loaded, known, realPrefix := s.keys.lookup(sha, pfx)' "a real key meets the unknown-key limiter" || return 1
  credgate_has credgate/server/server.go 'ck, ok := s.keyGate(w, r, rt)' "the body is read before the key on /v1/gw/" || return 1
  credgate_go '没 key / 坏 key / 不认识的 key / 吊销的 key / 范围不对：一个字节的请求体都不读；同一地址不停换编造的 key → 429 key_rate_limited、不再查库；真前缀配编的密钥不查库、按前缀限；同一来源洪水中重启后的真 key、新签的 key 照过；来源表满了新来源照过（go test）' \
    '^(TestKeyBeforeBody|TestUnknownKeyFlood|TestRealKeyThroughFlood|TestSourceTableFull|TestKeyLimiterBounded|TestMadeUpKeyNotKnown|TestKeyLimiterIPv6AndGlobal|TestKeyLimitBeforeLoad)$' ./hub/credgate/server || return 1
  SECS=$(since "$t0")
}

# ---- credgate-remote-renew: with the core on its own, the issuing node renews
# and inspects its session's pass — the hub names the person it judged the
# login to be (the claims' Sub); a login that is nobody now, another node: refused.
drill_credgate_remote_renew() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/fleet_session_cred.go 'rn, err := s.cred().RenewPass(s.nodePassClaims(ep, host, user, now), req.Cred, now)' "renew sends the core no person (Sub)" || return 1
  credgate_has api/fleet_session_cred.go 's.CredRemote.Call(r.Context(), "InspectPass", &cl, []any{ir, ep.ID, now}' "inspect sends the core no claims" || return 1
  credgate_has credgate/remote_gen.go 'err := r.call(context.Background(), "InspectPass", &a0,' "the remote InspectPass sends no claims" || return 1
  credgate_has credgate/pushed.go 'h.claims == nil || h.claims.Sub == "" || h.claims.Endpoint != endpointID' "the core reads the login's person from somewhere other than the claims" || return 1
  credgate_go '远程接法：签发它的节点续期 200、核验 200（hub 把它判定的这个登录的人放进声明的 Sub）；别的节点、已不是这个人的登录照样拒（go test）' \
    '^(TestRemoteRenewInspect|TestRemoteInspectCoreDown)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-push-lag: with the core on its own, a write wakes the pusher
# (no request waits for the core, none is refused or undone for it); the four
# calls that issue or lease push what they are judged by first and answer 503
# when they cannot; failures are counted on /healthz and backed off.
drill_credgate_push_lag() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_push.go 'wake := s.Store.CredDocsWake()' "a write waits for the 30 s reconcile" || return 1
  credgate_has api/cred_ensure.go 'func (c ensuringCore) MintPass(' "a pass is minted on documents the core may not have yet" || return 1
  credgate_has api/cred_push.go 'body["credgate_push_failures"]' "pushes failing are only log lines" || return 1
  credgate_has store/cred_docs_gen.go 'func (s *Store) CredDocsWake() <-chan struct{}' "nothing wakes the pusher on a write" || return 1
  credgate_go '远程接法：写入唤醒推送、几百毫秒内到核心，回答不等核心；签发前先推它要的文档；核心停掉时写入照样 200 不放回、签发 503、/healthz 计失败和落后秒数、核心回来自己补齐；付款回调核心不在照样 204 解除试用；内嵌什么都不做（go test）' \
    '^(TestCredPushWakes|TestCredPushCoreDown|TestCredEnsureBeforeUse|TestCredPushPayNotify|TestCredPushEmbeddedNothing|TestCredDocTablesPinned|TestCredDocsWritesWakeThePusher)$' ./hub/api ./hub/store || return 1
  SECS=$(since "$t0")
}

# ---- credgate-push-replicas: two hub replicas, one core — a replica whose
# view is older never overwrites or drops what a newer one pushed.
drill_credgate_push_replicas() {
  CAP=120; local t0
  t0=$(now)
  credgate_has store/cred_docs_gen.go 'func (s *Store) BumpCredDocsSeq(atLeast int64) (int64, error)' "a document's version is a process's clock" || return 1
  credgate_has api/cred_push.go 'settings, err := s.Store.FleetSettingsNow()' "the pusher translates a cached read" || return 1
  credgate_go '远程接法两个副本：A 收紧并推，B 之前读的旧内容晚到被拒、B 随后对账不改、A 新加的键不被删；同库同版本；并发推结束在库的状态；核心按读到的版本立下限、同正文的旧版本按正文+版本抬到读的前一个版本（同版本的推送照样收下），另一副本更早读的推送 / 删除晚到（路上落地的也算）被拒、两边都没有的键不被带回、旧核心照旧且只问一次、慢核心不算核心不答不 503、处处慢的核心上剩下的时间不够就不抬（go test）' \
    '^(TestCredPushTwoReplicas|TestCredBumpLatePushLoses|TestCredBumpLateDropLoses|TestCredBumpOldCore|TestCredBumpLateInsideTheRoad|TestCredgateBumpFloorRoutes|TestCredBumpSlowCoreNotDown|TestCredBumpSameVersionPushWins|TestCredEnsureBumpSlowCoreUniform|TestCredEnsureBumpCallerDeadline)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-ensure-load: the ensure before an issue under ordinary load —
# cursor writes, another person's pause toggles, a second replica, the writer's
# pusher stuck: every call goes through on its own documents, in a number of
# queries that does not grow, judged by what the database held when it began.
drill_credgate_ensure_load() {
  CAP=120; local t0
  t0=$(now)
  credgate_has store/cred_docs_gen.go 'UPDATE credgate_push_seq SET seq = seq + 1 WHERE id = 1' "a write on a replica whose pusher is stuck does not move the version" || return 1
  credgate_has api/cred_push.go 'case credgateEventsCursor, credgateRetireCursor, podChannelStateKey, releaseHoldKey, credgateQuotaEveryKey:' "a cursor write wakes the pusher and moves the version" || return 1
  credgate_has api/cred_ensure.go 'docs, err := s.credDocsFor(settings, principal, ms)' "an ensure translates every document" || return 1
  credgate_has api/cred_ensure.go 'go s.ensureFlight(f, id, principal, endpoint, ms, e.done[id])' "concurrent ensures each translate and push" || return 1
  credgate_go '远程接法负载下：两个副本、游标不停写、别人反复切换暂停，签发 / 续期全部成功、本人文档不重推、查询数 3 人和 43 人一样；A 推送器不动时 A 的收紧 B 下一次就按它判；游标写入不动版本（go test）' \
    '^(TestCredEnsureUnderLoad|TestCredEnsureOtherReplicaWrite|TestCredDocsQuietKeys|TestCredDocsForIsTheWhole)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-push-key-refused: the core refuses one document — that key is
# counted, the others go, nothing backs off, service runs keep starting.
drill_credgate_push_key_refused() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/wire.go 'Status int' "a core's answer and no answer are one error" || return 1
  credgate_has api/cred_push.go 'func credCoreUnreachable(err error) bool' "one refused key reads as the core down" || return 1
  credgate_has api/cred_push.go 'body["credgate_push_refused"]' "a refused key is only a log line" || return 1
  credgate_go '远程接法：核心拒一个键 → 别的键照推、/healthz 记 refused=1 failures=0、不退避、服务运行不停；放开后补上（go test）' \
    '^TestCredPushKeyRefused$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-push-tombstone: a dropped document keeps a tombstone; an equal
# version drops nothing; the translation never reads the pod cache.
drill_credgate_push_tombstone() {
  CAP=120; local t0
  t0=$(now)
  credgate_has store/credgate_tables.go "WHERE doc_key = ? AND body <> '' AND version < ?" "a drop deletes the row: a late push brings it back" || return 1
  credgate_has api/cred_push.go 'staleAt(st.Version) // a document as new as this read: not this pass' "an equal-version pass drops a just-pushed key" || return 1
  credgate_has api/fleet_region.go 'func (s *Server) podClusterNow(' "the translation reads a replica's pod cache" || return 1
  credgate_has credgate/server/server.go 'if cur.Version >= version { // an equal version is not newer' "the core drops at an equal version" || return 1
  credgate_has store/credgate_tables.go 'func (s *Store) PruneCredgateTombstones(' "tombstones are never purged" || return 1
  credgate_go '远程接法：同版本不删刚推的键（hub 和核心两边）；删后不比墓碑新的推送被拒、不复活，更新的才带回；核心存储层墓碑读不见、7 天后清掉；pod 簇不走缓存（go test）' \
    '^(TestCredPushTombstone|TestPodClusterNowUncached|TestCredgateStoreInterface|TestCredgateTombstonePrune)$' ./hub/api ./hub/store || return 1
  SECS=$(since "$t0")
}

# ---- credgate-counter-back: the hub's version counter goes back (its
# database restored from a backup) or a caller sets the core's floor / a
# document ahead of it. A tightening still reaches the core in one pass or
# one ensure: the hub learns the floor / the version and jumps past it; an
# ensure never lets a call through on a document a floor kept; a floor read
# writes nothing.
drill_credgate_counter_back() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_push.go 'staleAt(floorAt())' "a pass refused by a floor moves one version a try and gives up" || return 1
  credgate_has api/cred_ensure.go 'type credSeqBehind struct{ at int64 }' "an ensure reads a floor ahead of the hub as a newer read and lets the call through" || return 1
  credgate_has credgate/server/server.go 'lim := top + credgate.FloorAhead' "a floor is set at any time up to the core's clock" || return 1
  credgate_go '远程接法：hub 的计数器回退（从备份恢复）、或调用方把核心的下限 / 一份文档立到 hub 前面：暂停和收紧的预算一趟之内照样落到核心，计数器跳过核心见过的版本，ensure 不按下限留下的旧文档放行；ensure 只读下限、读不到就不放行；不跟核心走到 hub 的钟加 2 小时以外；下限路由不超过表里最高的版本加 2^30、不溢出（go test）' \
    '^(TestCredCounterBackTighteningLands|TestCredgateFloorNearTheTable|TestCredEnsureFloorReadOnly|TestCredEnsureFloorFailsClosed|TestCredCoreVersionPastClock|TestCredgateFloorNoOverflow|TestCredFloorReadWritesNothing|TestCredPushFloorOtherReplicaQuiet|TestCredFloorCappedNotSet|TestCredCounterBackAfterFailedPass)$' ./hub/api || return 1
  credgate_go '核心立下限时表里的最高版本走索引、读下限不排在写后面（go test）' '^(TestCredgateDocTopIndexed|TestCredgateDocFloorOffTheWriter)$' ./hub/store || return 1
  SECS=$(since "$t0")
}

# ---- credgate-floor-slow-core: a healthy core at a few hundred ms a call,
# and another replica's push at the same version first. The ensure reads the
# floor with what is left of the caller's wait — not at all when too little
# is left (stale trusted, as before M-F1) — and a floor read that hangs with
# time to spare is still the core not answering.
drill_credgate_floor_slow_core() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_ensure.go 'if left < max(2*lat, credFloorReadMin) {' "an ensure reads the floor with a fixed 500 ms and a slow core is 503" || return 1
  credgate_has api/cred_ensure.go 'if s.credPushed.floorKnown(half.name) && !s.credPushed.wentBack(v) {' "no time to read the floor lets a restored database through" || return 1
  credgate_has api/cred_push.go 'func (s *Server) credFloorRead(ctx context.Context, half credHalf) (int64, error) {' "a core before the read-only floor fails every ensure that reads it" || return 1
  credgate_has api/cred_ensure.go 'after := time.Duration(len(gone)+2*(len(halves)-1-hi)) * lat' "the bump's estimate leaves out the floor reads after it" || return 1
  credgate_go '远程接法：核心每次调用 600 毫秒、同版本的推送先到，签发不 503（时间不够就不读下限：见过核心立这张表的下限才信核心，重启后没见过就只让这一次失败、不算核心不答）；老核心拒按 0 读就按 1 读；读下限慢但有时间就读到；读下限挂住仍 503；抬版本的估算算上之后的读下限（go test）' \
    '^(TestCredEnsureFloorSlowCore|TestCredEnsureFloorHangsSlowCore|TestCredEnsureFloorFailsClosed|TestCredEnsureBumpCountsFloorReads|TestCredEnsureBumpSlowCoreUniform|TestCredEnsureNoTimeRestoredFailsClosed|TestCredFloorReadOldCore|TestCredEnsureFloorReadKeepsPushes)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-core-hangs: a core that connects and never answers. The pass
# lets go with one error, the hub's own writes answer at once, an issue says
# 503 in about 2 s, the core back gets everything.
drill_credgate_core_hangs() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_ensure.go 'err := fmt.Errorf("waiting for the push: %w", ctx.Err())' "an issue waits for a hung core without end" || return 1
  credgate_has api/cred_push.go 'r.down = fmt.Errorf("%s %s documents: %w", op, half.name, err)' "a timed-out pass lists every key" || return 1
  credgate_has api/cred_ensure.go 'func (c ensuringCore) ForgetPass(id string) { c.s.credForget(id) }' "a revoking write waits out every attempt of a hung core's ForgetPass" || return 1
  credgate_has api/cred_forget.go 'if err := s.Store.CredForgetMark(id, at); err != nil {' "a ForgetPass the core missed is never asked again" || return 1
  credgate_go '远程接法核心挂住（连得上不回答）：后台推送超时放手只记一条错、hub 写入和 /healthz 立即回答、签发约 2 秒 503、ForgetPass 先落库再发、最多等 1 秒（紧急停用先本地停、再等到核心确认，有上限，没确认就说 unconfirmed）、没收下的补做、核心恢复后补齐（go test）' \
    '^(TestCredPushCoreHangs|TestCredForgetHungCore|TestCredForgetEmergencyWaits|TestCredEmergencyStopLocalFirst|TestEmergencyStopEmbeddedOrder)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-ensure-shared-key-refused: the core refuses a document every
# call reads (the trial allowlist) — other people's issues still go, the key is
# counted, the refusal is not re-pushed each call; a service whose own document
# is refused is not started over and over.
drill_credgate_ensure_shared_key_refused() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_ensure.go 'if own(half, k) {' "any refused key fails every call" || return 1
  credgate_has api/cred_ensure.go 'func (s *Server) credRefusedFor(principal string) bool' "a service whose document is refused burns its attempts" || return 1
  credgate_go '远程接法：fleet 级的键被拒期间别人的签发 / 续期照过、/healthz 记 refused、同一份不重推；本人文档被拒才失败、别人的 ensure 照走快路径；服务运行不空烧（go test）' \
    '^(TestCredEnsureSharedKeyRefused|TestCredEnsureOwnKeyRefused|TestCredPushKeyRefused|TestCredFastPathOthersRefused)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-ensure-aba: pause, resume (dropped on the core), pause again —
# the next issue, on another replica or the same one, is judged by the pause.
drill_credgate_ensure_aba() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_ensure.go 'func (s *Server) ensureStamps(' "an ensure trusts what this replica last pushed" || return 1
  credgate_has credgate/remote.go 'func (r *Remote) PolicyStampsOf(' "the core cannot say what it holds for a few keys" || return 1
  credgate_go '远程接法：暂停—取消—再暂停，两副本和单副本上下一次签发都按暂停判；预算收紧—放宽—再收紧同样（go test）' \
    '^(TestCredEnsureABA|TestCredEnsureABABudget|TestCredEnsureABAPushersRunning|TestCredEnsureStampsOldCoreAndMany)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-gate-unrelated-refused: an admin's settings write is undone
# only when the core refuses a document that write changed.
drill_credgate_gate_unrelated_refused() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_push.go 'func credRefusedTouched(' "an unrelated refused key undoes every admin write" || return 1
  credgate_go '远程接法：核心拒一份不相干的文档时管理写入照过；拒的是这次写入改动的那份才撤销、答 503（go test）' \
    '^(TestCredPushGateUnrelatedRefused|TestCredGateBeforeFromDB)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-gate-unrelated-ingress: an admin's settings write is undone
# because an ingress in front of the core answers for an unrelated key; each
# pass logs every such key
drill_credgate_gate_unrelated_ingress() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_push_ingresslog.go 'func credWithIngress(' "an unrelated key an ingress answers for undoes every admin write" || return 1
  credgate_go '远程接法：入口对一份不相干的文档答 4xx 时管理写入照过；挡的是这次写入改动的那份才撤销、答 503；入口键的日志按键限流（go test）' \
    '^(TestCredPushGateUnrelatedIngress|TestCredIngressLogPerKey|TestCredIngressLogDue)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-push-translate-slow: a translation slower than a pass's 5 s
# fails that pass but never says the core is down.
drill_credgate_push_translate_slow() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_push.go 'type credDown struct' "a slow translation reads as the core down" || return 1
  credgate_go '远程接法：翻译慢过 5 秒——这一趟失败但核心不算不可达、服务运行照起；对核心的调用另有自己的 5 秒（go test）' \
    '^(TestCredPushSlowTranslation|TestCredPushWireOwnClock|TestCredEnsureSlowIsNotDown)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-machine-renamed: one endpoint in two m: documents — the core
# judges by the one naming the call's machine, and the ensure takes the
# endpoint out of the other.
drill_credgate_machine_renamed() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/pushed.go 'if strings.EqualFold(m.Machine, want) {' "the core takes the first m: listing the endpoint" || return 1
  credgate_has api/cred_ensure.go 'func (s *Server) ensureEndpointMoved(' "an ensure leaves the endpoint in the old machine's document" || return 1
  credgate_go '远程接法：同一个端点在两份 m: 里时核心按这次调用的机器判，ensure 把它从旧文档里去掉；续期 / 核验的声明也带机器（go test）' \
    '^(TestCredEnsureMachineRenamed|TestPushedMachineOfPrefersClaimed|TestCredRenewDuringRename)$' ./hub/api ./hub/credgate || return 1
  SECS=$(since "$t0")
}

# ---- credgate-remote-svc-mint: with the core on its own, a service run whose
# pass the core will not mint is ended at once (retried when it may pass), never
# left running until its deadline.
drill_credgate_remote_svc_mint() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/svc_runner.go 's.svcRemoteMintFailed(run, j.Attempt, err, now)' "a refused remote mint leaves the run running" || return 1
  credgate_has api/svc_runner.go 'returned, rerr := s.Store.ReturnSvcRun(run.ID, attempt, run.Engine' "a core that did not answer fails the run" || return 1
  credgate_has api/svc_runs.go 'cur.Attempt < svcLastAttempt && svcFallbackAllowed(cur, end.ErrorCode)' "a run returned to attempt 9 is requeued for a 10th" || return 1
  credgate_go '远程接法：核心拒签（服务被吊销）→ 运行当场以 credential_refused 结束；核心不可达 → 这次尝试不算、放回队列，单引擎也照样再起，推送报核心不在时不再起新的（go test）' \
    '^(TestRemoteSvcPassMintFails|TestRemoteSvcReturnedToTheLast|TestRemoteHubPass|TestRemoteHubPassRefused)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-remote-quota-unread: with the core on its own nobody read the
# pool's quota — the page showed none, pool.skip_pct had no reading to judge by,
# a refused login raised no pool_relogin. The core reads, the hub files it.
drill_credgate_remote_quota_unread() {
  CAP=120; local t0
  t0=$(now)
  credgate_has credgate/quotaread.go 'func (q *QuotaReader) Round(ctx context.Context) int' "the core has no quota reader" || return 1
  credgate_has api/cred_remote.go 'case credgate.EventQuotaRead:' "the hub does not file the core's quota readings" || return 1
  credgate_has cmd/ccquota/credgate.go 'reader := core.QuotaReader(quotaEvery)' "credgate serve does not run the quota reader" || return 1
  credgate_has cmd/ccquota/credgate.go 'credgate.WireReplicas(elector, vault, reader)' "the core's quota reader is not elected across replicas" || return 1
  credgate_has cmd/ccquota/credgate.go 'credgate.WireReplicas(elector, vault, nil)' "the core's vault holds no refresh across replicas (CrossLock)" || return 1
  credgate_has credgate/replicas.go 'vault.CrossLock, vault.Replica = e.Lock, e.Name()' "the core's vault holds no refresh across replicas (CrossLock)" || return 1
  credgate_has api/cred_remote.go 's.coreQuotaEveryLoad()' "a hub replica that files no events judges freshness by its own interval" || return 1
  credgate_go '远程接法：核心自己读池子额度、读数进核心的库（选号按它判），hub 从事件归档，额度页有读数；连续被拒起 pool_relogin、核心上标重登，读好了都撤（go test）' \
    '^(TestCredgateCoreReadsQuota|TestCredgateCoreQuotaHubSide|TestCredgateNodeReadingCopied|TestCredgateCoreQuotaOneReader|TestCredgateEventsOneHubReplica|TestCredgateQuotaFreshFollowsCore|TestCredgateQuotaSilentWarning|TestCredgateCoreQuotaLockedReplica|TestCredgateQuotaFreshAcrossReplicas|TestCredgateEventsRetakeResetsStreak)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-shared-refused-unbounded: a shared document the core refuses
# leaves a tightening unapplied — bounded by a window, then the calls judged by
# it fail closed (refused_stale), loudly; a writer outside the gate is told.
drill_credgate_shared_refused_unbounded() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_ensure.go 'func (s *Server) credStaleFor(' "a shared document refused for ever is never bounded" || return 1
  credgate_has api/cred_push.go 'func (s *Server) credAckWrite(' "an ungated tightening answers a plain 200 while not at the core" || return 1
  credgate_go '远程接法：共用文档被真的核心拒收，窗口内照过、过了窗口签发 / 续期 / 预检 / 租约 503 refused_stale，每趟一行 WARNING、/healthz 带时长；组织预算只挡成员；闸门外的写入答 202（go test）' \
    '^(TestCredRefusedSharedFailsClosed|TestCredRefusedScope|TestCredAckWriteRefused|TestCredAckPaths202|TestCredRefusedEmbeddedNothing)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-push-refused-silent: a document the core refuses, or a core
# the push cannot reach, is said on the hub's alert channel before it blocks
# anyone — not only on /healthz and in a log line nobody reads.
drill_credgate_push_refused_silent() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/fleet_alerts.go 's.CredPushAlertTick(since, now)' "the push's trouble never reaches the alert channel" || return 1
  credgate_has api/cred_push_alerts.go 'min(credPushRefusedAlertMax, window/2)' "the refused alert can come after the window" || return 1
  credgate_has api/cred_push_alerts.go 'store.AlertCredgatePushIngress' "an ingress refusing keys reads as the core unreachable" || return 1
  credgate_go '远程接法：真的核心拒收共用文档满 60 秒起 credgate_push_refused、详情不带键、核心不拒就撤；核心停了满 2 分钟起 credgate_push_failing、好的一趟撤；内嵌什么都不起（go test）' \
    '^(TestCredPushAlertRefused|TestCredPushAlertFailing|TestCredPushAlertEmbeddedNothing|TestCredPushAlertIngress|TestCredRefusedAlertHoldsAcrossFailedPasses|TestCredPushAlertsAlternatingFailures|TestCredPushAlertHoldByTime)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-refusal-window-renews: an ensure skipping a body refused
# lately renews its own window — it must run from the core's answer.
drill_credgate_refusal_window_renews() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_ensure.go 'not pushed again, and not refused again either' "a skip renews the refusal window" || return 1
  credgate_go '远程接法：跳过刚被拒的正文不续窗口、不改原因；窗口过了 ensure 再推一次（go test）' \
    '^TestCredRefusalWindowExpires$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-core-restarts-empty: the core comes back empty at the same
# version — what this replica remembers of it is dropped.
drill_credgate_core_restarts_empty() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_push.go 'func (s *Server) credForgetSeen()' "a replica trusts its memory of a core that lost its documents" || return 1
  credgate_go '远程接法：核心空着回来（版本没动）或一趟推送失败，本副本丢掉整趟和每个键集的记忆（go test）' \
    '^TestCredPushCoreLost$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-leader-misses-refusal: a service's own document refused, seen
# by the replica that does not dispatch — the leader asks the core first.
drill_credgate_leader_misses_refusal() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/svc_runs.go 's.credDocsEnsure(ctx, p, svcRunMachine)' "the leader starts runs the core will refuse" || return 1
  credgate_go '远程接法：服务自己的文档被拒、看到的是另一个副本：领头副本起运行前先问核心，运行留在队列，核心收下后照起；核心挂住时一轮最多等两次（go test）' \
    '^(TestSvcDispatchLearnsOtherReplicaRefusal|TestSvcDispatchHungCoreEndsTick)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-runner-turn-unavailable: a hosted turn whose pass the core
# could not be asked for is put back unspent, a bounded number of times.
drill_credgate_runner_turn_unavailable() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/task_runner.go 'func (s *Server) runnerPassReturn(' "a hosted turn ends infra_error when the core cannot be asked" || return 1
  credgate_go '远程接法：任务执行机的 m: 被拒时这一轮放回队列、不算尝试，放回后先等一阵（轮询不把它用完），15 分钟后照旧 infra_error（go test）' \
    '^TestRunnerTurnReturnedWhenCoreRefuses$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-refused-clock-restart: a hub restart (or another replica)
# while a shared document is refused — the window keeps its first start.
drill_credgate_refused_clock_restart() {
  CAP=120; local t0
  t0=$(now)
  credgate_has store/cred_docs_gen.go 'CREATE TABLE IF NOT EXISTS credgate_refused' "the refusal clock is process memory: a restart resets it" || return 1
  credgate_go '远程接法：被拒的起点在库里：同一个库上新起的 Server 在原来的截止时刻 fail closed；两个副本取最早的、一个看到核心收下另一个也不挡（go test）' \
    '^(TestCredRefusedClockSurvivesRestart|TestCredRefusedClockSharedByReplicas)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-ack-unauth-translation: a request with no credential to an
# ack or gated path costs no translation; a burst of ack writes one pass.
drill_credgate_ack_unauth_translation() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_push.go 'func (s *Server) credGateAuthed(' "a gated path translates before its route's authentication" || return 1
  credgate_has api/cred_push.go 'func (s *Server) credAckPass(' "every ack write runs a whole pass of its own" || return 1
  credgate_go '远程接法：没有凭据、不是管理员的 POST 一次翻译都不做；12 个并发的 ack 写入同时在飞的推送不超过 1 趟（go test）' \
    '^(TestCredGateUnauthTranslatesNothing|TestCredGateNonAdminTranslatesNothing|TestCredAckWritesOnePass)$' ./hub/api || return 1
  SECS=$(since "$t0")
}

# ---- credgate-live-pass-past-window: a pass minted before a shared document
# was refused past the window keeps resolving at the core — it is held there
# (credgate_stale, retryable), never revoked, and resolves again once the core
# takes the document; a hold nobody asserts expires.
drill_credgate_live_pass_past_window() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_hold.go 'func (s *Server) credHoldPass(' "a live pass resolves against a document refused past the window" || return 1
  credgate_has credgate/server/server.go 'func (s *Server) heldCall(' "the core answers a held pass's renew as valid" || return 1
  credgate_has api/cred_hold.go 'const credHoldOverKey = "hold over-cap"' "past 64 due documents the fleet-wide ones are never held" || return 1
  credgate_has credgate/server/server.go 'func (s *Server) heldPass(' "a pass that runs out during a hold gets a hard 403" || return 1
  credgate_go '远程接法：窗口前签的通行证过了窗口在核心暂挂（resolve credgate_stale、续期 503、不吊销）；核心收下后同一张接着用；不声明就到期；中心代理答 503 带 Retry-After；超过 64 份先挂全队的、整队暂挂、其余轮着挂；暂挂期间到期的通行证照样是 credgate_stale、解除后能续；中心代理的 rebind / fallback 也看暂挂；核心重启后下一趟重新挂上；核心慢时按到期先后轮转、超时的退避、截断出声（go test）' \
    '^(TestCredLivePassHeldPastWindow|TestCredPassScopeMatches|TestStaleHolds|TestCredRefusedEmbeddedNothing|TestCredHoldFleetWideFirst|TestCredHoldTTLFloor|TestCredHoldPassCancelled|TestCredHoldAfterCoreRestart|TestHoldProxyCallbacks|TestHoldPassExpiresDuringHold|TestCredHoldSlowCoreRotates|TestCredHoldTimeoutsBackOff)$' ./hub/api ./hub/credgate ./hub/credgate/server || return 1
  SECS=$(since "$t0")
}

# ---- credgate-refused-clock-races: the refusal clock's write fails, another
# replica records a newer refusal mid-ensure, an ack write races the pusher.
drill_credgate_refused_clock_races() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_ensure.go 'func (e *credEnsureState) stillRefused(' "a failed clock write restarts the window" || return 1
  credgate_has api/cred_ensure.go 'func (e *credEnsureState) took(hk string, read time.Time)' "an ensure clears another replica's newer refusal" || return 1
  credgate_go '远程接法：钟写失败后再写、不重新起钟；库里留最早的；ensure 只清它读库前的；推送器在跑时被拒的 ack 写入都是 202；一秒一读；另一副本清掉的不写回、解除不撤更新的声明（go test）' \
    '^(TestCredRefusedClockWriteFailed|TestCredHoldMarkRecovered|TestCredRefusedMarkKeepsEarliest|TestCredTookKeepsNewerRefusal|TestCredAckRacesPusher|TestCredRefusedReadCached|TestCredRemoteInitConcurrent|TestCredHoldWriteBackSkipsTaken|TestCredHoldLiftKeepsNewer|TestHoldLiftNeverUndoesNewer)$' ./hub/api ./hub/credgate/server || return 1
  SECS=$(since "$t0")
}

# ---- credgate-core-noanswer-as-refusal: a 429, 401/403, 5xx or an
# ingress's 413 from the core is the core giving no answer — never a refusal
# that starts the clock or a hold.
drill_credgate_core_noanswer_as_refusal() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/cred_push.go 'func credKeyRefused(err error) bool' "a core that does not answer is read as refusing a document" || return 1
  credgate_has api/cred_push.go 'func credIngressRefused(err error) bool' "an ingress's 400 on one key stops every pass and every renewal" || return 1
  credgate_go '远程接法：核心答 429 / 500 / 入口 413 / 入口 400（没有核心的码）时推送失败、不记拒收、ensure 是 credDown；失败的一趟之后不挂；空正文是核心的 400 args；入口答的单个键跳过、别的照推、照样加新暂挂和续、过了窗口按被拒挂上；重启后从库里续（go test）' \
    '^(TestCredHoldOnlyAfterGoodPass|TestCredKeyRefusedCoreCodesOnly|TestPutEmptyBodyIsArgs|TestCredIngressKeepsAddingHolds|TestCredHoldRestartDuringIngress|TestCredIngressClockReadOrder|TestCredIngressPassWritesBack)$' ./hub/api ./hub/credgate/server || return 1
  SECS=$(since "$t0")
}

# ---- credgate-remote-svc-door: with the core on its own, the service door
# (/v1/svc/pass, /renew, /v1/svc/credentials) and a standing pass the hub
# minted with a service token before the switch. The hub judges the service
# and asks the core; the service's tokens reach the core in its pushed
# document; svc-check asks every service in use before the proxy moves.
drill_credgate_remote_svc_door() {
  CAP=120; local t0
  t0=$(now)
  credgate_has api/svc_pass.go 's.svcPassIssueRemote(w, p, prefix, tenant, req.Kind, providers, ttl, now)' "a remote hub signs a service's standing pass itself (503)" || return 1
  credgate_has api/svc_creds.go 'pool, err := s.cred().ListSources(store.PoolPrincipal)' "a remote hub lends Codex from its own (empty) rows" || return 1
  credgate_has credgate/pushed.go 'return h.svcTokenRevoked(row.PrincipalID, prefix, now)' "the core knows no service token: every fcs: standing pass is «not on record»" || return 1
  credgate_has store/svc.go 'defer s.credDocsChanged() // a service' "a token issued just now is missing from the core's document" || return 1
  credgate_has api/svc_check.go 'func (s *Server) CredgateSvcCheck(ctx context.Context, now time.Time, opt SvcCheckOptions) ([]SvcCheckLine, error) {' "no check asks the services before the proxy moves" || return 1
  credgate_has api/svc_check.go 'if err == nil && asked == 0 && !opt.AllowNone {' "a check that asked no service passes the switch unasked" || return 1
  credgate_has api/svc.go 'svcNotTold(w, "the revoke of "+t.Prefix, t.Principal, err)' "a revoke the core never heard of answers 200" || return 1
  credgate_go '服务门两种接法同一套断言：常驻通行证签发 / 续期 / 经代理用 Codex / 记账 / 超预算拒 / 随 token 和服务停用失效，切换前签的常驻通行证照样用、随 token 吊销失效，借 Codex 只借池子的、带暂停、不给 refresh token、记审计；svc-check 签检查通行证、resolve、吊销，查出没有允许清单的服务和 token 没了的常驻通行证（go test）' \
    '^(TestSvcStandingPassBothWirings|TestSvcStandingPassFromBefore|TestSvcCredentialsBothWirings|TestSvcDoorCoreDown|TestSvcStandingDocPrunes|TestCredgateSvcCheck|TestCredgateSvcCheckAsksSomeone|TestCredRemoteRoutesOn)$' ./hub/api || return 1
  credgate_go '命令行（svc 子命令）的吊销 / 停用也告诉核心，告诉不了就报错、说怎么重试（go test）' '^(TestSvcTellCore)$' ./hub/cmd/ccquota || return 1
  credgate_go 'token 的签发 / 吊销叫醒推送、挪动文档版本（go test）' '^(TestCredDocsWritesWakeThePusher)$' ./hub/store || return 1
  SECS=$(since "$t0")
}

# ---- credgate-cutover-unmoved: a hub switched to a remote core (or back)
# with its rows left behind. `ccquota credgate migrate` moves them either
# way, idempotent, the target's newer rows kept, checked after the copy.
drill_credgate_cutover_unmoved() {
  CAP=120; local t0
  t0=$(now)
  credgate_has store/credmove.go 'func CredMove(ctx context.Context, from, to *Store, o CredMoveOptions) (*CredMoveReport, error)' "no move of the core's rows between a hub's database and a core's" || return 1
  credgate_has cmd/ccquota/credgate.go 'return credgateMigrate(args[1:])' "the credgate command has no migrate" || return 1
  credgate_go '搬进核心、远程期间核心签发 / 存来源 / 吊销、--back 导回后内嵌照样核验和租出；重跑不重复、核心更新的不覆盖、冲突非零退出（go test）' \
    '^(TestCredMigrateRoundTrip|TestCredMove.*|TestMoveIdentity|TestMoveOtherSessions.*|TestCredgateMigrateCLI|TestCredgateMigrateBackGuards|TestCredgateMigrateReplaceCoreKey)$' ./hub/api ./hub/store ./hub/cmd/ccquota || return 1
  SECS=$(since "$t0")
}

# ---- hub-move-task-number-collision: two hubs split from one database both
# numbered tasks after the split; people (and their Macs) move from one to the
# other. A moved session's T<n> must read its own record — never the target's
# other record under that number (a reaper reading its "closed" stops a live
# session) — the target's next record never takes a number the source gave, and
# nothing is bound to the target's retired endpoints. `ccquota db move-principals`.
drill_hub_move_task_number_collision() {
  CAP=120; local t0
  t0=$(now)
  credgate_has store/hubmove.go 'p.exec1(`UPDATE fleet_tasks SET id = ? WHERE id = ? AND token = ?`, m.to, -m.from, m.tok)' "the target's other record under a moved number is overwritten, not renumbered" || return 1
  credgate_has store/hubmove.go 'p.exec(`UPDATE fleet_operations SET task_ref = ? WHERE task_ref = ?`, newRef, oldRef)' "a renumbered record leaves its execution records under the number the moved record takes" || return 1
  credgate_has store/hubmove.go 'SET LOCAL lock_timeout' "the move waits on the live hub's table locks without a bound" || return 1
  credgate_has store/hubmove.go 'return fmt.Errorf("%w (%s)", errHubMoveStale, c.what)' "a plan made before the target changed is written anyway" || return 1
  credgate_has store/hubmove.go 'if open && !o.RenumberOpen {' "an open target record is renumbered under its live session" || return 1
  credgate_has store/hubmove.go 'want: hmCheckHash(table, cols, key, out.rows)' "the lock's check compares whole rows a live hub keeps changing: the move never commits" || return 1
  credgate_has store/hubmove.go 'if g, ok := hmGuard[table]; ok && cur != nil {' "an update overwrites a row the live hub changed after the plan" || return 1
  credgate_has store/hubmove.go 'if !d.retired && m.online(d) {' "a live binding stays on the split's old endpoint no machine answers" || return 1
  credgate_has store/hubmove.go '// both hubs hold it: the target'"'"'s stands, whatever the source says' "a delivered run on the target is put back to running from the source" || return 1
  credgate_has store/hubmove.go 'func raiseTaskCounter(' "the target's counter is left below the source's highest number" || return 1
  credgate_has store/hubmove.go 'if err := hmOthersLive(ctx, p, sq, o, eps); err != nil {' "live records of a person not named, bound to a machine moved, are stranded on the source" || return 1
  credgate_has store/hubmove.go '"fleet_tasks":         {"id", "token", "owner", "outcome", "state"},' "a target record reopened (state) after the plan is renumbered as closed" || return 1
  credgate_has store/hubmove.go 'err := hmLockInOrder(names, o.LockTimeout, time.Now, func(name string, wait time.Duration) error {' "each table waits its own --lock-timeout: the locks had hold the hub's writers up to 19 times as long" || return 1
  credgate_has cmd/ccquota/dbmove.go 'return dbMovePrincipals(ctx, args[1:], out)' "the db command has no move-principals" || return 1
  credgate_has api/fleet_accounts.go 'if s.autoAssignOffFor(principal) {' "fleet.auto_assign.<principal>=off is not read" || return 1
  credgate_go '两个 hub 从同一个库分出来后各自发号，人和机器从一边搬到另一边：搬来的会话读到的是自己的 T<n>（目标上同号的别的记录改号、列出；还开着的拒绝，除非 --renumber-open），目标的计数器抬过源的最大号，挂在已退役 endpoint 上的定时任务和 ID 改到重新加入的那台，映射不上 / 不在线 / 两个 / 限额超了一行不写，用量不重复算，重跑什么都不写也不让目标倒退；执行记录跟着号走（带不走的拒绝）；两边都有的运行记录留目标的；活的绑定不留在没机器的旧 endpoint；锁按固定顺序、所有表共用一份上限，锁内只比计划依据的列（任务含状态）、计划过期就不写；只动列出的、两边都在的人和列出的机器，没点名的人绑在被搬机器上的活记录拒绝；按人的 fleet.auto_assign 关掉（go test）' \
    '^(TestHubMove.*|TestDBMovePrincipalsCLI|TestAutoAssignPerson.*)$' ./hub/store ./hub/cmd/ccquota ./hub/api || return 1
  SECS=$(since "$t0")
}

# This file runs part 1/3 using bin/break-it-durations.txt; the rest are its
# part files (issue #2694). A weight change must select the whole family.
: "${BREAK_PART:=1/3}"
cred_run_drills "$0"
