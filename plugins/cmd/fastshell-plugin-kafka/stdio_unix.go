//go:build !windows

package main

import (
	"os"
	"syscall"
)

func duplicateStdout() (*os.File, error) {
	dupFD, err := syscall.Dup(int(os.Stdout.Fd()))
	if err != nil {
		return nil, err
	}
	syscall.CloseOnExec(dupFD)
	if nullFile, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0); err == nil {
		_ = syscall.Dup2(int(nullFile.Fd()), int(os.Stdout.Fd()))
		_ = syscall.Dup2(int(nullFile.Fd()), int(os.Stderr.Fd()))
		_ = nullFile.Close()
	}
	return os.NewFile(uintptr(dupFD), "fastshell-kafka-out"), nil
}
