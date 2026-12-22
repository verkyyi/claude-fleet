package api

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"log"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/matrender"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// 物料台 phase 2 (docs/dev/MATERIALS.md «二期»): a piece is a THREAD of
// versions. v1 is made one of three ways (materials_design.go) and rendered on
// the hub; every later version is one round of a conversation — the person
// says what to change, one model call sorts the change and rewrites the design:
//
//	text · style · layout   the design alone, re-rendered (no image model)
//	image                   a new picture under the same design (the image
//	                        model is called — the one change that counts
//	                        against the daily image limit)
//	size                    the same design fitted to another pack's canvas,
//	                        the picture kept
//
// A version may also be a re-draw (the same design, a picture from another
// model) or a step back to an earlier one (its bytes reused, nothing called).
// Every version keeps what it was asked, what was answered, what the check
// found; the page shows them side by side and lets the person go back.

const (
	materialsAskMax     = 500
	materialsHistoryAsk = 6 // earlier asks the revision is reminded of
)

// errMaterialsDaily: the day's image-model calls are used up.
var errMaterialsDaily = errors.New("今天的图片额度用完了")

// materialJob is one v2 generation's inputs beside its row.
type materialJob struct {
	pack     materialPack
	prod     materialProduct
	sections []materialSection
	drv      materialDriver
	mode     string          // new: auto · code · mix · image
	base     *store.Material // revise · redraw: the version it starts from
}

// materialsNewID mints a generation's id.
func materialsNewID() string {
	var rnd [8]byte
	_, _ = rand.Read(rnd[:])
	return "mg_" + hex.EncodeToString(rnd[:])
}

// materialsChargeImage books one image-model call against the person's day,
// or says the day is used up.
func (s *Server) materialsChargeImage(m store.Material) error {
	unlock := materialsLock(m.Principal)
	defer unlock()
	lim, err := s.materialsLimitOf(m.Principal, store.MaterialImage, time.Now())
	if err != nil {
		return err
	}
	if lim.Used >= lim.Limit {
		return fmt.Errorf("%w（%d/%d 张），北京时间明天 0 点恢复", errMaterialsDaily, lim.Used, lim.Limit)
	}
	return s.Store.ChargeMaterialImage(m.ID)
}

// materialsKeepBytes puts bytes in the bucket (key) or, with no bucket, hands
// them back base64 for the row.
func (s *Server) materialsKeepBytes(ctx context.Context, key, mime string, data []byte) (s3key, content string, err error) {
	if b := s.runnerBucket(); b != nil {
		if err := b.Put(ctx, key, mime, data); err == nil {
			return key, "", nil
		} else {
			log.Printf("materials: %s: to s3: %v", key, err)
		}
	}
	if len(data) > materialsPGBytesMax {
		return "", "", fmt.Errorf("图片 %d MB，hub 没有配置存储桶（%s），存不下", len(data)>>20, TaskRunnerBucketKey)
	}
	return "", base64.StdEncoding.EncodeToString(data), nil
}

// materialsReadBytes reads what materialsKeepBytes kept.
func (s *Server) materialsReadBytes(ctx context.Context, s3key, content, name string) ([]byte, error) {
	if s3key != "" {
		b := s.runnerBucket()
		if b == nil {
			return nil, errors.New("the hub's bucket is not set")
		}
		u, err := b.PresignGet(ctx, s3key, name, time.Minute, time.Now())
		if err != nil {
			return nil, err
		}
		return s.materialObject(ctx, u)
	}
	return base64.StdEncoding.DecodeString(content)
}

// materialsBg is the picture a version stands on: the bytes of the row
// bgFrom names (one of the person's own).
func (s *Server) materialsBg(ctx context.Context, principal, bgFrom string) ([]byte, string, error) {
	if bgFrom == "" {
		return nil, "", nil
	}
	r, err := s.Store.Material(principal, bgFrom)
	if err != nil {
		return nil, "", fmt.Errorf("配图（%s）读不到", bgFrom)
	}
	if r.BgKey == "" && r.BgContent == "" {
		return nil, "", fmt.Errorf("配图（%s）不在了", bgFrom)
	}
	data, err := s.materialsReadBytes(ctx, r.BgKey, r.BgContent, r.ID+"-bg"+materialExt(r.BgMime))
	return data, r.BgMime, err
}

// materialsJobV2 runs one v2 generation to its end — done with a rendered
// piece, or failed with why; never left running.
func (s *Server) materialsJobV2(m store.Material, j materialJob) {
	ctx, cancel := context.WithTimeout(context.Background(), materialsStale-time.Minute)
	defer cancel()
	fail := func(why string) {
		m.State, m.Error = store.MaterialFailed, clip(why, 500)
		if err := s.Store.FinishMaterial(m, time.Now()); err != nil {
			log.Printf("materials: %s: finish: %v", m.ID, err)
		}
	}
	defer func() {
		if v := recover(); v != nil {
			log.Printf("materials: %s: panic: %v", m.ID, v)
			fail("internal error")
		}
	}()
	book, _ := s.materialFacts()
	var err error
	switch m.Change {
	case "new":
		err = s.materialsMakeNew(ctx, &m, &j, book)
	case "redraw":
		err = s.materialsRedraw(ctx, &m, &j)
	default:
		err = s.materialsRevise(ctx, &m, &j, book)
	}
	if err != nil {
		fail(err.Error())
		return
	}
	if err := s.materialsRenderKeep(ctx, &m, j, book); err != nil {
		fail(err.Error())
		return
	}
	m.State = store.MaterialDone
	if err := s.Store.FinishMaterial(m, time.Now()); err != nil {
		log.Printf("materials: %s: finish: %v", m.ID, err)
	}
}

// materialsWork saves the row's progress; a failure to save is logged.
func (s *Server) materialsWork(m *store.Material) {
	if err := s.Store.SetMaterialWork(*m); err != nil {
		log.Printf("materials: %s: work: %v", m.ID, err)
	}
}

// materialsDraw calls the image model and keeps the picture on this row.
func (s *Server) materialsDraw(ctx context.Context, m *store.Material, drv materialDriver) error {
	if err := s.materialsChargeImage(*m); err != nil {
		return err
	}
	img, err := drv.generate(ctx, s, materialImageReq{Prompt: m.Prompt, Width: m.Width, Height: m.Height, Principal: m.Principal, ID: m.ID})
	if err != nil {
		return fmt.Errorf("出图（%s）：%v", drv.Label, err)
	}
	key, content, err := s.materialsKeepBytes(ctx, materialsObjPrefix+m.ID+"-bg"+materialExt(img.Mime), img.Mime, img.Data)
	if err != nil {
		return err
	}
	m.BgFrom, m.BgKey, m.BgContent, m.BgMime = m.ID, key, content, img.Mime
	m.Driver, m.Model, m.CostUSD = drv.Name, img.Model, m.CostUSD+img.CostUSD
	return nil
}

// materialsMakeNew is v1: the copy (it chooses the way when asked to), then
// the picture and the design side by side.
func (s *Server) materialsMakeNew(ctx context.Context, m *store.Material, j *materialJob, book materialFactBook) error {
	mode := j.mode
	var modes []string
	if mode == materialModeAuto {
		modes = []string{materialModeCode, materialModeMix, materialModeImage}
	}
	c, in, out, err := s.materialsCopy(ctx, *m, j.pack, j.prod, j.sections, modes...)
	m.TextIn, m.TextOut = m.TextIn+in, m.TextOut+out
	if err != nil {
		return errors.New("文案：" + err.Error())
	}
	note := ""
	if mode == materialModeAuto {
		mode = j.pack.Lean
		if v, ok := materialModeOf(c.Mode); ok && v != materialModeAuto {
			mode = v
		}
	}
	if materialModeNeedsImage(mode) && strings.TrimSpace(c.ImagePrompt) == "" {
		mode, note = materialModeCode, "文案步骤没有给配图描述，改用纯代码"
	}
	c.Mode = mode
	raw, _ := json.Marshal(c)
	m.CopyJSON, m.Mode = string(raw), mode
	if materialModeNeedsImage(mode) {
		m.Prompt = materialImagePrompt(c.ImagePrompt)
	}
	s.materialsWork(m)

	wantQR := j.pack.QR && j.prod.has("url")
	// the picture is drawn while the design is written: the design names it
	type drawn struct {
		key, content, mime, model string
		cost                      float64
		err                       error
	}
	var ch chan drawn
	if materialModeNeedsImage(mode) {
		if err := s.materialsChargeImage(*m); err != nil {
			if j.mode != materialModeAuto || !errors.Is(err, errMaterialsDaily) {
				return err
			}
			// 自动 on a day with no image left: the design alone
			mode, note = materialModeCode, "今天的图片额度用完了，这件改用纯代码"
			m.Mode, m.Prompt = mode, ""
		} else {
			ch = make(chan drawn, 1)
			id, prompt, w, h, who := m.ID, m.Prompt, m.Width, m.Height, m.Principal
			go func() {
				img, err := j.drv.generate(ctx, s, materialImageReq{Prompt: prompt, Width: w, Height: h, Principal: who, ID: id})
				if err != nil {
					ch <- drawn{err: fmt.Errorf("出图（%s）：%v", j.drv.Label, err)}
					return
				}
				key, content, err := s.materialsKeepBytes(ctx, materialsObjPrefix+id+"-bg"+materialExt(img.Mime), img.Mime, img.Data)
				ch <- drawn{key: key, content: content, mime: img.Mime, model: img.Model, cost: img.CostUSD, err: err}
			}()
		}
	}
	var design string
	var derr error
	if mode == materialModeImage {
		design = materialImageTemplate(j.pack, c, book.Brand, wantQR)
	} else {
		system, user := materialDesignPrompts(j.pack, j.prod, book.Brand, m.Topic, mode, c, wantQR)
		var text string
		var in, out int64
		text, in, out, derr = s.materialsTextCall(ctx, *m, system, user)
		m.TextIn, m.TextOut = m.TextIn+in, m.TextOut+out
		if derr == nil {
			design, derr = materialSanitize(text)
		}
	}
	if ch != nil {
		d := <-ch
		if d.err != nil {
			return d.err
		}
		m.BgFrom, m.BgKey, m.BgContent, m.BgMime = m.ID, d.key, d.content, d.mime
		m.Model, m.CostUSD = d.model, d.cost
	}
	if derr != nil {
		return errors.New("排版：" + derr.Error())
	}
	m.HTML, m.Reply = design, note
	s.materialsWork(m)
	return nil
}

// materialsRedraw is the same design over a picture from another model.
func (s *Server) materialsRedraw(ctx context.Context, m *store.Material, j *materialJob) error {
	if m.Prompt == "" {
		return errors.New("这一版没有配图，换模型重出无从谈起：在对话里说「加一张图」")
	}
	if err := s.materialsDraw(ctx, m, j.drv); err != nil {
		return err
	}
	if m.Mode == materialModeCode {
		m.Mode = materialModeMix
	}
	m.Reply = "换成 " + j.drv.Label + " 重画了配图，版式没动"
	s.materialsWork(m)
	return nil
}

// materialsRevise is one round of the conversation.
func (s *Server) materialsRevise(ctx context.Context, m *store.Material, j *materialJob, book materialFactBook) error {
	base := j.base
	var c materialCopy
	_ = json.Unmarshal([]byte(m.CopyJSON), &c)
	var history []string
	if rows, err := s.Store.MaterialThread(m.Principal, m.Thread); err == nil {
		for _, r := range rows {
			if r.Ask != "" && r.ID != m.ID && r.State == store.MaterialDone {
				history = append(history, r.Ask)
			}
		}
		if len(history) > materialsHistoryAsk {
			history = history[len(history)-materialsHistoryAsk:]
		}
	}
	wantQR := materialWantQR(j.pack, j.prod, base)
	system, user := materialRevisePrompts(j.pack, j.prod, book.Brand, m.Topic, c, wantQR, base.HTML, c.ImagePrompt, m.Ask, base.BgFrom != "", history)
	var head materialReviseHead
	var design string
	var err error
	for attempt := 0; attempt < 2; attempt++ {
		text, in, out, cerr := s.materialsTextCall(ctx, *m, system, user)
		m.TextIn, m.TextOut = m.TextIn+in, m.TextOut+out
		if cerr != nil {
			return errors.New("改稿：" + cerr.Error())
		}
		if head, design, err = parseMaterialRevise(text); err == nil {
			break
		}
		user += "\n\n上一次的回答格式不对（" + err.Error() + "）：第一行必须是那个 JSON 对象，然后是完整 HTML。"
	}
	if err != nil {
		return errors.New("改稿：" + err.Error())
	}
	m.Change, m.Reply, m.HTML = head.Change, head.Reply, design
	switch head.Change {
	case "size":
		to, ok := materialPackOf(strings.TrimSpace(head.Pack))
		if !ok || to.Key == j.pack.Key {
			m.Change = "layout"
			break
		}
		j.pack = to
		m.Pack, m.Width, m.Height = to.Key, to.Width, to.Height
	case "image":
		scene := strings.TrimSpace(head.ImagePrompt)
		if scene == "" {
			scene = c.ImagePrompt + "\n" + m.Ask
		}
		c.ImagePrompt = scene
		raw, _ := json.Marshal(c)
		m.CopyJSON, m.Prompt = string(raw), materialImagePrompt(scene)
		if err := s.materialsDraw(ctx, m, j.drv); err != nil {
			if errors.Is(err, errMaterialsDaily) {
				return errors.New(err.Error() + "；这一轮只能改字、配色、版式和尺寸")
			}
			return err
		}
		if m.Mode == materialModeCode {
			m.Mode = materialModeMix
		}
	}
	s.materialsWork(m)
	return nil
}

// materialsRenderKeep renders the version's design, checks it, sends it back
// for ONE fix round when the check found something, and keeps the final PNG
// with what the check still found.
func (s *Server) materialsRenderKeep(ctx context.Context, m *store.Material, j materialJob, book materialFactBook) error {
	pack, prod := j.pack, j.prod
	if p, ok := materialPackOf(m.Pack); ok {
		pack = p
	}
	wantQR := materialWantQR(pack, prod, j.base)
	fill := materialFactFill(book.Brand, prod)
	if wantQR {
		q, err := materialQR(prod.URL.Value)
		if err != nil {
			return fmt.Errorf("二维码：%v", err)
		}
		fill["asset:qr"] = q
	}
	if m.BgFrom != "" {
		var data []byte
		var mime string
		var err error
		if m.BgFrom == m.ID && m.BgContent != "" {
			data, err = base64.StdEncoding.DecodeString(m.BgContent)
			mime = m.BgMime
		} else if m.BgFrom == m.ID && m.BgKey != "" {
			data, err = s.materialsReadBytes(ctx, m.BgKey, "", m.ID+"-bg"+materialExt(m.BgMime))
			mime = m.BgMime
		} else {
			data, mime, err = s.materialsBg(ctx, m.Principal, m.BgFrom)
		}
		if err != nil {
			return fmt.Errorf("配图：%v", err)
		}
		fill["asset:bg"] = "data:" + mime + ";base64," + base64.StdEncoding.EncodeToString(data)
	}
	var allowed strings.Builder
	for k, v := range fill {
		if !strings.HasPrefix(k, "asset:") {
			allowed.WriteString(html.UnescapeString(v) + "\n")
		}
	}
	allowed.WriteString(m.Topic)
	check := func(design string, res renderOut) []materialIssue {
		return materialCheck(materialCheckIn{Pack: pack, WantQR: wantQR, NeedsTitle: true,
			Strays: materialStrayInDesign(design, allowed.String()), Unknown: materialUnknownPlaceholders(design, fill)}, res.lay)
	}
	res, err := s.materialsRenderOnce(ctx, m.HTML, pack, fill)
	if err != nil {
		return err
	}
	issues := check(m.HTML, res)
	if len(issues) > 0 {
		system, user := materialFixPrompt(pack, wantQR, m.HTML, issues)
		text, in, out, ferr := s.materialsTextCall(ctx, *m, system, user)
		m.TextIn, m.TextOut = m.TextIn+in, m.TextOut+out
		var fixed string
		if ferr == nil {
			fixed, ferr = materialSanitize(text)
		}
		if ferr == nil {
			if res2, rerr := s.materialsRenderOnce(ctx, fixed, pack, fill); rerr == nil {
				before := issues
				m.HTML, res, issues = fixed, res2, check(fixed, res2)
				if m.Reply != "" {
					m.Reply = materialFixedNote(m.Reply, before, issues)
				}
			}
		} else {
			log.Printf("materials: %s: fix round: %v", m.ID, ferr)
		}
	}
	data, mime := res.png, "image/png"
	if len(data) > materialImageKeepMax {
		img, err := materialNormalize(materialImage{Data: data, Mime: mime}, pack.Width, pack.Height)
		if err != nil {
			return err
		}
		data, mime = img.Data, img.Mime
	}
	key, content, err := s.materialsKeepBytes(ctx, materialsObjPrefix+m.ID+materialExt(mime), mime, data)
	if err != nil {
		return err
	}
	if issues == nil {
		issues = []materialIssue{}
	}
	ck, _ := json.Marshal(issues)
	m.S3Key, m.Content, m.Mime, m.Size, m.Checks = key, content, mime, int64(len(data)), string(ck)
	s.materialsWork(m)
	return nil
}

type renderOut struct {
	png []byte
	lay matrender.Layout
}

func (s *Server) materialsRenderOnce(ctx context.Context, design string, pack materialPack, fill map[string]string) (renderOut, error) {
	res, err := s.materialsRenderCall(ctx, materialDocument(design, pack.Width, pack.Height, fill), pack.Width, pack.Height)
	if err != nil {
		return renderOut{}, errors.New("渲染：" + err.Error())
	}
	return renderOut{png: res.PNG, lay: res.Layout}, nil
}

// materialsReviseIn is POST revise's body: the version to start from, the
// person's words, and (for a new picture) the image model to use.
type materialsReviseIn struct {
	ID      string `json:"id"`
	Message string `json:"message"`
	Driver  string `json:"driver"`
}

// materialsThreadBusy: a version of the thread is still being made.
func (s *Server) materialsThreadBusy(p, thread string) bool {
	rows, err := s.Store.MaterialThread(p, thread)
	if err != nil {
		return false
	}
	for _, r := range rows {
		if r.State == store.MaterialRunning && time.Since(r.Created) < materialsStale {
			return true
		}
	}
	return false
}

// materialsBase reads the version a revision, a re-draw or a step back
// starts from: the person's own, a finished v2 version.
func (s *Server) materialsBase(w http.ResponseWriter, p, id string) (store.Material, bool) {
	base, err := s.Store.Material(p, id)
	if err != nil {
		refuseJSON(w, http.StatusNotFound, "not_found", "没有这一版")
		return base, false
	}
	if base.Mode == "" || base.Thread == "" {
		refuseJSON(w, http.StatusConflict, "not_revisable", "这一件是旧版物料台做的，不能对话修改：用新的出法重新生成一件")
		return base, false
	}
	if base.State != store.MaterialDone {
		refuseJSON(w, http.StatusConflict, "not_done", "这一版还没做好（或失败了），从一版做好的开始改")
		return base, false
	}
	if s.materialsThreadBusy(p, base.Thread) {
		refuseJSON(w, http.StatusConflict, "busy", "这件成品还有一版在做，等它做完再说下一句")
		return base, false
	}
	return base, true
}

func (s *Server) materialsRevisePost(w http.ResponseWriter, r *http.Request, p, org string) {
	var in materialsReviseIn
	if err := json.NewDecoder(io.LimitReader(r.Body, 16<<10)).Decode(&in); err != nil {
		refuseJSON(w, http.StatusBadRequest, "invalid_argument", "body is {id, message, driver?}")
		return
	}
	in.Message = strings.TrimSpace(in.Message)
	if in.Message == "" || utf8.RuneCountInString(in.Message) > materialsAskMax {
		refuseJSON(w, http.StatusBadRequest, "invalid_message", fmt.Sprintf("说一句要改什么，最多 %d 字", materialsAskMax))
		return
	}
	if !s.materialsRenderReady() {
		refuseJSON(w, http.StatusServiceUnavailable, "render_off", "渲染服务没有配置（"+MaterialsRenderURLKey+"）")
		return
	}
	if s.setting(MaterialsCredproxyURLKey) == "" && s.MaterialsText == nil {
		refuseJSON(w, http.StatusServiceUnavailable, "text_off", "文案通道没有配置（"+MaterialsCredproxyURLKey+"）")
		return
	}
	unlock := materialsLock(p)
	defer unlock()
	base, ok := s.materialsBase(w, p, in.ID)
	if !ok {
		return
	}
	j, ok := s.materialsJobOf(w, p, base, in.Driver)
	if !ok {
		return
	}
	m := s.materialsNextRow(base, p, org)
	m.Ask, m.Change, m.Driver, m.Model = in.Message, "revise", j.drv.Name, base.Model
	s.materialsStartV2(w, m, j, "materials_revise")
}

// materialsJobOf rebuilds a job's inputs for a version of a thread.
func (s *Server) materialsJobOf(w http.ResponseWriter, p string, base store.Material, driver string) (materialJob, bool) {
	pack, ok := materialPackOf(base.Pack)
	if !ok {
		refuseJSON(w, http.StatusConflict, "unknown_pack", "这一版的场景包已经不在了")
		return materialJob{}, false
	}
	book, booked := s.materialFacts()
	if !booked {
		refuseJSON(w, http.StatusServiceUnavailable, "facts_unset", "事实库未配置")
		return materialJob{}, false
	}
	prod, ok := book.product(base.Product)
	if !ok {
		refuseJSON(w, http.StatusConflict, "unknown_product", "事实库里已经没有这个产品："+base.Product)
		return materialJob{}, false
	}
	if driver == "" {
		driver = base.Driver
	}
	drv, err := materialDriverOf(driver)
	if err != nil {
		if driver != base.Driver {
			refuseJSON(w, http.StatusBadRequest, "unknown_driver", err.Error())
			return materialJob{}, false
		}
		name, _ := s.materialsDefaultDriver(p)
		drv, _ = materialDriverOf(name)
	}
	sections, _, _ := materialPlan(pack, prod)
	b := base
	return materialJob{pack: pack, prod: prod, sections: sections, drv: drv, base: &b}, true
}

// materialsNextRow is a new version of base's thread, carrying what it keeps.
func (s *Server) materialsNextRow(base store.Material, p, org string) store.Material {
	v, err := s.Store.MaterialNextVersion(p, base.Thread)
	if err != nil || v <= base.Version {
		v = base.Version + 1
	}
	return store.Material{ID: materialsNewID(), Principal: p, OrgID: org, Kind: store.MaterialImage, Pack: base.Pack,
		Product: base.Product, Topic: base.Topic, Driver: base.Driver, Model: base.Model, State: store.MaterialRunning,
		Width: base.Width, Height: base.Height, Created: time.Now(), CopyJSON: base.CopyJSON, Prompt: base.Prompt,
		TextModel: s.materialsTextModel(s.setting(MaterialsTextEngineKey)), Mode: base.Mode, Thread: base.Thread,
		Version: v, Parent: base.ID, HTML: base.HTML, BgFrom: base.BgFrom}
}

// materialsStartV2 files the row and starts its job: 202 with the row.
func (s *Server) materialsStartV2(w http.ResponseWriter, m store.Material, j materialJob, audit string) {
	if err := s.Store.AddMaterial(m); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.chatAudit(m.Principal, audit, m.Pack+" "+m.Product+" "+m.Mode+" "+m.ID)
	go s.materialsJobV2(m, j)
	book, _ := s.materialFacts()
	writeJSON(w, http.StatusAccepted, materialItemOf(book, m))
}

// materialsRevertPost makes a new version that is an earlier one again: its
// design, picture and rendered bytes reused — nothing is called.
func (s *Server) materialsRevertPost(w http.ResponseWriter, r *http.Request, p, org string) {
	var in struct {
		ID string `json:"id"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, 4<<10)).Decode(&in); err != nil {
		refuseJSON(w, http.StatusBadRequest, "invalid_argument", "body is {id}")
		return
	}
	unlock := materialsLock(p)
	defer unlock()
	base, ok := s.materialsBase(w, p, in.ID)
	if !ok {
		return
	}
	m := s.materialsNextRow(base, p, org)
	m.Change, m.Ask = "revert", fmt.Sprintf("退回到 v%d", base.Version)
	if err := s.Store.AddMaterial(m); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	m.S3Key, m.Content, m.Mime, m.Size, m.Checks = base.S3Key, base.Content, base.Mime, base.Size, base.Checks
	m.Reply, m.State = fmt.Sprintf("已退回到 v%d 的样子", base.Version), store.MaterialDone
	s.materialsWork(&m)
	if err := s.Store.FinishMaterial(m, time.Now()); err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	s.chatAudit(p, "materials_revert", m.Thread+" v"+fmt.Sprint(base.Version)+" "+m.ID)
	book, _ := s.materialFacts()
	got, err := s.Store.Material(p, m.ID)
	if err != nil {
		got = m
	}
	writeJSON(w, http.StatusOK, materialItemOf(book, got))
}

// materialsThreadGet lists a thread's versions, oldest first.
func (s *Server) materialsThreadGet(w http.ResponseWriter, p, thread string) {
	rows, err := s.Store.MaterialThread(p, thread)
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if len(rows) == 0 {
		refuseJSON(w, http.StatusNotFound, "not_found", "没有这件成品")
		return
	}
	book, _ := s.materialFacts()
	out := make([]materialItem, 0, len(rows))
	for _, m := range rows {
		out = append(out, materialItemOf(book, m))
	}
	writeJSON(w, http.StatusOK, map[string]any{"thread": thread, "items": out})
}

// materialsRedrawPost is 换模型重出 on a v2 piece: a new version, the same
// design, a picture from driver.
func (s *Server) materialsRedrawPost(w http.ResponseWriter, p, org, id, driver string) {
	drv, err := materialDriverOf(driver)
	if err != nil {
		refuseJSON(w, http.StatusBadRequest, "unknown_driver", err.Error())
		return
	}
	if ok, why := drv.readyWhy(s, p); !ok {
		refuseJSON(w, http.StatusServiceUnavailable, "driver_off", drv.Label+" 现在用不了（"+why+"），换一个模型或联系管理员")
		return
	}
	unlock := materialsLock(p)
	defer unlock()
	base, ok := s.materialsBase(w, p, id)
	if !ok {
		return
	}
	if base.Prompt == "" {
		refuseJSON(w, http.StatusConflict, "no_picture", "这一版是纯代码，没有配图可换：在对话里说「加一张图」")
		return
	}
	lim, err := s.materialsLimitOf(p, store.MaterialImage, time.Now())
	if err != nil {
		httpError(w, http.StatusInternalServerError, err.Error())
		return
	}
	if lim.Used >= lim.Limit {
		writeJSON(w, http.StatusTooManyRequests, map[string]any{"code": "daily_limit",
			"error": fmt.Sprintf("今天的图片额度用完了（%d/%d 张），北京时间明天 0 点恢复", lim.Used, lim.Limit), "limit": lim})
		return
	}
	j, ok := s.materialsJobOf(w, p, base, drv.Name)
	if !ok {
		return
	}
	m := s.materialsNextRow(base, p, org)
	m.Change, m.Ask, m.Driver, m.Model = "redraw", "换 "+drv.Label+" 重画配图", drv.Name, drv.model(s)
	s.materialsStartV2(w, m, j, "materials_redraw")
}

// materialFixedNote adds to a conversation's reply what the fix round changed
// after the model wrote it — the reply was written before the check, so «二维码
// 仍在右下角» must not stand when the check had to put the QR code back.
func materialFixedNote(reply string, before, after []materialIssue) string {
	left := map[string]bool{}
	for _, i := range after {
		left[i.Code] = true
	}
	var done []string
	seen := map[string]bool{}
	for _, i := range before {
		if left[i.Code] || seen[i.Code] {
			continue
		}
		seen[i.Code] = true
		if w := materialFixWords[i.Code]; w != "" {
			done = append(done, w)
		}
	}
	if len(done) == 0 {
		return reply
	}
	return reply + "（体检后自动修正：" + strings.Join(done, "、") + "）"
}

var materialFixWords = map[string]string{
	"missing_qr": "补回二维码", "qr_small": "放大二维码", "overlap_qr": "让开二维码",
	"overflow": "收住溢出的文字", "clipped": "收住被裁的文字", "font_small": "加大过小的字",
	"safe_margin": "收回出界的内容", "overlap_mark": "让开署名", "missing_title": "补回主标题",
	"stray_number": "删掉事实库外的数字", "unknown_placeholder": "去掉不存在的占位符",
}
