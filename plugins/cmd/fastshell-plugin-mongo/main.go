package main

import (
	"context"
	"fmt"
	"os"
	"time"

	"fastshell/plugins/internal/mongoplugin"
)

const singleShotTimeout = 20 * time.Second

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--plugin-info" {
		fmt.Println(`{"id":"mongo","protocol":1,"daemon":true,"services":["MONGODB","MONGO"]}`)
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
		mongoplugin.RunDaemon(os.Stdin, protoOut)
		_ = protoOut.Close()
		os.Exit(0)
	}

	// Hard watchdog so hung sockets never leak single-shot processes.
	go func() {
		time.Sleep(singleShotTimeout + 2*time.Second)
		os.Exit(1)
	}()

	ctx, cancel := context.WithTimeout(context.Background(), singleShotTimeout)
	defer cancel()

	mongoplugin.RunSingleShot(ctx, os.Stdin, protoOut)
	_ = protoOut.Close()
	os.Exit(0)
}
