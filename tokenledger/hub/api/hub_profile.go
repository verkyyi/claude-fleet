package api

import (
	"fmt"
	"net/http"
	"strings"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// The hub's deploy profile (Tokenman P3, docs/dev/INTERNAL-HUB-M5.md):
// CCQUOTA_PROFILE=task makes a cloud hub a task hub only. Conversations — a
// person's own pod, the web chat, the terminal attach, the ssh relay, the door
// — live on an internal hub instead; this one keeps the API, MCP, OAuth,
// sign-in, payments, the task runner, schedules, service tenants and their
// model passes, and the credential proxy.
//
// What the profile turns off:
//   - person pods: no spare is kept and no pod is provisioned (sparesOn is
//     false, which also closes clusterPoolOn and placeOnCluster); no pod is
//     put to sleep, woken, rolled onto stable or moved along the channel;
//   - the routes of taskProfileOff: chat, terminal and attachment relays (both
//     halves), the ssh relay, the door's own node routes, the pods' sleep /
//     wake / channel admin routes — 404 with error "task_profile";
//   - the door's address records (RunEntryDNS) and the park census in the
//     node views.
//
// The ops link to a cluster stays: the task runner scales its own pods
// through it. So does the hub's own reading of the pool's quota
// (RunHubQuota, CCQUOTA_FLEET_HUB_QUOTA): this hub holds the pool's
// credentials, and the cluster's Codex pick reads what it files. Node routes a machine's agent uses for anything else stay too,
// so a machine (a service login, a status probe's schedule) can remain
// enrolled here while its people's conversations move.
//
// Unset ⇒ the full hub, byte for byte: taskProfileGate returns its argument
// and every check below reads false.

// ProfileTask is CCQUOTA_PROFILE=task.
const ProfileTask = "task"

// ProfileFromEnv reads CCQUOTA_PROFILE: "" (the full hub) or "task".
func ProfileFromEnv(getenv func(string) string) (string, error) {
	switch v := strings.ToLower(strings.TrimSpace(getenv("CCQUOTA_PROFILE"))); v {
	case "", "full":
		return "", nil
	case ProfileTask:
		return ProfileTask, nil
	default:
		return "", fmt.Errorf("CCQUOTA_PROFILE=%q: only \"task\" (or unset for the full hub)", v)
	}
}

// taskProfile says whether this hub runs the task profile.
func (s *Server) taskProfile() bool { return s != nil && s.Profile == ProfileTask }

// taskProfileOffExact are the routes the task profile does not serve, each
// the exact pattern server.go mounts (hub_profile_test.go holds them to it).
var taskProfileOffExact = []string{
	// web chat and its timing page
	ChatTimingStatsPath,
	control.ChatRelayDataPath, control.ChatAttachmentDataPath,
	// the terminal attach and a writing area's attach
	TermHealthPath, AttachmentPath,
	control.TermDataPath, control.AttachmentDataPath,
	// the ssh relay (a person's and a machine's peer relay) and its audit
	control.SSHRelayPath, control.SSHRelayDataPath, "/v1/node/peer-relay", "/v1/fleet/ssh-relays",
	// the door's own node routes
	control.DoorHomePath, control.DoorSessionPath, control.EntryRoutesNodePath,
	// person pods: sleep / wake and the release channel
	UserPodsWakePath, UserPodsSleepPath, PodChannelPath,
}

// taskProfileOffPrefix are the subtrees the task profile does not serve.
var taskProfileOffPrefix = []string{
	ChatPathPrefix, // /v1/chat/
	"/v1/term/",    // connect, home, client, client/actions
}

// taskProfileOff says whether path is a conversation route the task profile
// turns off. /v1/node/attachment/<id> (a start's attachments) is not:
// only the exact data path is.
func taskProfileOff(path string) bool {
	for _, p := range taskProfileOffExact {
		if path == p {
			return true
		}
	}
	for _, p := range taskProfileOffPrefix {
		if strings.HasPrefix(path, p) {
			return true
		}
	}
	return false
}

// taskProfileGate answers a conversation route 404 under the task profile.
// Off, it is not in the chain at all.
func (s *Server) taskProfileGate(next http.Handler) http.Handler {
	if !s.taskProfile() {
		return next
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if taskProfileOff(r.URL.Path) {
			writeJSON(w, http.StatusNotFound, map[string]any{
				"error":   "task_profile",
				"message": "this hub runs tasks only; conversations are on your internal hub",
			})
			return
		}
		next.ServeHTTP(w, r)
	})
}
