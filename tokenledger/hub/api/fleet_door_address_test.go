package api

import (
	"encoding/json"
	"strconv"
	"strings"
	"testing"
	"time"
)

// Each door's own public address (BREAK-IT door-geodns-wrong-cluster): two
// clusters' doors behind ONE region-resolved name (fleet.door_address) share
// a host key, so the hub's reach check — the name resolved where the HUB
// stands, then dialled — cannot tell which door answered. The hub picked the
// pod's own cluster's door (P0D4) yet handed the client an address that, from
// the person's region, lands on the other cluster's door: 「your pod does not
// answer」. fleet.door_address.<door> is the operator's word for where that
// one door answers; set, a pod behind that door is reached there.

// doorAddrRig: two clusters, one door each, both doors' reach rows the same
// region-resolved address (what the hub saw); a pod in each cluster, both
// ends ready for the jump, the door's host key known.
func doorAddrRig(t *testing.T) (*harness, time.Time, FleetMachine, FleetMachine) {
	t.Helper()
	h := entryHarness(t)
	now := time.Now().UTC()
	sz, aws := clusterPod(t, h, "ack-sz"), clusterPod(t, h, "aws-k3s")
	setSettings(t, h, DoorKey, "fleet-door,fleet-door-aws",
		DoorClusterPrefix+"fleet-door", "ack-sz", DoorClusterPrefix+"fleet-door-aws", "aws-k3s")
	key := reachKeyLine(reachKey(t)) // one key: the doors share their Secret
	for _, d := range []string{"fleet-door", "fleet-door-aws"} {
		dnsReach(t, h, d, now, true, "203.0.113.50")
		if err := h.srv.Store.SetEntryHostKey(d, key, now); err != nil {
			t.Fatal(err)
		}
	}
	jumpReady(h, now, "fleet-door", sz)
	jumpReady(h, now, "fleet-door-aws", aws)
	own := []string{"ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAAAgQC7"}
	return h, now, FleetMachine{Hostname: sz, HostKeys: own}, FleetMachine{Hostname: aws, HostKeys: own}
}

// entryRoutesOf is m's door routes as name=host:port jump→target.
func entryRoutesOf(h *harness, m FleetMachine, now time.Time) string {
	var rs []string
	for _, r := range h.srv.withEntryReach(m, now).Routes {
		rs = append(rs, r.Name+"="+r.Host+":"+strconv.Itoa(r.Port)+" "+r.Jump+"→"+r.Target)
	}
	return strings.Join(rs, ",")
}

// The AWS door's own address set: the AWS pod's route names it (the jump
// unchanged), the console's jump line too; the other cluster's pod keeps the
// reach address byte for byte.
func TestDoorAddressPerDoor(t *testing.T) {
	h, now, sz, aws := doorAddrRig(t)
	szBefore, _ := json.Marshal(h.srv.withEntryReach(sz, now))
	setSettings(t, h, DoorAddressPrefix+"fleet-door-aws", "door-aws.example.com:2222")

	want := "entry=door-aws.example.com:2222 fleet-jump→" + aws.Hostname + ".fleet-workers.svc.cluster.local"
	if got := entryRoutesOf(h, aws, now); got != want {
		t.Fatalf("door-geodns-wrong-cluster: the aws pod is reached at %s, want %s", got, want)
	}
	if got, _ := json.Marshal(h.srv.withEntryReach(sz, now)); string(got) != string(szBefore) {
		t.Fatalf("the ack-sz pod's route moved with another door's address:\n%s\nwant\n%s", got, szBefore)
	}
	if host, port, ok := h.srv.podDoorAddress(aws.Hostname, now); !ok || host != "door-aws.example.com" || port != 2222 {
		t.Fatalf("podDoorAddress(aws) = %s %d %v", host, port, ok)
	}
	if _, _, ok := h.srv.podDoorAddress(sz.Hostname, now); ok {
		t.Fatal("podDoorAddress(sz): an address for a door nobody named")
	}
	if p := h.srv.entryPublicPort(aws.Hostname, now); p != 2222 {
		t.Fatalf("entryPublicPort(aws) = %d, want the door's own 2222", p)
	}
	// the port defaults to the entry port
	setSettings(t, h, DoorAddressPrefix+"fleet-door-aws", "door-aws.example.com")
	if got := entryRoutesOf(h, aws, now); !strings.HasPrefix(got, "entry=door-aws.example.com:"+strconv.Itoa(entryPort)+" ") {
		t.Fatalf("no port: %s", got)
	}
	// the operator's word stands with no reach row (the hub cannot always dial its own door)
	dnsReach(t, h, "fleet-door-aws", now, false, "203.0.113.50")
	if got := entryRoutesOf(h, aws, now); !strings.HasPrefix(got, "entry=door-aws.example.com:") {
		t.Fatalf("the door unreached from the hub: %s, want its own address still", got)
	}
	// a home that is not a pod never takes a door's address
	home := FleetMachine{Hostname: "home-a"}
	setSettings(t, h, DoorAddressPrefix+"home-a", "door-aws.example.com")
	if got := entryRoutesOf(h, home, now); strings.Contains(got, "door-aws") {
		t.Fatalf("home-a took a door address: %s", got)
	}
}

// No door named with an address: byte for byte as before — every pod's route
// is the reach rows', the jump line the person's name.
func TestDoorAddressUnsetAsBefore(t *testing.T) {
	h, now, sz, aws := doorAddrRig(t)
	want := "entry=203.0.113.50:" + strconv.Itoa(entryPort) + " fleet-jump→" + aws.Hostname + ".fleet-workers.svc.cluster.local"
	if got := entryRoutesOf(h, aws, now); got != want {
		t.Fatalf("unset: %s, want %s", got, want)
	}
	before := map[string]string{}
	for _, m := range []FleetMachine{sz, aws} {
		b, _ := json.Marshal(h.srv.withEntryReach(m, now))
		before[m.Hostname] = string(b)
	}
	// "" is unset, and so is a value for a machine that is no door
	setSettings(t, h, DoorAddressPrefix+"fleet-door-aws", "", DoorAddressPrefix+"fleet-door-x", "door-x.example.com")
	for _, m := range []FleetMachine{sz, aws} {
		if b, _ := json.Marshal(h.srv.withEntryReach(m, now)); string(b) != before[m.Hostname] {
			t.Fatalf("%s changed with no address for its door:\n%s\nwant\n%s", m.Hostname, b, before[m.Hostname])
		}
		if _, _, ok := h.srv.podDoorAddress(m.Hostname, now); ok {
			t.Fatalf("%s: an address with none set", m.Hostname)
		}
	}
}

func TestDoorAddressSetting(t *testing.T) {
	h := entryHarness(t)
	for _, v := range []string{"door-aws.example.com", "door-aws.example.com:22022", " Door-AWS.example.com:2222 ", "198.51.100.7", ""} {
		if code, raw := h.post(t, "/v1/fleet/settings", kvBody(DoorAddressPrefix+"fleet-door-aws", v)); code != 200 {
			t.Fatalf("%s=%q: HTTP %d %s", DoorAddressPrefix, v, code, raw)
		}
	}
	for _, v := range []string{"bad name", "door.example.com:0", "door.example.com:x", "ssh://door.example.com", "a..b"} {
		if code, _ := h.post(t, "/v1/fleet/settings", kvBody(DoorAddressPrefix+"fleet-door-aws", v)); code != 400 {
			t.Fatalf("%s=%q taken: HTTP %d", DoorAddressPrefix, v, code)
		}
	}
	if code, _ := h.post(t, "/v1/fleet/settings", kvBody(DoorAddressPrefix+"u-k3x9q2", "door.example.com")); code != 400 {
		t.Fatalf("a pod named as a door: HTTP %d", code)
	}
	// the plain fleet.door_address is still its own key
	if code, raw := h.post(t, "/v1/fleet/settings", kvBody(DoorAddressKey, "door.example.com")); code != 200 {
		t.Fatalf("%s: HTTP %d %s", DoorAddressKey, code, raw)
	}
}
