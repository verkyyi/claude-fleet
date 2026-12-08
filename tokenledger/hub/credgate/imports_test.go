package credgate

import (
	"go/parser"
	"go/token"
	"os"
	"strconv"
	"strings"
	"testing"
)

// The core's logic depends only on its own interfaces (Store, PolicySource,
// BudgetSource, Hub) and the vault — never the hub's *store.Store. Only the
// embedded adapters may name hub/store: store.go (StoreOf, the vocabulary's
// aliases) and policy.go (the settings-backed sources). P1 ③a.
func TestCoreLogicImportsNoHubStore(t *testing.T) {
	adapters := map[string]bool{"store.go": true, "policy.go": true}
	ents, err := os.ReadDir(".")
	if err != nil {
		t.Fatal(err)
	}
	fs := token.NewFileSet()
	for _, e := range ents {
		n := e.Name()
		if !strings.HasSuffix(n, ".go") || strings.HasSuffix(n, "_test.go") || adapters[n] {
			continue
		}
		f, err := parser.ParseFile(fs, n, nil, parser.ImportsOnly)
		if err != nil {
			t.Fatal(err)
		}
		for _, im := range f.Imports {
			p, _ := strconv.Unquote(im.Path.Value)
			if strings.HasSuffix(p, "/hub/store") || strings.HasSuffix(p, "/hub/api") {
				t.Errorf("%s imports %s: core logic goes through credgate.Store / PolicySource / BudgetSource / Hub", n, p)
			}
		}
	}
}
