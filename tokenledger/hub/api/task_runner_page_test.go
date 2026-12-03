package api

import (
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/store"
)

// A runner row's url (/app/s/rt<n>) opens a read-only page of the task for its
// owner, and the 404 for anyone else.
func TestTaskRunnerPage(t *testing.T) {
	h, admin, user := rolesHarness(t)
	_ = h.srv.Store.EnsureRunnerTasks()
	now := time.Now()
	task, _, err := h.srv.Store.CreateRunnerTask(store.RunnerTask{Principal: "gh:200", Agent: "claude", Title: "write <b>hello</b>",
		IdemKey: "page-1", Prompt: "write hello.txt <script>x</script>"}, now)
	if err != nil {
		t.Fatal(err)
	}
	_ = h.srv.Store.AddRunnerEvents([]store.RunnerEvent{{TaskID: task.ID, Turn: 1, Role: "assistant", Kind: "message", Text: "Done."}}, now)
	hd := h.srv.Handler()
	got := consoleDo(hd, http.MethodGet, AppPrefix+"/s/"+task.Ref(), user)
	body := got.Body.String()
	if got.Code != http.StatusOK || !strings.Contains(body, "Done.") || !strings.Contains(body, task.Ref()) {
		t.Fatalf("owner GET = %d\n%s", got.Code, body)
	}
	if strings.Contains(body, "<script>x") || strings.Contains(body, "<b>hello") {
		t.Fatalf("the page does not escape the task's words:\n%s", body)
	}
	if !strings.Contains(body, `http-equiv="refresh"`) {
		t.Fatal("a queued task's page does not refresh")
	}
	for _, who := range []*http.Cookie{admin, nil} {
		if got := consoleDo(hd, http.MethodGet, AppPrefix+"/s/"+task.Ref(), who); got.Code == http.StatusOK {
			t.Fatalf("another person (%v) read the task's page: %d", who != nil, got.Code)
		}
	}
	if got := consoleDo(hd, http.MethodGet, AppPrefix+"/s/rt999999", user); got.Code != http.StatusNotFound {
		t.Fatalf("an unknown task = %d; want 404", got.Code)
	}
}
