package api

import (
	"log"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"github.com/verkyyi/claude-fleet/tokenledger/shared/control"
)

// A computer's own key on its person's door list (claude-fleet#3075, EPIC
// #3067 C9). `fleet login` makes ~/.ssh/fleet-cert and the hub registers it as
// a device; with the direct door on, the same public key is put on the
// person's entry keys as an ordinary key — the keys page shows it as
// 「<device> · fleet」 — so `fleet connect`'s `entry` route lets that computer in
// at its home's entry port with no Tailscale and no relay. Revoking the device
// revokes that key too. The door is off and the hub has no cluster door ⇒
// nothing here runs.

// entryDeviceSuffix marks a key the hub put there for a device.
const entryDeviceSuffix = " · fleet"

// entryDeviceLabel is the name a device's key carries on the keys page.
func entryDeviceLabel(device string) string {
	if device == "" {
		device = "这台电脑"
	}
	return entryLabel(device + entryDeviceSuffix)
}

// deviceKeysOnDoorList: a device's key belongs on its person's door list when
// the direct door is on — or when the hub has a cluster door at all: a pod is
// reached only through that door's jump (withEntryRoutes offers it with
// fleet.entry off), which lets a key through only when it is on the list. A
// computer that signed in with `fleet login` holds that key alone (BREAK-IT
// door-jump-device-key).
func (s *Server) deviceKeysOnDoorList() bool {
	return s.entryOn() || len(s.doorMachines()) > 0
}

// entryDeviceKey puts a device's public key on pid's door list. proof is a
// scan or a web issuance — the person just proved who they are, so a key they
// once revoked on the keys page comes back; a renewal (proof=false) adds it
// only when the list never held it, so a key the person took off stays off.
// Best effort: a refusal is logged, never fatal to the sign-in.
func (s *Server) entryDeviceKey(pid, keyLine, device string, proof bool, now time.Time) {
	if s.Store == nil || !s.deviceKeysOnDoorList() || pid == "" {
		return
	}
	_, _, fp, _, err := parseEntryKey(keyLine)
	if err != nil {
		return // a key the door does not take (an RSA under 3072 bits): the relay and the tailnet still work
	}
	keys, err := s.Store.EntryKeys(pid, true)
	if err != nil {
		log.Printf("entry: keys of %s: %v", pid, err)
		return
	}
	for _, k := range keys {
		if k.FP == fp && (k.RevokedAt == nil || !proof) {
			return // live already, or taken off by the person and this is no fresh proof
		}
	}
	// The same computer signed in as someone else before (a key is one
	// person's at a time): the device is pid's now — its holder proved the key
	// to the hub, which bound it to pid — so its key moves with it, off the
	// other person's list, instead of being refused there and logged
	// (BREAK-IT door-jump-device-key-other-person). A fresh proof moves any key
	// of theirs; a renewal only the one the hub put there for a device.
	if cur, ok, err := s.Store.EntryLiveKeyByFP(fp); err != nil {
		log.Printf("entry: key %s: %v", fp, err)
		return
	} else if ok && cur.Person != pid {
		if !proof && !strings.HasSuffix(cur.Name, entryDeviceSuffix) {
			log.Printf("entry: device %s of %s: its key is on %s's list as their own (%q); a fresh scan moves it", fp, pid, cur.Person, cur.Name)
			return
		}
		if _, _, err := s.entryRevoke(entryCaller{actor: pid, person: cur.Person}, cur.ID, now); err != nil {
			log.Printf("entry: device %s of %s: take it off %s's list: %v", fp, pid, cur.Person, err)
			return
		}
		log.Printf("entry: device %s moved from %s's door list to %s's (the device is theirs now)", fp, cur.Person, pid)
	}
	if _, _, _, err := s.entryAdd(entryCaller{actor: pid, person: pid}, keyLine, entryDeviceLabel(device), now); err != nil {
		log.Printf("entry: device %s of %s: %v", fp, pid, err)
	}
}

// entryDeviceRevoke revokes every live door key of pid's with the device's
// fingerprint fp — the same key, however it got on the list.
func (s *Server) entryDeviceRevoke(pid, fp, actor string, now time.Time) {
	if s.Store == nil || !s.deviceKeysOnDoorList() || pid == "" || fp == "" {
		return
	}
	keys, err := s.Store.EntryKeys(pid, false)
	if err != nil {
		log.Printf("entry: keys of %s: %v", pid, err)
		return
	}
	for _, k := range keys {
		if k.FP != fp {
			continue
		}
		if _, _, err := s.entryRevoke(entryCaller{actor: actor, person: pid}, k.ID, now); err != nil {
			log.Printf("entry: revoke device key %s of %s: %v", fp, pid, err)
		}
	}
}

// withEntryReach adds the entry port as `entry` routes to a machine in the
// route list from reachable(machine) (C6, EntryReachable): the addresses the
// hub actually reached it at, on the port the node reported — `entry`, then
// `entry-2` … A machine whose node already names an `entry` route (its
// `entry=<host>:<port>`, amendment 3) keeps that one alone; one never
// reached gets none. The door off ⇒ the machine as it was. A person's pod
// has no address of its own: its entry is the cluster door's address
// (entryAddrMachine, as its DNS name and public port already are —
// claude-fleet#3985), whether or not the home entry port is on.
func (s *Server) withEntryReach(m FleetMachine, now time.Time) FleetMachine {
	return s.withEntryReachRelay(m, now, false)
}

// withEntryReachRelay is withEntryReach for a machine the route list also
// offers a relay to: a pod behind the door keeps its own reported host keys
// beside the door's, since a relayed login meets the pod's sshd
// (claude-fleet#4149).
func (s *Server) withEntryReachRelay(m FleetMachine, now time.Time, relay bool) FleetMachine {
	if s.Store == nil {
		return m
	}
	pod := s.podBehindDoor(m.Hostname)
	if !pod && !s.entryOn() {
		return m
	}
	for _, r := range m.Routes {
		if r.Name == "entry" {
			return m
		}
	}
	orig := m
	door := s.entryAddrMachine(m.Hostname, now)
	addrs, err := s.EntryReachable(door, now)
	if pod && door != m.Hostname {
		// the door's own address, the operator's word (BREAK-IT
		// door-geodns-wrong-cluster): it alone, whatever the hub reached
		if host, port, ok := doorOwnAddress(s.doorSettings(), door); ok {
			addrs, err = []EntryReachable{{Addr: host, Family: "name", Port: port}}, nil
		}
	}
	if err != nil || len(addrs) == 0 {
		if pod && door != m.Hostname {
			noteJumpWhy(m.Hostname, door, "", "the door "+door+" has no address the outside reached lately")
		}
		return m
	}
	var own []string
	if pod && door != m.Hostname {
		// the person's ssh meets the door first (its jump hop): the key their
		// ssh meets under fleet-<pod> is the door's, never the pod's own —
		// whatever that pod's image carried (#4127). None known ⇒ none
		// listed: ssh asks once rather than refuse on a wrong one.
		own = m.HostKeys
		m.HostKeys = nil
		if k, err := s.Store.EntryHostKey(door); err == nil && k != "" {
			m.HostKeys = control.HostKeys([]string{k})
		}
		if relay {
			m.HostKeys = control.HostKeys(append(append([]string(nil), m.HostKeys...), own...))
		}
	}
	routes := append([]FleetRoute(nil), m.Routes...)
	for i, a := range addrs {
		name := "entry"
		if i > 0 {
			name = "entry-" + strconv.Itoa(i+1)
		}
		host := strings.Trim(a.Addr, "[]")
		if !sshToken(host) && !entryReachIPv6Token(host) {
			continue
		}
		routes = append(routes, FleetRoute{Name: name, Host: host, Port: a.Port})
	}
	m.Routes = routes
	if pod && door != m.Hostname {
		// the door's jump account to the pod's own sshd (claude-fleet#4193) —
		// the only road to a pod: with no jump ready the door's bare address
		// is not offered (it was the door's per-login account, retired by
		// T643; the person's /entry page says why).
		m = s.withJump(m, door, own, now)
		jumped := false
		for _, r := range m.Routes {
			jumped = jumped || r.Jump != ""
		}
		if !jumped {
			return orig
		}
	}
	return m
}

// entryReachIPv6Token: an IPv6 literal — what sshToken (letters, digits, . - _)
// leaves out, and still safe in an ssh config / argv.
func entryReachIPv6Token(h string) bool {
	ip, err := netip.ParseAddr(h)
	return err == nil && ip.Is6() && !ip.Is4In6() && ip.Zone() == ""
}
