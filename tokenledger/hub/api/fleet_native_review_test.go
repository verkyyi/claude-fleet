package api

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
	"github.com/verkyyi/claude-fleet/tokenledger/shared/sshca"
	"golang.org/x/crypto/ssh"
)

func exerciseSignedNativeReview(t *testing.T, h *harness, i nativeIntent, node, tree string) {
	t.Helper()
	k := newCertKit(t)
	h.srv.SSHCA = sshca.New(k.ca)
	now := time.Now()
	cert := k.cert(t, "person:gh:1005", []string{"frank"}, now.Add(-time.Minute), now.Add(time.Hour))
	args := map[string]string{"task": i.Task, "run": i.Run, "id": i.ID, "native": i.Native, "node": "mac-d", "login": "frank",
		"provider": "claude", "workspace": tree, "action": "approve", "idempotency_key": i.Run}
	signed := func() WriteRequest {
		raw, _ := json.Marshal(args)
		sum := sha256.Sum256(raw)
		msg := control.WriteSigMessage(now.Unix(), nativeReviewTool, hex.EncodeToString(sum[:]))
		return WriteRequest{Tool: nativeReviewTool, ArgsJSON: string(raw), TS: now.Unix(), Cert: string(ssh.MarshalAuthorizedKey(cert)),
			Sig: sshsig(t, k.user, control.WriteSigNamespace, []byte(msg))}
	}
	check := func(req WriteRequest, token, worker string, code int) {
		t.Helper()
		st, out := continueWriteCall(t, h, req, token, worker)
		if st != code {
			t.Fatalf("signed review got %d want %d %v", st, code, out)
		}
		if st == 200 && (out["task"] != i.Task || out["operation_id"] != i.Run || out["state"] != "approved" || out["status"] != "succeeded" || len(out) != 5) {
			t.Fatalf("unexpected review result %v", out)
		}
	}
	req := signed()
	check(req, node, "", 403)
	check(req, viewerToken, "", 403)
	check(req, "", "worker", 403)
	if _, err := h.srv.Store.AdoptPrincipal(pBob, "bob", "Bob", now); err != nil {
		t.Fatal(err)
	}
	original := cert
	cert = k.cert(t, "person:"+pBob, []string{"bob"}, now.Add(-time.Minute), now.Add(time.Hour))
	check(signed(), "", "", 404)
	cert = original
	check(WriteRequest{Tool: nativeReviewTool, ArgsJSON: req.ArgsJSON}, "", "", 403)
	tampered := req
	tampered.ArgsJSON += " "
	check(tampered, "", "", 401)
	scopes := h.srv.FleetPersonScopes
	h.srv.FleetPersonScopes = []string{"worker:stop"}
	check(req, "", "", 403)
	h.srv.FleetPersonScopes = scopes
	for key, want := range map[string]int{"node": 409, "login": 409, "provider": 404, "task": 404, "workspace": 404, "action": 400, "idempotency_key": 400, "extra": 400} {
		old := args[key]
		args[key] = "other"
		check(signed(), "", "", want)
		if old != "" {
			args[key] = old
		} else {
			delete(args, key)
		}
	}
	if found, err := h.srv.Store.HubAuditTargetHas("fleet.native_signed_review", i.Task); err != nil || found {
		t.Fatal("unexpected review before the owner decision")
	}
	check(req, "", "", 200)
	check(req, "", "", 409)
	if found, err := h.srv.Store.HubAuditTargetHas("fleet.native_signed_review", i.Task); err != nil || !found {
		t.Fatal("missing signed review audit")
	}
}
