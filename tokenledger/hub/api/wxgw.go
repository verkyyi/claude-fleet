package api

import (
	"bytes"
	"context"
	"crypto/hmac"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

// The company service account, through the company's workbench
// (claude-fleet#4054, EPIC #4048 共同约定 3). The hub holds no secret of the
// service account 「二四网络科技」: its access token comes from workbench-api's
// in-cluster endpoint GET /internal/wx/token, and who scanned one of our codes
// from GET /internal/wx/fleet-scan-login — workbench receives every scan event
// of the account and hands ClaudeFleet's own range to us (monorepo #12138).
// The gate is one header, x-internal-token = CCQUOTA_WX_INTERNAL_TOKEN, the
// same value as workbench's WX_INTERNAL_TOKEN. It can mint the whole
// account's access token, so this file is the ONE place it is read: it never
// enters a log, an audit row, an error text or a page (BREAK-IT
// notify-leaks-secret).
//
// The token itself is used against api.weixin.qq.com — qrcode/create and
// user/info for signing in, message/template/send and message/custom/send for
// the notices (notify.go, #4053) — and kept in memory until shortly before
// workbench says it expires. Every call gives up after three seconds.

// WxGateway is the service account's road: CCQUOTA_WX_INTERNAL_URL (e.g.
// http://workbench-backend.new-deploy.svc.cluster.local/internal/wx) and
// CCQUOTA_WX_INTERNAL_TOKEN. Both set, or the road is off — and with it off
// the sign-in page is what it was.
type WxGateway struct {
	URL   string
	Token string
	// AppID is the service account; empty means 「二四网络科技」.
	AppID string
	// APIBase is WeChat's API; empty means https://api.weixin.qq.com. Tests
	// point it at a fake.
	APIBase string
	// HTTP is the client; nil means one with a 3-second timeout.
	HTTP *http.Client

	// TplReview / TplNewReq are the template messages a request's result and
	// an admin's new-request notice go out as (CCQUOTA_WX_TPL_REVIEW /
	// CCQUOTA_WX_TPL_NEWREQ): 「项目申请审核结果通知」 / 「软件注册申请待审核通知」,
	// their fields filled by notify.go. Empty = no template for that kind; the
	// notice falls back to a customer-service message, then a mail.
	TplReview, TplNewReq string
	// SubReview is a one-time subscription notification (public template 30803).
	SubReview string
	// NewReqFields remaps the legacy notice fields to a registered template.
	// Empty preserves the old deployment during a rolling configuration change.
	NewReqFields string
	// TplNotice is the template an admin's service notice goes out as
	// (CCQUOTA_WX_TPL_NOTICE, a 「系统维护通知」-like one, claude-fleet#4063);
	// TplNoticeFields maps its fields to what fills them
	// (CCQUOTA_WX_TPL_NOTICE_FIELDS, "thing1=title,thing2=body,time3=time";
	// empty = that default — see noticeTplFields).
	TplNotice, TplNoticeFields string

	// The web-authorisation relay (claude-fleet#4055, wx_relay.go):
	// RelayURL is workbench's GET /node_w/wx/oauth/relay (CCQUOTA_WX_RELAY_URL),
	// empty = off; RelayTarget our name in its WX_OAUTH_RELAY_TARGETS (empty
	// means "fleet"); ComponentAppID the third-party platform that authorises
	// for the account (empty means the company's); AuthorizeBase WeChat's
	// authorize host (empty means the real one; tests point it at a fake).
	RelayURL, RelayTarget, ComponentAppID, AuthorizeBase string

	// OALogURL is workbench's POST /internal/oa/log (CCQUOTA_WX_OA_LOG_URL,
	// oa_log.go): every message sent is reported there. Empty = off.
	OALogURL  string
	oaOnce    sync.Once
	oaQ       chan oaLogItem
	oaMu      sync.Mutex
	oaPosted  int
	oaDropped int

	mu          sync.Mutex
	jsMu        sync.Mutex
	tok         string
	tokExp      time.Time
	jsTicket    string
	jsTicketExp time.Time
	nowFunc     func() time.Time
}

// wxServiceAppID is the service account 「二四网络科技」 (hosted by the company's
// third-party platform; space, 拓客 and 灵声 use it too).
const wxServiceAppID = "wxec2b6c9e4bc47af8"

// The scene_id range that is ClaudeFleet's (registered as kind fleet in
// workbench's wxSceneRanges.js): the hub draws codes only inside it, and asks
// workbench only about numbers inside it.
const (
	wxSceneMin = 3000000
	wxSceneMax = 4000000 // exclusive
)

func wxSceneInRange(n int64) bool { return n >= wxSceneMin && n < wxSceneMax }

func (g *WxGateway) ready() bool {
	return g != nil && strings.TrimSpace(g.URL) != "" && strings.TrimSpace(g.Token) != ""
}

func (g *WxGateway) appID() string { return orDefault(g.AppID, wxServiceAppID) }

func (g *WxGateway) apiBase() string {
	return strings.TrimRight(orDefault(g.APIBase, wechatAPIBase), "/")
}

func (g *WxGateway) client() *http.Client {
	if g.HTTP != nil {
		return g.HTTP
	}
	return wxHTTP
}

// wxHTTP is the road to workbench and to WeChat. Its idle connections are
// let go after wxIdle: api.weixin.qq.com closes a kept connection after about
// a minute without saying so, and a POST written onto one it has already
// closed fails at once — Go does not resend a POST by itself. A minute-paced
// caller (the health probe, a quiet hour's sign-ins) met that about one call
// in twelve (claude-fleet T: wechat health 8%).
var wxHTTP = &http.Client{Timeout: wxTimeout, Transport: wxTransport()}

const wxIdle = 20 * time.Second

func wxTransport() http.RoundTripper {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.IdleConnTimeout = wxIdle
	return t
}

// wxDo sends one request, and once more on a new connection when the first
// never got an answer (a transport error, not a timeout of the caller's
// context): WeChat's calls here are safe to resend — a QR code drawn twice is
// two unused tickets, a notice is only sent once WeChat has answered.
// What failed is logged by its class only — never the URL, which carries the
// access token.
func (g *WxGateway) wxDo(ctx context.Context, method, target string, body []byte, isJSON bool, what string) (*http.Response, error) {
	var last error
	for try := 0; try < 2; try++ {
		var rd io.Reader
		if body != nil {
			rd = bytes.NewReader(body)
		}
		req, err := http.NewRequestWithContext(ctx, method, target, rd)
		if err != nil {
			return nil, errWxDown
		}
		if isJSON {
			req.Header.Set("Content-Type", "application/json")
		}
		if try > 0 {
			req.Close = true
		}
		resp, err := g.client().Do(req)
		if err == nil {
			if try > 0 {
				log.Printf("wechat api %s: answered on a new connection after: %s", what, wxNetWhy(last))
			}
			return resp, nil
		}
		last = err
		if ctx.Err() != nil {
			break
		}
	}
	log.Printf("wechat api %s: no answer: %s", what, wxNetWhy(last))
	return nil, errWxDown
}

// wxNetWhy is a transport error without its URL (the token rides the query).
func wxNetWhy(err error) string {
	var ue *url.Error
	if errors.As(err, &ue) {
		err = ue.Err
	}
	if err == nil {
		return "unknown"
	}
	return err.Error()
}

func (g *WxGateway) now() time.Time {
	if g.nowFunc != nil {
		return g.nowFunc()
	}
	return time.Now()
}

// wxTimeout bounds every call to workbench and to WeChat.
const wxTimeout = 3 * time.Second

// errWxDown is every failure to reach the service account, said the same
// way: what the person sees is 「微信暂时不可用」, never why.
var errWxDown = errors.New("the service account cannot be reached")

// internal GETs path from workbench's /internal/wx with the gate header.
// status is the HTTP status; the body is decoded into out on a 200.
func (g *WxGateway) internal(ctx context.Context, path string, out any) (status int, err error) {
	resp, err := g.wxDoInternal(ctx, strings.TrimRight(g.URL, "/")+path)
	if err != nil {
		return 0, errWxDown
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4<<10))
		return resp.StatusCode, nil
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(out); err != nil {
		return resp.StatusCode, errWxDown
	}
	return resp.StatusCode, nil
}

// wxDoInternal is internal's GET through wxDo's one resend, with the gate header.
func (g *WxGateway) wxDoInternal(ctx context.Context, target string) (*http.Response, error) {
	var last error
	for try := 0; try < 2; try++ {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
		if err != nil {
			return nil, errWxDown
		}
		req.Header.Set("x-internal-token", g.Token)
		if try > 0 {
			req.Close = true
		}
		resp, err := g.client().Do(req)
		if err == nil {
			return resp, nil
		}
		last = err
		if ctx.Err() != nil {
			break
		}
	}
	log.Printf("wechat gateway: workbench: no answer: %s", wxNetWhy(last))
	return nil, errWxDown
}

// signGate puts workbench's gate on req (the message book's POST,
// oa_log.go): the token is read here alone.
func (g *WxGateway) signGate(req *http.Request) { req.Header.Set("x-internal-token", g.Token) }

// accessToken is the service account's current token, from workbench, kept
// until a minute before it expires. drop forgets the kept one first (WeChat
// said it is no longer good).
func (g *WxGateway) accessToken(ctx context.Context, drop bool) (string, error) {
	g.mu.Lock()
	defer g.mu.Unlock()
	now := g.now()
	if !drop && g.tok != "" && now.Before(g.tokExp) {
		return g.tok, nil
	}
	g.tok = ""
	var got struct {
		AccessToken string `json:"access_token"`
		ExpiresAt   int64  `json:"expires_at"`
	}
	st, err := g.internal(ctx, "/token?appid="+url.QueryEscape(g.appID()), &got)
	if err != nil || st != http.StatusOK || got.AccessToken == "" {
		return "", errWxDown
	}
	exp := time.Unix(got.ExpiresAt, 0).Add(-time.Minute)
	if got.ExpiresAt == 0 || exp.After(now.Add(time.Hour)) {
		exp = now.Add(5 * time.Minute)
	}
	g.tok, g.tokExp = got.AccessToken, exp
	return g.tok, nil
}

// wxTokenGone: WeChat's errcodes for a token that is no longer good.
func wxTokenGone(code int) bool { return code == 40001 || code == 40014 || code == 42001 }

// call does one api.weixin.qq.com call with the token (a POST when body is
// not nil), once more with a fresh token when WeChat says the kept one is
// gone. out must carry an `errcode` field; its errcode is returned.
func (g *WxGateway) call(ctx context.Context, path string, body any, out interface {
	code() int
	reset()
}) error {
	for attempt := 0; attempt < 2; attempt++ {
		tok, err := g.accessToken(ctx, attempt > 0)
		if err != nil {
			return err
		}
		sep := "?"
		if strings.Contains(path, "?") {
			sep = "&"
		}
		method, b := http.MethodGet, []byte(nil)
		if body != nil {
			b, _ = json.Marshal(body)
			method = http.MethodPost
		}
		what := path
		if i := strings.IndexByte(what, '?'); i >= 0 {
			what = what[:i]
		}
		resp, err := g.wxDo(ctx, method, g.apiBase()+path+sep+"access_token="+url.QueryEscape(tok), b, body != nil, what)
		if err != nil {
			return err
		}
		out.reset()
		err = json.NewDecoder(io.LimitReader(resp.Body, 64<<10)).Decode(out)
		resp.Body.Close()
		if resp.StatusCode != http.StatusOK || err != nil {
			return errWxDown
		}
		if wxTokenGone(out.code()) && attempt == 0 {
			continue
		}
		if c := out.code(); c != 0 {
			// The code only: WeChat's errmsg can echo the request, token included.
			log.Printf("wechat api %s: errcode %d", what, c)
			return &wxCodeError{c}
		}
		return nil
	}
	return errWxDown
}

// wxCodeError is WeChat saying no: its errcode, never its errmsg.
type wxCodeError struct{ Code int }

func (e *wxCodeError) Error() string { return fmt.Sprintf("%v (errcode %d)", errWxDown, e.Code) }
func (e *wxCodeError) Unwrap() error { return errWxDown }

// wxCode is err's WeChat errcode, 0 when WeChat did not answer one.
func wxCode(err error) int {
	var c *wxCodeError
	if errors.As(err, &c) {
		return c.Code
	}
	return 0
}

type wxErr struct {
	ErrCode int `json:"errcode"`
}

func (e *wxErr) code() int { return e.ErrCode }
func (e *wxErr) reset()    { e.ErrCode = 0 }

// qrCreate draws a temporary follow-and-scan code for scene, good for ttl:
// what the code encodes (WeChat's own short link).
func (g *WxGateway) qrCreate(ctx context.Context, scene int64, ttl time.Duration) (string, error) {
	if !wxSceneInRange(scene) {
		return "", fmt.Errorf("scene %d is not ClaudeFleet's", scene)
	}
	var out struct {
		wxErr
		Ticket string `json:"ticket"`
		URL    string `json:"url"`
	}
	body := map[string]any{
		"expire_seconds": int(ttl.Seconds()),
		"action_name":    "QR_SCENE",
		"action_info":    map[string]any{"scene": map[string]any{"scene_id": scene}},
	}
	if err := g.call(ctx, "/cgi-bin/qrcode/create", body, &out); err != nil {
		return "", err
	}
	if out.URL == "" {
		return "", errWxDown
	}
	return out.URL, nil
}

// The scene range of the 试用二维码 (claude-fleet MRGB), registered as kind
// fleet-trial in workbench's wxSceneRanges.js: a scan of one of these codes is
// handed to us at once (POST /internal/wx/trial-scan, wx_trial_scan.go) and
// our answer is the passive reply. A numeric scene_str — anything else lands
// in workbench's fallback and gets a merchant account made.
const (
	wxTrialSceneMin = 2800000
	wxTrialSceneMax = 2900000 // exclusive
)

func wxTrialSceneInRange(n int64) bool { return n >= wxTrialSceneMin && n < wxTrialSceneMax }

// wxTempMax is the longest a temporary code lives (WeChat's own bound).
const wxTempMax = 30 * 24 * time.Hour

// fromWorkbench says r carries workbench's gate — the same token the hub
// sends it — on its way in (a 试用二维码 scan handed over, wx_trial_scan.go):
// compared in constant time, never logged.
func (g *WxGateway) fromWorkbench(r *http.Request) bool {
	got := r.Header.Get("x-internal-token")
	want := strings.TrimSpace(g.Token)
	return g.ready() && got != "" && hmac.Equal([]byte(got), []byte(want))
}

// qrCreateTrial draws a trial code for scene: permanent (ttl 0,
// QR_LIMIT_STR_SCENE — the account holds 100 000 of those in all) or
// temporary for ttl (QR_STR_SCENE, at most 30 days). What the code encodes,
// and its ticket (the picture's address at showqrcode).
func (g *WxGateway) qrCreateTrial(ctx context.Context, scene int64, ttl time.Duration) (string, string, error) {
	if !wxTrialSceneInRange(scene) {
		return "", "", fmt.Errorf("scene %d is not a trial code's", scene)
	}
	if ttl > wxTempMax {
		ttl = wxTempMax
	}
	var out struct {
		wxErr
		Ticket string `json:"ticket"`
		URL    string `json:"url"`
	}
	body := map[string]any{
		"action_name": "QR_LIMIT_STR_SCENE",
		"action_info": map[string]any{"scene": map[string]any{"scene_str": strconv.FormatInt(scene, 10)}},
	}
	if ttl > 0 {
		body["action_name"] = "QR_STR_SCENE"
		body["expire_seconds"] = int(ttl.Seconds())
	}
	if err := g.call(ctx, "/cgi-bin/qrcode/create", body, &out); err != nil {
		return "", "", err
	}
	if out.URL == "" || out.Ticket == "" {
		return "", "", errWxDown
	}
	return out.URL, out.Ticket, nil
}

// scanOpenid is who scanned code scene: the openid, "" while nobody has (or
// it expired — workbench cannot tell those apart). Only ClaudeFleet's range
// is ever asked about (BREAK-IT fleet-scene-cross).
func (g *WxGateway) scanOpenid(ctx context.Context, scene int64) (string, error) {
	if !wxSceneInRange(scene) {
		return "", fmt.Errorf("scene %d is not ClaudeFleet's", scene)
	}
	var out struct {
		OpenID string `json:"openid"`
	}
	st, err := g.internal(ctx, "/fleet-scan-login?scene="+strconv.FormatInt(scene, 10), &out)
	switch {
	case err != nil:
		return "", err
	case st == http.StatusNotFound:
		return "", nil
	case st != http.StatusOK || out.OpenID == "":
		return "", errWxDown
	}
	return out.OpenID, nil
}

// wxUser is what user/info says of a follower.
type wxUser struct {
	OpenID   string
	UnionID  string // "" when the account is not bound to the open platform, or they don't follow
	Followed bool
	Nickname string // WeChat no longer sends one; kept for a stand-in that does
	Language string // their WeChat's language (zh_CN, en, …); "" unknown
}

// userInfo asks WeChat about openid.
func (g *WxGateway) userInfo(ctx context.Context, openid string) (wxUser, error) {
	var out struct {
		wxErr
		Subscribe int    `json:"subscribe"`
		UnionID   string `json:"unionid"`
		Nickname  string `json:"nickname"`
		Language  string `json:"language"`
	}
	q := url.Values{"openid": {openid}, "lang": {"zh_CN"}}
	if err := g.call(ctx, "/cgi-bin/user/info?"+q.Encode(), nil, &out); err != nil {
		return wxUser{}, err
	}
	return wxUser{OpenID: openid, UnionID: strings.TrimSpace(out.UnionID), Followed: out.Subscribe == 1,
		Nickname: strings.TrimSpace(out.Nickname), Language: strings.TrimSpace(out.Language)}, nil
}

// wxTplField is one value of a template message.
type wxTplField struct {
	Value string `json:"value"`
}

// templateSend sends template tpl to openid, opening link when tapped.
// WeChat's errcode comes back in the error (wxCode): 43004 = they no longer
// follow the account.
func (g *WxGateway) templateSend(ctx context.Context, openid, tpl, link string, data map[string]string) error {
	d := map[string]wxTplField{}
	for k, v := range data {
		d[k] = wxTplField{v}
	}
	body := map[string]any{"touser": openid, "template_id": tpl, "data": d}
	if link != "" {
		body["url"] = link
	}
	return g.sendMsg(ctx, "/cgi-bin/message/template/send", "template", "template", "template", openid, body)
}

// wxArticle is one card of a news message (a customer-service message, or
// the passive reply workbench sends for us).
type wxArticle struct {
	Title       string `json:"title"`
	Description string `json:"description"`
	URL         string `json:"url"`
	PicURL      string `json:"picurl"`
}

// customNews sends one card to openid as a customer-service message (the
// same 48-hour window as customSend).
func (g *WxGateway) customNews(ctx context.Context, openid string, a wxArticle) error {
	body := map[string]any{"touser": openid, "msgtype": "news", "news": map[string]any{"articles": []wxArticle{a}}}
	return g.sendMsg(ctx, "/cgi-bin/message/custom/send", "custom", "news", "custom.news", openid, body)
}

// customSend sends text to openid as a customer-service message: allowed
// only within 48 hours of their last interaction with the account (45015
// otherwise).
func (g *WxGateway) customSend(ctx context.Context, openid, text string) error {
	body := map[string]any{"touser": openid, "msgtype": "text", "text": map[string]string{"content": text}}
	return g.sendMsg(ctx, "/cgi-bin/message/custom/send", "custom", "text", "custom.text", openid, body)
}
