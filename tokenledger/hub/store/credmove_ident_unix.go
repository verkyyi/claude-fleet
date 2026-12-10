//go:build !windows

package store

import (
	"fmt"
	"os"
	"syscall"
)

// fileIdentity is a file's device and inode ("" when the platform has none).
func fileIdentity(fi os.FileInfo) string {
	if st, ok := fi.Sys().(*syscall.Stat_t); ok {
		return fmt.Sprintf("%d:%d", st.Dev, st.Ino)
	}
	return ""
}
