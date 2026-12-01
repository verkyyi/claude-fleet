//go:build !linux && !darwin

package api

import "errors"

func statBoxDisk(string) (boxDiskUsage, error) {
	return boxDiskUsage{}, errors.New("statfs: not on this platform")
}
