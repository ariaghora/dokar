package main

import (
	"flag"
	"fmt"
	"log"
	"os"
	"path/filepath"

	"github.com/dokar/desktop/internal/app"
	"github.com/dokar/desktop/internal/dokar"
)

func main() {
	renderIcon := flag.String("render-icon", "", "write a 1024x1024 PNG app icon to this path and exit")
	flag.Parse()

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
