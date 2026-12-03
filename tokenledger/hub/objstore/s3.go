// Package objstore is the hub's small S3 client: PUT an object, DELETE one,
// and presign a GET — SigV4 by hand, no SDK. Credentials come from the
// environment (AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY / AWS_SESSION_TOKEN)
// or else the instance's role through IMDSv2 (the box role), cached until five
// minutes before they expire.
package objstore

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

// Creds is one set of AWS credentials.
type Creds struct {
	KeyID, Secret, Token string
	Expires              time.Time // zero: never
}

// Bucket is one S3 bucket in one region.
type Bucket struct {
	Name, Region string
	// Endpoint overrides https://<bucket>.s3.<region>.amazonaws.com (tests,
	// S3-compatible stores): path-style <endpoint>/<bucket>/<key>.
	Endpoint string
	// Creds overrides the environment / IMDS chain (tests).
	Creds func(ctx context.Context) (Creds, error)
	HTTP  *http.Client

	mu     sync.Mutex
	cached Creds
}

// New is a bucket in region with the default credential chain.
func New(name, region string) *Bucket {
	return &Bucket{Name: name, Region: region, HTTP: &http.Client{Timeout: 60 * time.Second}}
}

func (b *Bucket) client() *http.Client {
	if b.HTTP != nil {
		return b.HTTP
	}
	return http.DefaultClient
}

// objectURL is the object's address, and its host as signed.
func (b *Bucket) objectURL(key string) (*url.URL, error) {
	if b.Endpoint != "" {
		u, err := url.Parse(strings.TrimRight(b.Endpoint, "/") + "/" + b.Name + "/" + uriEscape(key, false))
		return u, err
	}
	host := b.Name + ".s3." + b.Region + ".amazonaws.com"
	if b.Region == "us-east-1" {
		host = b.Name + ".s3.amazonaws.com"
	}
	return url.Parse("https://" + host + "/" + uriEscape(key, false))
}

func (b *Bucket) creds(ctx context.Context) (Creds, error) {
	if b.Creds != nil {
		return b.Creds(ctx)
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.cached.KeyID != "" && (b.cached.Expires.IsZero() || time.Until(b.cached.Expires) > 5*time.Minute) {
		return b.cached, nil
	}
	if id, sec := os.Getenv("AWS_ACCESS_KEY_ID"), os.Getenv("AWS_SECRET_ACCESS_KEY"); id != "" && sec != "" {
		b.cached = Creds{KeyID: id, Secret: sec, Token: os.Getenv("AWS_SESSION_TOKEN")}
		return b.cached, nil
	}
	c, err := imdsCreds(ctx, b.client())
	if err != nil {
		return Creds{}, err
	}
	b.cached = c
	return c, nil
}

const imdsBase = "http://169.254.169.254"

// imdsCreds reads the instance role's credentials through IMDSv2.
func imdsCreds(ctx context.Context, hc *http.Client) (Creds, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodPut, imdsBase+"/latest/api/token", nil)
	req.Header.Set("X-aws-ec2-metadata-token-ttl-seconds", "300")
	tok, err := imdsDo(hc, req)
	if err != nil {
		return Creds{}, fmt.Errorf("instance metadata token: %w", err)
	}
	get := func(path string) (string, error) {
		r, _ := http.NewRequestWithContext(ctx, http.MethodGet, imdsBase+path, nil)
		r.Header.Set("X-aws-ec2-metadata-token", tok)
		return imdsDo(hc, r)
	}
	role, err := get("/latest/meta-data/iam/security-credentials/")
	if err != nil {
		return Creds{}, fmt.Errorf("instance role: %w", err)
	}
	role = strings.TrimSpace(strings.SplitN(role, "\n", 2)[0])
	raw, err := get("/latest/meta-data/iam/security-credentials/" + role)
	if err != nil {
		return Creds{}, fmt.Errorf("instance role credentials: %w", err)
	}
	var v struct {
		AccessKeyID     string `json:"AccessKeyId"`
		SecretAccessKey string `json:"SecretAccessKey"`
		Token           string `json:"Token"`
		Expiration      time.Time
	}
	if err := json.Unmarshal([]byte(raw), &v); err != nil || v.AccessKeyID == "" {
		return Creds{}, errors.New("instance role credentials: unreadable")
	}
	return Creds{KeyID: v.AccessKeyID, Secret: v.SecretAccessKey, Token: v.Token, Expires: v.Expiration}, nil
}

func imdsDo(hc *http.Client, req *http.Request) (string, error) {
	resp, err := hc.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("%s", resp.Status)
	}
	return string(b), nil
}

// Put stores body at key.
func (b *Bucket) Put(ctx context.Context, key, contentType string, body []byte) error {
	return b.do(ctx, http.MethodPut, key, contentType, body)
}

// Delete removes key (absent is fine).
func (b *Bucket) Delete(ctx context.Context, key string) error {
	return b.do(ctx, http.MethodDelete, key, "", nil)
}

func (b *Bucket) do(ctx context.Context, method, key, contentType string, body []byte) error {
	c, err := b.creds(ctx)
	if err != nil {
		return err
	}
	u, err := b.objectURL(key)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, method, u.String(), bytes.NewReader(body))
	if err != nil {
		return err
	}
	if contentType != "" {
		req.Header.Set("Content-Type", contentType)
	}
	req.ContentLength = int64(len(body))
	SignHeader(req, body, c, b.Region, "s3", time.Now())
	resp, err := b.client().Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	msg, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
	if resp.StatusCode/100 != 2 {
		return fmt.Errorf("s3 %s: %s %s", method, resp.Status, strings.TrimSpace(string(msg)))
	}
	return nil
}

// PresignGet is a GET url for key valid for ttl (≤ 7 days); filename, when
// set, makes a browser save it under that name.
func (b *Bucket) PresignGet(ctx context.Context, key, filename string, ttl time.Duration, now time.Time) (string, error) {
	c, err := b.creds(ctx)
	if err != nil {
		return "", err
	}
	// a role's credentials end before the link would: the link lives no longer
	if !c.Expires.IsZero() && now.Add(ttl).After(c.Expires) {
		ttl = c.Expires.Sub(now)
	}
	u, err := b.objectURL(key)
	if err != nil {
		return "", err
	}
	q := url.Values{}
	if filename != "" {
		q.Set("response-content-disposition", `attachment; filename="`+strings.ReplaceAll(filename, `"`, "")+`"`)
	}
	return Presign(u, q, c, b.Region, "s3", ttl, now), nil
}

// --- SigV4 ------------------------------------------------------------------

func uriEscape(s string, encodeSlash bool) string {
	var out strings.Builder
	for _, c := range []byte(s) {
		switch {
		case 'A' <= c && c <= 'Z', 'a' <= c && c <= 'z', '0' <= c && c <= '9', c == '-', c == '_', c == '.', c == '~':
			out.WriteByte(c)
		case c == '/' && !encodeSlash:
			out.WriteByte(c)
		default:
			fmt.Fprintf(&out, "%%%02X", c)
		}
	}
	return out.String()
}

func hmacSHA(key []byte, s string) []byte {
	m := hmac.New(sha256.New, key)
	m.Write([]byte(s))
	return m.Sum(nil)
}

func sha256Hex(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

func canonicalQuery(q url.Values) string {
	keys := make([]string, 0, len(q))
	for k := range q {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	var parts []string
	for _, k := range keys {
		vs := append([]string(nil), q[k]...)
		sort.Strings(vs)
		for _, v := range vs {
			parts = append(parts, uriEscape(k, true)+"="+uriEscape(v, true))
		}
	}
	return strings.Join(parts, "&")
}

func signature(c Creds, region, service, amzDate, canonical string) (scope, sig string) {
	day := amzDate[:8]
	scope = day + "/" + region + "/" + service + "/aws4_request"
	sts := "AWS4-HMAC-SHA256\n" + amzDate + "\n" + scope + "\n" + sha256Hex([]byte(canonical))
	k := hmacSHA([]byte("AWS4"+c.Secret), day)
	k = hmacSHA(k, region)
	k = hmacSHA(k, service)
	k = hmacSHA(k, "aws4_request")
	return scope, hex.EncodeToString(hmacSHA(k, sts))
}

// SignHeader signs req (its body is payload) with an Authorization header.
func SignHeader(req *http.Request, payload []byte, c Creds, region, service string, now time.Time) {
	amzDate := now.UTC().Format("20060102T150405Z")
	ph := sha256Hex(payload)
	req.Header.Set("X-Amz-Date", amzDate)
	req.Header.Set("X-Amz-Content-Sha256", ph)
	if c.Token != "" {
		req.Header.Set("X-Amz-Security-Token", c.Token)
	}
	names := []string{"host"}
	for k := range req.Header {
		lk := strings.ToLower(k)
		if lk == "content-type" || strings.HasPrefix(lk, "x-amz-") {
			names = append(names, lk)
		}
	}
	sort.Strings(names)
	var ch strings.Builder
	for _, n := range names {
		v := req.URL.Host
		if n != "host" {
			v = strings.TrimSpace(req.Header.Get(n))
		}
		ch.WriteString(n + ":" + v + "\n")
	}
	signed := strings.Join(names, ";")
	canonical := req.Method + "\n" + req.URL.EscapedPath() + "\n" + canonicalQuery(req.URL.Query()) + "\n" + ch.String() + "\n" + signed + "\n" + ph
	scope, sig := signature(c, region, service, amzDate, canonical)
	req.Header.Set("Authorization", "AWS4-HMAC-SHA256 Credential="+c.KeyID+"/"+scope+", SignedHeaders="+signed+", Signature="+sig)
}

// Presign is u (a GET) signed in its query for ttl, extra query parameters
// included.
func Presign(u *url.URL, extra url.Values, c Creds, region, service string, ttl time.Duration, now time.Time) string {
	amzDate := now.UTC().Format("20060102T150405Z")
	q := url.Values{}
	for k, v := range extra {
		q[k] = v
	}
	q.Set("X-Amz-Algorithm", "AWS4-HMAC-SHA256")
	q.Set("X-Amz-Credential", c.KeyID+"/"+amzDate[:8]+"/"+region+"/"+service+"/aws4_request")
	q.Set("X-Amz-Date", amzDate)
	q.Set("X-Amz-Expires", fmt.Sprint(int(ttl.Seconds())))
	q.Set("X-Amz-SignedHeaders", "host")
	if c.Token != "" {
		q.Set("X-Amz-Security-Token", c.Token)
	}
	canonical := "GET\n" + u.EscapedPath() + "\n" + canonicalQuery(q) + "\nhost:" + u.Host + "\n\nhost\nUNSIGNED-PAYLOAD"
	_, sig := signature(c, region, service, amzDate, canonical)
	out := *u
	out.RawQuery = canonicalQuery(q) + "&X-Amz-Signature=" + sig
	return out.String()
}
