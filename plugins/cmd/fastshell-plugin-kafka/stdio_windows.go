//go:build windows

package main

import (
	"os"
	"syscall"
)

var (
	kernel32         = syscall.NewLazyDLL("kernel32.dll")
	procSetStdHandle = kernel32.NewProc("SetStdHandle")
)

func setStdHandle(stdhandle int32, handle syscall.Handle) {
	u := uintptr(uint32(stdhandle))
	_, _, _ = procSetStdHandle.Call(u, uintptr(handle))
}

func duplicateStdout() (*os.File, error) {
	proc, err := syscall.GetCurrentProcess()
	if err != nil {
		return nil, err
	}
	var dup syscall.Handle
	err = syscall.DuplicateHandle(
		proc,
		syscall.Handle(os.Stdout.Fd()),
		proc,
		&dup,
		0,
		false,
		syscall.DUPLICATE_SAME_ACCESS,
	)
	if err != nil {
		return nil, err
	}
	if nullFile, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0); err == nil {
		nh := syscall.Handle(nullFile.Fd())
		setStdHandle(syscall.STD_OUTPUT_HANDLE, nh)
		setStdHandle(syscall.STD_ERROR_HANDLE, nh)
		os.Stdout = nullFile
		os.Stderr = nullFile
	}
	return os.NewFile(uintptr(dup), "fastshell-kafka-out"), nil
}
