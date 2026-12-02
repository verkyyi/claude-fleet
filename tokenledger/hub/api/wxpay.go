package api

import (
	"bytes"
	"context"
	"crypto"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// WeChat Pay API v3, Native (a QR code the buyer scans) — the Tokenman 收银
// (plan in ~/Documents/tokenman-gtm-plan). Ported from 活页's
// core/space/src/pay/wxpay.ts: the same merchant, its own order prefix (TM),
// its own notify URL. Every request is signed with the merchant's API key
// (RSA-SHA256); every answer and every notification is checked against the one
// pinned WeChat Pay public key; a notification's resource is opened with the
// APIv3 key (AEAD_AES_256_GCM).

const wxPayBase = "https://api.mch.weixin.qq.com"

// WxPay is the merchant; nil = no 收银.
type WxPay struct {
	MchID, AppID, SerialNo string
	Key                    *rsa.PrivateKey
	APIv3Key               []byte // 32 bytes
	PlatformKeyID          string
	PlatformKey            *rsa.PublicKey
	NotifyURL              string
	// Probe: only these people may buy, each order at 1 fen (acceptance).
	Probe       bool
	ProbePeople map[string]bool

	base   string       // wxPayBase; a test's server
	client *http.Client // nil = 8 s timeout
	now    func() time.Time
}

// WxPayConfig is the merchant as the environment gives it.
type WxPayConfig struct {
	Mode, MchID, AppID, SerialNo, KeyPEM, APIv3Key, PlatformKeyPEM, PlatformKeyID, NotifyURL, ProbePeople string
}

// NewWxPay builds the merchant; Mode "" / "off" = nil, no error. A PEM may
// carry literal \n (one env line).
func NewWxPay(c WxPayConfig) (*WxPay, error) {
	mode := strings.ToLower(strings.TrimSpace(c.Mode))
	if mode == "" || mode == "off" {
		return nil, nil
	}
	if mode != "on" && mode != "probe" {
		return nil, fmt.Errorf("wxpay: mode %q: want on, probe or off", c.Mode)
	}
	var missing []string
	for k, v := range map[string]string{"mchid": c.MchID, "appid": c.AppID, "serial_no": c.SerialNo, "key_pem": c.KeyPEM,
		"apiv3_key": c.APIv3Key, "platform_key_pem": c.PlatformKeyPEM, "platform_key_id": c.PlatformKeyID, "notify_url": c.NotifyURL} {
		if strings.TrimSpace(v) == "" {
			missing = append(missing, k)
		}
	}
	if len(missing) > 0 {
		return nil, fmt.Errorf("wxpay: missing %s", strings.Join(missing, ", "))
	}
	key, err := parseRSAPrivate(unescapePEM(c.KeyPEM))
	if err != nil {
		return nil, fmt.Errorf("wxpay: merchant key: %w", err)
	}
	pub, err := parseRSAPublic(unescapePEM(c.PlatformKeyPEM))
	if err != nil {
		return nil, fmt.Errorf("wxpay: platform key: %w", err)
	}
	if pub.N.BitLen() < 2048 {
		return nil, errors.New("wxpay: platform key under 2048 bits")
	}
	if len(c.APIv3Key) != 32 {
		return nil, errors.New("wxpay: the APIv3 key is 32 bytes")
	}
	if u, err := url.Parse(c.NotifyURL); err != nil || u.Scheme != "https" {
		return nil, errors.New("wxpay: notify_url must be https")
	}
	p := &WxPay{MchID: strings.TrimSpace(c.MchID), AppID: strings.TrimSpace(c.AppID), SerialNo: strings.TrimSpace(c.SerialNo),
		Key: key, APIv3Key: []byte(c.APIv3Key), PlatformKeyID: strings.TrimSpace(c.PlatformKeyID), PlatformKey: pub,
		NotifyURL: strings.TrimSpace(c.NotifyURL), Probe: mode == "probe", ProbePeople: map[string]bool{}}
	for _, pid := range strings.FieldsFunc(c.ProbePeople, func(r rune) bool { return r == ',' || r == ' ' }) {
		p.ProbePeople[pid] = true
	}
	return p, nil
}

func unescapePEM(v string) string { return strings.ReplaceAll(strings.TrimSpace(v), `\n`, "\n") }

func parseRSAPrivate(p string) (*rsa.PrivateKey, error) {
	b, _ := pem.Decode([]byte(p))
	if b == nil {
		return nil, errors.New("not PEM")
	}
	if k, err := x509.ParsePKCS8PrivateKey(b.Bytes); err == nil {
		if rk, ok := k.(*rsa.PrivateKey); ok {
			return rk, nil
		}
		return nil, errors.New("not an RSA key")
	}
	return x509.ParsePKCS1PrivateKey(b.Bytes)
}

// parseRSAPublic reads a WeChat Pay public key, or a platform certificate.
func parseRSAPublic(p string) (*rsa.PublicKey, error) {
	b, _ := pem.Decode([]byte(p))
	if b == nil {
		return nil, errors.New("not PEM")
	}
	var k any
	var err error
	if b.Type == "CERTIFICATE" {
		var c *x509.Certificate
		if c, err = x509.ParseCertificate(b.Bytes); err == nil {
			k = c.PublicKey
		}
	} else if k, err = x509.ParsePKIXPublicKey(b.Bytes); err != nil {
		k, err = x509.ParsePKCS1PublicKey(b.Bytes)
	}
	if err != nil {
		return nil, err
	}
	rk, ok := k.(*rsa.PublicKey)
	if !ok {
		return nil, errors.New("not an RSA key")
	}
	return rk, nil
}

func (p *WxPay) clock() time.Time {
	if p.now != nil {
		return p.now()
	}
	return time.Now()
}

// authorization signs one request (method, path with query, body).
func (p *WxPay) authorization(method, path string, body []byte) (string, error) {
	nb := make([]byte, 16)
	if _, err := rand.Read(nb); err != nil {
		return "", err
	}
	nonce, ts := hex.EncodeToString(nb), strconv.FormatInt(p.clock().Unix(), 10)
	h := sha256.Sum256([]byte(method + "\n" + path + "\n" + ts + "\n" + nonce + "\n" + string(body) + "\n"))
	sig, err := rsa.SignPKCS1v15(rand.Reader, p.Key, crypto.SHA256, h[:])
	if err != nil {
		return "", err
	}
	return fmt.Sprintf(`WECHATPAY2-SHA256-RSA2048 mchid="%s",nonce_str="%s",signature="%s",timestamp="%s",serial_no="%s"`,
		p.MchID, nonce, base64.StdEncoding.EncodeToString(sig), ts, p.SerialNo), nil
}

var wxSigRE = regexp.MustCompile(`^[A-Za-z0-9+/]+={0,2}$`)

// verify checks a signed answer or notification: its four headers and body.
func (p *WxPay) verify(h http.Header, body []byte) error {
	ts, nonce, serial, sig := h.Get("Wechatpay-Timestamp"), h.Get("Wechatpay-Nonce"), h.Get("Wechatpay-Serial"), h.Get("Wechatpay-Signature")
	t, err := strconv.ParseInt(ts, 10, 64)
	if err != nil || len(ts) > 12 {
		return errors.New("wxpay: bad timestamp")
	}
	if d := p.clock().Sub(time.Unix(t, 0)); d > 5*time.Minute || d < -5*time.Minute {
		return errors.New("wxpay: stale timestamp")
	}
	if nonce == "" || len(nonce) > 128 || strings.ContainsAny(nonce, "\r\n") || !wxSigRE.MatchString(sig) || len(body) > 65536 {
		return errors.New("wxpay: bad signature headers")
	}
	if serial != p.PlatformKeyID {
		return errors.New("wxpay: unknown key " + clipText(serial, 64))
	}
	raw, err := base64.StdEncoding.DecodeString(sig)
	if err != nil {
		return errors.New("wxpay: bad signature")
	}
	sum := sha256.Sum256([]byte(ts + "\n" + nonce + "\n" + string(body) + "\n"))
	if err := rsa.VerifyPKCS1v15(p.PlatformKey, crypto.SHA256, sum[:], raw); err != nil {
		return errors.New("wxpay: signature mismatch")
	}
	return nil
}

// wxPayError is WeChat's refusal: its status and code.
type wxPayError struct {
	Status        int
	Code, Message string
}

func (e *wxPayError) Error() string {
	return fmt.Sprintf("wxpay: %d %s %s", e.Status, e.Code, clipText(e.Message, 120))
}

func (p *WxPay) call(ctx context.Context, method, path string, in any, out any) error {
	var body []byte
	if in != nil {
		var err error
		if body, err = json.Marshal(in); err != nil {
			return err
		}
	}
	auth, err := p.authorization(method, path, body)
	if err != nil {
		return err
	}
	base := p.base
	if base == "" {
		base = wxPayBase
	}
	req, err := http.NewRequestWithContext(ctx, method, base+path, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", auth)
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	hc := p.client
	if hc == nil {
		hc = &http.Client{Timeout: 8 * time.Second}
	}
	resp, err := hc.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode >= 300 {
		var e struct{ Code, Message string }
		_ = json.Unmarshal(raw, &e)
		return &wxPayError{Status: resp.StatusCode, Code: e.Code, Message: e.Message}
	}
	if len(raw) == 0 {
		return nil
	}
	if err := p.verify(resp.Header, raw); err != nil {
		return err
	}
	if out != nil {
		return json.Unmarshal(raw, out)
	}
	return nil
}

// wxTimeExpire is t as WeChat wants it: RFC 3339 in Beijing time.
func wxTimeExpire(t time.Time) string { return t.In(chinaTZ).Format("2006-01-02T15:04:05+08:00") }

// NativeOrder places an order and returns the code_url the buyer scans.
func (p *WxPay) NativeOrder(ctx context.Context, outTradeNo, description string, fen int64, expire time.Time) (string, error) {
	if r := []rune(description); len(r) > 127 {
		description = string(r[:127])
	}
	var out struct {
		CodeURL string `json:"code_url"`
	}
	err := p.call(ctx, http.MethodPost, "/v3/pay/transactions/native", map[string]any{
		"appid": p.AppID, "mchid": p.MchID, "description": description, "out_trade_no": outTradeNo,
		"time_expire": wxTimeExpire(expire), "notify_url": p.NotifyURL,
		"amount": map[string]any{"total": fen, "currency": "CNY"},
	}, &out)
	if err != nil {
		return "", err
	}
	if out.CodeURL == "" {
		return "", errors.New("wxpay: no code_url")
	}
	return out.CodeURL, nil
}

// WxTrade is an order as WeChat has it.
type WxTrade struct {
	OutTradeNo    string `json:"out_trade_no"`
	TransactionID string `json:"transaction_id"`
	TradeState    string `json:"trade_state"`
	MchID         string `json:"mchid"`
	AppID         string `json:"appid"`
	SuccessTime   string `json:"success_time"`
	Amount        struct {
		Total int64 `json:"total"`
	} `json:"amount"`
}

// QueryOrder is WeChat's view of one order; nil, nil = WeChat has none.
func (p *WxPay) QueryOrder(ctx context.Context, outTradeNo string) (*WxTrade, error) {
	var t WxTrade
	err := p.call(ctx, http.MethodGet, "/v3/pay/transactions/out-trade-no/"+url.PathEscape(outTradeNo)+"?mchid="+url.QueryEscape(p.MchID), nil, &t)
	var we *wxPayError
	if errors.As(err, &we) && we.Status == http.StatusNotFound {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	return &t, nil
}

// CloseOrder closes an unpaid order; one WeChat no longer has open is closed.
func (p *WxPay) CloseOrder(ctx context.Context, outTradeNo string) error {
	err := p.call(ctx, http.MethodPost, "/v3/pay/transactions/out-trade-no/"+url.PathEscape(outTradeNo)+"/close",
		map[string]string{"mchid": p.MchID}, nil)
	var we *wxPayError
	if errors.As(err, &we) && (we.Status == http.StatusBadRequest || we.Status == http.StatusNotFound) {
		return nil
	}
	return err
}

// ParseNotify checks a notification and opens its resource: the order's
// out_trade_no (whatever it says, the caller asks WeChat before crediting).
func (p *WxPay) ParseNotify(h http.Header, body []byte) (eventType string, t WxTrade, err error) {
	if err = p.verify(h, body); err != nil {
		return "", t, err
	}
	var env struct {
		EventType string `json:"event_type"`
		Resource  struct {
			Algorithm      string `json:"algorithm"`
			Ciphertext     string `json:"ciphertext"`
			Nonce          string `json:"nonce"`
			AssociatedData string `json:"associated_data"`
		} `json:"resource"`
	}
	if err = json.Unmarshal(body, &env); err != nil {
		return "", t, err
	}
	plain, err := wxDecrypt(p.APIv3Key, env.Resource.Nonce, env.Resource.AssociatedData, env.Resource.Ciphertext)
	if err != nil {
		return env.EventType, t, err
	}
	if err = json.Unmarshal(plain, &t); err != nil {
		return env.EventType, t, err
	}
	if t.OutTradeNo == "" || t.TradeState == "" {
		return env.EventType, t, errors.New("wxpay: notification without an order")
	}
	return env.EventType, t, nil
}

// wxDecrypt opens an AEAD_AES_256_GCM resource (the tag is the last 16 bytes).
func wxDecrypt(key []byte, nonce, ad, ciphertext string) ([]byte, error) {
	raw, err := base64.StdEncoding.DecodeString(ciphertext)
	if err != nil {
		return nil, err
	}
	blk, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	g, err := cipher.NewGCMWithNonceSize(blk, len(nonce))
	if err != nil {
		return nil, err
	}
	return g.Open(nil, []byte(nonce), raw, []byte(ad))
}
