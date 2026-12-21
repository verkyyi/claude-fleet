package main

import (
	"context"
	"errors"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/matrender"
)

// `ccquota materials-render` — 物料台's renderer (docs/dev/MATERIALS.md «渲染服务»):
// the hub's image, its own Deployment (deploy/k8s/base/materials-render.yaml),
// reachable only from the hub. A self-contained HTML document in, the PNG of
// its canvas and the measured layout out; no script runs, nothing leaves.
//
// The bearer: CCQUOTA_MATERIALS_RENDER_SECRET[_FILE] (the same on the hub);
// unset = none asked, the NetworkPolicy alone keeps it to the hub.
func runMaterialsRender(args []string) error {
	fs := flag.NewFlagSet("materials-render", flag.ExitOnError)
	addr := fs.String("addr", "0.0.0.0:8790", "listen address")
	chrome := fs.String("chrome", os.Getenv("CCQUOTA_MATERIALS_RENDER_CHROME"), "the Chromium binary (default: /usr/bin/chromium-browser, else chromedp's search)")
	slots := fs.Int("slots", 2, "renders at once")
	_ = fs.Parse(args)
	if *chrome == "" {
		for _, p := range []string{"/usr/bin/chromium-browser", "/usr/bin/chromium"} {
			if _, err := os.Stat(p); err == nil {
				*chrome = p
				break
			}
		}
	}
	secret := strings.TrimSpace(os.Getenv("CCQUOTA_MATERIALS_RENDER_SECRET"))
	if p := strings.TrimSpace(os.Getenv("CCQUOTA_MATERIALS_RENDER_SECRET_FILE")); p != "" {
		b, err := os.ReadFile(p)
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		secret = strings.TrimSpace(string(b))
	}
	r := &matrender.Renderer{ExecPath: *chrome, Slots: *slots}
	if err := r.Start(); err != nil {
		return err
	}
	defer r.Close()
	srv := &http.Server{Addr: *addr, Handler: matrender.Handler(r, secret), ReadHeaderTimeout: 10 * time.Second}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	go func() {
		<-ctx.Done()
		sctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		_ = srv.Shutdown(sctx)
	}()
	log.Printf("materials-render: listening on %s (bearer %v)", *addr, secret != "")
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
