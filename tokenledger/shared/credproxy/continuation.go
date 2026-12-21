package credproxy

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
)

const MaxCodexReferences = 4096

// ResolveBodyMax bounds a resolve callback's body on every reader (the core's
// proxy route, the hub's embedded route). It must hold a full Codex route or
// record — MaxCodexReferences digests of 64 hex characters plus JSON quoting
// and commas (67 bytes each, ≈ 275 KiB) beside the pass and the rejection —
// or a long Codex session is refused (413 code body) on every request, and no
// retry helps (claude-fleet: XK5S, 2026-12-17). TestResolveBodyMaxHoldsFullRoute
// holds the two together.
const ResolveBodyMax = 1 << 20

const CodexContinuationUnavailable = "codex_continuation_unavailable"

// References are purpose-separated SHA256 digests, never provider IDs or
// encrypted reasoning. Unknown shapes cannot establish an independent request.
type CodexRoute struct {
	Independent bool     `json:"independent,omitempty"`
	References  []string `json:"references,omitempty"`
	Unknown     bool     `json:"unknown,omitempty"`
	// Gaps says what made the route Unknown: field paths and type words
	// only, at most MaxCodexGaps of MaxCodexGapLen bytes each.
	Gaps []string `json:"gaps,omitempty"`
}

const (
	MaxCodexGaps   = 8
	MaxCodexGapLen = 96
)

// addCodexGap keeps a gap list short, unique and free of anything but a
// field path: a client-chosen key is cut and stripped to [A-Za-z0-9_.:[\]-].
func addCodexGap(gaps []string, path string) []string {
	var b strings.Builder
	for _, r := range path {
		if b.Len() >= MaxCodexGapLen {
			break
		}
		if r < 128 && (r == '_' || r == '.' || r == ':' || r == '[' || r == ']' || r == '-' ||
			(r >= '0' && r <= '9') || (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z')) {
			b.WriteRune(r)
		} else {
			b.WriteByte('?')
		}
	}
	path = b.String()
	if len(gaps) >= MaxCodexGaps || slices.Contains(gaps, path) {
		return gaps
	}
	return append(gaps, path)
}

type CodexAffinityRecord struct {
	AccountKey   string   `json:"account_key"`
	Owner        string   `json:"owner"`
	Account      string   `json:"account"`
	CredentialID string   `json:"credential_id"`
	References   []string `json:"references"`
}

type CodexRouter interface {
	ResolveCodex(context.Context, string, CodexRoute) (Resolution, error)
	RecordCodexAffinity(context.Context, string, Resolution, []string) error
}

func (h *HubResolver) ResolveCodex(ctx context.Context, pass string, route CodexRoute) (Resolution, error) {
	answer, err := h.resolveRequest(ctx, ResolveRequest{Cred: pass, Provider: Codex, Codex: &route})
	if err == nil && answer.Valid && !answer.CodexAffinityV1 {
		return Resolution{Error: CodexContinuationUnavailable, Reason: "affinity_protocol_unavailable"}, nil
	}
	return answer, err
}

func (h *HubResolver) RecordCodexAffinity(ctx context.Context, pass string, res Resolution, refs []string) error {
	answer, err := h.resolveRequest(ctx, ResolveRequest{Cred: pass, Provider: Codex, CodexRecord: &CodexAffinityRecord{
		Owner: res.Owner, Account: res.Account, CredentialID: res.CredentialID, AccountKey: CodexReference("account", res.AccountID), References: refs,
	}})
	if err == nil && (!answer.Valid || !answer.CodexAffinityV1) {
		return errors.New("continuation record refused: " + answer.Error + " " + answer.Reason)
	}
	return err
}

func CodexReference(kind, value string) string {
	sum := sha256.Sum256([]byte("fleet-codex-affinity-v1\x00" + kind + "\x00" + value))
	return hex.EncodeToString(sum[:])
}

func ValidCodexReferences(refs []string) bool {
	if len(refs) == 0 || len(refs) > MaxCodexReferences {
		return false
	}
	for _, ref := range refs {
		raw, err := hex.DecodeString(ref)
		if err != nil || len(raw) != 32 {
			return false
		}
	}
	return true
}

// codexRoute recognizes a deliberately narrow, self-contained input surface.
// New stateful fields default to unknown until their provenance is supported.
func codexRoute(r *http.Request, body []byte) CodexRoute {
	route := CodexRoute{}
	refs := map[string]bool{}
	// gap marks the request unknown and says where: a path of field names
	// and type words (never a value) that the hub logs and alerts on, so a
	// new Codex shape is added here before anyone has to report it.
	gap := func(path string) {
		route.Unknown = true
		route.Gaps = addCodexGap(route.Gaps, path)
	}
	add := func(kind string, v any) {
		if v == nil {
			return
		}
		s, ok := v.(string)
		if !ok {
			gap("ref:" + kind + ":not_string")
			return
		}
		if s != "" {
			refs[CodexReference(kind, s)] = true
		}
	}
	for _, name := range []string{"X-Codex-Turn-State", "X-Codex-Routing-Hint"} {
		for _, value := range r.Header.Values(name) {
			add("header:"+strings.ToLower(name), value)
		}
	}
	if r.URL.RawQuery != "" && !(r.Method == http.MethodGet && len(r.URL.Query()) == 1 && r.URL.Query().Get("client_version") != "") {
		gap("query")
	}
	if r.Header.Get("Content-Encoding") != "" {
		gap("content_encoding")
	}
	if r.Method == http.MethodGet {
		for ref := range refs {
			route.References = append(route.References, ref)
		}
		route.Independent = !route.Unknown && len(refs) == 0
		return route
	}
	var root map[string]any
	if !uniqueCodexJSON(body) || json.Unmarshal(body, &root) != nil || root == nil {
		gap("body")
		return route
	}
	if strings.HasSuffix(r.URL.Path, "/alpha/search") {
		if !codexSearchIndependent(root) {
			gap("search")
		}
		for ref := range refs {
			route.References = append(route.References, ref)
		}
		route.Independent = !route.Unknown && len(refs) == 0
		return route
	}
	allowed := strings.Fields("model instructions input tools tool_choice parallel_tool_calls stream store include reasoning text temperature top_p max_output_tokens max_tool_calls truncation metadata prompt_cache_key prompt_cache_retention safety_identifier service_tier background context_management previous_response_id conversation stream_options client_metadata")
	for key := range root {
		if !contains(allowed, key) {
			gap("key:" + key)
		}
	}
	if metadata, ok := root["client_metadata"].(map[string]any); ok {
		for _, name := range []string{"x-codex-turn-state", "x-codex-routing-hint"} {
			add("header:"+name, metadata[name])
		}
	}
	if root["tools"] != nil && !codexToolsIndependent(root["tools"]) {
		gap("tools")
	}

	add("id", root["previous_response_id"])
	switch v := root["conversation"].(type) {
	case nil:
	case string:
		add("id", v)
	case map[string]any:
		add("id", v["id"])
		if len(v) != 1 {
			gap("conversation")
		}
	default:
		gap("conversation")
	}
	var inputItem func(any)
	inputItem = func(value any) {
		m, ok := value.(map[string]any)
		if !ok {
			gap("input[]")
			return
		}
		typ, typeOK := m["type"].(string)
		if _, present := m["type"]; present && !typeOK {
			gap("input[].type")
		}
		switch typ {
		case "", "message", "function_call", "function_call_output", "custom_tool_call", "custom_tool_call_output", "additional_tools", "local_shell_call", "web_search_call", "tool_search_call", "tool_search_output", "reasoning", "compaction", "item_reference":
		case "agent_message":
			// Codex multi-agent v2 (T1381): one thread's message to another. Its
			// id is client-minted; a sealed payload is the provider's ciphertext
			// (the parent's collaboration call argument) and stays affinity.
			if !codexAgentMessage(m) {
				gap("input[].agent_message")
			}
			if content, ok := m["content"].([]any); ok {
				for _, part := range content {
					if p, ok := part.(map[string]any); ok && p["type"] == "encrypted_content" {
						add("encrypted", p["encrypted_content"])
					}
				}
			}
		default:
			gap("input[].type:" + typ)
		}
		// Native full client inputs carry locally minted IDs before inference.
		// Tool results identify the source by call_id; assistant/provider IDs
		// and all opaque state remain source affinity.
		for _, k := range []string{"id", "call_id"} {
			if k != "id" || !codexClientInputID(m) {
				add("id", m[k])
			}
		}
		add("encrypted", m["encrypted_content"])
		if m["tools"] != nil && !codexToolsIndependent(m["tools"]) {
			gap("input[].tools")
		}
		if (typ == "function_call_output" || typ == "custom_tool_call_output") && m["call_id"] == nil && m["id"] == nil && !codexStandaloneOutput(m) {
			gap("input[]." + typ + ":no_call_id")
		}
		if output, ok := m["output"].([]any); ok {
			inputItem(map[string]any{"type": "message", "content": output})
		}
		if typ == "item_reference" && m["id"] == nil {
			gap("input[].item_reference:no_id")
		}
		if (typ == "reasoning" || typ == "compaction") && m["id"] == nil && m["encrypted_content"] == nil {
			gap("input[]." + typ + ":no_id")
		}
		for key := range m {
			if !contains(strings.Fields("type role content id call_id name namespace arguments input output status summary encrypted_content phase tools action execution"), key) &&
				!(typ == "agent_message" && (key == "author" || key == "recipient")) {
				gap("input[].key:" + key)
			}
		}
		if content, ok := m["content"].([]any); ok {
			for _, part := range content {
				p, ok := part.(map[string]any)
				if !ok {
					gap("content[]")
					continue
				}
				switch p["type"] {
				case "input_text", "output_text":
					for k := range p {
						if !contains([]string{"type", "text", "annotations", "logprobs"}, k) {
							gap("content[]." + p["type"].(string) + ".key:" + k)
						}
					}
				case "input_image":
					u, ok := p["image_url"].(string)
					if !ok || !strings.HasPrefix(u, "data:") {
						gap("content[].input_image:not_data_url")
					}
					for k := range p {
						if !contains([]string{"type", "image_url", "detail"}, k) {
							gap("content[].input_image.key:" + k)
						}
					}
				case "input_audio":
					// Codex attaches a viewed audio file to the tool result
					// inline (Q61H, 2026-12-20). Like input_image, only the
					// client's own data: URL is self-contained.
					u, ok := p["audio_url"].(string)
					if !ok || !strings.HasPrefix(u, "data:") {
						gap("content[].input_audio:not_data_url")
					}
					for k := range p {
						if !contains([]string{"type", "audio_url"}, k) {
							gap("content[].input_audio.key:" + k)
						}
					}
				case "encrypted_content":
					if typ != "agent_message" {
						gap("content[].encrypted_content")
					} // else checked and collected above (codexAgentMessage)
				default:
					gap("content[].type:" + fmt.Sprint(p["type"]))
				}
			}
		} else if m["content"] != nil {
			if _, ok := m["content"].(string); !ok {
				gap("content")
			}
		}
	}
	switch input := root["input"].(type) {
	case nil, string:
	case []any:
		for _, item := range input {
			inputItem(item)
		}
	default:
		gap("input")
	}
	for ref := range refs {
		route.References = append(route.References, ref)
	}
	if len(refs) > MaxCodexReferences {
		gap("references:over_max")
		route.References = nil
	}
	route.Independent = !route.Unknown && len(refs) == 0
	return route
}

// codexClientInputID recognizes full, self-contained client input, never by
// ID prefix or metadata. Extra or opaque fields cannot acquire the exemption.
// Keep this surface aligned with fleet-cred-proxy.py and the shared vectors.
func codexClientInputID(m map[string]any) bool {
	if _, ok := m["id"].(string); !ok {
		return false
	}
	only := func(keys []string, obj map[string]any) bool {
		for key := range obj {
			if !contains(keys, key) {
				return false
			}
		}
		return true
	}
	if _, hasCall := m["call_id"]; m["type"] == "function_call_output" && !hasCall {
		return codexStandaloneOutput(m)
	}
	if m["type"] == "function_call_output" || m["type"] == "custom_tool_call_output" {
		// Native result IDs are client-minted. call_id remains mandatory source
		// affinity; never exempt reference-only, opaque or extended outputs.
		call, ok := m["call_id"].(string)
		if !ok || call == "" || !only([]string{"type", "id", "call_id", "output"}, m) {
			return false
		}
		return codexClientInputID(map[string]any{"id": m["id"], "role": "user", "content": m["output"]})
	}
	if m["type"] == "additional_tools" {
		return m["role"] == "developer" && only([]string{"type", "id", "role", "tools"}, m) && codexToolsIndependent(m["tools"])
	}
	if m["type"] == "agent_message" {
		return codexAgentMessage(m)
	}
	typ, ok := m["type"].(string)
	if _, present := m["type"]; present && !ok {
		return false
	}
	role, _ := m["role"].(string)
	if (typ != "" && typ != "message") || !contains([]string{"user", "developer", "system"}, role) || !only([]string{"type", "id", "role", "content"}, m) {
		return false
	}
	if _, ok := m["content"].(string); ok {
		return true
	}
	content, ok := m["content"].([]any)
	if !ok || len(content) == 0 {
		return false
	}
	for _, value := range content {
		part, ok := value.(map[string]any)
		if !ok {
			return false
		}
		switch part["type"] {
		case "input_text":
			if _, ok := part["text"].(string); !ok || !only([]string{"type", "text"}, part) {
				return false
			}
		case "input_image":
			if url, ok := part["image_url"].(string); !ok || !strings.HasPrefix(url, "data:") || !only([]string{"type", "image_url", "detail"}, part) {
				return false
			}
		case "input_audio":
			if url, ok := part["audio_url"].(string); !ok || !strings.HasPrefix(url, "data:") || !only([]string{"type", "audio_url"}, part) {
				return false
			}
		default:
			return false
		}
	}
	return true
}

// codexStandaloneOutput recognizes a Codex standalone tool output (0.177+):
// a function_call_output with NO call_id that the client puts into its own
// history to carry context — the goal objective (name goal_objective), the
// context-window hint (thread_hint), an approved plan (proposed_plan), other
// additional context — all under a namespace such as "agent". It answers no
// provider call, and the provider never emits a function_call_output, so its
// fco_ id is minted by the client (Codex assigns it when it projects the
// history) and no response can ever have carried it: collecting it as a
// source reference made the first such item answer unknown_reference on
// every later request of the conversation. Only a whole client shape is
// exempt: a name, an optional namespace and client text (or data: images);
// call_id present (even null or ""), extra fields or opaque output keep the
// id a reference. Without an id it is independent client input too. Keep it aligned with codex_standalone_output in
// fleet-cred-proxy.py.
func codexStandaloneOutput(m map[string]any) bool {
	if m["type"] != "function_call_output" {
		return false
	}
	if _, hasCall := m["call_id"]; hasCall {
		return false
	}
	for key := range m {
		if !contains([]string{"type", "id", "name", "namespace", "output"}, key) {
			return false
		}
	}
	if s, ok := m["name"].(string); !ok || s == "" {
		return false
	}
	if ns, present := m["namespace"]; present {
		if s, ok := ns.(string); !ok || s == "" {
			return false
		}
	}
	if id, present := m["id"]; present {
		if _, ok := id.(string); !ok {
			return false
		}
	}
	// the output as a client message's content (the id is checked above)
	return codexClientInputID(map[string]any{"id": "", "role": "user", "content": m["output"]})
}

// codexAgentMessage recognizes a whole Codex multi-agent v2 message (T1381):
// client-minted id, the two agent paths, and parts that are client text or one
// sealed provider payload. Anything else keeps the request unknown. Keep it
// aligned with codex_agent_message in fleet-cred-proxy.py.
func codexAgentMessage(m map[string]any) bool {
	if m["type"] != "agent_message" {
		return false
	}
	for key := range m {
		if !contains([]string{"type", "id", "author", "recipient", "content"}, key) {
			return false
		}
	}
	for _, key := range []string{"id", "author", "recipient"} {
		if s, ok := m[key].(string); !ok || s == "" {
			return false
		}
	}
	content, ok := m["content"].([]any)
	if !ok || len(content) == 0 {
		return false
	}
	for _, value := range content {
		part, ok := value.(map[string]any)
		if !ok {
			return false
		}
		switch part["type"] {
		case "input_text":
			if _, ok := part["text"].(string); !ok || len(part) != 2 {
				return false
			}
		case "encrypted_content":
			if s, ok := part["encrypted_content"].(string); !ok || s == "" || len(part) != 2 {
				return false
			}
		default:
			return false
		}
	}
	return true
}

// codexCollabSealed returns the sealed message a provider's collaboration call
// carries, else "". Codex multi-agent v2 hands it to the child as an
// agent_message's encrypted_content; it is provider ciphertext, so it is
// recorded like one. The only tool argument ever read, and only this key.
func codexCollabSealed(m map[string]any) string {
	args, ok := m["arguments"].(string)
	if m["type"] != "function_call" || m["namespace"] != "collaboration" || !ok {
		return ""
	}
	var parsed map[string]any
	if json.Unmarshal([]byte(args), &parsed) != nil {
		return ""
	}
	msg, _ := parsed["message"].(string)
	return msg
}

// Called on provider JSON only, never on user input or a tool schema. Missing
// or oversized events leave references unknown, which resolution refuses.
func codexOutputReferences(v map[string]any) ([]string, error) {
	refs := map[string]bool{}
	var visit func(any)
	visit = func(value any) {
		switch x := value.(type) {
		case map[string]any:
			if sealed := codexCollabSealed(x); sealed != "" {
				refs[CodexReference("encrypted", sealed)] = true
			}
			for k, v := range x {
				kind := ""
				if k == "id" || k == "call_id" || k == "conversation" {
					kind = "id"
				}
				if k == "encrypted_content" {
					kind = "encrypted"
				}
				if s, ok := v.(string); kind != "" && ok && s != "" {
					refs[CodexReference(kind, s)] = true
				}
				if _, ok := v.(string); !ok {
					visit(v)
				}
			}
		case []any:
			for _, v := range x {
				visit(v)
			}
		}
	}
	// Skip arbitrary tool arguments, text and metadata. Only response/item
	// envelopes supply references; nested textual JSON is never decoded but
	// for a collaboration call's sealed message (codexCollabSealed).
	if response, ok := v["response"].(map[string]any); ok {
		v = response
	}
	for _, k := range []string{"id", "output", "item", "conversation"} {
		if k == "id" || (k == "conversation" && v[k] != nil) {
			if s, ok := v[k].(string); ok {
				refs[CodexReference("id", s)] = true
				continue
			}
		}
		visit(v[k])
	}
	if len(refs) > MaxCodexReferences {
		return nil, errors.New("affinity_references_too_many")
	}
	out := make([]string, 0, len(refs))
	for ref := range refs {
		out = append(out, ref)
	}
	return out, nil
}

// Duplicate JSON keys have no portable interpretation across parsers. Reject
// them instead of classifying one value and forwarding another interpretation.
func uniqueCodexJSON(body []byte) bool {
	d := json.NewDecoder(bytes.NewReader(body))
	var value func(int) bool
	value = func(depth int) bool {
		if depth > 128 {
			return false
		}
		token, err := d.Token()
		if err != nil {
			return false
		}
		delim, ok := token.(json.Delim)
		if !ok {
			return true
		}
		switch delim {
		case '{':
			keys := map[string]bool{}
			for d.More() {
				token, err := d.Token()
				if err != nil {
					return false
				}
				key, ok := token.(string)
				if !ok || keys[key] {
					return false
				}
				keys[key] = true
				if !value(depth + 1) {
					return false
				}
			}
			end, err := d.Token()
			return err == nil && end == json.Delim('}')
		case '[':
			for d.More() {
				if !value(depth + 1) {
					return false
				}
			}
			end, err := d.Token()
			return err == nil && end == json.Delim(']')
		}
		return false
	}
	if !value(0) {
		return false
	}
	_, err := d.Token()
	return err == io.EOF
}

// codexImageToolKeys are the image_generation tool's settings: none of them
// is a provider handle. KEEP IN SYNC with bin/fleet-cred-proxy.py.
var codexImageToolKeys = strings.Fields("type model n quality size output_format output_compression background moderation partial_images input_fidelity")

// Function/custom definitions and namespaces contain local tool schemas, not
// provider-side file or vector-store handles. Other tool families need their
// own reference handling before they can establish independence.
func codexToolsIndependent(value any) bool {
	tools, ok := value.([]any)
	if !ok {
		return false
	}
	for _, value := range tools {
		tool, ok := value.(map[string]any)
		if !ok {
			return false
		}
		switch tool["type"] {
		case "function", "custom":
		case "namespace":
			if !codexToolsIndependent(tool["tools"]) {
				return false
			}
		case "web_search", "web_search_preview":
			for key := range tool {
				if !contains([]string{"type", "filters", "user_location", "search_context_size", "external_web_access"}, key) {
					return false
				}
			}
		case "image_generation":
			// The hosted image tool (Codex CLI's image_generation feature, the
			// materials desk's codex-image driver): settings only. An edit mask
			// can name a provider file (input_image_mask.file_id), so it stays
			// unknown until its provenance is handled.
			for key := range tool {
				if !contains(codexImageToolKeys, key) {
					return false
				}
			}
		default:
			return false
		}
	}
	return true
}
