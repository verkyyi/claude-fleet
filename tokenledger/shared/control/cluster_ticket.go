package control

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"time"
)

// The cluster provisioner's signed ticket (claude-fleet#3558, EPIC #3500 C16).
//
// In a cluster ONE service may write to Kubernetes: fleet-provisioner, which
// never talks to the hub — fleet-ops (read-only) hands it what the hub sent.
// It runs an op only on a ticket the hub signed with its account-op key (the
// admin seat's key, C15 — one key for every account op, here and on a
// machine) under its own domain, so an account ticket can never stand in for
// a cluster one or the other way round. The fields are typed per op: a person's
// pod by its u-<nonce> name, limits and its one login + UID, a Job by the pod it serves and one
// commit — never a manifest; the provisioner renders the fixed template and
// the cluster's admission policy holds it to that template. Single-use (the
// nonce is spent in the provisioner's book), short-lived. The verifier that
// acts is bin/fleet_cluster_ticket.py; this is its Go twin, and the test pins
// one ticket both make byte for byte.

// The provisioner's ops. create-job carries the Job's kind and its one command
// line (claude-fleet#3552, C7). create-user-pod carries the pod's one-time machine
// join code (the provisioner writes it into the Secret u-<nonce>-join), and
// bind-user-pod the label-safe principal a claimed spare pod is labelled with
// (claude-fleet#3553, EPIC #3500 C8).
const (
	ClusterCreateUserPod  = "create-user-pod"
	ClusterDestroyUserPod = "destroy-user-pod"
	ClusterSetLimits      = "set-limits"
	ClusterCreateJob      = "create-job"
	ClusterBindUserPod    = "bind-user-pod"
	// roll-user-pod moves a person's pod onto the provisioner template's
	// user_pod.image (claude-fleet#4174): the ticket names only the pod — the
	// image is the cluster's, never the hub's word.
	ClusterRollUserPod = "roll-user-pod"
	// sleep-user-pod / wake-user-pod scale a person's pod's Deployment to 0 /
	// 1 (claude-fleet#5794): the ticket names only the pod — its disk, Service
	// and join Secret stay, and a wake is a Recreate whose sessions come back
	// through restore.
	ClusterSleepUserPod = "sleep-user-pod"
	ClusterWakeUserPod  = "wake-user-pod"
	// sleep-task-runner / wake-task-runner scale the shared task runner's
	// Deployment (tokenman-runner, docs/dev/TASK-RUNNER.md) to 0 / 1: the op
	// alone names it — the ticket carries nothing but the common fields.
	ClusterSleepTaskRunner = "sleep-task-runner"
	ClusterWakeTaskRunner  = "wake-task-runner"
	// A service run's throwaway environment (claude-fleet#4005): create-svc-run
	// carries the run, its attempt, its principal's name, its deadline and the
	// Job's one-time key to the hub (written into its Secret); delete-svc-run
	// takes the Job (and that Secret) away.
	ClusterCreateSvcRun = "create-svc-run"
	ClusterDeleteSvcRun = "delete-svc-run"
)

// PodLoginUID is the number a fresh person's pod runs its one login as
// (claude-fleet#3757): a pod holds one login, so the number need not be unique
// across the cluster; a person moved with their old disk keeps their own.
const PodLoginUID = 10002

// ClusterTicketTTL: an op is run within seconds of its send; a re-ask signs a
// fresh ticket under a fresh nonce.
const ClusterTicketTTL = 5 * time.Minute

const (
	clusterTicketPrefix = "c1."
	clusterTicketDomain = "fleet-cluster-ticket-v1\x00"
)

// ClusterTicket is what the hub signs for one provisioner op. The field order
// is the encoding (bin/fleet_cluster_ticket.py ORDER). Login and UID are the
// one login a person's pod is built for (create-user-pod, claude-fleet#3757):
// its passwd line is written when the pod is made and its node runs as that
// UID, never root.
type ClusterTicket struct {
	Op        string `json:"op"`
	Cluster   string `json:"cluster"`
	Pod       string `json:"pod,omitempty"`
	Limits    string `json:"limits,omitempty"`
	Login     string `json:"login,omitempty"`
	UID       int    `json:"uid,omitempty"`
	Repo      string `json:"repo,omitempty"`
	Ref       string `json:"ref,omitempty"`
	Kind      string `json:"kind,omitempty"`
	Cmd       string `json:"cmd,omitempty"`
	Join      string `json:"join,omitempty"`
	Principal string `json:"principal,omitempty"`
	Run       string `json:"run,omitempty"`
	Attempt   int    `json:"attempt,omitempty"`
	Svc       string `json:"svc,omitempty"`
	Deadline  int    `json:"deadline,omitempty"`
	Token     string `json:"token,omitempty"`
	Nonce     string `json:"nonce"`
	Exp       int64  `json:"exp"`
}

// clusterTicketWithLimits is ClusterTicket for the ops whose shape has a
// limits field (create-user-pod, set-limits): it is written even when empty —
// a spare pod has no owner and so no ceiling, and the provisioner refuses a
// ticket whose fields are not exactly its op's (task PNWW).
type clusterTicketWithLimits struct {
	Op        string `json:"op"`
	Cluster   string `json:"cluster"`
	Pod       string `json:"pod,omitempty"`
	Limits    string `json:"limits"`
	Login     string `json:"login,omitempty"`
	UID       int    `json:"uid,omitempty"`
	Repo      string `json:"repo,omitempty"`
	Ref       string `json:"ref,omitempty"`
	Kind      string `json:"kind,omitempty"`
	Cmd       string `json:"cmd,omitempty"`
	Join      string `json:"join,omitempty"`
	Principal string `json:"principal,omitempty"`
	Run       string `json:"run,omitempty"`
	Attempt   int    `json:"attempt,omitempty"`
	Svc       string `json:"svc,omitempty"`
	Deadline  int    `json:"deadline,omitempty"`
	Token     string `json:"token,omitempty"`
	Nonce     string `json:"nonce"`
	Exp       int64  `json:"exp"`
}

// SignClusterTicket is `c1.<payload>.<sig>`, both base64url (no padding).
func SignClusterTicket(key ed25519.PrivateKey, t ClusterTicket) (string, error) {
	if len(key) != ed25519.PrivateKeySize {
		return "", errors.New("no account key")
	}
	switch t.Op {
	case ClusterCreateUserPod, ClusterDestroyUserPod, ClusterSetLimits, ClusterCreateJob, ClusterBindUserPod, ClusterRollUserPod,
		ClusterSleepUserPod, ClusterWakeUserPod, ClusterSleepTaskRunner, ClusterWakeTaskRunner, ClusterCreateSvcRun, ClusterDeleteSvcRun:
	default:
		return "", errors.New("not a provisioner op: " + t.Op)
	}
	var payload []byte
	var err error
	if t.Op == ClusterCreateUserPod || t.Op == ClusterSetLimits {
		payload, err = json.Marshal(clusterTicketWithLimits(t))
	} else {
		payload, err = json.Marshal(t)
	}
	if err != nil {
		return "", err
	}
	sig := ed25519.Sign(key, append([]byte(clusterTicketDomain), payload...))
	enc := base64.RawURLEncoding
	return clusterTicketPrefix + enc.EncodeToString(payload) + "." + enc.EncodeToString(sig), nil
}

// VerifyClusterTicket checks a ticket's signature and expiry and returns it;
// the provisioner still matches the cluster, the op's exact field set and
// spends the nonce.
func VerifyClusterTicket(pub ed25519.PublicKey, s string, now time.Time) (ClusterTicket, error) {
	var t ClusterTicket
	rest, ok := strings.CutPrefix(s, clusterTicketPrefix)
	if !ok {
		return t, errors.New("not a c1 cluster ticket")
	}
	p64, s64, ok := strings.Cut(rest, ".")
	if !ok {
		return t, errors.New("malformed cluster ticket")
	}
	enc := base64.RawURLEncoding
	payload, err1 := enc.DecodeString(p64)
	sig, err2 := enc.DecodeString(s64)
	if err1 != nil || err2 != nil || len(pub) != ed25519.PublicKeySize {
		return t, errors.New("malformed cluster ticket")
	}
	if !ed25519.Verify(pub, append([]byte(clusterTicketDomain), payload...), sig) {
		return t, errors.New("cluster ticket: bad signature")
	}
	if err := json.Unmarshal(payload, &t); err != nil {
		return t, errors.New("malformed cluster ticket")
	}
	if t.Nonce == "" || t.Op == "" || t.Cluster == "" {
		return t, errors.New("cluster ticket: missing field")
	}
	if now.Unix() >= t.Exp {
		return t, errors.New("cluster ticket: expired")
	}
	return t, nil
}
