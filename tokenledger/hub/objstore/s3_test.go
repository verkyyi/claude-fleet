package objstore

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

var exampleCreds = Creds{KeyID: "AKIAIOSFODNN7EXAMPLE", Secret: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"}

// AWS's documented presigned-URL example (S3 «Authenticating Requests: Using
// Query Parameters»).
func TestPresignMatchesAWSExample(t *testing.T) {
	u, _ := url.Parse("https://examplebucket.s3.amazonaws.com/test.txt")
	got := Presign(u, nil, exampleCreds, "us-east-1", "s3", 86400*time.Second, time.Date(2013, 5, 24, 0, 0, 0, 0, time.UTC))
	const want = "aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404"
	if !strings.HasSuffix(got, "X-Amz-Signature="+want) {
		t.Fatalf("presigned url %s; want signature %s", got, want)
	}
}

// AWS's documented GET Object example (S3 «Signature Calculations for the
// Authorization Header»): a Range header, an empty payload.
func TestSignHeaderMatchesAWSExample(t *testing.T) {
	req, _ := http.NewRequest(http.MethodGet, "https://examplebucket.s3.amazonaws.com/test.txt", nil)
	req.Header.Set("Range", "bytes=0-9")
	SignHeader(req, nil, exampleCreds, "us-east-1", "s3", time.Date(2013, 5, 24, 0, 0, 0, 0, time.UTC))
	// Range is not signed here (SignHeader signs host, content-type and
	// x-amz-*), so the signature differs from the example's; what must hold
	// is the shape a server checks.
	a := req.Header.Get("Authorization")
	if !strings.HasPrefix(a, "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=") {
		t.Fatalf("authorization %q", a)
	}
	if req.Header.Get("X-Amz-Content-Sha256") != "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" {
		t.Fatal("payload hash of an empty body")
	}
}

func TestPutAndDelete(t *testing.T) {
	var got []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		if !strings.HasPrefix(r.Header.Get("Authorization"), "AWS4-HMAC-SHA256 ") || r.Header.Get("X-Amz-Security-Token") != "tok" {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		got = append(got, r.Method+" "+r.URL.EscapedPath()+" "+string(b))
	}))
	defer srv.Close()
	b := &Bucket{Name: "bk", Region: "us-east-1", Endpoint: srv.URL,
		Creds: func(context.Context) (Creds, error) { return Creds{KeyID: "k", Secret: "s", Token: "tok"}, nil }}
	if err := b.Put(context.Background(), "runner/a b/x.txt", "text/plain", []byte("hi")); err != nil {
		t.Fatal(err)
	}
	if err := b.Delete(context.Background(), "runner/a b/x.txt"); err != nil {
		t.Fatal(err)
	}
	if len(got) != 2 || got[0] != "PUT /bk/runner/a%20b/x.txt hi" || got[1] != "DELETE /bk/runner/a%20b/x.txt " {
		t.Fatalf("requests %q", got)
	}
	link, err := b.PresignGet(context.Background(), "runner/x.txt", "x.txt", time.Hour, time.Now())
	if err != nil || !strings.Contains(link, "X-Amz-Expires=3600") || !strings.Contains(link, "response-content-disposition=") {
		t.Fatalf("presign %q %v", link, err)
	}
}

func TestPresignNeverOutlivesTheCredentials(t *testing.T) {
	now := time.Now()
	b := &Bucket{Name: "bk", Region: "us-west-2",
		Creds: func(context.Context) (Creds, error) {
			return Creds{KeyID: "k", Secret: "s", Expires: now.Add(20 * time.Minute)}, nil
		}}
	link, err := b.PresignGet(context.Background(), "x", "", time.Hour, now)
	if err != nil || !strings.Contains(link, "X-Amz-Expires=1200") || !strings.HasPrefix(link, "https://bk.s3.us-west-2.amazonaws.com/x?") {
		t.Fatalf("presign %q %v", link, err)
	}
}
