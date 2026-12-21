package app

import (
	"image/png"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/egoist/mygo/plugins/render"
	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

func TestViewsInteractiveAndNoPanic(t *testing.T) {
	dataDir := t.TempDir()
	logPath := filepath.Join(dataDir, "run", "logs", "a1b2c3d4e5f6.log")
	if err := os.MkdirAll(filepath.Dir(logPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(logPath, []byte("boot ok\nlistening on :80\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	a := New(dokar.EnvPaths{DokarHome: dataDir, Home: t.TempDir()})
	defer a.Stop()
	a.containers = []dokar.ContainerRecord{
		{
			ID:          "a1b2c3d4e5f6",
			Name:        "web-api",
			PID:         os.Getpid(),
			Image:       "alpine:3.21",
			Command:     "httpd -f -p 80",
			CreatedUnix: 1700000200,
			MemMiB:      256,
			VCPUs:       2,
			Ports:       []string{"127.0.0.1:8080->80/tcp"},
			Mounts:      []dokar.BindMount{{Source: "/tmp", Destination: "/workspace", ReadOnly: false}},
			NetworkMode: "user",
			Ephemeral:   true,
			Detached:    true,
			Status:      "running",
			LogPath:     logPath,
		},
		{
			ID:           "f6e5d4c3b2a1",
			Name:         "migrate-db",
			PID:          0,
			Image:        "alpine:3.21",
			Command:      "sh -c 'exit 1'",
			CreatedUnix:  1700000100,
			FinishedUnix: 1700000105,
			MemMiB:       128,
			VCPUs:        1,
			Status:       "exited",
			ExitCode:     1,
			Detached:     true,
		},
	}
	a.selectContainer("a1b2c3d4e5f6")

	// 1. Default view: 3-island layout with real nav items (no Snapshots/Ports/Files) and Info tab open by default
	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()
	if a.containerTab != TabInfo {
		t.Fatalf("expected default container tab to be TabInfo, got %d", a.containerTab)
	}
	if !tt.HasText("Containers") || !tt.HasText("Images") || !tt.HasText("Settings") {
		t.Fatalf("expected 3-island sidebar nav items; got texts: %v", tt.Texts())
	}
	if tt.HasText("Snapshots") || tt.HasText("Files") {
		t.Fatalf("unexpected fake placeholder items in 3-island layout: %v", tt.Texts())
	}
	if !tt.HasText("web-api") || !tt.HasText("Ephemeral") || !tt.HasText("localhost:8080 → 80/tcp") || !tt.HasText("10.0.2.15") {
		t.Fatalf("expected Info tab grouped cards by default; got texts: %v", tt.Texts())
	}
	if !tt.HasText("exit 1") {
		t.Fatalf("expected non-zero exit badge on exited container")
	}

	// 2. Switch to Logs tab
	if err := tt.Click("Logs"); err != nil {
		t.Fatalf("click Logs: %v", err)
	}
	tt.Frame()
	if !tt.HasText("listening on :80") {
		t.Fatalf("expected live logs on Logs tab; got texts: %v", tt.Texts())
	}

	// 2b. Selecting stopped container shows in-place Start action (never Re-run) on Info & Terminal tabs
	a.selectContainer("f6e5d4c3b2a1")
	tt.Frame()
	if !tt.HasText("Start") || tt.HasText("Re-run") {
		t.Fatalf("expected Start button (not Re-run) for stopped container; got texts: %v", tt.Texts())
	}
	if err := tt.Click("Terminal"); err != nil {
		t.Fatalf("click Terminal on stopped container: %v", err)
	}
	tt.Frame()
	if !tt.HasText("Start the container to attach an interactive shell.") || !tt.HasText("Start") || tt.HasText("Re-run") {
		t.Fatalf("expected stopped Terminal tab to prompt in-place Start; got texts: %v", tt.Texts())
	}
	a.selectContainer("a1b2c3d4e5f6")
	tt.Frame()

	// 3. Switch to Settings via left sidebar rail
	if err := tt.Click("Settings"); err != nil {
		t.Fatalf("click Settings: %v", err)
	}
	tt.Frame()
	if a.page != PageSettings {
		t.Fatalf("expected PageSettings after clicking Settings, got %d", a.page)
	}
	if !tt.HasText("Docker CLI Shim") || !tt.HasText("CLI & Guest Assets") || !tt.HasText("Storage") {
		t.Fatalf("expected Settings grouped cards in workspace; got texts: %v", tt.Texts())
	}

	// 4. Switch back to Containers and open Run Container sheet
	if err := tt.Click("Containers"); err != nil {
		t.Fatalf("click Containers: %v", err)
	}
	a.openRunSheet("alpine:3.21")
	tt.Frame()
	if !tt.HasText("Run Container") || !tt.HasText("dokar run -d alpine:3.21") {
		t.Fatalf("expected Run Container sheet and live CLI preview; got texts: %v", tt.Texts())
	}
	a.runSheetOpen = false

	// 5. Standalone Settings view test
	a.envStatus.HasKernel = true
	a.envStatus.HasInitrd = true
	st := ui.NewTester(a.ViewSettings, 760, 680)
	st.Frame()
	if !st.HasText("Docker CLI Shim") || !st.HasText("CLI & Guest Assets") {
		t.Fatalf("expected Settings sections; got texts: %v", st.Texts())
	}
	if st.HasText("Default Alpine") || st.HasText("Missing") {
		t.Fatalf("expected Settings to treat Image + initramfs.cpio as complete without alpine.img; got texts: %v", st.Texts())
	}

	// 6. Menu bar popover view
	pt := ui.NewTester(a.ViewPopover, 344, 260)
	pt.Frame()
	if !pt.HasText("web-api") || !pt.HasText("Run Container…") || !pt.HasText("Open Dokar") || !pt.HasText("CLI stays active") {
		t.Fatalf("expected Popover entries matching design; got texts: %v", pt.Texts())
	}

	// 7. 06 — Pull Image modal sheet: untagged :latest hint, live registry resolution, tag chips
	a.page = PageImages
	a.openPullSheet("python")
	tt.Frame()
	if !tt.HasText("Pull Image") || !tt.HasText("docker.io/library/python:latest") || !tt.HasText(":latest") || !tt.HasText("Closes and streams progress in Images") {
		t.Fatalf("expected 06 Pull Image sheet details; got texts: %v", tt.Texts())
	}
	if err := tt.Click("Tag 3.12-slim"); err != nil {
		t.Fatalf("click tag chip: %v", err)
	}
	tt.Frame()
	if a.pullSheetRef != "python:3.12-slim" || !tt.HasText("docker.io/library/python:3.12-slim") {
		t.Fatalf("expected tag chip to update pullSheetRef to python:3.12-slim, got %q", a.pullSheetRef)
	}
	a.pullSheetOpen = false

	// 8. 05 — Images — Pulling: concurrent pulls + all 5 layer states + local image clickable during pull
	now := time.Now()
	p1 := dokar.NewPullProgress("pull-demo-1", "python:latest", now.Add(-3*time.Second))
	p1.Phase = dokar.PullPhaseDownload
	p1.HasDeterminate = true
	p1.OverallPct = 64
	p1.BytesDone = 40_500_000
	p1.BytesTotal = 63_200_000
	p1.SpeedBPS = 14_200_000
	p1.LayersTotal = 5
	p1.ActiveLayerIdx = 3
	p1.Layers = []dokar.LayerProgress{
		{Index: 0, Digest: "sha256:a1c9f04e8b210000", ShortDigest: "a1c9f04e8b21", BytesDone: 3_400_000, BytesTotal: 3_400_000, Status: dokar.LayerCached},
		{Index: 1, Digest: "sha256:4f2d8b71c3090000", ShortDigest: "4f2d8b71c309", BytesDone: 12_600_000, BytesTotal: 12_600_000, Status: dokar.LayerDone},
		{Index: 2, Digest: "sha256:8c71e20a5d440000", ShortDigest: "8c71e20a5d44", BytesDone: 6_200_000, BytesTotal: 6_200_000, Status: dokar.LayerVerifying},
		{Index: 3, Digest: "sha256:9eeb2fc611870000", ShortDigest: "9eeb2fc61187", BytesDone: 18_300_000, BytesTotal: 28_400_000, Status: dokar.LayerDownloading},
		{Index: 4, Digest: "sha256:e30b9d14f6720000", ShortDigest: "e30b9d14f672", BytesDone: 0, BytesTotal: 12_600_000, Status: dokar.LayerQueued},
	}
	p2 := dokar.NewPullProgress("pull-demo-2", "postgres:16-alpine", now)

	canceled2 := false
	a.pulls = []*pullJob{
		{id: "pull-demo-1", progress: p1},
		{id: "pull-demo-2", progress: p2, cancel: func() { canceled2 = true }},
	}
	a.selectedPullID = "pull-demo-1"
	a.imageStore = dokar.ImageStoreSummary{
		Images: []dokar.ImageRecord{
			{
				CanonicalRef:   "registry-1.docker.io/library/alpine:3.21",
				DisplayName:    "alpine",
				DisplayRef:     "alpine:3.21",
				Registry:       "registry-1.docker.io",
				Repository:     "library/alpine",
				Tag:            "3.21",
				ManifestDigest: "sha256:1122334455667788",
				TotalDiskBytes: 8_000_000,
			},
		},
		TotalDiskBytes: 8_000_000,
	}
	tt.Frame()
	for _, want := range []string{
		"2 pulling · 1 local",
		"Pulling",
		"Local",
		"python:latest",
		"postgres:16-alpine",
		"Resolving manifest…",
		"Downloading layers",
		"1. Resolve",
		"2. Download",
		"3. Build rootfs",
		"40.5 of 63.2 MB",
		"14.2 MB/s",
		"Layer 4 of 5",
		"Cached · 3.4 MB",
		"Done · 12.6 MB",
		"Verifying · 6.2 MB",
		"18.3 / 28.4 MB",
		"Queued · 12.6 MB",
	} {
		if !tt.HasText(want) {
			t.Fatalf("05 Images Pulling missing %q; got texts: %v", want, tt.Texts())
		}
	}

	// Canceling second pull invokes cancel func and removes it from list
	a.cancelPull("pull-demo-2")
	if !canceled2 || len(a.pulls) != 1 {
		t.Fatalf("cancelPull did not cancel & remove pull-demo-2 (canceled=%v len=%d)", canceled2, len(a.pulls))
	}

	// Switching to a local image while pull continues clears selectedPullID and renders local image inspector
	a.selectedPullID = ""
	a.selectedImageRef = a.imageStore.Images[0].CanonicalRef
	tt.Frame()
	if !tt.HasText("Disk breakdown") || !tt.HasText("1 pulling · 1 local") {
		t.Fatalf("expected local image inspector while pull runs; got texts: %v", tt.Texts())
	}
	a.pulls = nil

	// 9. 07 — Run Container — Pulling: Not cached badge + 76px progress footer + working Cancel
	a.openRunSheet("python:3.12-slim")
	a.runName = "py-script"
	a.runCommand = "python -m http.server 8000"
	a.runPorts = "8000:8000"
	tt.Frame()
	if !tt.HasText("Not cached") {
		t.Fatalf("expected 'Not cached' badge for uncached image; got texts: %v", tt.Texts())
	}
	runCanceled := false
	runProg := dokar.NewPullProgress("run-pull", "python:3.12-slim", now)
	runProg.Phase = dokar.PullPhaseDownload
	runProg.HasDeterminate = true
	runProg.OverallPct = 63
	runProg.BytesDone = 28_400_000
	runProg.BytesTotal = 45_000_000
	runProg.LayersTotal = 5
	runProg.ActiveLayerIdx = 2
	a.runSubmitting = true
	a.runPullProgress = &runProg
	a.runCancel = func() { runCanceled = true }
	tt.Frame()
	if !tt.HasText("Pulling python:3.12-slim · Layer 3 of 5") || !tt.HasText("28.4 / 45.0 MB · 63%") {
		t.Fatalf("expected 07 Run Container live pull footer; got texts: %v", tt.Texts())
	}
	if err := tt.Click("Cancel"); err != nil {
		t.Fatalf("click Cancel on run pull footer: %v", err)
	}
	if !runCanceled || a.runSubmitting || a.runPullProgress != nil {
		t.Fatalf("Cancel did not abort in-flight run pull (canceled=%v submitting=%v)", runCanceled, a.runSubmitting)
	}
	a.runSheetOpen = false
}

// TestCaptureLiveScreenshots renders Retina PNG screenshots of the live $DOKAR_HOME
// state when DOKAR_CAPTURE_DIR is set (no-op during ordinary `go test`).
func TestCaptureLiveScreenshots(t *testing.T) {
	outDir := os.Getenv("DOKAR_CAPTURE_DIR")
	if outDir == "" {
		t.Skip("set DOKAR_CAPTURE_DIR to render visual verification screenshots")
	}
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		t.Fatal(err)
	}

	a := New(dokar.CurrentEnv())
	defer a.Stop()

	save := func(name string, w, h int, view func(*ui.Context)) {
		t.Helper()
		comp := render.Composition{
			Width:      w * 2,
			Height:     h * 2,
			Scale:      2,
			Frames:     1,
			Dark:       true,
			Background: colWindow,
			View: func(c *ui.Context, _ render.Frame) {
				view(c)
			},
		}
		img, err := render.Still(comp, 0, render.Options{})
		if err != nil {
			t.Fatalf("render %s: %v", name, err)
		}
		f, err := os.Create(filepath.Join(outDir, name))
		if err != nil {
			t.Fatalf("create %s: %v", name, err)
		}
		defer f.Close()
		if err := png.Encode(f, img); err != nil {
			t.Fatalf("encode %s: %v", name, err)
		}
	}

	// 1. Containers — Default Info tab (3-island layout)
	a.page = PageContainers
	a.containerTab = TabInfo
	if len(a.containers) > 0 {
		a.selectContainer(a.containers[0].ID)
	}
	save("01-containers-info.png", 1280, 800, a.ViewMain)

	// 2. Containers — Logs tab
	a.containerTab = TabLogs
	save("02-containers-logs.png", 1280, 800, a.ViewMain)

	// 3. Images — 3-island layout with Disk breakdown + Used by + Config + Layers
	a.page = PageImages
	if len(a.imageStore.Images) > 0 {
		a.selectedImageRef = a.imageStore.Images[0].CanonicalRef
	}
	save("03-images.png", 1280, 800, a.ViewMain)

	// 4. Settings — Floating island inside main window
	a.showSettingsWindow()
	save("04-settings.png", 1280, 800, a.ViewMain)

	// 5. Run Container Sheet (Cmd+N)
	a.page = PageContainers
	a.containerTab = TabInfo
	prefill := "alpine:3.21"
	if len(a.imageStore.Images) > 0 {
		prefill = a.imageStore.Images[0].DisplayRef
	}
	a.openRunSheet(prefill)
	a.runPorts = "18080:80"
	a.runCommand = "httpd -f -p 80"
	a.runMounts = "/tmp:/workspace:ro"
	save("05-run-sheet.png", 1280, 800, a.ViewMain)
	a.runSheetOpen = false

	// 6. Menu Bar Companion Popover
	save("06-popover.png", 344, 260, a.ViewPopover)

	// 7. 05 — Images — Pulling (live pull progress inspector + concurrent resolving pull)
	a.page = PageImages
	now := time.Now()
	p1 := dokar.NewPullProgress("shot-pull-1", "python:latest", now.Add(-3*time.Second))
	p1.Phase = dokar.PullPhaseDownload
	p1.HasDeterminate = true
	p1.OverallPct = 64
	p1.BytesDone = 40_500_000
	p1.BytesTotal = 63_200_000
	p1.SpeedBPS = 14_200_000
	p1.LayersTotal = 7
	p1.ActiveLayerIdx = 3
	p1.Layers = []dokar.LayerProgress{
		{Index: 0, Digest: "sha256:a1c9f04e8b21", ShortDigest: "a1c9f04e8b21", BytesDone: 3_400_000, BytesTotal: 3_400_000, Status: dokar.LayerCached},
		{Index: 1, Digest: "sha256:4f2d8b71c309", ShortDigest: "4f2d8b71c309", BytesDone: 12_600_000, BytesTotal: 12_600_000, Status: dokar.LayerDone},
		{Index: 2, Digest: "sha256:8c71e20a5d44", ShortDigest: "8c71e20a5d44", BytesDone: 6_200_000, BytesTotal: 6_200_000, Status: dokar.LayerVerifying},
		{Index: 3, Digest: "sha256:9eeb2fc61187", ShortDigest: "9eeb2fc61187", BytesDone: 18_300_000, BytesTotal: 28_400_000, Status: dokar.LayerDownloading},
		{Index: 4, Digest: "sha256:e30b9d14f672", ShortDigest: "e30b9d14f672", BytesTotal: 7_800_000, Status: dokar.LayerQueued},
		{Index: 5, Digest: "sha256:71ab40c9e215", ShortDigest: "71ab40c9e215", BytesTotal: 3_600_000, Status: dokar.LayerQueued},
		{Index: 6, Digest: "sha256:d904c2fe18a3", ShortDigest: "d904c2fe18a3", BytesTotal: 1_200_000, Status: dokar.LayerQueued},
	}
	p2 := dokar.NewPullProgress("shot-pull-2", "postgres:16-alpine", now)
	a.pulls = []*pullJob{
		{id: "shot-pull-1", progress: p1},
		{id: "shot-pull-2", progress: p2},
	}
	a.selectedPullID = "shot-pull-1"
	a.animTick = 0
	save("07-images-pulling.png", 1280, 800, a.ViewMain)

	// 8. 06 — Pull Image Modal Sheet
	a.pulls = nil
	a.selectedPullID = ""
	a.openPullSheet("python")
	save("08-pull-sheet.png", 1280, 800, a.ViewMain)
	a.pullSheetOpen = false

	// 9. 07 — Run Container — Pulling Modal Sheet
	a.page = PageContainers
	a.openRunSheet("python:3.12-slim")
	a.runPorts = "8000:8000"
	a.runCommand = "python -m http.server 8000"
	a.runMounts = "~/code/scripts:/app"
	runProg := dokar.NewPullProgress("shot-run-pull", "python:3.12-slim", now)
	runProg.Phase = dokar.PullPhaseDownload
	runProg.HasDeterminate = true
	runProg.OverallPct = 63
	runProg.BytesDone = 28_400_000
	runProg.BytesTotal = 45_000_000
	runProg.LayersTotal = 5
	runProg.ActiveLayerIdx = 2
	a.runSubmitting = true
	a.runPullProgress = &runProg
	save("09-run-pulling.png", 1280, 800, a.ViewMain)
	a.runSubmitting = false
	a.runPullProgress = nil
	a.runSheetOpen = false
}