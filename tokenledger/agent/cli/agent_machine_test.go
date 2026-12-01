package cli

import (
	"os"
	"os/user"
	"path/filepath"
	"strings"
	"testing"
)

// `ccquota agent --machine` reads one <login>.env per login (claude-fleet#2333).
func TestMachineTenantsFromLoginsDir(t *testing.T) {
	me, err := user.Current()
	if err != nil || me.Uid == "0" {
		t.Skip("needs a non-root login to serve")
	}
	dir, state := t.TempDir(), t.TempDir()
	env := "# the login's agent settings\nexport CCQUOTA_TOKEN='tok-1'\nCCQUOTA_FLEET=1\nCCQUOTA_FLEET_ADMIN=1\n" +
		"FLEET_CONF_DIR=\"/x/conf\"\nCCQUOTA_FLEET_CREDS=1\nCCQUOTA_FLEET_CRED_STORE=/var/run/fleet-cred/.shared/ctl.sock\n"
	if err := os.WriteFile(filepath.Join(dir, me.Username+".env"), []byte(env), 0o600); err != nil {
		t.Fatal(err)
	}
	ts, err := machineTenants(dir, state, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(ts) != 1 {
		t.Fatalf("tenants = %d", len(ts))
	}
	c := ts[0]
	if c.Token != "tok-1" || !c.Fleet || !c.FleetAdmin || !c.FleetCreds || c.FleetCredStore == "" ||
		c.RunAs == nil || c.RunAs.Login != me.Username || c.Home != me.HomeDir ||
		c.StateDir != filepath.Join(state, me.Username) || c.FleetNodeEnvPath != "/x/conf/node.env" ||
		c.FleetNudgePath != "/x/conf/global/hub-nudge" {
		t.Fatalf("tenant = %+v", c)
	}

	// Strict (root): a token file anyone else can read is refused.
	if err := os.Chmod(filepath.Join(dir, me.Username+".env"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := machineTenants(dir, state, true); err == nil || !strings.Contains(err.Error(), "only root may read it") {
		t.Fatalf("a world-readable token file: %v", err)
	}

	// No token, no login: refused, never served half-configured.
	os.WriteFile(filepath.Join(dir, me.Username+".env"), []byte("CCQUOTA_FLEET=1\n"), 0o600)
	if _, err := machineTenants(dir, state, false); err == nil || !strings.Contains(err.Error(), "CCQUOTA_TOKEN") {
		t.Fatalf("no token: %v", err)
	}
	// An empty directory is no tenants, not an error: RunMachine refuses it
	// unless the machine opens its own logins (claude-fleet#3554)
	if ts, err := machineTenants(t.TempDir(), state, false); err != nil || len(ts) != 0 {
		t.Fatalf("an empty logins directory: %v %v, want none and no error", ts, err)
	}
	// The machine's own token comes from its root-only file the same way.
	me2 := filepath.Join(t.TempDir(), "machine.env")
	os.WriteFile(me2, []byte("CCQUOTA_TOKEN=mach-tok\nCCQUOTA_HUB_URL=https://hub.example\n"), 0o600)
	if env, err := readLoginEnv(me2, false); err != nil || env["CCQUOTA_TOKEN"] != "mach-tok" || env["CCQUOTA_HUB_URL"] != "https://hub.example" {
		t.Fatalf("machine.env = %v %v", env, err)
	}
	if !machineFlag([]string{"--hub", "x", "--machine"}) || machineFlag([]string{"--hub", "x"}) {
		t.Fatal("machineFlag")
	}
}

// A Mac's machine program never opens logins, whatever machine.env says; a
// Linux one only with FLEET_NODE_ACCOUNT_OPS=1 (claude-fleet#3210).
func TestAccountOpenerOnlyOnLinuxWhenOn(t *testing.T) {
	old := accountGOOS
	t.Cleanup(func() { accountGOOS = old })
	t.Setenv("CCQUOTA_MACHINE_OPENER", "/opt/claude-fleet/current/bin/fleet-node-linux.py")
	accountGOOS = "darwin"
	if got := accountOpener("1"); got != "" {
		t.Fatalf("darwin opener = %q; want none", got)
	}
	accountGOOS = "linux"
	if got := accountOpener(""); got != "" {
		t.Fatalf("linux, FLEET_NODE_ACCOUNT_OPS unset: opener = %q; want none", got)
	}
	if got := accountOpener("1"); got == "" {
		t.Fatal("linux, FLEET_NODE_ACCOUNT_OPS=1: no opener")
	}
}

// From the command's own entry: an empty logins directory reaches
// agent.RunMachine, which alone decides (claude-fleet#3554 — the read of the
// directory refused it first, so a person's pod never started its link).
// Without account ops it is RunMachine's refusal, not the directory read's.
func TestAgentMachineEmptyLoginsReachesRunMachine(t *testing.T) {
	t.Setenv("CCQUOTA_TOKEN", "mach-tok")
	t.Setenv("FLEET_NODE_ACCOUNT_OPS", "")
	t.Setenv("CCQUOTA_TOKEN_FD", "")
	err := runAgentMachine([]string{"--machine", "--hub", "http://127.0.0.1:1",
		"--logins", t.TempDir(), "--state", t.TempDir()})
	if err == nil || !strings.Contains(err.Error(), "no logins to serve") {
		t.Fatalf("empty logins, no account ops: %v, want RunMachine's refusal", err)
	}
	if strings.Contains(err.Error(), "lists no") {
		t.Fatalf("the directory read refused it before RunMachine: %v", err)
	}
}

// A person's pod: image-owned lists no CapRelease (""), sidecar-owned wakes the
// updater sidecar through the report directory (claude-fleet pod runtime).
func TestUpdateNowByRuntimeOwner(t *testing.T) {
	t.Setenv("FLEET_NODE_UPDATE_OWNER", "image")
	if got := updateNow("/x/state"); got != "" {
		t.Fatalf("image-owned: %q, want none", got)
	}
	t.Setenv("FLEET_NODE_UPDATE_OWNER", "sidecar")
	t.Setenv("FLEET_POD_REPORT_DIR", "/run/r")
	if got := updateNow("/x/state"); got != "/run/r/update-now" {
		t.Fatalf("sidecar-owned: %q", got)
	}
	t.Setenv("FLEET_POD_REPORT_DIR", "")
	if got := updateNow("/x/state"); got != "/run/fleet-pod-report/update-now" {
		t.Fatalf("sidecar-owned default: %q", got)
	}
}
