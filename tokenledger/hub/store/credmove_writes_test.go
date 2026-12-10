package store

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"reflect"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"testing"

	"github.com/verkyyi/claude-fleet/tokenledger/hub/credgate/corestore"
)

// coreWrittenTables is every table a method of corestore.Store writes on
// *Store — read off this package's source: each method's SQL literals
// (INSERT INTO / UPDATE / DELETE FROM <table>), and those of every function
// or method of the package it calls, transitively.
func coreWrittenTables(t *testing.T) map[string][]string {
	t.Helper()
	fset := token.NewFileSet()
	pkgs, err := parser.ParseDir(fset, ".", func(fi os.FileInfo) bool {
		return !strings.HasSuffix(fi.Name(), "_test.go")
	}, 0)
	if err != nil {
		t.Fatal(err)
	}
	type fn struct {
		lits  []string
		calls []string
	}
	fns := map[string]*fn{}
	for _, p := range pkgs {
		for _, f := range p.Files {
			for _, d := range f.Decls {
				fd, ok := d.(*ast.FuncDecl)
				if !ok || fd.Body == nil {
					continue
				}
				x := fns[fd.Name.Name]
				if x == nil {
					x = &fn{}
					fns[fd.Name.Name] = x
				}
				ast.Inspect(fd.Body, func(n ast.Node) bool {
					switch v := n.(type) {
					case *ast.BasicLit:
						if v.Kind == token.STRING {
							if s, err := strconv.Unquote(v.Value); err == nil {
								x.lits = append(x.lits, s)
							}
						}
					case *ast.CallExpr:
						switch c := v.Fun.(type) {
						case *ast.Ident:
							x.calls = append(x.calls, c.Name)
						case *ast.SelectorExpr:
							x.calls = append(x.calls, c.Sel.Name)
						}
					}
					return true
				})
			}
		}
	}
	write := regexp.MustCompile(`(INSERT INTO|UPDATE|DELETE FROM)\s+([a-z_][a-z0-9_]*)`)
	out := map[string][]string{}
	it := reflect.TypeOf((*corestore.Store)(nil)).Elem()
	for i := 0; i < it.NumMethod(); i++ {
		m := it.Method(i).Name
		if fns[m] == nil {
			t.Fatalf("corestore.Store.%s: no such method in hub/store", m)
		}
		seen := map[string]bool{}
		queue := []string{m}
		for len(queue) > 0 {
			n := queue[0]
			queue = queue[1:]
			if seen[n] || fns[n] == nil {
				continue
			}
			seen[n] = true
			for _, l := range fns[n].lits {
				for _, w := range write.FindAllStringSubmatch(l, -1) {
					out[w[2]] = append(out[w[2]], m)
				}
			}
			queue = append(queue, fns[n].calls...)
		}
	}
	for k := range out {
		sort.Strings(out[k])
	}
	return out
}
