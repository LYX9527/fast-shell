//go:build windows

package kafkaplugin

import (
	"os"
	"path/filepath"
)

func openClientCertFile(path string) (*os.File, error) {
	if !filepath.IsAbs(path) {
		return nil, Fail("INVALID_CLIENT_CERT")
	}
	linfo, err := os.Lstat(path)
	if err != nil || (linfo.Mode()&os.ModeSymlink) != 0 || !linfo.Mode().IsRegular() {
		return nil, Fail("INVALID_CLIENT_CERT")
	}
	return os.Open(path)
}
