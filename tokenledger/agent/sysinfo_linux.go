package agent

import (
	"bufio"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// readSysInfo reads /proc: loadavg, and MemAvailable (the kernel's own
// estimate of what can be allocated without swapping).
func readSysInfo() sysInfo {
	var si sysInfo
	if b, err := os.ReadFile("/proc/loadavg"); err != nil {
		si.unread("load", err.Error())
	} else if f := strings.Fields(string(b)); len(f) == 0 {
		si.unread("load", "/proc/loadavg: empty")
	} else if si.Load1, err = strconv.ParseFloat(f[0], 64); err != nil {
		si.unread("load", "/proc/loadavg: "+err.Error())
	}
	f, err := os.Open("/proc/meminfo")
	if err != nil {
		si.unread("mem", err.Error())
		return si
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		fields := strings.Fields(sc.Text())
		if len(fields) < 2 {
			continue
		}
		kb, err := strconv.ParseUint(fields[1], 10, 64)
		if err != nil {
			continue
		}
		switch fields[0] {
		case "MemTotal:":
			si.MemTotal = kb << 10
		case "MemAvailable:":
			si.MemFree = kb << 10
		}
	}
	if si.MemTotal == 0 {
		si.unread("mem", "/proc/meminfo: no MemTotal")
		return si
	}
	if total, free, ok := cgroupMem(cgroupDir); ok && total < si.MemTotal {
		si.MemTotal, si.MemFree = total, free
	}
	return si
}

// cgroupDir is the cgroup v2 directory a container sees as its own (a
// variable for tests).
var cgroupDir = "/sys/fs/cgroup"

// cgroupMem is a container's memory against its own limit (claude-fleet#5789):
// /proc/meminfo inside a pod is the NODE's, so a person's pod limited to 3 GiB
// on a 15 GiB k3s node was placed by «11.5/15 GiB free». total is memory.max;
// free is what is left once the cgroup's file page cache (active_file +
// inactive_file in memory.stat — reclaimed before anything is OOM-killed) is
// taken off memory.current: the cgroup's MemAvailable. ok = false when there is
// no limit ("max"), no cgroup v2 files (a host's root cgroup has no
// memory.max), or a value that does not parse — the caller keeps /proc's.
func cgroupMem(dir string) (total, free uint64, ok bool) {
	rd := func(name string) (uint64, bool) {
		b, err := os.ReadFile(filepath.Join(dir, name))
		if err != nil {
			return 0, false
		}
		v, err := strconv.ParseUint(strings.TrimSpace(string(b)), 10, 64)
		return v, err == nil
	}
	lim, ok1 := rd("memory.max")
	cur, ok2 := rd("memory.current")
	if !ok1 || !ok2 || lim == 0 {
		return 0, 0, false
	}
	var cache uint64
	if b, err := os.ReadFile(filepath.Join(dir, "memory.stat")); err == nil {
		for _, ln := range strings.Split(string(b), "\n") {
			f := strings.Fields(ln)
			if len(f) != 2 || (f[0] != "active_file" && f[0] != "inactive_file") {
				continue
			}
			if v, err := strconv.ParseUint(f[1], 10, 64); err == nil {
				cache += v
			}
		}
	}
	used := uint64(0)
	if cur > cache {
		used = cur - cache
	}
	if used < lim {
		free = lim - used
	}
	return lim, free, true
}
