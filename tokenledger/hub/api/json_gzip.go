package api

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"io"
	"net/http"
	"sync"
)

// JSON answers are compressed on the way out (claude-fleet#5749): the hub's
// public egress is almost all API response bodies, and nothing between it and
// the client (traefik, the ingress) compresses them. writeJSON gzips a body
// of jsonGzipMin bytes or more when the request said it takes gzip — Go's
// http client asks for it by itself and decompresses transparently, a browser
// and node's fetch do the same, and curl / Python's urllib never ask, so
// they get the plain body as before.
//
// Only a response that goes through logRequests' writer is eligible
// (gzipJSONer): a handler that writes into a recorder of its own, to read the
// answer back, is never handed gzip bytes.

// jsonGzipMin is the body size below which compression is not worth a header.
const jsonGzipMin = 1024

// gzipJSONer is the response writer that knows whether its request takes gzip.
type gzipJSONer interface{ gzipJSON() bool }

// jsonGzipOK walks w's wrappers to the request's own writer and asks it.
func jsonGzipOK(w http.ResponseWriter) bool {
	for w != nil {
		if g, ok := w.(gzipJSONer); ok {
			return g.gzipJSON()
		}
		u, ok := w.(interface{ Unwrap() http.ResponseWriter })
		if !ok {
			return false
		}
		w = u.Unwrap()
	}
	return false
}

var gzipWriters = sync.Pool{New: func() any {
	zw, _ := gzip.NewWriterLevel(io.Discard, gzip.DefaultCompression)
	return zw
}}

// writeJSONBody writes an encoded JSON body with status: gzipped when it is
// large enough and the request takes gzip, else as it is.
func writeJSONBody(w http.ResponseWriter, status int, body []byte) error {
	if len(body) < jsonGzipMin || !jsonGzipOK(w) {
		w.WriteHeader(status)
		_, err := w.Write(body)
		return err
	}
	h := w.Header()
	h.Add("Vary", "Accept-Encoding")
	h.Set("Content-Encoding", "gzip")
	h.Del("Content-Length")
	w.WriteHeader(status)
	zw := gzipWriters.Get().(*gzip.Writer)
	defer gzipWriters.Put(zw)
	zw.Reset(w)
	if _, err := zw.Write(body); err != nil {
		return err
	}
	return zw.Close()
}

// encodeJSON is json.NewEncoder(&buf).Encode(v)'s bytes: what writeJSON has
// always sent, trailing newline included.
func encodeJSON(v any) ([]byte, error) {
	var buf bytes.Buffer
	err := json.NewEncoder(&buf).Encode(v)
	return buf.Bytes(), err
}
