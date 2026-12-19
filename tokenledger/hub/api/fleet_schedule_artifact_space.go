package api

import (
	"context"
	"errors"
	"log"
	"regexp"
	"strings"
)

// The space a task's result page lives in (2026-12-19, the founder's call:
// the personal space wears the person's WeChat identity). After a run's page
// is written:
//
//   - a space Tokenman opened for the person, still wearing LivePage's
//     generated name («从容的琥珀 4070 的工作区»), is renamed once to
//     «<微信昵称>的空间» — «我的空间» when WeChat gave no name. A name the
//     person chose themselves in LivePage since is put back and kept.
//   - the page is filed under the space's «Tokenman 任务» folder, made once
//     and remembered. Every run files it again (one cheap call), so pages
//     written before this existed move in on their next run.
//
// Neither step may cost anyone a result: a failure is logged and tried again
// on the next run.
const scheduleTaskFolder = "Tokenman 任务"

var livePageAutoSpaceName = regexp.MustCompile(`^\S+ \d{4} 的工作区$`)

type spaceCall func(tool string, input map[string]any) (map[string]any, error)

// tokenmanSpaceName is the personal space's name for a person shown as nick.
func tokenmanSpaceName(nick, pid string) string {
	nick = strings.TrimSpace(strings.NewReplacer("<", "", ">", "").Replace(nick))
	if nick == "" || strings.HasPrefix(nick, "微信用户") || strings.EqualFold(nick, pid) || strings.Contains(nick, ":") {
		return "我的空间"
	}
	return clipRunes(nick, 36) + "的空间"
}

// scheduleSpaceTidy names c's space and files proposal; it reports whether c
// changed (and so must be saved).
func (s *Server) scheduleSpaceTidy(c *runtimeConnection, pid, proposal string, call spaceCall) bool {
	changed := false
	if c.Auth == "tokenman" && c.Named == "" {
		if !livePageAutoSpaceName.MatchString(c.SpaceName) {
			c.Named, changed = c.SpaceName, true // not LivePage's generated name: leave it alone
		} else {
			nick := ""
			if s.Store != nil {
				if p, e := s.Store.Principal(pid); e == nil {
					nick = p.DisplayName
				}
			}
			want := tokenmanSpaceName(nick, pid)
			if r, e := call("rename_workspace", map[string]any{"name": want}); e != nil {
				log.Printf("schedule artifact: naming %s's space: %v", pid, e)
			} else {
				prev := asString(r["previous_name"])
				if prev != "" && prev != c.SpaceName && !livePageAutoSpaceName.MatchString(prev) {
					// renamed by its owner since we last looked: theirs stands
					if _, e = call("rename_workspace", map[string]any{"name": prev}); e != nil {
						log.Printf("schedule artifact: restoring %s's space name: %v", pid, e)
					}
					want = prev
				}
				c.Named, c.SpaceName, changed = want, want, true
			}
		}
	}
	if proposal == "" {
		return changed
	}
	if c.TaskFolder == "" {
		id, e := scheduleTaskFolderID(call)
		if e != nil {
			log.Printf("schedule artifact: %s's task folder: %v", pid, e)
			return changed
		}
		c.TaskFolder, changed = id, true
	}
	if r, e := call("move_proposal", map[string]any{"proposal_id": proposal, "folder_id": c.TaskFolder}); e != nil || asString(r["folder_id"]) != c.TaskFolder {
		// the folder may be gone (deleted by its owner): find or make it again next run
		log.Printf("schedule artifact: filing %s's page: %v", pid, e)
		c.TaskFolder, changed = "", true
	}
	return changed
}

func scheduleTaskFolderID(call spaceCall) (string, error) {
	r, e := call("list_folders", map[string]any{})
	if e != nil {
		return "", e
	}
	folders, _ := r["folders"].([]any)
	for _, f := range folders {
		if m, _ := f.(map[string]any); m != nil && asString(m["name"]) == scheduleTaskFolder && asString(m["folder_id"]) != "" {
			return asString(m["folder_id"]), nil
		}
	}
	r, e = call("create_folder", map[string]any{"name": scheduleTaskFolder, "intro": "Tokenman 定时任务的结果页：一个任务一页，每次运行更新。"})
	if e != nil {
		return "", e
	}
	if id := asString(r["folder_id"]); id != "" {
		return id, nil
	}
	return "", errors.New("folder not confirmed")
}

// scheduleSpaceAfterPublish tidies the space behind c after key's page was
// written, saving what it learned on the person's runtime document.
func (s *Server) scheduleSpaceAfterPublish(ctx context.Context, pid, key string, c runtimeConnection, allowed func() bool) {
	if c.Auth == "tokenman" && !s.runtimePartnerReady() {
		return
	}
	p, e := s.Store.RuntimePage(pid, key)
	if e != nil || p.Page == "" || p.Binding != runtimePageBinding(c) {
		return
	}
	client := s.runtimeSpace(c)
	if _, e = client.rpc(ctx, "initialize", map[string]any{"protocolVersion": "2025-03-26", "capabilities": map[string]any{}, "clientInfo": map[string]string{"name": "tokenman", "version": "1"}}); e != nil {
		return
	}
	if _, e = client.rpc(ctx, "notifications/initialized", map[string]any{}); e != nil {
		return
	}
	call := func(tool string, input map[string]any) (map[string]any, error) {
		if !allowed() {
			return nil, errors.New("permission expired")
		}
		input["workspace"] = c.Workspace
		return client.tool(ctx, tool, input)
	}
	if !s.scheduleSpaceTidy(&c, pid, p.Page, call) {
		return
	}
	d, e := s.runtimeLoad(pid)
	if e != nil {
		return
	}
	cur, ok := d.Connections["livepage"]
	if !ok || cur.User != c.User || cur.Workspace != c.Workspace {
		return
	}
	cur.Named, cur.SpaceName, cur.TaskFolder = c.Named, c.SpaceName, c.TaskFolder
	d.Connections["livepage"] = cur
	if e = s.runtimeSave(pid, d); e != nil {
		log.Printf("schedule artifact: saving %s's space: %v", pid, e)
	}
}
