package api

import (
	"context"
	"errors"
	"regexp"
)

// An existing external agent may already have the final document. Give it
// the same private-page operations without consuming a cloud task or model
// tokens. No arbitrary proposal ID or task/schedule page is addressable.
// All writes pin both the approved LivePage account and the previous version.
var directPageKey = regexp.MustCompile("^lp-[a-f0-9]{32}$")

func (s *Server) runtimeDirectPage(ctx context.Context, pid string, d *runtimeDocument, action string, args map[string]any) (any, error) {
	const id = "livepage"
	ref := asString(args["profile"])
	grant := d.Profiles[ref]
	tool := map[string]string{"livepage_save": "save_private_page", "livepage_status": "page_status", "livepage_read": "read_page"}[action]
	granted := func(doc *runtimeDocument) bool {
		p := doc.Profiles[ref]
		return p.Name == id && p.ref() == ref && doc.validateProfile(p) == nil && hasString(p.Tools[id], tool)
	}
	if !granted(d) {
		return nil, errors.New("choose a connected livepage@version with this tool enabled in runtime_list")
	}
	key := asString(args["page_ref"])
	var previous *string
	var op string
	write := action == "livepage_save"
	if write {
		if e := checkFields(args, []string{"title", "html", "profile", "idempotency_key"}, "page_ref", "expected_version"); e != nil {
			return nil, e
		}
		token, e := idemKey(args)
		if e != nil {
			return nil, e
		}
		version := asString(args["expected_version"])
		if _, supplied := args["page_ref"]; !supplied {
			if _, hasVersion := args["expected_version"]; hasVersion {
				return nil, errors.New("expected_version requires page_ref")
			}
			key = "lp-" + scheduleHash("private-page", pid, token)
		} else if version == "" || len(version) > 128 {
			return nil, errors.New("send the current expected_version with page_ref")
		}
		op = scheduleHash("livepage", key, token)
		previous = &version
	} else if e := checkFields(args, []string{"profile", "page_ref"}); e != nil {
		return nil, e
	}
	if !directPageKey.MatchString(key) {
		return nil, errors.New("invalid page_ref")
	}
	c := d.Connections[id]
	p, e := s.Store.RuntimePage(pid, key)
	if e != nil || (p.Binding != "" && p.Binding != runtimePageBinding(c)) || (p.Binding == "" && (!write || *previous != "")) {
		return nil, errors.New("private page not found for this account")
	}
	if write && p.Version != *previous {
		// A lost acknowledgement may be retried with its original key.
		receipt, e := s.Store.RuntimePageOperation(pid, key, op)
		if e != nil || receipt.Binding != p.Binding || receipt.Operation != op {
			return nil, errors.New("page changed. Read the current version before updating")
		}
		out := s.runtimePageReceipt(c, receipt)
		out["page_ref"] = key
		return out, nil
	}
	c, e = s.runtimeRefresh(ctx, pid, c)
	if e != nil {
		return nil, e
	}
	allowed := func() bool {
		current, err := s.runtimeLoad(pid)
		return err == nil && granted(current) && current.Connections[id].Generation == grant.Pins[id] && ctx.Err() == nil
	}
	var params map[string]any
	if write {
		params = map[string]any{"title": args["title"], "html": args["html"]}
	}
	result, err := s.runtimeReport(ctx, pid, key, op, c, tool, params, allowed, previous)
	if err != nil || !allowed() {
		if write {
			// Return only the local handle on an ambiguous result. Do not
			// re-submit a write when a provider acknowledgement is missing.
			mark, _ := s.Store.RuntimePageOperation(pid, key, op)
			if mark.Operation == op && mark.Binding == runtimePageBinding(c) && allowed() {
				return map[string]any{"page_ref": key, "status": "unconfirmed"}, nil
			}
		}
		return nil, errors.New("LivePage did not confirm the operation. Check permission, page status and version before retrying")
	}
	out := result.(map[string]any)
	out["page_ref"] = key
	return out, nil
}
