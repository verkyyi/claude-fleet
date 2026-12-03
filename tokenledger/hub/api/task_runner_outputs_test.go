package api

import (
	"context"
	"encoding/base64"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/objstore"
)

// runnerTurnWithOutputs runs one turn of a new task of pAlice that hands in outputs.
func runnerTurnWithOutputs(t *testing.T, h *harness, tok, key string, outputs []any) string {
	t.Helper()
	id := runnerNewTask(t, h, pAlice, key, "make a chart")
	if got := runnerClaim(t, h, tok, "r1", 4); len(got) != 1 {
		t.Fatalf("claimed %v", got)
	}
	st, res := svcDo(t, h, http.MethodPost, TaskRunnerPath+id+"/result", tok, map[string]any{"runner": "r1", "ok": true,
		"final": "done", "outputs": outputs})
	if st != http.StatusOK {
		t.Fatalf("result: %d %v", st, res)
	}
	return id
}

func runnerOutputFiles(t *testing.T, h *harness, id string) []map[string]any {
	t.Helper()
	rd, err := h.srv.CallSessionTool(agentReq(pAlice), "session_read", map[string]any{"id": id})
	if err != nil {
		t.Fatal(err)
	}
	got, _ := rd.(map[string]any)["output_files"].([]map[string]any)
	return got
}

func TestTaskRunnerOutputsInPostgres(t *testing.T) {
	h, tok := runnerRig(t)
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	png := []byte{0x89, 'P', 'N', 'G', 0, 1, 2}
	id := runnerTurnWithOutputs(t, h, tok, "o1", []any{
		map[string]any{"path": "chart.png", "data": base64.StdEncoding.EncodeToString(png)},
		map[string]any{"path": "../escape.txt", "data": "eA=="},
		map[string]any{"path": "huge.bin", "data": base64.StdEncoding.EncodeToString(make([]byte, taskRunnerOutputsPG+1))},
	})
	files := runnerOutputFiles(t, h, id)
	if len(files) != 1 || files[0]["path"] != "chart.png" || files[0]["size"] != int64(len(png)) {
		t.Fatalf("output_files %v", files)
	}
	url := files[0]["url"].(string)
	if !strings.Contains(url, AppPrefix+"/s/"+id+"/o/") {
		t.Fatalf("a Postgres output's link %q is not the task's page", url)
	}
	// the owner downloads it; another person gets the 404
	n := runnerTaskID(t, id)
	oid := mustOutputID(t, url)
	for who, want := range map[string]int{pAlice: 200, pBob: 404} {
		w := httptest.NewRecorder()
		r := httptest.NewRequest(http.MethodGet, url, nil).WithContext(withPrincipal(context.Background(), who))
		h.srv.serveRunnerOutput(w, r, n, oid)
		if w.Code != want || (want == 200 && w.Body.String() != string(png)) {
			t.Fatalf("%s GET output = %d", who, w.Code)
		}
	}
	rd, _ := h.srv.CallSessionTool(agentReq(pAlice), "session_read", map[string]any{"id": id})
	var notes []string
	for _, turn := range rd.(map[string]any)["turns"].([]map[string]any) {
		if turn["kind"] == "note" {
			notes = append(notes, turn["text"].(string))
		}
	}
	if len(notes) != 1 || !strings.Contains(notes[0], "2 output file(s) were not kept") {
		t.Fatalf("no note of what was dropped: %v", notes)
	}
}

func TestTaskRunnerOutputsInS3(t *testing.T) {
	var mu sync.Mutex
	objects := map[string]string{}
	s3 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasPrefix(r.Header.Get("Authorization"), "AWS4-HMAC-SHA256 ") || r.Method != http.MethodPut {
			w.WriteHeader(http.StatusForbidden)
			return
		}
		b, _ := io.ReadAll(r.Body)
		mu.Lock()
		objects[r.URL.Path] = string(b)
		mu.Unlock()
	}))
	defer s3.Close()
	h, tok := runnerRig(t)
	h.srv.RunnerBucket = &objstore.Bucket{Name: "outs", Region: "us-west-2", Endpoint: s3.URL,
		Creds: func(context.Context) (objstore.Creds, error) { return objstore.Creds{KeyID: "AKID", Secret: "s"}, nil }}
	runnerSet(t, h, TaskRunnerKey, "on", TaskRunnerPrefix+pAlice, "on")
	big := strings.Repeat("x", taskRunnerOutputsPG+10) // over Postgres' room, fine for S3
	id := runnerTurnWithOutputs(t, h, tok, "o2", []any{
		map[string]any{"path": "report/out.csv", "data": base64.StdEncoding.EncodeToString([]byte(big))}})
	key := "/outs/runner/" + id + "/t1/report/out.csv"
	if objects[key] != big {
		t.Fatalf("s3 has %v; want %s", keys(objects), key)
	}
	files := runnerOutputFiles(t, h, id)
	if len(files) != 1 {
		t.Fatalf("output_files %v", files)
	}
	url := files[0]["url"].(string)
	if !strings.HasPrefix(url, s3.URL+"/outs/runner/"+id+"/t1/report/out.csv?") || !strings.Contains(url, "X-Amz-Signature=") ||
		!strings.Contains(url, "X-Amz-Expires=3600") || files[0]["expires"] == nil {
		t.Fatalf("not a signed link: %s", url)
	}
}

func runnerTaskID(t *testing.T, ref string) int64 {
	t.Helper()
	var n int64
	for _, c := range strings.TrimPrefix(ref, "rt") {
		n = n*10 + int64(c-'0')
	}
	return n
}

func mustOutputID(t *testing.T, url string) int64 {
	t.Helper()
	i := strings.LastIndex(url, "/o/")
	return runnerTaskID(t, "rt"+url[i+3:])
}

func keys(m map[string]string) []string {
	var out []string
	for k := range m {
		out = append(out, k)
	}
	return out
}
