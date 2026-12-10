//go:build windows

package store

import "os"

func fileIdentity(os.FileInfo) string { return "" }
