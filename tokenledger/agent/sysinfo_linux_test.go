package agent

import (
	"os"
	"path/filepath"
	"testing"
)

func writeCgroup(t *testing.T, files map[string]string) string {
	t.Helper()
	d := t.TempDir()
	for n, v := range files {
		if err := os.WriteFile(filepath.Join(d, n), []byte(v), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return d
}

// claude-fleet#5789: a pod limited to 3 GiB, 2.4 GiB charged, most of it page
// cache from an unpacked transcript — free is the limit less what processes hold.
func TestCgroupMemCountsCacheFree(t *testing.T) {
	const gi = 1 << 30
	d := writeCgroup(t, map[string]string{
		"memory.max":     "3221225472\n",
		"memory.current": "2576980377\n", // 2.4 GiB
		"memory.stat":    "anon 391118848\nfile 2147483648\nactive_file 1073741824\ninactive_file 1073741824\nshmem 0\n",
	})
	total, free, ok := cgroupMem(d)
	if !ok || total != 3*gi {
		t.Fatalf("total=%d ok=%v", total, ok)
	}
	used := uint64(2576980377 - 2*gi)
	if free != 3*gi-used {
		t.Fatalf("free=%d want %d", free, 3*gi-used)
	}
}

func TestCgroupMemNoLimit(t *testing.T) {
	for name, files := range map[string]map[string]string{
		"max":     {"memory.max": "max\n", "memory.current": "100\n"},
		"missing": {"memory.current": "100\n"},
		"zero":    {"memory.max": "0\n", "memory.current": "100\n"},
	} {
		if _, _, ok := cgroupMem(writeCgroup(t, files)); ok {
			t.Errorf("%s: read as a limit", name)
		}
	}
}

func TestCgroupMemOverLimitIsZeroFree(t *testing.T) {
	d := writeCgroup(t, map[string]string{"memory.max": "1000\n", "memory.current": "1500\n"})
	total, free, ok := cgroupMem(d)
	if !ok || total != 1000 || free != 0 {
		t.Fatalf("total=%d free=%d ok=%v", total, free, ok)
	}
}

// readSysInfo takes the cgroup's figures only when its limit is under the
// node's RAM.
func TestReadSysInfoCgroupBelowNode(t *testing.T) {
	old := cgroupDir
	defer func() { cgroupDir = old }()
	cgroupDir = writeCgroup(t, map[string]string{"memory.max": "1048576\n", "memory.current": "524288\n"})
	si := readSysInfo()
	if si.MemTotal != 1048576 || si.MemFree != 524288 {
		t.Fatalf("got total=%d free=%d", si.MemTotal, si.MemFree)
	}
	cgroupDir = writeCgroup(t, map[string]string{"memory.max": "18446744073709551615\n", "memory.current": "1\n"})
	if si := readSysInfo(); si.MemTotal == 18446744073709551615 {
		t.Fatal("a limit above the node's RAM replaced it")
	}
}
