package api

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"strings"
	"time"
)

// The service account's message book (企微客服「客户档案」第二版): every message
// the hub sends through 「二四 活页」 — a template message, a customer-service
// text or card, a one-time subscription notice — is told to workbench-api's
// POST /internal/oa/log once WeChat has answered, so the customer panel can
// draw the thread exactly as the customer saw it. workbench owns the book; the
// hub only reports.
//
// The road is CCQUOTA_WX_OA_LOG_URL (e.g.
// http://workbench-backend.new-deploy.svc.cluster.local/internal/oa/log),
// gated by the same x-internal-token as /internal/wx. Unset = off: nothing is
// queued, nothing is sent, every send is byte for byte what it was.
//
// A report never blocks or fails a send: it is queued (dropped when the queue
// is full), sent in batches by one goroutine, and a failure is one log line
// naming the count and the class — never an openid, a payload or the token.

// oaLogItem is one entry of the book, in the shared contract's shape.
type oaLogItem struct {
	OA      string          `json:"oa"`
	OpenID  string          `json:"openid"`
	UnionID string          `json:"unionid,omitempty"`
	Dir     string          `json:"dir"`
	Product string          `json:"product"`
	Scene   string          `json:"scene"`
	API     string          `json:"api"`
	MsgType string          `json:"msgtype"`
	Payload json.RawMessage `json:"payload"`
	AI      bool            `json:"ai"`
	At      string          `json:"at"`
	OK      bool            `json:"ok"`
	ErrCode int             `json:"errcode,omitempty"`
}

const (
	oaLogQueue = 256 // items waiting; past it a report is dropped
	oaLogBatch = 20  // items per POST
)

type oaSceneKey struct{}

// withOAScene names the scene the next sends on ctx are reported under
// (「notice.review」, 「trial.turn」…); without one a send says what it is.
func withOAScene(ctx context.Context, scene string) context.Context {
	return context.WithValue(ctx, oaSceneKey{}, scene)
}

func oaSceneOf(ctx context.Context, def string) string {
	if s, ok := ctx.Value(oaSceneKey{}).(string); ok && s != "" {
		return s
	}
	return def
}

// sendMsg is one message out through the account: the call, then its report.
func (g *WxGateway) sendMsg(ctx context.Context, path, api, msgtype, scene, openid string, body map[string]any) error {
	var out wxErr
	err := g.call(ctx, path, body, &out)
	g.oaRecord(ctx, api, msgtype, scene, openid, body, err)
	return err
}

// oaRecord queues the report of one send. A send WeChat never answered
// (errWxDown with no errcode) reached nobody and is not reported.
func (g *WxGateway) oaRecord(ctx context.Context, api, msgtype, scene, openid string, body map[string]any, err error) {
	if g == nil || strings.TrimSpace(g.OALogURL) == "" || openid == "" {
		return
	}
	code := wxCode(err)
	if err != nil && code == 0 {
		return
	}
	// The body is what went to WeChat; the token rides the URL, never the body.
	raw, merr := json.Marshal(body)
	if merr != nil {
		return
	}
	it := oaLogItem{OA: "ersi", OpenID: openid, Dir: "out", Product: "tokenman", Scene: oaSceneOf(ctx, scene),
		API: api, MsgType: msgtype, Payload: raw, At: g.now().UTC().Format("2006-01-02T15:04:05.000Z"),
		OK: err == nil, ErrCode: code}
	g.oaOnce.Do(func() {
		g.oaQ = make(chan oaLogItem, oaLogQueue)
		go g.oaRun()
	})
	select {
	case g.oaQ <- it:
	default:
		// Said once per hundred drops: a stalled workbench must not flood the log.
		g.oaMu.Lock()
		g.oaDropped++
		n := g.oaDropped
		g.oaMu.Unlock()
		if n%100 == 1 {
			log.Printf("oa log: queue full, reports dropped (%d so far)", n)
		}
	}
}

// oaRun sends the queue in batches, for the life of the process.
func (g *WxGateway) oaRun() {
	for it := range g.oaQ {
		batch := []oaLogItem{it}
	fill:
		for len(batch) < oaLogBatch {
			select {
			case more := <-g.oaQ:
				batch = append(batch, more)
			default:
				break fill
			}
		}
		g.oaPost(batch)
		g.oaMu.Lock()
		g.oaPosted += len(batch)
		g.oaMu.Unlock()
	}
}

// oaPost is one POST of a batch; a failure is said by count and class only.
func (g *WxGateway) oaPost(batch []oaLogItem) {
	b, err := json.Marshal(map[string]any{"items": batch})
	if err != nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), wxTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimSpace(g.OALogURL), bytes.NewReader(b))
	if err != nil {
		log.Printf("oa log: %d reports not recorded: bad address", len(batch))
		return
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("x-internal-token", g.Token)
	resp, err := g.client().Do(req)
	if err != nil {
		log.Printf("oa log: %d reports not recorded: %s", len(batch), wxNetWhy(err))
		return
	}
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 4<<10))
	resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		log.Printf("oa log: %d reports not recorded: workbench answered %d", len(batch), resp.StatusCode)
	}
}

// oaLogWait is a test's: until n reports have been tried (or d passes).
func (g *WxGateway) oaLogWait(n int, d time.Duration) bool {
	deadline := time.Now().Add(d)
	for time.Now().Before(deadline) {
		g.oaMu.Lock()
		got := g.oaPosted
		g.oaMu.Unlock()
		if got >= n {
			return true
		}
		time.Sleep(10 * time.Millisecond)
	}
	return false
}
