package main

import (
	"context"
	"fmt"
	"os"
	"sync/atomic"
	"time"

	"fastshell/plugins/internal/kafkaplugin"
)

const requestMillis = 18_000

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--plugin-info" {
		fmt.Println(`{"id":"kafka","protocol":1,"daemon":true,"services":["KAFKA"]}`)
		return
	}

	daemonMode := len(os.Args) == 2 && os.Args[1] == "--daemon"
	if len(os.Args) > 1 && !daemonMode {
		os.Exit(2)
	}

	protoOut, err := duplicateStdout()
	if err != nil {
		os.Exit(1)
	}
	defer protoOut.Close()

	if devNull, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0); err == nil {
		os.Stdout = devNull
		os.Stderr = devNull
	}

	if daemonMode {
		kafkaplugin.RunDaemon(os.Stdin, protoOut)
		_ = protoOut.Close()
		os.Exit(0)
	}

	// Hard watchdog matching original Worker.java so hung DNS or TLS sockets never leak single-shot processes.
	go func() {
		time.Sleep((requestMillis + 2_000) * time.Millisecond)
		os.Exit(1)
	}()

	ctx, cancel := context.WithTimeout(context.Background(), requestMillis*time.Millisecond)
	defer cancel()

	var writeStarted atomic.Bool
	var output []byte
	req, err := kafkaplugin.ReadRequest(os.Stdin)
	if err != nil {
		output = kafkaplugin.FormatErrorLine(kafkaplugin.ClassifyError(err, false))
	} else {
		res, err := kafkaplugin.RunRequest(ctx, req, &writeStarted)
		if err != nil {
			output = kafkaplugin.FormatErrorLine(kafkaplugin.ClassifyError(err, writeStarted.Load()))
		} else {
			output = res
		}
	}

	_, _ = protoOut.Write(output)
	_ = protoOut.Close()
	os.Exit(0)
}
