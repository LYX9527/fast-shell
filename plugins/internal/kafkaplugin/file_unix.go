//go:build !windows

package kafkaplugin

import (
	"os"
	"strings"
	"syscall"
)

func openClientCertFile(path string) (*os.File, error) {
	if !strings.HasPrefix(path, "/") {
		return nil, Fail("INVALID_CLIENT_CERT")
	}
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(fd), path), nil
}
