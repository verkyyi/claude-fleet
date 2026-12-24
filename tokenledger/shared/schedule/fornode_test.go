package schedule

import (
	"encoding/json"
	"os"
	"reflect"
	"regexp"
	"strings"
	"testing"
)

// nodeFields is bin/fleet_schedule.py's FIELDS: what a login's runtime accepts
// in a spec — one key more and it refuses the whole schedule.
func nodeFields(t *testing.T) map[string]bool {
	t.Helper()
	b, err := os.ReadFile("../../../bin/fleet_schedule.py")
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(`(?m)^FIELDS\s*=\s*\{([^}]*)\}`).FindSubmatch(b)
	if m == nil {
		t.Fatal("bin/fleet_schedule.py: no FIELDS = {...} line")
	}
	out := map[string]bool{}
	for _, q := range regexp.MustCompile(`'([a-z_]+)'`).FindAllSubmatch(m[1], -1) {
		out[string(q[1])] = true
	}
	if len(out) == 0 {
		t.Fatal("FIELDS parsed empty")
	}
	return out
}

// full is a Spec with every field set to a non-zero value, so json.Marshal
// writes every key (omitempty or not).
func full() Spec {
	var s Spec
	v := reflect.ValueOf(&s).Elem()
	for i := 0; i < v.NumField(); i++ {
		f := v.Field(i)
		switch f.Kind() {
		case reflect.String:
			f.SetString("x")
		case reflect.Bool:
			f.SetBool(true)
		case reflect.Int, reflect.Int64:
			f.SetInt(1)
		case reflect.Slice:
			f.Set(reflect.ValueOf([]string{"x"}))
		case reflect.Struct:
			for j := 0; j < f.NumField(); j++ {
				if f.Field(j).Kind() == reflect.Bool {
					f.Field(j).SetBool(true)
				}
			}
		}
	}
	return s
}

func keys(t *testing.T, s Spec) map[string]bool {
	t.Helper()
	b, _ := json.Marshal(s)
	var m map[string]any
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	out := map[string]bool{}
	for k := range m {
		out[k] = true
	}
	return out
}

// Every json field of Spec is either one a login's runtime accepts (the node's
// FIELDS) or RunnerOnly, which ForNode never sends: a field added for one
// runtime alone (#5836's engine) must not make the other refuse the task.
func TestSpecFieldsNodeOrRunnerOnly(t *testing.T) {
	node := nodeFields(t)
	runner := map[string]bool{}
	for _, k := range RunnerOnly {
		runner[k] = true
		if node[k] {
			t.Errorf("%q is both in the node's FIELDS and RunnerOnly", k)
		}
	}
	all := keys(t, full())
	for k := range all {
		if !node[k] && !runner[k] {
			t.Errorf("Spec field %q is neither in bin/fleet_schedule.py FIELDS nor schedule.RunnerOnly (a runtime would refuse the whole schedule)", k)
		}
	}
	for k := range runner {
		if !all[k] {
			t.Errorf("RunnerOnly names %q, which Spec has no json field for", k)
		}
	}
	sent := keys(t, ForNode(full()))
	for k := range sent {
		if !node[k] {
			t.Errorf("ForNode still sends %q, which the node's FIELDS refuses", k)
		}
	}
	for k := range runner {
		if sent[k] {
			t.Errorf("ForNode sends runner-only %q", k)
		}
	}
}

// ForNode touches nothing but the runner-only fields.
func TestForNodeKeepsTheRest(t *testing.T) {
	s := full()
	got := ForNode(s)
	s.Site, s.Engine, s.EngineSet, s.Profile, s.Notify = "", "", false, "", ""
	if !reflect.DeepEqual(got, s) {
		t.Fatalf("ForNode changed more than the runner-only fields:\n got %+v\nwant %+v", got, s)
	}
	if b, _ := json.Marshal(ForNode(Spec{Engine: "full", EngineSet: true, Site: "global", Profile: "daily@1"})); strings.Contains(string(b), "engine") || strings.Contains(string(b), "site") || strings.Contains(string(b), "profile") {
		t.Fatal(string(b))
	}
}
