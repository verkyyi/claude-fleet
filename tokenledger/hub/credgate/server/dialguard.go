package server

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strings"
	"syscall"
	"time"
)

// A remote source's URL is named by a caller holding sources:admin; the core
// then dials it (CRED-GATEWAY.md §7 ⑤b 第 6 条). The guard is at the dial —
// the address the connection is actually made to, after every DNS answer and
// redirect — never at the name: a name that resolves to a public address
// when checked and to an inner one when dialled is still refused.

// ErrDialRefused is a dial to an address the guard does not allow.
var ErrDialRefused = errors.New("credgate: the remote source's address is not a public one")

// innerNets are the addresses a remote source may not reach unless the
// operator allows them: private, loopback, link-local (the cloud metadata
// endpoints with it), shared (CGNAT), unspecified, multicast and the IPv6
// equivalents.
var innerNets = func() []*net.IPNet {
	var out []*net.IPNet
	for _, c := range []string{
		"0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
		"192.0.0.0/24", "192.168.0.0/16", "198.18.0.0/15", "224.0.0.0/4", "240.0.0.0/4",
		"::/128", "::1/128", "fc00::/7", "fe80::/10", "ff00::/8", "64:ff9b::/96",
	} {
		_, n, _ := net.ParseCIDR(c)
		out = append(out, n)
	}
	return out
}()

// ParseCIDRs reads a comma list of CIDRs (a bare address is its /32 or /128).
func ParseCIDRs(list string) ([]*net.IPNet, error) {
	var out []*net.IPNet
	for _, f := range strings.Split(list, ",") {
		f = strings.TrimSpace(f)
		if f == "" {
			continue
		}
		if !strings.Contains(f, "/") {
			ip := net.ParseIP(f)
			if ip == nil {
				return nil, fmt.Errorf("%q: not an address or a CIDR", f)
			}
			bits := 128
			if ip.To4() != nil {
				ip, bits = ip.To4(), 32
			}
			out = append(out, &net.IPNet{IP: ip, Mask: net.CIDRMask(bits, bits)})
			continue
		}
		_, n, err := net.ParseCIDR(f)
		if err != nil {
			return nil, fmt.Errorf("%q: %v", f, err)
		}
		out = append(out, n)
	}
	return out, nil
}

// DialAllowed is whether ip may be dialled: a public address, or one inside
// an allowed CIDR.
func DialAllowed(ip net.IP, allow []*net.IPNet) bool {
	if v4 := ip.To4(); v4 != nil {
		ip = v4
	}
	for _, n := range allow {
		if n.Contains(ip) {
			return true
		}
	}
	for _, n := range innerNets {
		if n.Contains(ip) {
			return false
		}
	}
	return true
}

// GuardedClient is an HTTP client for remote sources: no proxy from the
// environment, every connection's address checked as it is dialled.
func GuardedClient(allow []*net.IPNet) *http.Client {
	d := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second,
		Control: func(_, address string, _ syscall.RawConn) error {
			host, _, err := net.SplitHostPort(address)
			if err != nil {
				return ErrDialRefused
			}
			ip := net.ParseIP(host)
			if ip == nil || !DialAllowed(ip, allow) {
				return fmt.Errorf("%w (%s)", ErrDialRefused, host)
			}
			return nil
		}}
	tr := &http.Transport{
		Proxy: nil,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			return d.DialContext(ctx, network, addr)
		},
		ForceAttemptHTTP2:     true,
		TLSHandshakeTimeout:   10 * time.Second,
		ResponseHeaderTimeout: 30 * time.Second,
		MaxIdleConns:          16,
		IdleConnTimeout:       90 * time.Second,
	}
	return &http.Client{Transport: tr}
}
