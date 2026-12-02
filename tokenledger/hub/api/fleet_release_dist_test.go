package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"mime/multipart"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/release"
)

// A release's ccquota-<os>-<arch> from the train (BREAK-IT
// release-ccquota-from-train): the train builds them from the commit's node
// source and uploads them with the publish; the hub holds each binary to that
// source and builds the release from that set alone — so a node-only change
// needs no hub redeploy. No upload is the image's dist, as before.

// publishDist POSTs one stable with dist parts (name → bytes) and any fields.
func (p *publishRig) publishDist(tok, sha, prev string, dist map[string][]byte, extra map[string]string) (int, string) {
	p.t().Helper()
	var body bytes.Buffer
	mw := multipart.NewWriter(&body)
	_ = mw.WriteField("sha", sha)
	_ = mw.WriteField("prev", prev)
	for k, v := range extra {
		_ = mw.WriteField(k, v)
	}
	fw, _ := mw.CreateFormFile("commits", "commits")
	_, _ = fw.Write(p.repo.commits(prev, sha))
	fw, _ = mw.CreateFormFile("tree", "tree.tar.gz")
	_, _ = fw.Write(p.repo.archive(sha))
	for n, b := range dist {
		fw, _ = mw.CreateFormFile("dist", n)
		_, _ = fw.Write(b)
	}
	_ = mw.Close()
	req, _ := http.NewRequest(http.MethodPost, p.h.http.URL+release.Path+"publish", &body)
	req.Header.Set("Content-Type", mw.FormDataContentType())
	req.Header.Set("Authorization", "Bearer "+tok)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		p.t().Fatal(err)
	}
	defer resp.Body.Close()
	var b bytes.Buffer
	_, _ = b.ReadFrom(resp.Body)
	return resp.StatusCode, b.String()
}

// fakeCCQuota is a "binary" stamped with src, as -X main.SrcDigest leaves it.
func fakeCCQuota(plat, src string) []byte {
	return []byte("\x7fELF ccquota " + plat + " version prod-1234567 src " + src + " \x00 end")
}

func sum256(b []byte) string {
	s := sha256.Sum256(b)
	return hex.EncodeToString(s[:])
}

// ccquotaOf: the manifest's ccquota-* name → sha256.
func ccquotaOf(m *release.Manifest) map[string]string {
	out := map[string]string{}
	for _, a := range m.Artifacts {
		if strings.HasPrefix(a.Name, "ccquota-") {
			out[a.Name] = a.SHA256
		}
	}
	return out
}

func TestPublishTakesTheTrainsCCQuota(t *testing.T) {
	p := newPublishRig(t)
	tok := p.oidc.token(nil)
	a := p.repo.commit("A", map[string]string{"tokenledger/agent/x.go": "package agent\n"})
	srcA := release.SourceDigest(map[string][]byte{"tokenledger/agent/x.go": []byte("package agent\n")})
	if srcA == p.rs.DistSrc {
		t.Fatal("rig: the image's dist is already A's")
	}
	// no upload: the image's dist, held as before (compat-1v)
	if code, body := p.publish(tok, a, "", nil, nil); code != 422 || !strings.Contains(body, "ccquota:") {
		t.Fatalf("a node change over an old image, no upload: %d %s", code, body)
	}
	// an upload built from another source: 422 naming the binary
	other := map[string][]byte{"ccquota-darwin-arm64": fakeCCQuota("darwin-arm64", srcA), "ccquota-linux-amd64": fakeCCQuota("linux-amd64", p.rs.DistSrc)}
	if code, body := p.publishDist(tok, a, "", other, nil); code != 422 || !strings.Contains(body, "ccquota:") || !strings.Contains(body, "ccquota-linux-amd64") {
		t.Fatalf("an upload of another source: %d %s", code, body)
	}
	if code, body := p.publishDist(tok, a, "", map[string][]byte{"ccquota-windows-amd64": fakeCCQuota("w", srcA)}, nil); code != 400 {
		t.Fatalf("a dist part that is no ccquota-<os>-<arch>: %d %s", code, body)
	}
	if p.rs.stable().SHA != "" {
		t.Fatal("stable moved on a refused upload")
	}
	// the train's own build of A: taken, and only it
	dist := map[string][]byte{"ccquota-darwin-arm64": fakeCCQuota("darwin-arm64", srcA), "ccquota-linux-amd64": fakeCCQuota("linux-amd64", srcA)}
	if code, body := p.publishDist(tok, a, "", dist, nil); code != 200 {
		t.Fatalf("A with the train's ccquota: %d %s", code, body)
	}
	m := p.stable(t)
	got := ccquotaOf(m)
	if m.SHA != a || m.CCQuotaSrc != srcA || len(got) != 2 ||
		got["ccquota-darwin-arm64"] != sum256(dist["ccquota-darwin-arm64"]) || got["ccquota-linux-amd64"] != sum256(dist["ccquota-linux-amd64"]) {
		t.Fatalf("stable %s ccquota_src %q ccquota %v", m.SHA, m.CCQuotaSrc, got)
	}
	// a set without one platform the image has: never filled from the image
	b := p.repo.commit("B", map[string]string{"tokenledger/agent/x.go": "package agent\n\nconst B = 1\n"})
	srcB := release.SourceDigest(map[string][]byte{"tokenledger/agent/x.go": []byte("package agent\n\nconst B = 1\n")})
	one := map[string][]byte{"ccquota-darwin-arm64": fakeCCQuota("darwin-arm64", srcB)}
	if code, body := p.publishDist(tok, b, a, one, nil); code != 200 {
		t.Fatalf("B with one platform: %d %s", code, body)
	}
	if got := ccquotaOf(p.stable(t)); len(got) != 1 || got["ccquota-darwin-arm64"] != sum256(one["ccquota-darwin-arm64"]) {
		t.Fatalf("B's ccquota %v: the image's mixed in", got)
	}
	// the hub says it takes the train's build
	resp, body := getBody(t, p.h.http.URL+release.Path+"artifacts")
	var arts struct {
		DistUpload bool `json:"dist_upload"`
	}
	if resp.StatusCode != 200 || json.Unmarshal([]byte(body), &arts) != nil || !arts.DistUpload {
		t.Fatalf("/artifacts: %d %s", resp.StatusCode, body)
	}
	// nothing of the upload is left behind outside the release
	if left, _ := filepath.Glob(filepath.Join(os.TempDir(), "ccquota-dist-*")); len(left) > 0 {
		for _, d := range left {
			if fi, err := os.Stat(d); err == nil && fi.ModTime().After(m.Created) {
				t.Fatalf("an upload's scratch dir stayed: %s", d)
			}
		}
	}
}

func TestReleaseTrainSignedTakesTheTrainsCCQuota(t *testing.T) {
	p := newPublishRig(t)
	tok := p.oidc.token(nil)
	rootPub, root := newKey(t)
	trainPub, train := newKey(t)
	chain := []release.Doc{keyCert(t, p.key, rootPub, release.RoleRoot), keyCert(t, root, trainPub, release.RoleSign)}
	p.rs.Root, p.rs.Key = rootPub, nil
	node := "package agent\n\nconst T = 1\n"
	a := p.repo.commit("A", map[string]string{ReleaseKeysChain: jsonOf(t, chain), "tokenledger/agent/x.go": node})
	srcA := release.SourceDigest(map[string][]byte{"tokenledger/agent/x.go": []byte(node)})
	signer := map[string]string{"signer": release.FormatPublicKey(trainPub)}
	bad := map[string][]byte{"ccquota-darwin-arm64": fakeCCQuota("darwin-arm64", rigSrc)}
	if code, body := p.publishDist(tok, a, "", bad, signer); code != 422 || !strings.Contains(body, "ccquota-darwin-arm64") {
		t.Fatalf("a staged upload of another source: %d %s", code, body)
	}
	dist := map[string][]byte{"ccquota-darwin-arm64": fakeCCQuota("darwin-arm64", srcA), "ccquota-linux-amd64": fakeCCQuota("linux-amd64", srcA)}
	code, body := p.publishDist(tok, a, "", dist, signer)
	if code != http.StatusAccepted {
		t.Fatalf("stage A with the train's ccquota: %d %s", code, body)
	}
	mb := staged(t, body)
	var sm release.Manifest
	must(t, json.Unmarshal(mb, &sm))
	if got := ccquotaOf(&sm); sm.CCQuotaSrc != srcA || got["ccquota-darwin-arm64"] != sum256(dist["ccquota-darwin-arm64"]) || got["ccquota-linux-amd64"] != sum256(dist["ccquota-linux-amd64"]) {
		t.Fatalf("the staged manifest: src %q ccquota %v", sm.CCQuotaSrc, got)
	}
	if code, body := p.sign(tok, a, train, mb); code != 200 {
		t.Fatalf("sign A: %d %s", code, body)
	}
	got, err := (&release.Fetcher{Hub: p.h.http.URL, Key: rootPub}).Fetch(context.Background(), "stable", filepath.Join(t.TempDir(), "a"), true)
	if err != nil || got.SHA != a {
		t.Fatalf("a machine pinned to the root: %v %v", got, err)
	}
	if c := ccquotaOf(got); c["ccquota-linux-amd64"] != sum256(dist["ccquota-linux-amd64"]) {
		t.Fatalf("the signed release's ccquota %v", c)
	}
}

// /v1/node/dist/<platform> follows the stable release: a hub left on an older
// image (a node-only change) still hands a joining machine stable's ccquota.
func TestNodeDistFollowsStable(t *testing.T) {
	h := newFleetHarness(t)
	old := t.TempDir()
	must(t, os.WriteFile(filepath.Join(old, "ccquota-linux-amd64"), []byte("OLD image ccquota"), 0o755))
	h.srv.FleetDistDir = old
	_, out := joinWith(t, h, mintJoinCode(t, h, "").Code, "m6", "ivan")
	// no release store: the image's, byte for byte as before
	if resp, body := getWithToken(t, h, "/v1/node/dist/linux-amd64", out.Token); resp.StatusCode != 200 || string(body) != "OLD image ccquota" {
		t.Fatalf("no store: %d %q", resp.StatusCode, body)
	}
	r := newReleaseRig(t)
	must(t, r.rs.promote(context.Background(), shaA))
	h.srv.Releases = r.rs
	resp, body := getWithToken(t, h, "/v1/node/dist/linux-amd64", out.Token)
	if resp.StatusCode != 200 || string(body) != "\x7fBIN linux" || resp.Header.Get("X-Ccquota-Sha256") != sum256(body) {
		t.Fatalf("with a stable release: %d %q", resp.StatusCode, body)
	}
	// a platform only the release carries is served, and listed
	if resp, body := getWithToken(t, h, "/v1/node/dist/darwin-arm64", out.Token); resp.StatusCode != 200 || string(body) != "\x7fBIN darwin" {
		t.Fatalf("darwin-arm64 from the release: %d %q", resp.StatusCode, body)
	}
	if names := h.srv.distNames(); strings.Join(names, ",") != "darwin-arm64,linux-amd64" {
		t.Fatalf("distNames %v", names)
	}
	if resp, _ := getWithToken(t, h, "/v1/node/dist/linux-arm64", out.Token); resp.StatusCode != 404 {
		t.Fatalf("a platform nobody has: %d", resp.StatusCode)
	}
}
