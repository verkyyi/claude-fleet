//go:build linux || darwin

package api

import "syscall"

func statBoxDisk(path string) (boxDiskUsage, error) {
	var st syscall.Statfs_t
	if err := syscall.Statfs(path, &st); err != nil {
		return boxDiskUsage{}, err
	}
	bs := uint64(st.Bsize)
	return boxDiskUsage{Total: uint64(st.Blocks) * bs, Avail: uint64(st.Bavail) * bs,
		Files: uint64(st.Files), Ffree: uint64(st.Ffree)}, nil
}
