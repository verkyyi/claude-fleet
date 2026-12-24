package schedule

import (
	"encoding/json"
	"strings"
	"testing"
)

// No list is absent on the wire (what an older runtime takes); an empty one is
// not: it means only the fleet's own servers.
func TestMCPOnTheWire(t *testing.T) {
	for _, c := range []struct {
		mcp  []string
		want string
	}{{nil, ""}, {[]string{}, `"mcp":[]`}, {[]string{"space", "github"}, `"mcp":["space","github"]`}} {
		b, _ := json.Marshal(ForNode(Spec{MCP: c.mcp}))
		if c.want == "" && strings.Contains(string(b), "mcp") || !strings.Contains(string(b), c.want) {
			t.Errorf("%v: %s; want %q", c.mcp, b, c.want)
		}
		var back Spec
		if err := json.Unmarshal(b, &back); err != nil || (back.MCP == nil) != (c.mcp == nil) {
			t.Errorf("%v did not survive the wire: %v %v", c.mcp, back.MCP, err)
		}
	}
}

func TestMCPNames(t *testing.T) {
	base := Spec{ID: "schedule-a", Revision: 1, Name: "n", Prompt: "p", At: "08:00", Timezone: "Asia/Shanghai"}
	for _, c := range []struct {
		mcp []string
		ok  bool
	}{{nil, true}, {[]string{}, true}, {[]string{"space", "mcp-image", "a.b_c"}, true},
		{[]string{"a,b"}, false}, {[]string{"$(x)"}, false}, {[]string{""}, false}, {[]string{"none"}, false},
		{[]string{"*"}, false}, {[]string{"a", "a"}, false}, {make([]string, MaxMCP+1), false}} {
		s := base
		s.MCP = c.mcp
		if _, err := Validate(s); (err == nil) != c.ok {
			t.Errorf("%q: %v; want ok %v", c.mcp, err, c.ok)
		}
	}
	s := base
	s.Agent, s.Profile, s.MCP = "codex", "brief@1", []string{}
	if _, err := Validate(s); err == nil {
		t.Error("a cloud profile took an MCP list")
	}
}
