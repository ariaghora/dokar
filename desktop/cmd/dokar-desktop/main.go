package main

import (
	"flag"
	"fmt"
	"log"
	"os"
	"path/filepath"

	"github.com/egoist/mygo/plugins/terminal"

	"github.com/dokar/desktop/internal/app"
	"github.com/dokar/desktop/internal/dokar"
)

var (
	dokarRelease = "dev"
	dokarBuiltOn = ""
)

func main() {
	renderIcon := flag.String("render-icon", "", "write a 1024x1024 PNG app icon to this path and exit")
	checkTerminal := flag.Bool("check-terminal", false, "verify bundled libghostty-vt loads cleanly and exit")
	showVersion := flag.Bool("version", false, "print desktop version and exit")
	flag.Parse()

	if *showVersion {
		if dokarBuiltOn != "" {
			fmt.Printf("Dokar.app %s (%s)\n", dokarRelease, dokarBuiltOn)
		} else {
			fmt.Printf("Dokar.app %s\n", dokarRelease)
		}
		return
	}

	if *checkTerminal {
		libPath, err := terminal.LibraryPath()
		if err == nil {
			err = terminal.Load()
		}
		if err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			os.Exit(1)
		}
		fmt.Println(libPath)
		return
	}

	if *renderIcon != "" {
		pngBytes := app.RenderAppIconPNG(1024)
		if err := os.MkdirAll(filepath.Dir(*renderIcon), 0o755); err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			os.Exit(1)
		}
		if err := os.WriteFile(*renderIcon, pngBytes, 0o644); err != nil {
			fmt.Fprintf(os.Stderr, "error: %v\n", err)
			os.Exit(1)
		}
		return
	}

	application := app.New(dokar.CurrentEnv())
	if err := application.Run(); err != nil {
		log.Fatal(err)
	}
}
