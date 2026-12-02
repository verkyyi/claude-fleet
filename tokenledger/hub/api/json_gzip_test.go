package api

import (
	"compress/gzip"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"
)

// A JSON answer of jsonGzipMin bytes or more goes out gzipped to a request
// that takes gzip, and as before to one that does not; a small one is never
// compressed; the request log names the bytes sent on the wire
// (claude-fleet#5749).
func TestWriteJSONGzipsLargeAnswers(t *testing.T) {
	big := map[string]string{"rows": strings.Repeat("session-row ", 400)}
	small := map[string]string{"ok": "yes"}
	var mu sync.Mutex
	var lines []string
	s := &Server{LogWriter: func(l string) { mu.Lock(); lines = append(lines, l); mu.Unlock() }}
	mux := http.NewServeMux()
	mux.HandleFunc("/big", func(w http.ResponseWriter, r *http.Request) { writeJSON(w, http.StatusOK, big) })
	mux.HandleFunc("/small", func(w http.ResponseWriter, r *http.Request) { writeJSON(w, http.StatusCreated, small) })
	// A handler that reads an answer back from its own recorder never gets gzip.
	mux.HandleFunc("/inner", func(w http.ResponseWriter, r *http.Request) {
		rec := httptest.NewRecorder()
		writeJSON(rec, http.StatusOK, big)
		if rec.Header().Get("Content-Encoding") != "" {
			t.Error("a recorder of the handler's own got a compressed body")
		}
		w.Write(rec.Body.Bytes())
	})
	ts := httptest.NewServer(s.logRequests(mux))
	defer ts.Close()
	raw := &http.Client{Transport: &http.Transport{DisableCompression: true}}
	get := func(path, ae string) (*http.Response, []byte) {
		t.Helper()
		req, _ := http.NewRequest(http.MethodGet, ts.URL+path, nil)
		if ae != "" {
			req.Header.Set("Accept-Encoding", ae)
		}
		res, err := raw.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer res.Body.Close()
		b, _ := io.ReadAll(res.Body)
		return res, b
	}
	want, _ := encodeJSON(big)

	res, body := get("/big", "gzip, deflate, br")
	if res.Header.Get("Content-Encoding") != "gzip" || !strings.Contains(res.Header.Get("Vary"), "Accept-Encoding") {
		t.Fatalf("big answer to a gzip asker: Content-Encoding %q Vary %q", res.Header.Get("Content-Encoding"), res.Header.Get("Vary"))
	}
	zr, err := gzip.NewReader(strings.NewReader(string(body)))
	if err != nil {
		t.Fatal(err)
	}
	plain, _ := io.ReadAll(zr)
	if string(plain) != string(want) {
		t.Fatal("gzipped body does not decompress to the JSON writeJSON always sent")
	}
	if len(body) >= len(want)/4 {
		t.Fatalf("compressed %d of %d bytes", len(body), len(want))
	}
	mu.Lock()
	last := lines[len(lines)-1]
	mu.Unlock()
	if !strings.HasPrefix(last, "GET /big 200 ") || !strings.HasSuffix(last, " bytes="+strconv.Itoa(len(body))) {
		t.Fatalf("log line %q does not name the %d bytes sent", last, len(body))
	}

	for _, ae := range []string{"", "identity", "gzip;q=0"} {
		res, body = get("/big", ae)
		if res.Header.Get("Content-Encoding") != "" || string(body) != string(want) {
			t.Fatalf("Accept-Encoding %q: got Content-Encoding %q, %d bytes", ae, res.Header.Get("Content-Encoding"), len(body))
		}
	}
	res, body = get("/small", "gzip")
	if res.StatusCode != http.StatusCreated || res.Header.Get("Content-Encoding") != "" || string(body) != "{\"ok\":\"yes\"}\n" {
		t.Fatalf("small answer: %d %q %q", res.StatusCode, res.Header.Get("Content-Encoding"), body)
	}
	res, body = get("/inner", "gzip")
	if res.Header.Get("Content-Encoding") != "" || string(body) != string(want) {
		t.Fatal("a body copied out of a handler's recorder changed")
	}

	// Go's own client asks for gzip and reads the plain JSON back.
	res2, err := http.Get(ts.URL + "/big")
	if err != nil {
		t.Fatal(err)
	}
	defer res2.Body.Close()
	b2, _ := io.ReadAll(res2.Body)
	if string(b2) != string(want) || !res2.Uncompressed {
		t.Fatalf("Go client: uncompressed=%v, body differs=%v", res2.Uncompressed, string(b2) != string(want))
	}
}
