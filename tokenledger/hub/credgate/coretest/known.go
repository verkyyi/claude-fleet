package coretest

import "testing"

// Known is one step where the two ways answer differently by design: the
// step, where the design says so, and what differs. One line each; nothing
// else may differ (Compare).
type Known struct {
	Step string
	Doc  string
	Why  string
}

// KnownDifferences is the whole list.
var KnownDifferences = []Known{
	{"bedrock.fallback", "CRED-GATEWAY.md §7 ③c 第二轮审查 B; ④ 第三轮", "remote: the core's pushed switch, cap, profile and trial mark and the pass the proxy sent, verified on its clock; embedded: the caller's BedrockCaller record"},
	{"import-browser", "CRED-GATEWAY.md §7 ③c 留给 P2「浏览器登录导入」", "remote: ErrRemoteUnsupported"},
	{"fail.off.on", "CRED-GATEWAY.md §5.1 第 1 条 On(); §7 ④「关闭的核心」", "remote: a configured core is on (Remote.On is true); its vault routes answer vault_off"},
	{"fail.off.can-refresh", "CRED-GATEWAY.md §7 ④「关闭的核心」", "embedded: reads the nil vault (the hub asks On() first); remote: vault_off read as false"},
	{"fail.off.locked", "CRED-GATEWAY.md §7 ④「关闭的核心」", "embedded: reads the nil vault; remote: vault_off read as locked, «no key»"},
	{"fail.off.lease", "CRED-GATEWAY.md §7 ④「关闭的核心」", "embedded: reads the nil vault; remote: 503 vault_off"},
	{"fail.off.put", "CRED-GATEWAY.md §7 ④「关闭的核心」", "embedded: reads the nil vault; remote: 503 vault_off"},
	{"fail.locked.state", "CRED-GATEWAY.md §7 ⑤b 第 2 条（错误文字不过线）", "remote: the lock's reason is the fixed word and a reference; the KMS's own words stay in the core's log"},
	{"now.parse-future", "CRED-GATEWAY.md §7 ③c 第二轮审查 C", "remote: the caller's now is replaced by the core's clock"},
	{"sign.unrecorded", "CRED-GATEWAY.md §7 ③c 安全审查第 3 条", "remote: SignPass signs only a pass the core has on record (403 pass_unsignable)"},
}

// Compare holds two runs' transcripts to each other: the same steps in the
// same order, the same answers — except each step on KnownDifferences, which
// must differ (a line that no longer differs comes off the list).
func Compare(t *testing.T, embedded, remote []Line) {
	t.Helper()
	known := map[string]Known{}
	for _, k := range KnownDifferences {
		known[k.Step] = k
	}
	if len(embedded) != len(remote) {
		t.Errorf("coretest: the embedded run has %d steps, the remote run %d", len(embedded), len(remote))
	}
	hit := map[string]bool{}
	for i := 0; i < len(embedded) && i < len(remote); i++ {
		a, b := embedded[i], remote[i]
		if a.Step != b.Step {
			t.Fatalf("coretest: step %d is %q embedded, %q remote", i, a.Step, b.Step)
		}
		k, isKnown := known[a.Step]
		switch {
		case a.Got == b.Got && isKnown:
			t.Errorf("coretest: %s no longer differs (%s) — take it off KnownDifferences", a.Step, k.Doc)
		case a.Got != b.Got && !isKnown:
			t.Errorf("coretest: %s differs\n  embedded: %s\n  remote:   %s", a.Step, a.Got, b.Got)
		}
		if isKnown {
			hit[a.Step] = true
		}
	}
	for _, k := range KnownDifferences {
		if !hit[k.Step] {
			t.Errorf("coretest: known difference %s (%s) is no step of the suite", k.Step, k.Doc)
		}
	}
}
