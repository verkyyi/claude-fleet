package api

import (
	"context"
	"encoding/base64"
	"fmt"
	"log"
	"mime"
	"net/http"
	"os"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/objstore"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A runner task's outputs (docs/dev/TASK-RUNNER.md «Outputs»): the files a
// turn left under outputs/, any bytes. With fleet.task_runner.bucket set the
// hub puts each in that S3 bucket (its own credentials: the box role through
// IMDS, else AWS_* in its environment) under runner/rt<n>/t<turn>/<path> — the
// bucket's lifecycle rule ends them after 30 days — and session_read hands a
// signed link (1 h). With no bucket they are kept in Postgres (at most
// taskRunnerOutputsPG together, else dropped with a note) and the link is the
// task's page, which only its owner opens. Rows go after 30 days either way.
const (
	TaskRunnerBucketKey       = "fleet.task_runner.bucket"
	TaskRunnerBucketRegionKey = "fleet.task_runner.bucket_region"
	taskRunnerOutputsMax      = 20
	taskRunnerOutputBytes     = 25 << 20
	taskRunnerOutputsPG       = 2 << 20
	taskRunnerOutputsKeep     = 30 * 24 * time.Hour
	taskRunnerOutputLinkTTL   = time.Hour
	taskRunnerOutputPrefix    = "runner/"
)

func init() {
	taskRunnerSettingKeys[TaskRunnerBucketKey] = true
	taskRunnerSettingKeys[TaskRunnerBucketRegionKey] = true
	hubSettings[TaskRunnerBucketKey] = hubSetting{def: "",
		help: "the S3 bucket the hub keeps task-runner outputs in (runner/…, with a 30-day lifecycle rule; the hub's own AWS credentials, the box role); empty = Postgres, small outputs only",
		check: func(_ *Server, v string) (string, string) {
			v = strings.TrimSpace(v)
			if v != "" && !s3BucketRE(v) {
				return "", TaskRunnerBucketKey + " is an S3 bucket name, or empty"
			}
			return v, ""
		}}
	hubSettings[TaskRunnerBucketRegionKey] = hubSetting{def: "",
		help: "the region of " + TaskRunnerBucketKey + "; empty = the hub's AWS_REGION, else us-east-1",
		check: func(_ *Server, v string) (string, string) {
			v = strings.TrimSpace(v)
			for _, c := range v {
				if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
					return "", TaskRunnerBucketRegionKey + " is an AWS region (us-east-1), or empty"
				}
			}
			return v, ""
		}}
}

func s3BucketRE(v string) bool {
	if len(v) < 3 || len(v) > 63 {
		return false
	}
	for i, c := range v {
		ok := c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || (c == '-' || c == '.') && i > 0 && i < len(v)-1
		if !ok {
			return false
		}
	}
	return true
}

// runnerBuckets keeps one client per (bucket, region), so its credentials stay
// cached across turns.
var runnerBuckets sync.Map

// runnerBucket is the outputs bucket, nil when none is set.
func (s *Server) runnerBucket() *objstore.Bucket {
	if s.RunnerBucket != nil {
		return s.RunnerBucket
	}
	name := strings.TrimSpace(s.setting(TaskRunnerBucketKey))
	if name == "" {
		return nil
	}
	region := strings.TrimSpace(s.setting(TaskRunnerBucketRegionKey))
	if region == "" {
		region = os.Getenv("AWS_REGION")
	}
	if region == "" {
		region = "us-east-1"
	}
	k := name + "@" + region
	if b, ok := runnerBuckets.Load(k); ok {
		return b.(*objstore.Bucket)
	}
	b, _ := runnerBuckets.LoadOrStore(k, objstore.New(name, region))
	return b.(*objstore.Bucket)
}

// runnerOutputIn is one output as the runner hands it in.
type runnerOutputIn struct {
	Path string `json:"path"`
	Data string `json:"data"`
}

// keepRunnerOutputs stores a turn's outputs and says what it could not keep
// (a note for the conversation, "" when all were kept).
func (s *Server) keepRunnerOutputs(ctx context.Context, t store.RunnerTask, in []runnerOutputIn, now time.Time) string {
	bucket := s.runnerBucket()
	var keep []store.RunnerOutput
	var dropped []string
	pgBytes := 0
	for _, o := range in {
		if len(keep)+len(dropped) >= taskRunnerOutputsMax*2 {
			break
		}
		if len(keep) >= taskRunnerOutputsMax || !runnerPathRE.MatchString(o.Path) || strings.Contains("/"+o.Path+"/", "/../") || strings.Contains(o.Path, "\\") {
			dropped = append(dropped, o.Path)
			continue
		}
		data, err := base64.StdEncoding.DecodeString(o.Data)
		if err != nil || len(data) > taskRunnerOutputBytes {
			dropped = append(dropped, o.Path)
			continue
		}
		row := store.RunnerOutput{TaskID: t.ID, Turn: t.Turn, Path: o.Path, Size: int64(len(data))}
		if bucket != nil {
			key := fmt.Sprintf("%s%s/t%d/%s", taskRunnerOutputPrefix, t.Ref(), t.Turn, o.Path)
			ct := mime.TypeByExtension(path.Ext(o.Path))
			if ct == "" {
				ct = "application/octet-stream"
			}
			if err := bucket.Put(ctx, key, ct, data); err == nil {
				row.S3Key = key
				keep = append(keep, row)
				continue
			} else {
				log.Printf("task runner: %s: output %s to s3: %v", t.Ref(), o.Path, err)
			}
		}
		// no bucket, or it would not take it: Postgres, while small
		if pgBytes+len(data) > taskRunnerOutputsPG {
			dropped = append(dropped, o.Path)
			continue
		}
		pgBytes += len(data)
		row.Content = base64.StdEncoding.EncodeToString(data)
		keep = append(keep, row)
	}
	if err := s.Store.AddRunnerOutputs(keep, now); err != nil {
		log.Printf("task runner: %s: outputs: %v", t.Ref(), err)
		return "the turn's output files could not be kept"
	}
	if len(dropped) > 0 {
		return fmt.Sprintf("%d output file(s) were not kept (too big, too many, or a bad name): %s", len(dropped), clip(strings.Join(dropped, ", "), 300))
	}
	return ""
}

// runnerOutputLinks is a task's outputs as session_read lists them: each with
// a link the person can open — signed (S3, 1 h) or the task's page.
func (s *Server) runnerOutputLinks(r *http.Request, t store.RunnerTask) []map[string]any {
	outs, err := s.Store.RunnerOutputs(t.ID)
	if err != nil || len(outs) == 0 {
		return nil
	}
	bucket := s.runnerBucket()
	now := time.Now()
	list := make([]map[string]any, 0, len(outs))
	for _, o := range outs {
		m := map[string]any{"path": o.Path, "size": o.Size, "turn": o.Turn}
		if o.S3Key != "" && bucket != nil {
			if u, err := bucket.PresignGet(r.Context(), o.S3Key, path.Base(o.Path), taskRunnerOutputLinkTTL, now); err == nil {
				m["url"], m["expires"] = u, now.Add(taskRunnerOutputLinkTTL).UTC().Format(time.RFC3339)
			}
		}
		if m["url"] == nil {
			m["url"] = s.nodeHubURL(r) + runnerOutputPath(t, o.ID)
		}
		list = append(list, m)
	}
	return list
}

// runnerOutputPath is the hub's own address for one output (the owner signs in).
func runnerOutputPath(t store.RunnerTask, id int64) string {
	return AppPrefix + "/s/" + t.Ref() + "/o/" + strconv.FormatInt(id, 10)
}

// serveRunnerOutput answers /app/s/rt<n>/o/<id> for the task's owner: the
// bytes from Postgres, or a redirect to a fresh signed S3 link.
func (s *Server) serveRunnerOutput(w http.ResponseWriter, r *http.Request, id, oid int64) {
	pid := principalOf(r.Context())
	t, err := s.Store.RunnerTask(id)
	if err != nil || pid == "" || t.Principal != pid {
		http.NotFound(w, r)
		return
	}
	o, err := s.Store.RunnerOutput(id, oid)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	if o.S3Key != "" {
		b := s.runnerBucket()
		if b == nil {
			http.Error(w, "the outputs bucket is not set on this hub", http.StatusServiceUnavailable)
			return
		}
		u, err := b.PresignGet(r.Context(), o.S3Key, path.Base(o.Path), taskRunnerOutputLinkTTL, time.Now())
		if err != nil {
			http.Error(w, "could not sign the link", http.StatusServiceUnavailable)
			return
		}
		http.Redirect(w, r, u, http.StatusFound)
		return
	}
	data, err := base64.StdEncoding.DecodeString(o.Content)
	if err != nil {
		http.Error(w, "unreadable", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Content-Disposition", `attachment; filename="`+strings.ReplaceAll(path.Base(o.Path), `"`, "")+`"`)
	w.Header().Set("Content-Security-Policy", "default-src 'none'; sandbox")
	_, _ = w.Write(data)
}
