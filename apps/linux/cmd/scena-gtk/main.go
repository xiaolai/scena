package main

import (
	"fmt"
	"os"
	"runtime"
	"runtime/debug"

	"github.com/xiaolai/scena/apps/linux/internal/ui"
)

func main() {
	logCloser := ui.InstallLogger()
	defer func() { _ = logCloser.Close() }()

	defer func() {
		if r := recover(); r != nil {
			reportPath := ui.WritePanicCrashReport(r, debug.Stack())
			if reportPath != "" {
				fmt.Fprintf(os.Stderr, "scena-gtk panic: %v (crash report: %s)\n", r, reportPath)
			} else {
				fmt.Fprintf(os.Stderr, "scena-gtk panic: %v\n", r)
			}
			os.Exit(2)
		}
	}()

	if handled, code := ui.HandleHeadlessCLI(os.Args[1:]); handled {
		os.Exit(code)
	}

	runtime.LockOSThread()

	opts, _ := ui.ParseLaunchOptions(os.Args[1:])
	// Always preserve ALL flags alongside positional filenames for both primary & forwarded runs.
	gtkArgs := append([]string{os.Args[0]}, os.Args[1:]...)
	app := ui.NewAppController(opts)
	os.Exit(app.Run(gtkArgs))
}
