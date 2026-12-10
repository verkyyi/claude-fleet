package main

import (
	"bytes"
	"strings"
	"testing"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/api"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate"
	"github.com/verkyyi/claude-fleet/tokenledger/hub/credvault"
)

// CCQUOTA_FLEET_HUB_QUOTA (claude-fleet#2169): unset or off reads nothing —
// srv.HubQuota stays nil, exactly as before; relay needs the relay URL and the
// pass key; a bad value or interval refuses to start.
func TestFleetHubQuota(t *testing.T) {
	v := &credvault.Vault{}
	for _, off := range []string{"", "off", "OFF"} {
		t.Setenv("CCQUOTA_FLEET_HUB_QUOTA", off)
		srv := &api.Server{SessionCredKey: bytes.Repeat([]byte{9}, 32)}
		t.Setenv("CCQUOTA_FLEET_CRED_RELAY_URL", "https://relay.example")
		if err := fleetHubQuota(srv, v); err != nil || srv.HubQuota != nil {
			t.Fatalf("%q: %v %#v", off, err, srv.HubQuota)
		}
	}
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA", "relay")
	srv := &api.Server{}
	t.Setenv("CCQUOTA_FLEET_CRED_RELAY_URL", "")
	if err := fleetHubQuota(srv, v); err == nil || !strings.Contains(err.Error(), "CCQUOTA_FLEET_CRED_RELAY_URL") {
		t.Fatalf("no URL: %v", err)
	}
	t.Setenv("CCQUOTA_FLEET_CRED_RELAY_URL", "https://relay.example")
	if err := fleetHubQuota(srv, v); err == nil || !strings.Contains(err.Error(), "CCQUOTA_FLEET_SESSION_CRED_KEY") {
		t.Fatalf("no key: %v", err)
	}
	srv.SessionCredKey = bytes.Repeat([]byte{9}, 32)
	if err := fleetHubQuota(srv, nil); err != nil || srv.HubQuota != nil {
		t.Fatalf("vault off: %v %#v", err, srv.HubQuota)
	}
	if err := fleetHubQuota(srv, v); err != nil || srv.HubQuota == nil || srv.HubQuota.Interval != api.DefaultHubQuotaInterval || srv.HubQuota.RelayURL != "https://relay.example" {
		t.Fatalf("on: %v %#v", err, srv.HubQuota)
	}
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA_INTERVAL", "10m")
	srv.HubQuota = nil
	if err := fleetHubQuota(srv, v); err != nil || srv.HubQuota.Interval != 10*time.Minute {
		t.Fatalf("interval: %v %#v", err, srv.HubQuota)
	}
	for _, bad := range []string{"10s", "soon"} {
		t.Setenv("CCQUOTA_FLEET_HUB_QUOTA_INTERVAL", bad)
		if err := fleetHubQuota(&api.Server{SessionCredKey: srv.SessionCredKey}, v); err == nil {
			t.Fatalf("interval %q accepted", bad)
		}
	}
	// direct: no relay URL, no pass key — the upstreams from the hub itself.
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA", "direct")
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA_INTERVAL", "")
	t.Setenv("CCQUOTA_FLEET_CRED_RELAY_URL", "")
	d := &api.Server{}
	if err := fleetHubQuota(d, v); err != nil || d.HubQuota == nil || !d.HubQuota.Direct || d.HubQuota.RelayURL != "" || d.HubQuota.Interval != api.DefaultHubQuotaInterval {
		t.Fatalf("direct: %v %#v", err, d.HubQuota)
	}
	if err := fleetHubQuota(&api.Server{}, nil); err != nil {
		t.Fatalf("direct, vault off: %v", err)
	}
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA_INTERVAL", "10s")
	if err := fleetHubQuota(&api.Server{}, v); err == nil {
		t.Fatal("direct: a short interval was accepted")
	}
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA", "node")
	if err := fleetHubQuota(srv, v); err == nil {
		t.Fatal("an unknown mode was accepted")
	}
}

// With a remote core (CRED-GATEWAY §5.6 末尾, P2b) the hub holds no credential
// to read with: core files the core's readings (HubQuota.AtCore), off reads
// nothing, direct / relay refuse to start naming the core's variable; core on
// an embedded hub refuses too.
func TestFleetHubQuotaRemote(t *testing.T) {
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA_INTERVAL", "")
	rem := &api.Server{CredRemote: &credgate.Remote{}}
	for _, off := range []string{"", "off"} {
		t.Setenv("CCQUOTA_FLEET_HUB_QUOTA", off)
		if err := fleetHubQuota(rem, nil); err != nil || rem.HubQuota != nil {
			t.Fatalf("remote %q: %v %#v", off, err, rem.HubQuota)
		}
	}
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA", "core")
	if err := fleetHubQuota(rem, nil); err != nil || rem.HubQuota == nil || !rem.HubQuota.AtCore || rem.HubQuota.Direct || rem.HubQuota.Interval != api.DefaultHubQuotaInterval {
		t.Fatalf("remote core: %v %#v", err, rem.HubQuota)
	}
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA_INTERVAL", "10s")
	if err := fleetHubQuota(&api.Server{CredRemote: &credgate.Remote{}}, nil); err == nil {
		t.Fatal("remote core: a short interval was accepted")
	}
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA_INTERVAL", "")
	for _, m := range []string{"direct", "relay"} {
		t.Setenv("CCQUOTA_FLEET_HUB_QUOTA", m)
		err := fleetHubQuota(&api.Server{CredRemote: &credgate.Remote{}}, nil)
		if err == nil || !strings.Contains(err.Error(), "CCQUOTA_CREDGATE_QUOTA=direct") {
			t.Fatalf("remote %s: %v", m, err)
		}
	}
	t.Setenv("CCQUOTA_FLEET_HUB_QUOTA", "core")
	if err := fleetHubQuota(&api.Server{}, &credvault.Vault{}); err == nil {
		t.Fatal("core on an embedded hub was accepted")
	}
}

// CCQUOTA_CREDGATE_QUOTA (the core's own reader): off by default, direct with
// an interval of at least a minute, relay refused at start.
func TestCredgateQuotaEnv(t *testing.T) {
	env := map[string]string{}
	get := func(k string) string { return env[k] }
	for _, off := range []string{"", "off", "OFF"} {
		env["CCQUOTA_CREDGATE_QUOTA"] = off
		if on, _, err := credgateQuota(get); on || err != nil {
			t.Fatalf("%q: %v %v", off, on, err)
		}
	}
	env["CCQUOTA_CREDGATE_QUOTA"] = "direct"
	if on, every, err := credgateQuota(get); !on || every != credgate.QuotaReadEvery || err != nil {
		t.Fatalf("direct: %v %v %v", on, every, err)
	}
	env["CCQUOTA_CREDGATE_QUOTA_INTERVAL"] = "2m"
	if _, every, _ := credgateQuota(get); every != 2*time.Minute {
		t.Fatalf("interval: %v", every)
	}
	for _, bad := range []string{"10s", "soon"} {
		env["CCQUOTA_CREDGATE_QUOTA_INTERVAL"] = bad
		if _, _, err := credgateQuota(get); err == nil {
			t.Fatalf("interval %q accepted", bad)
		}
	}
	env["CCQUOTA_CREDGATE_QUOTA_INTERVAL"] = ""
	env["CCQUOTA_CREDGATE_QUOTA"] = "relay"
	if _, _, err := credgateQuota(get); err == nil || !strings.Contains(err.Error(), "use direct") {
		t.Fatalf("relay: %v", err)
	}
	env["CCQUOTA_CREDGATE_QUOTA"] = "node"
	if _, _, err := credgateQuota(get); err == nil {
		t.Fatal("node accepted")
	}
}
