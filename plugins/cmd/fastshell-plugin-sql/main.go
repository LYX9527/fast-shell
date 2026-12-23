package main

import (
	"fmt"
	"os"

	"fastshell/plugins/internal/sqlplugin"
)

func main() {
	if len(os.Args) == 2 && os.Args[1] == "--plugin-info" {
		fmt.Println(`{"id":"sql","protocol":4,"engines":["POSTGRES","MYSQL","MARIADB","SQLSERVER","ORACLE","DM","KINGBASE"]}`)
		return
	}
	if len(os.Args) != 2 {
		os.Exit(2)
	}
	engine, ok := sqlplugin.ParseEngine(os.Args[1])
	if !ok {
		os.Exit(2)
	}

	// Detach protocol stdout so no driver debug print can ever corrupt the binary framing channel.
	protoFD, err := duplicateStdout()
	if err != nil {
		os.Exit(1)
	}
	defer protoFD.Close()

	devNull, err := os.OpenFile(os.DevNull, os.O_WRONLY, 0)
	if err == nil {
		os.Stdout = devNull
		os.Stderr = devNull
	}

	sqlplugin.NewBroker(engine, protoFD).Run(os.Stdin)
}
