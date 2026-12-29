package app

import (
	"fmt"
	"image/png"
	"os"
	"path/filepath"
	"sort"
	"strings"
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

	// 1. Default view: 3-island layout with all 5 real nav items + Settings (no Files/Ports) and Info tab open by default
	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()
	if a.containerTab != TabInfo {
		t.Fatalf("expected default container tab to be TabInfo, got %d", a.containerTab)
	}
	if !tt.HasText("Containers") || !tt.HasText("Images") || !tt.HasText("Volumes") || !tt.HasText("Networks") || !tt.HasText("Snapshots") || !tt.HasText("Settings") {
		t.Fatalf("expected 3-island sidebar nav items; got texts: %v", tt.Texts())
	}
	if tt.HasText("Files") {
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
	wantPreview := fmt.Sprintf("dokar run -d --cpus %d --mem %d alpine:3.21", a.prefs.DefaultVCPUs, a.prefs.DefaultMemoryMiB)
	if !tt.HasText("Run Container") || !tt.HasText(wantPreview) {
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

	// 7. 06 Pull Image modal sheet: untagged :latest hint, live registry resolution, tag chips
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

	// 8. 05 Images Pulling: concurrent pulls + all 5 layer states + local image clickable during pull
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
		"2 pulling",
		"1 local",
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
		"Cached",
		"3.4 MB",
		"Done",
		"12.6 MB",
		"Verifying",
		"6.2 MB",
		"18.3 / 28.4 MB",
		"Queued",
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
	if !tt.HasText("Disk Breakdown") || !tt.HasText("1 pulling") || !tt.HasText("1 local") {
		t.Fatalf("expected local image inspector while pull runs; got texts: %v", tt.Texts())
	}
	a.pulls = nil

	// 9. 07 Run Container Pulling: Not cached badge + 76px progress footer + working Cancel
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
	if !tt.HasText("Pulling python:3.12-slim") || !tt.HasText("Layer 3 of 5") || !tt.HasText("28.4 / 45.0 MB") || !tt.HasText("63%") {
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

	// 1. Containers: Default Info tab (3-island layout)
	a.page = PageContainers
	a.containerTab = TabInfo
	if len(a.containers) > 0 {
		a.selectContainer(a.containers[0].ID)
	}
	save("01-containers-info.png", 1280, 800, a.ViewMain)

	// 2. Containers: Logs tab
	a.containerTab = TabLogs
	save("02-containers-logs.png", 1280, 800, a.ViewMain)

	// 3. Images: 3-island layout with Disk Breakdown + Used By + Config + Layers
	a.page = PageImages
	if len(a.imageStore.Images) > 0 {
		a.selectedImageRef = a.imageStore.Images[0].CanonicalRef
	}
	save("03-images.png", 1280, 800, a.ViewMain)

	// 4. Settings: Floating island inside main window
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

	// 7. 05 Images Pulling (live pull progress inspector + concurrent resolving pull)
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
	save("07-images-pulling.png", 1280, 800, a.ViewMain)

	// 8. 06 Pull Image Modal Sheet
	a.pulls = nil
	a.selectedPullID = ""
	a.openPullSheet("python")
	save("08-pull-sheet.png", 1280, 800, a.ViewMain)
	a.pullSheetOpen = false

	// 9. 07 Run Container Pulling Modal Sheet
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

	// 10. Containers: Multi-select bulk inspector (mixed running + stopped)
	a.page = PageContainers
	if len(a.containers) >= 2 {
		a.selectAllVisibleContainers()
		save("10-containers-multiselect.png", 1280, 800, a.ViewMain)
		a.containerBulkDeleteConfirm = true
		save("11-containers-multiselect-confirm.png", 1280, 800, a.ViewMain)
		a.exitContainerMultiSelect()
	}

	// 11. Images: Multi-select bulk inspector (coexisting with Prune footer)
	a.page = PageImages
	if len(a.imageStore.Images) >= 2 {
		a.selectAllVisibleImages()
		save("12-images-multiselect.png", 1280, 800, a.ViewMain)
		a.exitImageMultiSelect()
	}
}

func newMultiSelectTestApp(t *testing.T) *App {
	t.Helper()
	dataDir := t.TempDir()
	a := New(dokar.EnvPaths{DokarHome: dataDir, Home: t.TempDir()})
	t.Cleanup(a.Stop)

	myPID := os.Getpid()
	a.containers = []dokar.ContainerRecord{
		{ID: "c-api", Name: "api", PID: myPID, Image: "nginx:alpine", Status: "running", MemMiB: 256, VCPUs: 2, Detached: true},
		{ID: "c-web", Name: "web", PID: myPID, Image: "alpine:3.21", Status: "running", MemMiB: 128, VCPUs: 1, Detached: true},
		{ID: "c-migrate", Name: "migrate", PID: 0, Image: "postgres:16", Status: "exited", ExitCode: 1, MemMiB: 512, VCPUs: 1, Detached: true},
		{ID: "c-worker", Name: "worker", PID: 0, Image: "redis:7-alpine", Status: "exited", ExitCode: 0, MemMiB: 128, VCPUs: 1, Detached: true},
	}
	a.selectContainer("c-api")
	a.containerAnchorID = "c-api"

	a.imageStore = dokar.ImageStoreSummary{
		Images: []dokar.ImageRecord{
			{
				CanonicalRef:   "registry-1.docker.io/library/nginx:alpine",
				DisplayName:    "nginx",
				DisplayRef:     "nginx:alpine",
				Tag:            "alpine",
				ManifestDigest: "sha256:aaaa111122223333",
				TotalDiskBytes: 28 * 1024 * 1024,
				UsedBy:         []dokar.ContainerRecord{a.containers[0]},
				RunningCount:   1,
			},
			{
				CanonicalRef:   "registry-1.docker.io/library/postgres:16",
				DisplayName:    "postgres",
				DisplayRef:     "postgres:16",
				Tag:            "16",
				ManifestDigest: "sha256:bbbb111122223333",
				TotalDiskBytes: 420 * 1024 * 1024,
				UsedBy:         []dokar.ContainerRecord{a.containers[2]},
			},
			{
				CanonicalRef:   "registry-1.docker.io/library/alpine:3.21",
				DisplayName:    "alpine",
				DisplayRef:     "alpine:3.21",
				Tag:            "3.21",
				ManifestDigest: "sha256:cccc111122223333",
				TotalDiskBytes: 8 * 1024 * 1024,
			},
			{
				CanonicalRef:   "registry-1.docker.io/library/redis:7-alpine",
				DisplayName:    "redis",
				DisplayRef:     "redis:7-alpine",
				Tag:            "7-alpine",
				ManifestDigest: "sha256:dddd111122223333",
				TotalDiskBytes: 42 * 1024 * 1024,
			},
		},
		TotalDiskBytes:   498 * 1024 * 1024,
		ReclaimableBytes: 50 * 1024 * 1024,
		UnusedCount:      2,
	}
	a.selectedImageRef = a.imageStore.Images[0].CanonicalRef
	a.imageAnchorRef = a.selectedImageRef
	return a
}

func TestMultiSelectContainersInteractionsAndInspector(t *testing.T) {
	a := newMultiSelectTestApp(t)
	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()

	// 1. Default single-select mode: clean UI with no checkboxes and no selection footer.
	if _, ok := tt.Find("Select api"); ok {
		t.Fatalf("expected no row checkboxes in default single-select mode")
	}
	if _, ok := tt.Find("Select Multiple"); ok {
		t.Fatalf("expected no modal Select Multiple header button")
	}
	if tt.HasText("selected") {
		t.Fatalf("expected no selection footer in default single-select mode; texts: %v", tt.Texts())
	}
	apiSingleRect, ok := tt.Find("api")
	if !ok {
		t.Fatalf("expected api row rect")
	}

	// 2. Plain click selects a single container and opens its single-item inspector.
	if err := tt.Click("migrate"); err != nil {
		t.Fatalf("plain click migrate: %v", err)
	}
	tt.Frame()
	if a.selectedContainerID != "c-migrate" || a.isContainerMultiSelect() {
		t.Fatalf("expected single selection c-migrate, got id=%q multi=%v", a.selectedContainerID, a.isContainerMultiSelect())
	}
	if !tt.HasText("Info") || !tt.HasText("Start") {
		t.Fatalf("expected single-item inspector for stopped container migrate; texts: %v", tt.Texts())
	}

	// 3. Cmd-click toggles a second container into multi-selection -> Bulk Inspector appears.
	if err := tt.ClickWith(ui.Cmd, "api"); err != nil {
		t.Fatalf("cmd-click api: %v", err)
	}
	tt.Frame()
	if a.selectedContainerCount() != 2 || !a.isContainerMultiSelect() {
		t.Fatalf("expected 2 containers selected after Cmd-click, got %d", a.selectedContainerCount())
	}
	for _, want := range []string{"2 selected", "2 containers selected", "1 running", "1 stopped", "Start (1)", "Stop (1)", "Restart (2)", "Delete (2)"} {
		if !tt.HasText(want) {
			t.Fatalf("containers bulk inspector missing %q; texts: %v", want, tt.Texts())
		}
	}
	// Native macOS multi-select: zero checkboxes and zero horizontal layout shift when entering multi-select.
	if _, ok := tt.Find("Select api"); ok {
		t.Fatalf("expected zero row checkboxes even in multi-select mode")
	}
	apiMultiRect, ok := tt.Find("api")
	if !ok || apiMultiRect.X != apiSingleRect.X {
		t.Fatalf("expected zero horizontal shift on row text in multi-select (single X=%v, multi X=%v)", apiSingleRect.X, apiMultiRect.X)
	}

	// Cmd-clicking api again removes it and collapses back to single-item inspector.
	if err := tt.ClickWith(ui.Cmd, "api"); err != nil {
		t.Fatalf("cmd-click api again: %v", err)
	}
	tt.Frame()
	if a.selectedContainerCount() != 1 || a.isContainerMultiSelect() || a.selectedContainerID != "c-migrate" {
		t.Fatalf("expected collapse back to single c-migrate, got count=%d id=%q", a.selectedContainerCount(), a.selectedContainerID)
	}
	// Cmd-clicking the sole remaining selected container keeps it selected cleanly.
	if err := tt.ClickWith(ui.Cmd, "migrate"); err != nil {
		t.Fatalf("cmd-click sole selected container: %v", err)
	}
	tt.Frame()
	if a.selectedContainerCount() != 1 || a.selectedContainerID != "c-migrate" {
		t.Fatalf("expected sole selected container to remain selected, got count=%d id=%q", a.selectedContainerCount(), a.selectedContainerID)
	}

	// 4. Shift-click selects contiguous range in visible display order (running first: api, web, migrate, worker).
	if err := tt.Click("api"); err != nil {
		t.Fatalf("click api: %v", err)
	}
	tt.Frame()
	if err := tt.ClickWith(ui.Shift, "migrate"); err != nil {
		t.Fatalf("shift-click migrate: %v", err)
	}
	tt.Frame()
	if a.selectedContainerCount() != 3 || !a.isContainerSelected("c-api") || !a.isContainerSelected("c-web") || !a.isContainerSelected("c-migrate") || a.isContainerSelected("c-worker") {
		t.Fatalf("unexpected Shift-click range selection: %+v", a.selectedContainerIDs)
	}
	for _, want := range []string{"3 selected", "3 containers selected", "2 running", "1 stopped", "Start (1)", "Stop (2)", "Restart (3)", "Delete (3)"} {
		if !tt.HasText(want) {
			t.Fatalf("shift-range bulk inspector missing %q; texts: %v", want, tt.Texts())
		}
	}

	// 4b. Cmd+Shift-click adds a contiguous range to an existing selection without dropping prior rows.
	if err := tt.Click("api"); err != nil {
		t.Fatalf("click api: %v", err)
	}
	tt.Frame()
	if err := tt.ClickWith(ui.Cmd, "migrate"); err != nil {
		t.Fatalf("cmd-click migrate: %v", err)
	}
	tt.Frame()
	if err := tt.ClickWith(ui.Cmd|ui.Shift, "worker"); err != nil {
		t.Fatalf("cmd+shift-click worker: %v", err)
	}
	tt.Frame()
	if a.selectedContainerCount() != 3 || !a.isContainerSelected("c-api") || a.isContainerSelected("c-web") || !a.isContainerSelected("c-migrate") || !a.isContainerSelected("c-worker") {
		t.Fatalf("unexpected Cmd+Shift-click additive selection: %+v", a.selectedContainerIDs)
	}

	// Re-select api..migrate for mixed delete confirmation test.
	if err := tt.Click("api"); err != nil {
		t.Fatalf("click api: %v", err)
	}
	tt.Frame()
	if err := tt.ClickWith(ui.Shift, "migrate"); err != nil {
		t.Fatalf("shift-click migrate: %v", err)
	}
	tt.Frame()

	// 5. Delete confirmation for mixed running+stopped offers both stopped-only and force-delete-all; Esc cancels confirmation first, then exits multi-select.
	if err := tt.Click("Delete (3)"); err != nil {
		t.Fatalf("click Delete (3): %v", err)
	}
	tt.Frame()
	if !a.containerBulkDeleteConfirm || !tt.HasText("Delete 1 Stopped Only") || !tt.HasText("Force Delete All (3)") {
		t.Fatalf("expected safe mixed delete confirmation options; texts: %v", tt.Texts())
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.containerBulkDeleteConfirm || !a.isContainerMultiSelect() {
		t.Fatalf("first Esc should cancel delete confirmation while keeping selection (confirm=%v multi=%v)", a.containerBulkDeleteConfirm, a.isContainerMultiSelect())
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.isContainerMultiSelect() {
		t.Fatalf("second Esc should exit multi-select cleanly")
	}

	// 6. Cmd+A selects all visible (filtered) containers, but steps aside when filter input has focus.
	a.filterOpen = true
	a.filterQuery = "w" // matches "web" and "worker"
	a.filterHandle.Focus()
	tt.Frame()
	tt.Key(ui.Cmd, ui.KeyA)
	tt.Frame()
	if a.isContainerMultiSelect() {
		t.Fatalf("Cmd+A must not select list rows while filter TextInput is focused")
	}
	if err := tt.Click("web"); err != nil {
		t.Fatalf("click filtered row web to move focus out of filter: %v", err)
	}
	tt.Frame()
	tt.Key(ui.Cmd, ui.KeyA)
	tt.Frame()
	if a.selectedContainerCount() != 2 || !a.isContainerSelected("c-web") || !a.isContainerSelected("c-worker") {
		t.Fatalf("Cmd+A with filter 'w' should select only web and worker; got %+v", a.selectedContainerIDs)
	}
	a.filterOpen = false
	a.filterQuery = ""
	tt.Key(0, ui.KeyEscape)
	tt.Frame()

	// 7. Native macOS keyboard navigation: Up/Down moves single selection; Shift+Up/Down extends & contracts range.
	if err := tt.Click("api"); err != nil {
		t.Fatalf("click api: %v", err)
	}
	tt.Frame()
	tt.Key(0, ui.KeyDown)
	tt.Frame()
	if a.isContainerMultiSelect() || a.selectedContainerID != "c-web" {
		t.Fatalf("Down should move single selection to c-web; multi=%v id=%q", a.isContainerMultiSelect(), a.selectedContainerID)
	}
	tt.Key(ui.Shift, ui.KeyDown)
	tt.Frame()
	if a.selectedContainerCount() != 2 || !a.isContainerSelected("c-web") || !a.isContainerSelected("c-migrate") {
		t.Fatalf("Shift+Down should extend range to {web, migrate}; got %+v", a.selectedContainerIDs)
	}
	tt.Key(ui.Shift, ui.KeyDown)
	tt.Frame()
	if a.selectedContainerCount() != 3 || !a.isContainerSelected("c-worker") {
		t.Fatalf("second Shift+Down should extend range to {web, migrate, worker}; got %+v", a.selectedContainerIDs)
	}
	tt.Key(ui.Shift, ui.KeyUp)
	tt.Frame()
	if a.selectedContainerCount() != 2 || a.isContainerSelected("c-worker") || !a.isContainerSelected("c-migrate") {
		t.Fatalf("Shift+Up should contract range back to {web, migrate}; got %+v", a.selectedContainerIDs)
	}
	tt.Key(ui.Shift, ui.KeyUp)
	tt.Frame()
	if a.isContainerMultiSelect() || a.selectedContainerID != "c-web" {
		t.Fatalf("second Shift+Up should contract back to single c-web; multi=%v id=%q", a.isContainerMultiSelect(), a.selectedContainerID)
	}
	tt.Key(ui.Shift, ui.KeyUp)
	tt.Frame()
	if a.selectedContainerCount() != 2 || !a.isContainerSelected("c-api") || !a.isContainerSelected("c-web") {
		t.Fatalf("Shift+Up past anchor should extend upward to {api, web}; got %+v", a.selectedContainerIDs)
	}
	if err := tt.Click("Clear"); err != nil {
		t.Fatalf("click Clear in footer: %v", err)
	}
	tt.Frame()
	if a.isContainerMultiSelect() {
		t.Fatalf("expected Clear to exit multi-select")
	}

	// 8. Verify applicable counts & disabled states for all-running vs all-stopped selections.
	a.handleContainerRowClick("c-api", 0)
	a.handleContainerRowClick("c-web", ui.Cmd)
	tt.Frame()
	if !tt.HasText("2 running") || !tt.HasText("Start (0)") || !tt.HasText("Stop (2)") {
		t.Fatalf("expected all-running counts; texts: %v", tt.Texts())
	}
	if acc, ok := tt.Access("Start (0)"); !ok || !acc.Disabled {
		t.Fatalf("expected Start (0) to be disabled for all-running selection (ok=%v disabled=%v)", ok, acc.Disabled)
	}
	if acc, ok := tt.Access("Stop (2)"); !ok || acc.Disabled {
		t.Fatalf("expected Stop (2) to be enabled for all-running selection (ok=%v disabled=%v)", ok, acc.Disabled)
	}

	a.handleContainerRowClick("c-migrate", 0)
	a.handleContainerRowClick("c-worker", ui.Cmd)
	tt.Frame()
	if !tt.HasText("2 stopped") || !tt.HasText("Start (2)") || !tt.HasText("Stop (0)") {
		t.Fatalf("expected all-stopped counts; texts: %v", tt.Texts())
	}
	if acc, ok := tt.Access("Stop (0)"); !ok || !acc.Disabled {
		t.Fatalf("expected Stop (0) to be disabled for all-stopped selection (ok=%v disabled=%v)", ok, acc.Disabled)
	}
	if acc, ok := tt.Access("Start (2)"); !ok || acc.Disabled {
		t.Fatalf("expected Start (2) to be enabled for all-stopped selection (ok=%v disabled=%v)", ok, acc.Disabled)
	}
}

func TestMultiSelectImagesInteractionsAndInspector(t *testing.T) {
	a := newMultiSelectTestApp(t)
	a.page = PageImages
	// Include an active pull job to verify multi-select applies ONLY to local cached images.
	a.pulls = []*pullJob{
		{id: "pull-1", progress: dokar.NewPullProgress("pull-1", "python:latest", time.Now())},
	}

	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()

	// 1. Default mode: no checkboxes, Prune footer present.
	if _, ok := tt.Find("Select nginx:alpine"); ok {
		t.Fatalf("expected no checkboxes in default images mode")
	}
	if _, ok := tt.Find("Select Multiple"); ok {
		t.Fatalf("expected no modal Select Multiple button on Images header")
	}
	if !tt.HasText("Prune") {
		t.Fatalf("expected existing Prune footer")
	}
	nginxSingleRect, ok := tt.Find("nginx")
	if !ok {
		t.Fatalf("expected nginx row rect")
	}

	// 2. Cmd-click mixes in-use (nginx:alpine) and unused (alpine:3.21) images.
	if err := tt.ClickWith(ui.Cmd, "3.21"); err != nil {
		t.Fatalf("cmd-click alpine image: %v", err)
	}
	tt.Frame()
	if a.selectedImageCount() != 2 || !a.isImageMultiSelect() {
		t.Fatalf("expected 2 images selected, got %d", a.selectedImageCount())
	}
	for _, want := range []string{"2 selected", "2 images selected", "1 unused", "1 in use", "Delete Unused (1)", "Force Delete All (2)", "Prune"} {
		if !tt.HasText(want) {
			t.Fatalf("images bulk inspector missing %q; texts: %v", want, tt.Texts())
		}
	}
	// Native macOS multi-select: zero checkboxes and zero horizontal shift in Images list.
	if _, ok := tt.Find("Select nginx:alpine"); ok {
		t.Fatalf("expected zero checkboxes in images multi-select")
	}
	nginxMultiRect, ok := tt.Find("nginx")
	if !ok || nginxMultiRect.X != nginxSingleRect.X {
		t.Fatalf("expected zero horizontal shift on image row text (single X=%v, multi X=%v)", nginxSingleRect.X, nginxMultiRect.X)
	}

	// 3. Cmd+A selects all 4 local cached images and never includes in-flight pull job.
	tt.Key(ui.Cmd, ui.KeyA)
	tt.Frame()
	if a.selectedImageCount() != 4 || a.selectedPullID != "" {
		t.Fatalf("Cmd+A should select all 4 local images only; got count=%d pullID=%q", a.selectedImageCount(), a.selectedPullID)
	}
	if !tt.HasText("4 images selected") || !tt.HasText("2 unused") || !tt.HasText("2 in use") {
		t.Fatalf("expected 4 images summary; texts: %v", tt.Texts())
	}

	// 4. Independent selection state preserved across page switch Containers <-> Images.
	a.handleContainerRowClick("c-api", 0)
	a.handleContainerRowClick("c-web", ui.Cmd)
	if err := tt.Click("Containers"); err != nil {
		t.Fatalf("switch to Containers: %v", err)
	}
	tt.Frame()
	if a.selectedContainerCount() != 2 || a.selectedImageCount() != 4 {
		t.Fatalf("expected independent selection state preserved (c=%d i=%d)", a.selectedContainerCount(), a.selectedImageCount())
	}
	if err := tt.Click("Images"); err != nil {
		t.Fatalf("switch back to Images: %v", err)
	}
	tt.Frame()
	if a.selectedImageCount() != 4 {
		t.Fatalf("expected 4 images still selected after returning to Images, got %d", a.selectedImageCount())
	}

	// 5. Clicking an in-flight pull row exits image multi-select and opens the pull inspector.
	if err := tt.Click("python:latest"); err != nil {
		t.Fatalf("click pulling row: %v", err)
	}
	tt.Frame()
	if a.selectedPullID != "pull-1" || a.isImageMultiSelect() {
		t.Fatalf("expected clicking pull row to open pull inspector and clear multi-select (pull=%q multi=%v)", a.selectedPullID, a.isImageMultiSelect())
	}

	// 6. All-in-use selection disables Delete Unused (0) and offers Force Delete (2) with confirmation.
	a.handleImageRowClick(a.imageStore.Images[0].CanonicalRef, 0)
	a.handleImageRowClick(a.imageStore.Images[1].CanonicalRef, ui.Shift)
	tt.Frame()
	if a.selectedImageCount() != 2 || !tt.HasText("2 in use") {
		t.Fatalf("expected 2 in-use images selected via Shift-click; count=%d texts=%v", a.selectedImageCount(), tt.Texts())
	}
	if acc, ok := tt.Access("Delete Unused (0)"); !ok || !acc.Disabled {
		t.Fatalf("expected Delete Unused (0) disabled when all selected images are in use (ok=%v disabled=%v)", ok, acc.Disabled)
	}
	if err := tt.Click("Force Delete (2)"); err != nil {
		t.Fatalf("click Force Delete (2): %v", err)
	}
	tt.Frame()
	if !a.imageBulkDeleteConfirm || !a.imageBulkDeleteForce || !tt.HasText("Force Delete 2 Images") {
		t.Fatalf("expected explicit force delete confirmation for in-use images; texts: %v", tt.Texts())
	}

	// Esc cancels confirmation, second Esc exits multi-select.
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.imageBulkDeleteConfirm || !a.isImageMultiSelect() {
		t.Fatalf("first Esc should cancel image delete confirm")
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.isImageMultiSelect() {
		t.Fatalf("second Esc should exit image multi-select")
	}

	// 7. Native macOS keyboard navigation on Images: Up/Down and Shift+Up/Down over local images.
	a.handleImageRowClick(a.imageStore.Images[0].CanonicalRef, 0)
	tt.Frame()
	tt.Key(0, ui.KeyDown)
	tt.Frame()
	if a.isImageMultiSelect() || a.selectedImageRef != a.imageStore.Images[1].CanonicalRef {
		t.Fatalf("Down should move to postgres:16; multi=%v ref=%q", a.isImageMultiSelect(), a.selectedImageRef)
	}
	tt.Key(ui.Shift, ui.KeyDown)
	tt.Frame()
	if a.selectedImageCount() != 2 || !a.isImageSelected(a.imageStore.Images[1].CanonicalRef) || !a.isImageSelected(a.imageStore.Images[2].CanonicalRef) {
		t.Fatalf("Shift+Down should select postgres:16 and alpine:3.21; got %+v", a.selectedImageRefs)
	}
	tt.Key(ui.Shift, ui.KeyUp)
	tt.Frame()
	if a.isImageMultiSelect() || a.selectedImageRef != a.imageStore.Images[1].CanonicalRef {
		t.Fatalf("Shift+Up should contract back to single postgres:16; multi=%v ref=%q", a.isImageMultiSelect(), a.selectedImageRef)
	}

	// Cmd+Shift-click additive range on Images: nginx + (alpine..redis).
	a.handleImageRowClick(a.imageStore.Images[0].CanonicalRef, 0)
	a.handleImageRowClick(a.imageStore.Images[2].CanonicalRef, ui.Cmd)
	a.handleImageRowClick(a.imageStore.Images[3].CanonicalRef, ui.Cmd|ui.Shift)
	tt.Frame()
	if a.selectedImageCount() != 3 || !a.isImageSelected(a.imageStore.Images[0].CanonicalRef) || a.isImageSelected(a.imageStore.Images[1].CanonicalRef) || !a.isImageSelected(a.imageStore.Images[2].CanonicalRef) || !a.isImageSelected(a.imageStore.Images[3].CanonicalRef) {
		t.Fatalf("unexpected Cmd+Shift additive image selection: %+v", a.selectedImageRefs)
	}
}

func TestBulkActionsAsyncExecutionProgressPruningAndErrors(t *testing.T) {
	dataDir := t.TempDir()
	containersDir := dokar.ContainersDir(dataDir)
	if err := os.MkdirAll(containersDir, 0o755); err != nil {
		t.Fatal(err)
	}

	myPID := os.Getpid()
	writeContainer := func(id, name, status string, pid int) {
		t.Helper()
		raw := fmt.Sprintf(`{"id":%q,"name":%q,"pid":%d,"image":"alpine:3.21","status":%q,"detached":true,"mem_mib":128,"vcpus":1}`, id, name, pid, status)
		if err := os.WriteFile(filepath.Join(containersDir, id+".json"), []byte(raw), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	writeContainer("c1", "alpha", "running", myPID)
	writeContainer("c2", "beta", "exited", 0)
	writeContainer("c3", "gamma", "exited", 0)

	logFile := filepath.Join(dataDir, "cli.log")
	binDir := filepath.Join(dataDir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	fakeBin := filepath.Join(binDir, "dokar")
	script := `#!/bin/sh
printf '%s\n' "$*" >> ` + dokar.ShellQuote(logFile) + `
case "$1" in
  rm)
    target="$2"
    if [ "$2" = "-f" ]; then target="$3"; fi
    if [ "$target" = "c3" ]; then
      echo "permission denied removing gamma" >&2
      exit 1
    fi
    rm -f ` + dokar.ShellQuote(containersDir) + `/"$target".json
    ;;
  rmi)
    target="$2"
    if [ "$2" = "-f" ]; then target="$3"; fi
    if [ "$target" = "registry-1.docker.io/library/fail:latest" ]; then
      echo "image store locked" >&2
      exit 1
    fi
    ;;
esac
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	a := New(dokar.EnvPaths{DokarHome: dataDir, Home: t.TempDir(), DokarBinDir: binDir, PathEnv: binDir})
	defer a.Stop()
	a.client.Binary = fakeBin

	// Channel-backed main-thread dispatcher mirroring mygo.RunOnMain cleanly & race-free.
	mainQ := make(chan func(), 64)
	a.dispatchFn = func(fn func()) {
		mainQ <- fn
	}
	drainUntilDone := func(t *testing.T) (sawProgress bool) {
		t.Helper()
		deadline := time.After(5 * time.Second)
		for a.bulk != nil {
			select {
			case fn := <-mainQ:
				fn()
				if a.bulk != nil && a.bulk.statusLine() != "" {
					sawProgress = true
				}
			case <-deadline:
				t.Fatalf("timed out waiting for bulk operation to complete")
			}
		}
		return sawProgress
	}

	// 1. Bulk Start stopped containers (c2, c3) + duplicate submission prevention while busy.
	a.selectAllVisibleContainers()
	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()
	a.bulkStartContainers(a.selectedContainersInOrder())
	if a.bulk == nil || a.bulk.verb != "Starting" || a.bulk.total != 2 {
		t.Fatalf("expected active bulk Start op for 2 stopped containers, got %+v", a.bulk)
	}
	// Render while in-flight to verify live progress card appears cleanly without panic.
	tt.Frame()
	if !tt.HasText("Starting 1 of 2…") {
		t.Fatalf("expected live progress text in bulk inspector; texts: %v", tt.Texts())
	}
	// Duplicate submission while busy must be ignored.
	a.bulkStopContainers(a.selectedContainersInOrder())
	if a.bulk.verb != "Starting" {
		t.Fatalf("duplicate bulk submission overwrote active op")
	}
	if !drainUntilDone(t) {
		t.Fatalf("expected live progress dispatches during bulk Start")
	}
	if a.errorBanner != "" {
		t.Fatalf("unexpected error after bulk Start: %q", a.errorBanner)
	}

	// 2. Bulk Stop running containers (c1) & Bulk Restart (all 3).
	a.bulkStopContainers(a.selectedContainersInOrder())
	drainUntilDone(t)
	a.bulkRestartContainers(a.selectedContainersInOrder())
	drainUntilDone(t)

	// 3. Bulk Delete with partial failure: c1 (running -> rm -f) & c2 (stopped -> rm) succeed & get pruned; c3 fails & shows error banner.
	a.selectAllVisibleContainers()
	a.bulkRemoveContainers(a.selectedContainersInOrder(), true)
	drainUntilDone(t)

	if len(a.containers) != 1 || a.containers[0].ID != "c3" {
		t.Fatalf("expected c1 and c2 deleted and only c3 remaining; got %+v", a.containers)
	}
	if a.isContainerMultiSelect() || a.selectedContainerID != "c3" {
		t.Fatalf("expected deleted containers pruned from selection leaving c3; multi=%v id=%q map=%+v", a.isContainerMultiSelect(), a.selectedContainerID, a.selectedContainerIDs)
	}
	if !strings.Contains(a.errorBanner, "gamma") || !strings.Contains(a.errorBanner, "permission denied") {
		t.Fatalf("expected partial-failure error banner naming gamma, got %q", a.errorBanner)
	}
	tt.Frame()
	if !tt.HasText("permission denied removing gamma") {
		t.Fatalf("expected error banner rendered in UI; texts: %v", tt.Texts())
	}

	// 4. Bulk Image Delete: Delete Unused skips in-use, reports partial failure cleanly.
	a.page = PageImages
	a.imageStore = dokar.ImageStoreSummary{
		Images: []dokar.ImageRecord{
			{CanonicalRef: "registry-1.docker.io/library/used:latest", DisplayRef: "used:latest", UsedBy: []dokar.ContainerRecord{{ID: "c3", Name: "gamma"}}},
			{CanonicalRef: "registry-1.docker.io/library/ok:latest", DisplayRef: "ok:latest"},
			{CanonicalRef: "registry-1.docker.io/library/fail:latest", DisplayRef: "fail:latest"},
		},
		UnusedCount: 2,
	}
	a.selectAllVisibleImages()
	a.bulkRemoveImages(a.selectedImagesInOrder(), false) // skip in-use
	drainUntilDone(t)
	if !strings.Contains(a.errorBanner, "fail:latest") || !strings.Contains(a.errorBanner, "image store locked") {
		t.Fatalf("expected image partial-failure error banner, got %q", a.errorBanner)
	}

	// Force delete includes in-use image with rmi -f.
	a.imageStore = dokar.ImageStoreSummary{
		Images: []dokar.ImageRecord{
			{CanonicalRef: "registry-1.docker.io/library/used:latest", DisplayRef: "used:latest", UsedBy: []dokar.ContainerRecord{{ID: "c3", Name: "gamma"}}},
			{CanonicalRef: "registry-1.docker.io/library/ok:latest", DisplayRef: "ok:latest"},
		},
		UnusedCount: 1,
	}
	a.selectAllVisibleImages()
	a.bulkRemoveImages(a.selectedImagesInOrder(), true)
	drainUntilDone(t)

	rawLog, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(rawLog)), "\n")
	gotSet := make(map[string]bool, len(lines))
	for _, l := range lines {
		gotSet[l] = true
	}
	for _, want := range []string{
		"start c2",
		"start c3",
		"stop c1",
		"restart c1",
		"restart c2",
		"restart c3",
		"rm -f c1",
		"rm c2",
		"rm c3",
		"rmi registry-1.docker.io/library/ok:latest",
		"rmi registry-1.docker.io/library/fail:latest",
		"rmi -f registry-1.docker.io/library/used:latest",
		"rmi -f registry-1.docker.io/library/ok:latest",
	} {
		if !gotSet[want] {
			sort.Strings(lines)
			t.Fatalf("missing expected CLI invocation %q; recorded:\n%s", want, strings.Join(lines, "\n"))
		}
	}
	if gotSet["rmi registry-1.docker.io/library/used:latest"] {
		t.Fatalf("non-force Delete Unused must never invoke rmi on in-use image")
	}
}

func TestMultiSelectLayoutGeometryAndOffscreenRender(t *testing.T) {
	a := newMultiSelectTestApp(t)

	overlaps := func(r1, r2 ui.Rect) bool {
		return r1.X < r2.X+r2.W && r2.X < r1.X+r1.W && r1.Y < r2.Y+r2.H && r2.Y < r1.Y+r1.H
	}
	mustRect := func(tt *ui.Tester, label string) ui.Rect {
		t.Helper()
		r, ok := tt.Find(label)
		if !ok {
			t.Fatalf("missing element %q in view; texts: %v", label, tt.Texts())
		}
		if r.W <= 0 || r.H <= 0 {
			t.Fatalf("element %q has degenerate bounds %+v", label, r)
		}
		return r
	}

	// 1. Containers multi-select geometry at 1280x800 (and with collapsed sidebar).
	a.page = PageContainers
	a.selectAllVisibleContainers()
	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()

	// Island 2 bounds: padding(8) + sidebar(180) + gap(8) = x 196..492
	selCountR := mustRect(tt, "4 selected")
	selAllR := mustRect(tt, "Select All")
	clearR := mustRect(tt, "Clear")
	if selCountR.X < 196 || clearR.X+clearR.W > 492 {
		t.Fatalf("containers selection footer overflows Island 2 (196..492): count=%+v clear=%+v", selCountR, clearR)
	}
	if overlaps(selCountR, selAllR) || overlaps(selAllR, clearR) {
		t.Fatalf("containers selection footer controls overlap: count=%+v all=%+v clear=%+v", selCountR, selAllR, clearR)
	}

	// Island 3 bulk action buttons must sit cleanly inside x 500..1272 without overlapping.
	startR := mustRect(tt, "Start (2)")
	stopR := mustRect(tt, "Stop (2)")
	restartR := mustRect(tt, "Restart (4)")
	deleteR := mustRect(tt, "Delete (4)")
	for name, r := range map[string]ui.Rect{"Start": startR, "Stop": stopR, "Restart": restartR, "Delete": deleteR} {
		if r.X < 500 || r.X+r.W > 1272 {
			t.Fatalf("container bulk button %s outside Island 3: %+v", name, r)
		}
	}
	if overlaps(startR, stopR) || overlaps(stopR, restartR) || overlaps(restartR, deleteR) {
		t.Fatalf("container bulk action buttons overlap: start=%+v stop=%+v restart=%+v del=%+v", startR, stopR, restartR, deleteR)
	}

	// Collapsed sidebar header controls must still fit cleanly inside 296px list island (x 8..304).
	a.sidebarCollapsed = true
	tt.Frame()
	hdrSearch := mustRect(tt, "Filter Containers (⌘F)")
	hdrNew := mustRect(tt, "Run Container (⌘N)")
	if hdrSearch.X < 8 || hdrNew.X+hdrNew.W > 304 || overlaps(hdrSearch, hdrNew) {
		t.Fatalf("collapsed-sidebar header icons overlap/overflow: search=%+v new=%+v", hdrSearch, hdrNew)
	}
	a.sidebarCollapsed = false

	// 2. Images multi-select geometry: selection footer coexists cleanly ABOVE Prune footer.
	a.page = PageImages
	a.selectAllVisibleImages()
	tt.Frame()

	imgSelCountR := mustRect(tt, "4 selected")
	imgClearR := mustRect(tt, "Clear")
	pruneR := mustRect(tt, "Prune")
	if imgSelCountR.Y+imgSelCountR.H > pruneR.Y {
		t.Fatalf("images selection footer overlaps Prune footer: sel=%+v prune=%+v", imgSelCountR, pruneR)
	}
	if imgClearR.X+imgClearR.W > 492 || pruneR.Y+pruneR.H > 792 {
		t.Fatalf("images footers overflow Island 2 bounds: clear=%+v prune=%+v", imgClearR, pruneR)
	}
	delUnusedR := mustRect(tt, "Delete Unused (2)")
	forceDelR := mustRect(tt, "Force Delete All (4)")
	if delUnusedR.X < 500 || forceDelR.X+forceDelR.W > 1272 || overlaps(delUnusedR, forceDelR) {
		t.Fatalf("images bulk action buttons overlap/overflow Island 3: unused=%+v force=%+v", delUnusedR, forceDelR)
	}

	// 3. Offscreen PNG render check via MyGo plugins/render for both Containers & Images multi-select states.
	renderCheck := func(label string) {
		t.Helper()
		comp := render.Composition{
			Width:      1280,
			Height:     800,
			Scale:      1,
			Frames:     1,
			Dark:       true,
			Background: colWindow,
			View: func(c *ui.Context, _ render.Frame) {
				a.ViewMain(c)
			},
		}
		img, err := render.Still(comp, 0, render.Options{})
		if err != nil {
			t.Fatalf("offscreen render %s failed: %v", label, err)
		}
		if img.Bounds().Dx() != 1280 || img.Bounds().Dy() != 800 {
			t.Fatalf("offscreen render %s unexpected bounds %v", label, img.Bounds())
		}
	}

	a.page = PageContainers
	a.containerBulkDeleteConfirm = true
	renderCheck("containers-multiselect-confirm")
	a.containerBulkDeleteConfirm = false
	a.bulk = &bulkOp{page: PageContainers, verb: "Starting", total: 4, completed: 2, current: "worker"}
	renderCheck("containers-multiselect-progress")
	a.bulk = nil

	a.page = PageImages
	a.imageBulkDeleteConfirm = true
	a.imageBulkDeleteForce = true
	renderCheck("images-multiselect-force-confirm")
	a.imageBulkDeleteConfirm = false
	a.imageBulkDeleteForce = false
}

func TestSettingsStorageBreakdownConfirmBusyAndPostPruneRefresh(t *testing.T) {
	dataDir := t.TempDir()
	binDir := filepath.Join(dataDir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}

	writeChunk := func(rel string, n int) {
		t.Helper()
		p := filepath.Join(dataDir, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		buf := make([]byte, n)
		for i := range buf {
			buf[i] = 0x42
		}
		if err := os.WriteFile(p, buf, 0o644); err != nil {
			t.Fatal(err)
		}
	}

	// Seed realistic $DOKAR_HOME categories (including a stopped container JSON).
	writeChunk("oci/blobs/sha256/blob1", 64*1024)
	writeChunk("build-cache/step1.json", 32*1024)
	writeChunk("build-cache/mounts/pip/wheel.bin", 64*1024)
	writeChunk("volumes/pgdata/_data/table.dat", 48*1024)
	writeChunk("run/logs/c-stopped.log", 24*1024)
	if err := os.MkdirAll(dokar.ContainersDir(dataDir), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(
		filepath.Join(dokar.ContainersDir(dataDir), "c-stopped.json"),
		[]byte(`{"id":"c-stopped","name":"old-job","pid":0,"image":"alpine:3.21","status":"exited","detached":true,"mem_mib":128,"vcpus":1}`),
		0o644,
	); err != nil {
		t.Fatal(err)
	}

	logFile := filepath.Join(dataDir, "storage-cli.log")
	fakeBin := filepath.Join(binDir, "dokar")
	script := `#!/bin/sh
printf '%s\n' "$*" >> ` + dokar.ShellQuote(logFile) + `
case "$1" in
  builder)
    rm -rf ` + dokar.ShellQuote(filepath.Join(dataDir, "build-cache")) + `
    echo "Total reclaimed space: 96.0 KB"
    ;;
  container)
    rm -f ` + dokar.ShellQuote(filepath.Join(dokar.ContainersDir(dataDir), "c-stopped.json")) + `
    rm -f ` + dokar.ShellQuote(filepath.Join(dataDir, "run", "logs", "c-stopped.log")) + `
    echo "Total reclaimed space: 24.0 KB"
    ;;
  system)
    echo "Total reclaimed space: 12.0 KB"
    ;;
esac
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	a := New(dokar.EnvPaths{DokarHome: dataDir, Home: t.TempDir(), DokarBinDir: binDir, PathEnv: binDir})
	defer a.Stop()
	a.client.Binary = fakeBin

	// Channel-backed main-thread dispatcher for deterministic race-free async testing.
	mainQ := make(chan func(), 64)
	a.dispatchFn = func(fn func()) {
		mainQ <- fn
	}
	drainUntil := func(t *testing.T, cond func() bool, what string) {
		t.Helper()
		deadline := time.After(5 * time.Second)
		for !cond() {
			select {
			case fn := <-mainQ:
				fn()
			case <-deadline:
				t.Fatalf("timed out waiting for %s", what)
			}
		}
	}

	// Navigate to Settings -> triggers async storage scan.
	a.showSettingsWindow()
	if !a.storageScanning {
		t.Fatalf("expected showSettingsWindow to start async storage scan")
	}

	st := ui.NewTester(a.ViewSettings, 840, 1280)
	st.Frame()
	if !st.HasText("Calculating…") {
		t.Fatalf("expected Calculating… while initial scan is in flight; texts: %v", st.Texts())
	}

	drainUntil(t, func() bool { return a.storageScanned && !a.storageScanning }, "initial storage scan")
	st.Frame()
	for _, want := range []string{
		"Storage",
		"$DOKAR_HOME",
		"Images",
		"Build Cache",
		"Volumes",
		"Containers",
		"Prune Unused Data…",
		"Local OCI images & rootfs",
		"Cached layer mounts & build steps",
		"Persistent named volumes",
		"Stopped & persistent container data",
	} {
		if !st.HasText(want) {
			t.Fatalf("expected Settings → Storage text %q; got: %v", want, st.Texts())
		}
	}
	if a.storageUsage.BuildCache.Bytes <= 0 || a.storageUsage.Volumes.Bytes <= 0 {
		t.Fatalf("expected positive BuildCache and Volumes bytes, got %+v", a.storageUsage)
	}

	// 1. Inline confirmation open + cancel flow (Volumes: must mention named volumes).
	if err := st.Click("Prune Unused Volumes"); err != nil {
		t.Fatalf("click Prune Unused Volumes: %v", err)
	}
	st.Frame()
	if a.storageConfirm != storageCleanupVolumes {
		t.Fatalf("expected volumes inline confirmation open, got %q", a.storageConfirm)
	}
	if !st.HasText("Confirm Prune Volumes") || !st.HasText("Cancel") {
		t.Fatalf("expected volumes inline confirmation controls; texts: %v", st.Texts())
	}
	if err := st.Click("Cancel"); err != nil {
		t.Fatalf("click Cancel: %v", err)
	}
	st.Frame()
	if a.storageConfirm != storageCleanupNone {
		t.Fatalf("expected Cancel to close inline confirmation, got %q", a.storageConfirm)
	}

	// 2. Confirm Build Cache clear -> busy state disables actions -> re-scans & updates notice.
	if err := st.Click("Clear Build Cache"); err != nil {
		t.Fatalf("click Clear Build Cache: %v", err)
	}
	st.Frame()
	if !st.HasText("Confirm Clear") {
		t.Fatalf("expected Confirm Clear button; texts: %v", st.Texts())
	}
	if err := st.Click("Confirm Clear"); err != nil {
		t.Fatalf("click Confirm Clear: %v", err)
	}
	if a.storageBusyAction != "Clearing build cache…" {
		t.Fatalf("expected busy status while clearing build cache, got %q", a.storageBusyAction)
	}
	// Render while busy: busy status visible and clicks on other cleanup buttons must not open confirms.
	st.Frame()
	if !st.HasText("Clearing build cache…") {
		t.Fatalf("expected busy text rendered while clearing build cache; texts: %v", st.Texts())
	}
	_ = st.Click("Prune Unused Volumes")
	st.Frame()
	if a.storageConfirm != storageCleanupNone {
		t.Fatalf("cleanup buttons must stay disabled while busy; got confirm=%q", a.storageConfirm)
	}

	drainUntil(t, func() bool { return a.storageBusyAction == "" }, "build cache clear")
	st.Frame()
	if a.storageUsage.BuildCache.Bytes != 0 {
		t.Fatalf("expected BuildCache rescan to report 0 B after clear, got %d", a.storageUsage.BuildCache.Bytes)
	}
	if !strings.Contains(a.settingsNotice, "Cleared build cache") || !strings.Contains(a.settingsNotice, "freed") {
		t.Fatalf("expected freed-space notice after clearing build cache, got %q", a.settingsNotice)
	}

	// 3. Prune Stopped Containers -> updates containers list & notice.
	if len(a.containers) != 1 {
		t.Fatalf("expected 1 stopped container before prune, got %d", len(a.containers))
	}
	if err := st.Click("Prune Stopped Containers"); err != nil {
		t.Fatalf("click Prune Stopped Containers: %v", err)
	}
	st.Frame()
	if err := st.Click("Confirm Prune"); err != nil {
		t.Fatalf("click Confirm Prune: %v", err)
	}
	drainUntil(t, func() bool { return a.storageBusyAction == "" }, "container prune")
	if len(a.containers) != 0 {
		t.Fatalf("expected post-prune snapshot refresh to clear pruned stopped container, got %+v", a.containers)
	}

	// 4. Prune Unused Data… confirmation explicitly states named volumes are preserved.
	if err := st.Click("Prune Unused Data"); err != nil {
		t.Fatalf("click Prune Unused Data: %v", err)
	}
	st.Frame()
	if !st.HasText("Named volumes are preserved.") {
		t.Fatalf("expected system prune confirmation to note named volumes are preserved; texts: %v", st.Texts())
	}
	if err := st.Click("Confirm Prune"); err != nil {
		t.Fatalf("click Confirm Prune (system): %v", err)
	}
	drainUntil(t, func() bool { return a.storageBusyAction == "" }, "system prune")

	// 5. Verify recorded CLI commands match exact dokar subcommands.
	rawLog, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(rawLog)), "\n")
	wantLines := []string{
		"builder prune -a -f",
		"container prune -f",
		"system prune -f",
	}
	if len(lines) != len(wantLines) {
		t.Fatalf("unexpected CLI log lines:\ngot:  %#v\nwant: %#v", lines, wantLines)
	}
	for i := range wantLines {
		if lines[i] != wantLines[i] {
			t.Fatalf("CLI log line %d = %q, want %q", i, lines[i], wantLines[i])
		}
	}

	// 6. Offscreen render smoke check via MyGo render plugin.
	comp := render.Composition{
		Width:      1280,
		Height:     900,
		Scale:      1,
		Frames:     1,
		Dark:       true,
		Background: colWindow,
		View: func(c *ui.Context, _ render.Frame) {
			a.ViewMain(c)
		},
	}
	if _, err := render.Still(comp, 0, render.Options{}); err != nil {
		t.Fatalf("offscreen Settings → Storage render failed: %v", err)
	}
}

func TestVolumesNetworksSnapshotsNavigationViewsSheetsAndBulk(t *testing.T) {
	dataDir := t.TempDir()
	homeDir := t.TempDir()
	binDir := t.TempDir()
	logFile := filepath.Join(t.TempDir(), "cli.log")
	fakeBin := filepath.Join(binDir, "dokar")

	script := `#!/bin/sh
printf '%s\n' "$*" >> ` + dokar.ShellQuote(logFile) + `
if [ "$1" = "volume" ] && [ "$2" = "create" ]; then
  mkdir -p "$DOKAR_HOME/volumes/$3/_data"
  echo "$3"
  exit 0
fi
if [ "$1" = "volume" ] && [ "$2" = "rm" ]; then
  target="$3"
  if [ "$3" = "-f" ]; then target="$4"; fi
  rm -rf "$DOKAR_HOME/volumes/$target"
  echo "$target"
  exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "create" ]; then
  eval last="\${$#}"
  mkdir -p "$DOKAR_HOME/networks/$last/peers"
  printf '{"id":"deadbeef1234","name":"%s","driver":"bridge","subnet":"172.25.0.0/24","gateway":"172.25.0.1"}\n' "$last" > "$DOKAR_HOME/networks/$last/meta.json"
  echo "deadbeef1234"
  exit 0
fi
if [ "$1" = "network" ] && [ "$2" = "rm" ]; then
  rm -rf "$DOKAR_HOME/networks/$3"
  echo "$3"
  exit 0
fi
if [ "$1" = "snapshot" ] && [ "$2" = "create" ]; then
  mkdir -p "$DOKAR_HOME/snapshots/$4"
  printf '{"name":"%s","source":"%s","source_kind":"container","image":"alpine:3.21","mem_mib":128,"vcpus":1,"created_unix":1700001000}\n' "$4" "$3" > "$DOKAR_HOME/snapshots/$4/info.json"
  printf 'meta' > "$DOKAR_HOME/snapshots/$4/meta.snap"
  printf 'mem' > "$DOKAR_HOME/snapshots/$4/mem.raw"
  exit 0
fi
if [ "$1" = "snapshot" ] && [ "$2" = "rm" ]; then
  rm -rf "$DOKAR_HOME/snapshots/$3"
  echo "$3"
  exit 0
fi
if [ "$1" = "run" ]; then
  echo "restored9999"
  exit 0
fi
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	// Seed containers, volumes, networks, and snapshots on disk.
	volUsedData := filepath.Join(dataDir, "volumes", "pgdata", "_data")
	if err := os.MkdirAll(volUsedData, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(volUsedData, "db.dat"), make([]byte, 16*1024), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(dataDir, "volumes", "scratch", "_data"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(dataDir, "volumes", "extra", "_data"), 0o755); err != nil {
		t.Fatal(err)
	}

	netAppDir := filepath.Join(dataDir, "networks", "appnet")
	if err := os.MkdirAll(filepath.Join(netAppDir, "peers"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(netAppDir, "meta.json"), []byte(`{"id":"112233445566","name":"appnet","driver":"bridge","subnet":"172.20.0.0/24","gateway":"172.20.0.1","dns_ip":"172.20.0.1"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(netAppDir, "peers", "c1.peer"), []byte("id=c1\nip=172.20.0.9\nmac=52:54:00:aa:bb:cc\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	netIdleDir := filepath.Join(dataDir, "networks", "idlenet")
	if err := os.MkdirAll(netIdleDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(netIdleDir, "meta.json"), []byte(`{"id":"665544332211","name":"idlenet","driver":"bridge","subnet":"172.21.0.0/24","gateway":"172.21.0.1"}`), 0o644); err != nil {
		t.Fatal(err)
	}

	snap1Dir := filepath.Join(dataDir, "snapshots", "warm-alpine")
	if err := os.MkdirAll(snap1Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(snap1Dir, "info.json"), []byte(`{"name":"warm-alpine","source":"web-api","source_kind":"container","image":"alpine:3.21","mem_mib":256,"vcpus":2,"created_unix":1700000500}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(snap1Dir, "meta.snap"), make([]byte, 4096), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(snap1Dir, "mem.raw"), make([]byte, 8192), 0o644); err != nil {
		t.Fatal(err)
	}
	snap2Dir := filepath.Join(dataDir, "snapshots", "base-py")
	if err := os.MkdirAll(snap2Dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(snap2Dir, "info.json"), []byte(`{"name":"base-py","source":"python:3.12","source_kind":"image","image":"python:3.12","mem_mib":128,"vcpus":1,"created_unix":1700000400}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(snap2Dir, "meta.snap"), make([]byte, 4096), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(snap2Dir, "mem.raw"), make([]byte, 4096), 0o644); err != nil {
		t.Fatal(err)
	}

	if err := os.MkdirAll(dokar.ContainersDir(dataDir), 0o755); err != nil {
		t.Fatal(err)
	}
	c1JSON := fmt.Sprintf(`{"id":"c1","name":"web-api","pid":%d,"image":"alpine:3.21","status":"running","network_mode":"appnet","network_aliases":["api","backend"],"mounts":[{"type":"volume","name":"pgdata","source":%q,"destination":"/var/lib/postgresql/data","read_only":false}]}`, os.Getpid(), volUsedData)
	if err := os.WriteFile(filepath.Join(dokar.ContainersDir(dataDir), "c1.json"), []byte(c1JSON), 0o644); err != nil {
		t.Fatal(err)
	}

	a := New(dokar.EnvPaths{DokarHome: dataDir, Home: homeDir, DokarBinDir: binDir})
	defer a.Stop()
	a.client.Binary = fakeBin

	// Serialized main-thread dispatch queue for deterministic async tests.
	mainQueue := make(chan func(), 64)
	a.dispatchFn = func(fn func()) {
		mainQueue <- fn
	}
	drainUntil := func(cond func() bool) {
		t.Helper()
		deadline := time.After(4 * time.Second)
		for !cond() {
			select {
			case fn := <-mainQueue:
				fn()
			case <-deadline:
				t.Fatalf("timed out waiting for async condition")
			}
		}
	}

	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()

	// 1. Navigate via Cmd+3 (Volumes), Cmd+4 (Networks), Cmd+5 (Snapshots), Cmd+1 (Containers).
	tt.Key(ui.Cmd, ui.Key3)
	tt.Frame()
	if a.page != PageVolumes {
		t.Fatalf("expected PageVolumes after Cmd+3, got %d", a.page)
	}
	if !tt.HasText("Volumes") || !tt.HasText("pgdata") || !tt.HasText("In Use") || !tt.HasText("1 container") || !tt.HasText("Unused") {
		t.Fatalf("expected Volumes list & usage rows; got: %v", tt.Texts())
	}

	// Select pgdata and inspect Overview + Used By + container jump link.
	a.handleVolumeRowClick("pgdata", 0)
	tt.Frame()
	if !tt.HasText("Overview") || !tt.HasText("Used By") || !tt.HasText("Reveal in Finder") || !tt.HasText("/var/lib/postgresql/data") {
		t.Fatalf("expected Volume inspector sections; got: %v", tt.Texts())
	}
	if err := tt.Click("Open container web-api"); err != nil {
		t.Fatalf("click Used By container jump: %v", err)
	}
	tt.Frame()
	if a.page != PageContainers || a.selectedContainerID != "c1" {
		t.Fatalf("expected jump to container c1 in PageContainers, got page=%d sel=%q", a.page, a.selectedContainerID)
	}

	// Back to Volumes -> test Cmd+N Create Volume sheet + submit.
	tt.Key(ui.Cmd, ui.Key3)
	tt.Frame()
	tt.Key(ui.Cmd, ui.KeyN)
	tt.Frame()
	if !a.volumeSheetOpen || !tt.HasText("Create Volume") {
		t.Fatalf("expected Create Volume sheet after Cmd+N on Volumes")
	}
	a.volumeSheetName = "newvol"
	tt.Frame()
	if !tt.HasText("dokar volume create newvol") {
		t.Fatalf("expected volume create preview; got: %v", tt.Texts())
	}
	a.submitVolumeSheet()
	drainUntil(func() bool { return !a.volumeSheetSubmitting && !a.volumeSheetOpen })
	if a.selectedVolumeName != "newvol" {
		t.Fatalf("expected newly created volume selected, got %q", a.selectedVolumeName)
	}

	// Inline delete confirmation + Esc cancel + multi-select bulk delete on unused volumes.
	a.handleVolumeRowClick("scratch", 0)
	tt.Frame()
	if err := tt.Click("Remove Volume"); err != nil {
		t.Fatalf("click Remove Volume: %v", err)
	}
	tt.Frame()
	if !a.volumeDeleteConfirm {
		t.Fatalf("expected inline volumeDeleteConfirm")
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.volumeDeleteConfirm {
		t.Fatalf("expected Esc to close volumeDeleteConfirm")
	}
	a.handleVolumeRowClick("extra", ui.Cmd)
	tt.Frame()
	if !a.isVolumeMultiSelect() || !tt.HasText("2 volumes selected") {
		t.Fatalf("expected 2 volumes multi-selected; got: %v", tt.Texts())
	}
	a.bulkRemoveVolumes(a.selectedVolumesInOrder(), false)
	drainUntil(func() bool { return a.bulk == nil && a.busyAction == "" })

	// 2. Networks (Cmd+4): Built-in protection, Connected Containers IP/aliases + jump, Create Network sheet, Multi-select skipping built-in.
	tt.Key(ui.Cmd, ui.Key4)
	tt.Frame()
	if a.page != PageNetworks {
		t.Fatalf("expected PageNetworks after Cmd+4, got %d", a.page)
	}
	if !tt.HasText("bridge") || !tt.HasText("Built-in") || !tt.HasText("Built-in networks cannot be deleted.") {
		t.Fatalf("expected bridge built-in protection; got: %v", tt.Texts())
	}
	a.handleNetworkRowClick("appnet", 0)
	tt.Frame()
	if !tt.HasText("172.20.0.0/24") || !tt.HasText("172.20.0.9") || !tt.HasText("aliases: api, backend") || !tt.HasText("Stop 1 running container(s) on this network before deleting.") {
		t.Fatalf("expected appnet details, IP/aliases, and in-use guard; got: %v", tt.Texts())
	}
	if err := tt.Click("Open container web-api"); err != nil {
		t.Fatalf("click Connected Containers jump: %v", err)
	}
	tt.Frame()
	if a.page != PageContainers || a.selectedContainerID != "c1" {
		t.Fatalf("expected jump to container c1 from Networks")
	}

	// Back to Networks -> Cmd+N Create Network sheet + multi-select skipping built-in.
	tt.Key(ui.Cmd, ui.Key4)
	tt.Frame()
	tt.Key(ui.Cmd, ui.KeyN)
	tt.Frame()
	if !a.networkSheetOpen || !tt.HasText("Create Network") {
		t.Fatalf("expected Create Network sheet after Cmd+N on Networks")
	}
	a.networkSheetName = "meshnet"
	a.networkSheetSubnet = "172.25.0.0/24"
	tt.Frame()
	if !tt.HasText("dokar network create --subnet 172.25.0.0/24 meshnet") {
		t.Fatalf("expected network create CLI preview; got: %v", tt.Texts())
	}
	a.submitNetworkSheet()
	drainUntil(func() bool { return !a.networkSheetSubmitting && !a.networkSheetOpen })

	a.handleNetworkRowClick("bridge", 0)
	a.handleNetworkRowClick("idlenet", ui.Cmd)
	tt.Frame()
	if !a.isNetworkMultiSelect() || !tt.HasText("1 removable") || !tt.HasText("1 built-in") {
		t.Fatalf("expected bulk network breakdown protecting built-in; got: %v", tt.Texts())
	}
	a.bulkRemoveNetworks(a.selectedNetworksInOrder())
	drainUntil(func() bool { return a.bulk == nil && a.busyAction == "" })

	// 3. Snapshots (Cmd+5): List, Inspector, Launch from Snapshot -> Run Sheet --from-snapshot, Create Snapshot sheet, Multi-select bulk delete.
	tt.Key(ui.Cmd, ui.Key5)
	tt.Frame()
	if a.page != PageSnapshots {
		t.Fatalf("expected PageSnapshots after Cmd+5, got %d", a.page)
	}
	if !tt.HasText("warm-alpine") || !tt.HasText("256 MB") || !tt.HasText("2 vCPU") || !tt.HasText("Launch") {
		t.Fatalf("expected Snapshot inspector details; got: %v", tt.Texts())
	}

	// Click Launch -> opens Run sheet pre-wired to --from-snapshot.
	if err := tt.Click("Launch"); err != nil {
		t.Fatalf("click Launch: %v", err)
	}
	tt.Frame()
	if !a.runSheetOpen || a.runFromSnapshot != "warm-alpine" || !tt.HasText("dokar run -d --from-snapshot warm-alpine") {
		t.Fatalf("expected Run sheet pre-wired to --from-snapshot warm-alpine; got: %v", tt.Texts())
	}
	a.submitRunSheet()
	drainUntil(func() bool { return !a.runSubmitting && !a.runSheetOpen })
	if a.page != PageContainers {
		t.Fatalf("expected launch from snapshot to navigate to PageContainers, got %d", a.page)
	}
	tt.Frame() // Flush unmount of closed Run sheet (mirrors invalidateMain in production).

	// Back to Snapshots -> Cmd+N Create Snapshot sheet.
	tt.Key(ui.Cmd, ui.Key5)
	tt.Frame()
	if a.page != PageSnapshots {
		t.Fatalf("expected PageSnapshots after Cmd+5, got %d", a.page)
	}
	tt.Key(ui.Cmd, ui.KeyN)
	tt.Frame()
	if !a.snapshotSheetOpen || !tt.HasText("Create Snapshot") || a.snapshotSheetTarget != "web-api" {
		t.Fatalf("expected Create Snapshot sheet pre-selecting running container web-api; got target=%q", a.snapshotSheetTarget)
	}
	a.snapshotSheetName = "snap-live"
	tt.Frame()
	if !tt.HasText("dokar snapshot create web-api snap-live") {
		t.Fatalf("expected snapshot create CLI preview; got: %v", tt.Texts())
	}
	a.submitSnapshotSheet()
	drainUntil(func() bool { return !a.snapshotSheetSubmitting && !a.snapshotSheetOpen })

	// Multi-select snapshots and bulk delete.
	a.handleSnapshotRowClick("warm-alpine", 0)
	a.handleSnapshotRowClick("base-py", ui.Cmd)
	tt.Frame()
	if !a.isSnapshotMultiSelect() || !tt.HasText("2 snapshots selected") {
		t.Fatalf("expected 2 snapshots multi-selected; got: %v", tt.Texts())
	}
	a.bulkRemoveSnapshots(a.selectedSnapshotsInOrder())
	drainUntil(func() bool { return a.bulk == nil && a.busyAction == "" })

	// Verify recorded CLI calls (including that built-in 'bridge' was NEVER passed to network rm).
	rawLog, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatal(err)
	}
	logText := string(rawLog)
	for _, mustContain := range []string{
		"volume create newvol",
		"volume rm scratch",
		"volume rm extra",
		"network create --subnet 172.25.0.0/24 meshnet",
		"network rm idlenet",
		"run -d --from-snapshot warm-alpine",
		"snapshot create web-api snap-live",
		"snapshot rm warm-alpine",
		"snapshot rm base-py",
	} {
		if !strings.Contains(logText, mustContain) {
			t.Fatalf("expected CLI log to contain %q;\nfull log:\n%s", mustContain, logText)
		}
	}
	if strings.Contains(logText, "network rm bridge") || strings.Contains(logText, "network rm none") {
		t.Fatalf("built-in network must never be passed to network rm;\nfull log:\n%s", logText)
	}

	// Offscreen render smoke checks for all 3 new pages.
	for _, p := range []int{PageVolumes, PageNetworks, PageSnapshots} {
		a.page = p
		comp := render.Composition{
			Width:      1280,
			Height:     800,
			Scale:      1,
			Frames:     1,
			Dark:       true,
			Background: colWindow,
			View: func(c *ui.Context, _ render.Frame) {
				a.ViewMain(c)
			},
		}
		if _, err := render.Still(comp, 0, render.Options{}); err != nil {
			t.Fatalf("offscreen render failed for page %d: %v", p, err)
		}
	}
}

func TestMotionTokensRestrainedCharacter(t *testing.T) {
	// Verify near-critically damped, slightly-serious developer tool tuning (no rubbery bounce).
	if glideSpring.Spring.Duration < 180*time.Millisecond || glideSpring.Spring.Duration > 200*time.Millisecond {
		t.Fatalf("expected glideSpring duration in 180-200ms, got %v", glideSpring.Spring.Duration)
	}
	if glideSpring.Spring.Bounce < 0.04 || glideSpring.Spring.Bounce > 0.06 {
		t.Fatalf("expected glideSpring bounce in 0.04-0.06, got %v", glideSpring.Spring.Bounce)
	}
	if pillSpring.Spring.Duration < 200*time.Millisecond || pillSpring.Spring.Duration > 220*time.Millisecond {
		t.Fatalf("expected pillSpring duration in 200-220ms, got %v", pillSpring.Spring.Duration)
	}
	if pillSpring.Spring.Bounce < 0.06 || pillSpring.Spring.Bounce > 0.08 {
		t.Fatalf("expected pillSpring bounce in 0.06-0.08, got %v", pillSpring.Spring.Bounce)
	}
	if pressOutAnim.Spring.Duration < 160*time.Millisecond || pressOutAnim.Spring.Duration > 180*time.Millisecond {
		t.Fatalf("expected pressOutAnim duration in 160-180ms, got %v", pressOutAnim.Spring.Duration)
	}
	if pressOutAnim.Spring.Bounce < 0.06 || pressOutAnim.Spring.Bounce > 0.08 {
		t.Fatalf("expected pressOutAnim bounce in 0.06-0.08, got %v", pressOutAnim.Spring.Bounce)
	}
	if sheetSpring.Spring.Duration < 220*time.Millisecond || sheetSpring.Spring.Duration > 240*time.Millisecond {
		t.Fatalf("expected sheetSpring duration in 220-240ms, got %v", sheetSpring.Spring.Duration)
	}
	if sheetSpring.Spring.Bounce < 0.05 || sheetSpring.Spring.Bounce > 0.07 {
		t.Fatalf("expected sheetSpring bounce in 0.05-0.07, got %v", sheetSpring.Spring.Bounce)
	}
	if hoverColorAnim.Duration < 120*time.Millisecond || hoverColorAnim.Duration > 140*time.Millisecond {
		t.Fatalf("expected hoverColorAnim duration in 120-140ms, got %v", hoverColorAnim.Duration)
	}
	if pressScaleSmall < 0.98 || pressScaleSmall > 0.99 || pressScaleChip < 0.985 || pressScaleChip > 0.995 {
		t.Fatalf("expected restrained press scales, got small=%v chip=%v", pressScaleSmall, pressScaleChip)
	}

	// Sub-0.5 DIP jitter suppression.
	base := ui.Rect{X: 10, Y: 20, W: 200, H: 48}
	if rectApart(base, ui.Rect{X: 10.49, Y: 19.51, W: 200.3, H: 47.7}) {
		t.Fatalf("rectApart should ignore sub-0.5 DIP deltas")
	}
	if !rectApart(base, ui.Rect{X: 10, Y: 20.51, W: 200, H: 48}) {
		t.Fatalf("rectApart should detect >0.5 DIP movement")
	}
}

func TestGlidingBackdropTrackerSidebarAndLists(t *testing.T) {
	a := New(dokar.EnvPaths{DokarHome: t.TempDir(), Home: t.TempDir()})
	defer a.Stop()
	a.containers = []dokar.ContainerRecord{
		{ID: "c1", Name: "alpha-srv", Image: "alpine:3.21", Status: "exited", ExitCode: 0},
		{ID: "c2", Name: "beta-worker", Image: "alpine:3.21", Status: "exited", ExitCode: 0},
		{ID: "c3", Name: "gamma-cron", Image: "alpine:3.21", Status: "exited", ExitCode: 0},
	}
	a.selectContainer("c1")

	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()
	tt.Advance(20 * time.Millisecond)

	// 1. Sidebar active marker is placed on Containers; hovering Images tracks Images' rect.
	if len(a.sidebarGlide.marks) != 1 {
		t.Fatalf("expected 1 sidebar active marker, got %d", len(a.sidebarGlide.marks))
	}
	initialSidebarBox := a.sidebarGlide.marks[PageContainers].box

	imgRect, ok := tt.Find("Images")
	if !ok {
		t.Fatalf("could not locate Images sidebar row")
	}
	tt.Move(imgRect.X+imgRect.W/2, imgRect.Y+imgRect.H/2)
	tt.Advance(40 * time.Millisecond)
	if !a.sidebarGlide.hover.shown || a.sidebarGlide.hover.at.H <= 0 {
		t.Fatalf("expected sidebar hover glide to track Images row, got %+v", a.sidebarGlide.hover)
	}
	imagesHoverY := a.sidebarGlide.hover.at.Y

	// Glide to Volumes and verify target Y advances smoothly downward.
	volRect, ok := tt.Find("Volumes")
	if !ok {
		t.Fatalf("could not locate Volumes sidebar row")
	}
	tt.Move(volRect.X+volRect.W/2, volRect.Y+volRect.H/2)
	tt.Advance(40 * time.Millisecond)
	if a.sidebarGlide.hover.at.Y <= imagesHoverY {
		t.Fatalf("expected sidebar hover glide Y to move down from Images (%v) to Volumes (%v)", imagesHoverY, a.sidebarGlide.hover.at.Y)
	}

	// Clicking Images hands off the single active marker box so the active indicator glides on pillSpring.
	if err := tt.Click("Images"); err != nil {
		t.Fatalf("click Images: %v", err)
	}
	tt.Advance(40 * time.Millisecond)
	if a.page != PageImages {
		t.Fatalf("expected PageImages, got %d", a.page)
	}
	m, exists := a.sidebarGlide.marks[PageImages]
	if !exists || m.box != initialSidebarBox {
		t.Fatalf("expected single active sidebar marker handoff reusing %q, got %+v", initialSidebarBox, a.sidebarGlide.marks)
	}

	// 2. Return to Containers: verify row hover gliding + single-select marker handoff + multi-select additive marker.
	if err := tt.Click("Containers"); err != nil {
		t.Fatalf("click Containers: %v", err)
	}
	tt.Advance(250 * time.Millisecond)

	betaRect, ok := tt.Find("beta-worker")
	if !ok {
		t.Fatalf("could not locate beta-worker row")
	}
	tt.Move(betaRect.X+betaRect.W/2, betaRect.Y+betaRect.H/2)
	tt.Advance(40 * time.Millisecond)
	if !a.containersGlide.hover.shown || a.containersGlide.hover.at.H <= 0 {
		t.Fatalf("expected containers hover glide to track beta-worker, got %+v", a.containersGlide.hover)
	}
	betaY := a.containersGlide.hover.at.Y

	gammaRect, ok := tt.Find("gamma-cron")
	if !ok {
		t.Fatalf("could not locate gamma-cron row")
	}
	tt.Move(gammaRect.X+gammaRect.W/2, gammaRect.Y+gammaRect.H/2)
	tt.Advance(40 * time.Millisecond)
	if a.containersGlide.hover.at.Y <= betaY {
		t.Fatalf("expected containers hover glide to move from beta (%v) to gamma (%v)", betaY, a.containersGlide.hover.at.Y)
	}

	// Single-select handoff from c1 -> c2 reuses active marker box.
	c1Box := a.containersGlide.marks["c1"].box
	a.handleContainerRowClick("c2", 0)
	tt.Frame()
	if m2, ok := a.containersGlide.marks["c2"]; !ok || m2.box != c1Box {
		t.Fatalf("expected single-select container marker handoff reusing %q, got %+v", c1Box, a.containersGlide.marks)
	}

	// Multi-select (Cmd+click c3) adds a second active marker while keeping c2's marker.
	a.handleContainerRowClick("c3", ui.Cmd)
	tt.Frame()
	if len(a.containersGlide.marks) != 2 {
		t.Fatalf("expected 2 active container markers in multi-select, got %d", len(a.containersGlide.marks))
	}
}

func TestSegmentedPillTrackGlidesAndSettles(t *testing.T) {
	a := New(dokar.EnvPaths{DokarHome: t.TempDir(), Home: t.TempDir()})
	defer a.Stop()
	a.containers = []dokar.ContainerRecord{
		{ID: "stopped-1", Name: "idle-box", Image: "alpine:3.21", Status: "exited", ExitCode: 0},
	}
	a.selectContainer("stopped-1")

	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()
	tt.Advance(300 * time.Millisecond)

	if err := tt.Click("Logs"); err != nil {
		t.Fatalf("click Logs: %v", err)
	}
	if a.containerTab != TabLogs {
		t.Fatalf("expected TabLogs, got %d", a.containerTab)
	}
	tt.Advance(500 * time.Millisecond)

	if err := tt.Click("Terminal"); err != nil {
		t.Fatalf("click Terminal: %v", err)
	}
	if a.containerTab != TabTerminal {
		t.Fatalf("expected TabTerminal, got %d", a.containerTab)
	}
	tt.Advance(500 * time.Millisecond)

	if err := tt.Click("Info"); err != nil {
		t.Fatalf("click Info: %v", err)
	}
	if a.containerTab != TabInfo {
		t.Fatalf("expected TabInfo, got %d", a.containerTab)
	}
	tt.Advance(600 * time.Millisecond)
	if tt.FramePending() {
		t.Fatalf("expected segmented pill and inspector transitions on stopped container to settle completely")
	}
}

func TestReduceMotionFallback(t *testing.T) {
	a := New(dokar.EnvPaths{DokarHome: t.TempDir(), Home: t.TempDir()})
	defer a.Stop()
	a.containers = []dokar.ContainerRecord{
		{ID: "run-1", Name: "live-api", PID: os.Getpid(), Image: "alpine:3.21", Status: "running", Ports: []string{"127.0.0.1:8080->80/tcp"}},
		{ID: "run-2", Name: "live-db", PID: os.Getpid(), Image: "postgres:16", Status: "running"},
	}
	a.selectContainer("run-1")

	var checkedTransitions bool
	tt := ui.NewTester(func(c *ui.Context) {
		if c.Preferences().ReduceMotion && !checkedTransitions {
			checkedTransitions = true
			for name, tr := range map[string]ui.ElementTransition{
				"sheet":     sheetPanelTransition(c),
				"footer":    selectionFooterTransition(c),
				"filter":    filterBarTransition(c),
				"inspector": inspectorEnterTransition(c),
				"confirm":   confirmStripTransition(c),
				"popover":   attachedPopoverTransition(c),
			} {
				if tr.Enter != nil && (tr.Enter.Y != 0 || tr.Enter.X != 0 || tr.Enter.Scale != 0) {
					t.Errorf("%s transition kept spatial Enter motion under ReduceMotion: %+v", name, tr.Enter)
				}
				if tr.Exit != nil && (tr.Exit.Y != 0 || tr.Exit.X != 0 || tr.Exit.Scale != 0) {
					t.Errorf("%s transition kept spatial Exit motion under ReduceMotion: %+v", name, tr.Exit)
				}
			}
		}
		a.ViewMain(c)
	}, 1280, 800)

	tt.SetPreferences(ui.Preferences{ReduceMotion: true})
	tt.Frame()
	tt.Advance(400 * time.Millisecond)

	if !checkedTransitions {
		t.Fatalf("expected ReduceMotion transition assertions to run")
	}

	// Running containers (livePulseDot) must NOT schedule continuous 30fps frames under ReduceMotion.
	if tt.FramePending() {
		t.Fatalf("expected zero continuous animation frames on running containers under ReduceMotion")
	}

	// Active indeterminate pull (liveSpinner + indeterminateGlideBar) must also stay still under ReduceMotion.
	a.page = PageImages
	p := dokar.NewPullProgress("rm-pull", "alpine:3.21", time.Now())
	a.pulls = []*pullJob{{id: "rm-pull", progress: p}}
	a.selectedPullID = "rm-pull"
	tt.Frame()
	tt.Advance(400 * time.Millisecond)
	if tt.FramePending() {
		t.Fatalf("expected zero continuous animation frames for indeterminate pull/spinner under ReduceMotion")
	}

	// Modal sheets render cleanly and settle under ReduceMotion.
	a.openPullSheet("alpine")
	tt.Frame()
	tt.Advance(300 * time.Millisecond)
	if !tt.HasText("Pull Image") {
		t.Fatalf("expected Pull Image sheet visible under ReduceMotion")
	}
	a.pullSheetOpen = false
	tt.Frame()
	tt.Advance(300 * time.Millisecond)
}

func TestPopoverGlidingHoverAndActions(t *testing.T) {
	a := New(dokar.EnvPaths{DokarHome: t.TempDir(), Home: t.TempDir()})
	defer a.Stop()
	a.containers = []dokar.ContainerRecord{
		{ID: "p1", Name: "web-front", PID: os.Getpid(), Image: "nginx:alpine", Status: "running", Ports: []string{"127.0.0.1:8080->80/tcp"}},
		{ID: "p2", Name: "redis-cache", PID: os.Getpid(), Image: "redis:alpine", Status: "running"},
	}

	pt := ui.NewTester(a.ViewPopover, 344, 280)
	pt.Frame()
	pt.Advance(20 * time.Millisecond)

	rowRect, ok := pt.Find("web-front")
	if !ok {
		t.Fatalf("could not locate web-front in popover")
	}
	pt.Move(rowRect.X+rowRect.W/2, rowRect.Y+rowRect.H/2)
	pt.Advance(40 * time.Millisecond)
	if !a.popoverListGlide.hover.shown || a.popoverListGlide.hover.at.H <= 0 {
		t.Fatalf("expected popover list hover glide to track web-front, got %+v", a.popoverListGlide.hover)
	}

	menuRect, ok := pt.Find("Run Container…")
	if !ok {
		t.Fatalf("could not locate Run Container… in popover")
	}
	pt.Move(menuRect.X+menuRect.W/2, menuRect.Y+menuRect.H/2)
	pt.Advance(40 * time.Millisecond)
	if !a.popoverMenuGlide.hover.shown || a.popoverMenuGlide.hover.at.H <= 0 {
		t.Fatalf("expected popover menu hover glide to track Run Container…, got %+v", a.popoverMenuGlide.hover)
	}
}

func TestLiveResourcesCardAndSparklineLayout(t *testing.T) {
	const mb = 1024 * 1024
	a := New(dokar.EnvPaths{DokarHome: t.TempDir(), Home: t.TempDir()})
	defer a.Stop()

	a.containers = []dokar.ContainerRecord{
		{
			ID:          "live-1",
			Name:        "web-api",
			PID:         os.Getpid(),
			Image:       "alpine:3.21",
			Command:     "httpd -f -p 80",
			CreatedUnix: time.Now().Add(-5 * time.Minute).Unix(),
			MemMiB:      4096,
			VCPUs:       2,
			Status:      "running",
			Ephemeral:   true,
			Detached:    true,
		},
		{
			ID:           "dead-1",
			Name:         "db-migrate",
			PID:          0,
			Image:        "alpine:3.21",
			CreatedUnix:  time.Now().Add(-10 * time.Minute).Unix(),
			FinishedUnix: time.Now().Add(-9 * time.Minute).Unix(),
			MemMiB:       512,
			VCPUs:        1,
			Status:       "exited",
			ExitCode:     0,
		},
	}
	a.metrics = dokar.MetricsSnapshot{
		ByContainer: map[string]dokar.ContainerMetrics{
			"live-1": {
				ContainerID:  "live-1",
				PID:          os.Getpid(),
				VCPUs:        2,
				MemLimit:     4096 * mb,
				HasSample:    true,
				HasCPUDelta:  true,
				CPUPercent:   14.2,
				MemBytes:     66 * mb,
				MemPercent:   (66.0 / 4096.0) * 100.0,
				PeakCPUPct:   22.8,
				PeakMemBytes: 74 * mb,
				SampledAt:    time.Now(),
				History: []dokar.MetricPoint{
					{CPUPercent: 0.4, MemBytes: 74 * mb, MemPercent: 1.8},
					{CPUPercent: 8.6, MemBytes: 72 * mb, MemPercent: 1.75},
					{CPUPercent: 22.8, MemBytes: 70 * mb, MemPercent: 1.7},
					{CPUPercent: 18.0, MemBytes: 68 * mb, MemPercent: 1.66},
					{CPUPercent: 14.2, MemBytes: 66 * mb, MemPercent: 1.61},
				},
			},
		},
		Aggregate: dokar.AggregateMetrics{
			RunningCount:  1,
			SampledCount:  1,
			TotalCPUPct:   14.2,
			TotalMemBytes: 66 * mb,
			TotalMemLimit: 4096 * mb,
		},
	}
	a.selectContainer("live-1")

	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()
	for _, want := range []string{
		"Live Resources",
		"CPU",
		"2 vCPU",
		"14.2%",
		"Peak 22.8%",
		"Physical RAM",
		"66 MB",
		"/ 4.0 GB",
		"Peak 74 MB",
		"alpine:3.21",
	} {
		if !tt.HasText(want) {
			t.Fatalf("expected Live Resources text %q; got texts: %v", want, tt.Texts())
		}
	}

	// Exercise actual vector rasterization (gradient fill, 1.5px stroke, terminal dot) at both desktop & min width.
	if img := ui.Render(a.ViewMain, 1280, 800, 1); img == nil || img.Bounds().Dx() != 1280 {
		t.Fatalf("expected valid 1280x800 render with sparklines")
	}
	if img := ui.Render(a.ViewMain, 960, 600, 1); img == nil || img.Bounds().Dx() != 960 {
		t.Fatalf("expected valid 960x600 min-width render with sparklines")
	}

	// Single-point history & empty history must also render cleanly without panic.
	cm := a.metrics.ByContainer["live-1"]
	cm.History = cm.History[:1]
	a.metrics.ByContainer["live-1"] = cm
	if img := ui.Render(a.ViewMain, 1280, 800, 1); img == nil {
		t.Fatalf("expected valid render with single-point sparkline")
	}
	cm.History = nil
	a.metrics.ByContainer["live-1"] = cm
	if img := ui.Render(a.ViewMain, 1280, 800, 1); img == nil {
		t.Fatalf("expected valid render with empty sparkline")
	}

	// Under ReduceMotion, utilization bars and sparklines must settle with zero pending frames.
	tt.SetPreferences(ui.Preferences{ReduceMotion: true})
	tt.Frame()
	tt.Advance(300 * time.Millisecond)
	if tt.FramePending() {
		t.Fatalf("expected zero continuous animation frames for Live Resources under ReduceMotion")
	}

	// Exited container must not display the Live Resources card.
	a.selectContainer("dead-1")
	tt.Frame()
	if tt.HasText("Live Resources") {
		t.Fatalf("did not expect Live Resources card for exited container; got texts: %v", tt.Texts())
	}
}

func TestPopoverLiveTelemetryGlanceAndAlignment(t *testing.T) {
	const mb = 1024 * 1024
	a := New(dokar.EnvPaths{DokarHome: t.TempDir(), Home: t.TempDir()})
	defer a.Stop()

	a.containers = []dokar.ContainerRecord{
		{ID: "p1", Name: "web-front", PID: os.Getpid(), Image: "nginx:alpine", Status: "running", VCPUs: 2, MemMiB: 2048, Ports: []string{"127.0.0.1:8080->80/tcp"}},
		{ID: "p2", Name: "redis-cache", PID: os.Getpid(), Image: "redis:7-alpine", Status: "running", VCPUs: 1, MemMiB: 1024},
	}
	a.metrics = dokar.MetricsSnapshot{
		ByContainer: map[string]dokar.ContainerMetrics{
			"p1": {ContainerID: "p1", PID: os.Getpid(), VCPUs: 2, MemLimit: 2048 * mb, HasSample: true, HasCPUDelta: true, CPUPercent: 14.2, MemBytes: 66 * mb, MemPercent: 3.2},
			"p2": {ContainerID: "p2", PID: os.Getpid(), VCPUs: 1, MemLimit: 1024 * mb, HasSample: true, HasCPUDelta: true, CPUPercent: 0.4, MemBytes: 76 * mb, MemPercent: 7.4},
		},
		Aggregate: dokar.AggregateMetrics{
			RunningCount:  2,
			SampledCount:  2,
			TotalCPUPct:   14.6,
			TotalMemBytes: 142 * mb,
			TotalMemLimit: 3072 * mb,
		},
	}

	const popW = 344
	pt := ui.NewTester(a.ViewPopover, popW, 280)
	pt.Frame()

	for _, want := range []string{
		"Dokar",
		"2 running",
		"142 MB",
		"14.6% CPU",
		"web-front",
		"nginx:alpine",
		":8080",
		"14.2%",
		"66 MB",
		"redis-cache",
		"0.4%",
		"76 MB",
	} {
		rect, ok := pt.Find(want)
		if !ok {
			t.Fatalf("expected popover text %q; got texts: %v", want, pt.Texts())
		}
		if rect.X < 0 || rect.X+rect.W > float32(popW) {
			t.Fatalf("popover text %q clipped outside [0, %d]: %+v", want, popW, rect)
		}
	}

	// Verify right-aligned metrics do not collide horizontally with container names.
	nameRect, _ := pt.Find("web-front")
	cpuRect, _ := pt.Find("14.2%")
	if cpuRect.X < nameRect.X+nameRect.W {
		t.Fatalf("popover CPU readout %+v overlaps container name %+v", cpuRect, nameRect)
	}

	// Hovering a row replaces telemetry with hover action controls cleanly.
	pt.Move(nameRect.X+nameRect.W/2, nameRect.Y+nameRect.H/2)
	pt.Advance(40 * time.Millisecond)
	if img := ui.Render(a.ViewPopover, popW, 280, 1); img == nil {
		t.Fatalf("expected clean popover render")
	}

	// Zero running containers state.
	a.containers = nil
	a.metrics = dokar.MetricsSnapshot{}
	pt.Frame()
	if !pt.HasText("0 running") || !pt.HasText("No running containers") {
		t.Fatalf("expected idle popover state; got texts: %v", pt.Texts())
	}
}

func TestSparklineScalingAndPathHelpers(t *testing.T) {
	if got := computeCPUSparklineCeiling(0, 200); got != 10.0 {
		t.Fatalf("expected idle CPU sparkline floor 10.0, got %v", got)
	}
	if got := computeCPUSparklineCeiling(40, 200); got != 50.0 {
		t.Fatalf("expected 40%% peak CPU sparkline ceiling 50.0, got %v", got)
	}
	if got := computeCPUSparklineCeiling(190, 200); got != 200.0 {
		t.Fatalf("expected CPU sparkline ceiling clamped to maxCPU 200.0, got %v", got)
	}

	// 4096 MiB container with 66 MiB peak uses 10% floor (409.6 MiB) so balloon drops stay visible.
	if got := computeMemSparklineCeiling(66, 4096); got < 409.0 || got > 410.0 {
		t.Fatalf("expected mem sparkline floor ~409.6 MiB, got %v", got)
	}
	if got := computeMemSparklineCeiling(3800, 4096); got != 4096.0 {
		t.Fatalf("expected mem sparkline capped at limit 4096.0, got %v", got)
	}

	// Path builder handles 0, 1, 2, and multi-point series cleanly.
	for _, pts := range [][][2]float32{
		nil,
		{{4, 20}},
		{{4, 30}, {100, 10}},
		{{4, 30}, {36, 12}, {68, 22}, {100, 16}},
	} {
		lp := &ui.Path{}
		ap := &ui.Path{}
		buildSparklinePaths(pts, 38, lp, ap)
	}
}

func TestComposeStacksGroupingCollapseMultiSelectAndStackActions(t *testing.T) {
	dataDir := t.TempDir()
	binDir := filepath.Join(dataDir, "bin")
	if err := os.MkdirAll(binDir, 0o755); err != nil {
		t.Fatal(err)
	}
	argsLog := filepath.Join(dataDir, "cli.log")
	fakeBin := filepath.Join(binDir, "dokar")
	script := "#!/bin/sh\necho \"$*\" >> " + dokar.ShellQuote(argsLog) + "\n"
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	// Write real Compose project state for "shop" so stack actions invoke `dokar compose -p shop ...`.
	// Leave "analytics" without project.json to verify graceful per-container fallback.
	shopState := dokar.ComposeProjectStatePath(dataDir, "shop")
	if err := os.MkdirAll(filepath.Dir(shopState), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(shopState, []byte(`{"name":"shop"}`), 0o644); err != nil {
		t.Fatal(err)
	}

	dispatchCh := make(chan func(), 32)
	a := New(dokar.EnvPaths{DokarHome: dataDir, DokarBinDir: binDir, Home: t.TempDir()})
	defer a.Stop()
	a.client.SetBinary(fakeBin)
	a.dispatchFn = func(fn func()) {
		dispatchCh <- fn
	}

	a.containers = []dokar.ContainerRecord{
		{
			ID:     "shop-web-id",
			Name:   "shop-web-1",
			PID:    os.Getpid(),
			Image:  "nginx:alpine",
			Status: "running",
			Labels: map[string]string{
				dokar.LabelComposeProject: "shop",
				dokar.LabelComposeService: "web",
			},
			Health: &dokar.HealthState{Status: "healthy"},
		},
		{
			ID:       "shop-worker-id",
			Name:     "shop-worker-1",
			Image:    "python:3.12-alpine",
			Status:   "exited",
			ExitCode: 1,
			Labels: map[string]string{
				dokar.LabelComposeProject: "shop",
				dokar.LabelComposeService: "worker",
			},
			Health: &dokar.HealthState{Status: "unhealthy", FailingStreak: 2},
		},
		{
			ID:     "analytics-etl-id",
			Name:   "analytics-etl-1",
			Image:  "alpine:3.21",
			Status: "exited",
			Labels: map[string]string{
				dokar.LabelComposeProject: "analytics",
				dokar.LabelComposeService: "etl",
			},
		},
		{
			ID:     "solo-redis-id",
			Name:   "solo-redis",
			PID:    os.Getpid(),
			Image:  "redis:7-alpine",
			Status: "running",
			Health: &dokar.HealthState{Status: "starting"},
		},
		{
			ID:     "solo-job-id",
			Name:   "solo-job",
			Image:  "busybox:1.37",
			Status: "exited",
		},
	}
	a.selectContainer("shop-web-id")

	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()
	tt.Advance(20 * time.Millisecond)

	// 1. Both Compose stacks, counts, standalone sections, and exception-only health indicators are rendered (never a "healthy" row pill).
	for _, want := range []string{"shop", "1/2", "analytics", "0/1", "Running", "Stopped", "shop-web-1", "shop-worker-1", "analytics-etl-1", "solo-redis", "solo-job", "unhealthy", "starting"} {
		if !tt.HasText(want) {
			t.Fatalf("expected %q in Compose-grouped container list; got texts: %v", want, tt.Texts())
		}
	}
	for _, txt := range tt.Texts() {
		if txt == "healthy" {
			t.Fatalf("healthy containers must not render a 'healthy' pill on list rows; got texts: %v", tt.Texts())
		}
	}

	// 2. Collapse "shop" stack via header toggle button: child rows hide and visibleContainers() updates.
	if err := tt.Click("Toggle stack shop"); err != nil {
		t.Fatalf("click Toggle stack shop: %v", err)
	}
	tt.Frame()
	if !a.isStackCollapsed("shop") {
		t.Fatalf("expected shop stack to be collapsed")
	}
	if tt.HasText("shop-worker-1") {
		t.Fatalf("expected collapsed shop child row shop-worker-1 to be hidden")
	}
	// Visible list omits collapsed shop's 2 children -> 3 visible (analytics-etl-1, solo-redis, solo-job).
	if vis := a.visibleContainers(); len(vis) != 3 {
		t.Fatalf("expected 3 visible containers when shop is collapsed, got %d", len(vis))
	}

	// Active filter temporarily expands collapsed stack matches without mutating collapse state.
	a.filterOpen = true
	a.filterQuery = "worker"
	tt.Frame()
	if !tt.HasText("shop-worker-1") || !a.isStackCollapsed("shop") {
		t.Fatalf("expected search filter to reveal collapsed match while keeping collapsedStacks intact")
	}
	a.filterQuery = ""
	a.filterOpen = false
	tt.Frame()

	// 3. Expand "shop" again and verify multi-select + gliding hover across stack & standalone rows.
	if err := tt.Click("Toggle stack shop"); err != nil {
		t.Fatalf("re-expand shop stack: %v", err)
	}
	tt.Frame()
	if a.isStackCollapsed("shop") || !tt.HasText("shop-worker-1") {
		t.Fatalf("expected shop stack to expand cleanly")
	}

	soloRect, ok := tt.Find("solo-redis")
	if !ok {
		t.Fatalf("missing solo-redis row")
	}
	tt.Move(soloRect.X+soloRect.W/2, soloRect.Y+soloRect.H/2)
	tt.Advance(40 * time.Millisecond)
	if !a.containersGlide.hover.shown {
		t.Fatalf("expected gliding hover backdrop to track rows in Compose-grouped list")
	}

	if err := tt.ClickWith(ui.Cmd, "solo-redis"); err != nil {
		t.Fatalf("cmd-click solo-redis: %v", err)
	}
	tt.Frame()
	if !a.isContainerMultiSelect() || a.selectedContainerCount() != 2 {
		t.Fatalf("expected 2-item multi-select across stack + standalone rows, got %d", a.selectedContainerCount())
	}
	a.exitContainerMultiSelect()
	tt.Frame()

	// 4. Stack quick actions invoke real `dokar compose -p <project> ...` when project.json exists,
	// and fall back to per-container bulk actions when no project.json exists.
	drainUntilIdle := func() {
		t.Helper()
		deadline := time.After(3 * time.Second)
		for a.isBusy() {
			select {
			case fn := <-dispatchCh:
				fn()
			case <-deadline:
				t.Fatalf("timed out waiting for async stack action (busyAction=%q bulk=%+v)", a.busyAction, a.bulk)
			}
		}
	}

	if err := tt.Click("Start stack shop"); err != nil {
		t.Fatalf("click Start stack shop: %v", err)
	}
	drainUntilIdle()
	if a.errorBanner != "" {
		t.Fatalf("unexpected error after Start stack shop: %q", a.errorBanner)
	}
	// Restore in-memory containers after fake CLI refresh so subsequent stack buttons render.
	a.containers = []dokar.ContainerRecord{
		{ID: "shop-web-id", Name: "shop-web-1", PID: os.Getpid(), Image: "nginx:alpine", Status: "running", Labels: map[string]string{dokar.LabelComposeProject: "shop", dokar.LabelComposeService: "web"}},
		{ID: "analytics-etl-id", Name: "analytics-etl-1", Image: "alpine:3.21", Status: "exited", Labels: map[string]string{dokar.LabelComposeProject: "analytics", dokar.LabelComposeService: "etl"}},
	}
	tt.Frame()

	if err := tt.Click("Stop stack shop"); err != nil {
		t.Fatalf("click Stop stack shop: %v", err)
	}
	drainUntilIdle()
	if a.errorBanner != "" {
		t.Fatalf("unexpected error after Stop stack shop: %q", a.errorBanner)
	}
	a.containers = []dokar.ContainerRecord{
		{ID: "analytics-etl-id", Name: "analytics-etl-1", Image: "alpine:3.21", Status: "exited", Labels: map[string]string{dokar.LabelComposeProject: "analytics", dokar.LabelComposeService: "etl"}},
	}
	tt.Frame()

	if err := tt.Click("Start stack analytics"); err != nil {
		t.Fatalf("click Start stack analytics: %v", err)
	}
	drainUntilIdle()
	if a.errorBanner != "" {
		t.Fatalf("unexpected error after fallback Start stack analytics: %q", a.errorBanner)
	}

	rawLog, err := os.ReadFile(argsLog)
	if err != nil {
		t.Fatalf("read fake CLI args log: %v", err)
	}
	logText := string(rawLog)
	for _, wantCmd := range []string{"compose -p shop start", "compose -p shop stop", "start analytics-etl-id"} {
		if !strings.Contains(logText, wantCmd) {
			t.Fatalf("expected CLI invocation %q in log:\n%s", wantCmd, logText)
		}
	}
}

func TestContainerInspectorHealthcheckRestartPolicyAndLabels(t *testing.T) {
	a := New(dokar.EnvPaths{DokarHome: t.TempDir(), Home: t.TempDir()})
	defer a.Stop()

	probeTS := time.Now().Add(-15 * time.Second).UTC().Format(time.RFC3339)
	a.containers = []dokar.ContainerRecord{
		{
			ID:                "hc-1",
			Name:              "shop-api-1",
			PID:               os.Getpid(),
			Image:             "nginx:alpine",
			Command:           "nginx -g 'daemon off;'",
			CreatedUnix:       time.Now().Add(-10 * time.Minute).Unix(),
			MemMiB:            512,
			VCPUs:             2,
			Status:            "running",
			RestartPolicy:     "on-failure",
			RestartMaxRetries: 5,
			RestartCount:      2,
			Labels: map[string]string{
				dokar.LabelComposeProject: "shop",
				dokar.LabelComposeService: "api",
				"app.tier":                "backend",
			},
			Healthcheck: &dokar.HealthcheckConfig{
				Test:       []string{"CMD-SHELL", "curl -fsS http://127.0.0.1:8080/health"},
				IntervalNS: int64(15 * time.Second),
				TimeoutNS:  int64(5 * time.Second),
				Retries:    3,
			},
			Health: &dokar.HealthState{
				Status:        "unhealthy",
				FailingStreak: 3,
				Log: []dokar.HealthLogEntry{
					{Start: probeTS, End: probeTS, ExitCode: 1, Output: "connection refused\n"},
				},
			},
		},
		{
			ID:     "plain-1",
			Name:   "plain-box",
			PID:    os.Getpid(),
			Image:  "alpine:3.21",
			Status: "running",
		},
	}
	a.selectContainer("hc-1")

	tt := ui.NewTester(a.ViewMain, 1280, 1280)
	tt.Frame()

	for _, want := range []string{
		"Unhealthy",
		"Compose",
		"shop / api",
		"Restart Policy",
		"on-failure:5",
		"2 restarts",
		"2 vCPU",
		"512 MB",
		"Healthcheck",
		"3 consecutive failures",
		"curl -fsS http://127.0.0.1:8080/health",
		"Interval",
		"15s",
		"Timeout",
		"5s",
		"Start Period",
		"-",
		"Retries",
		"3",
		"Latest Probe",
		"exit 1",
		"connection refused",
		"Labels",
		dokar.LabelComposeProject,
		dokar.LabelComposeService,
		"app.tier",
		"backend",
	} {
		if !tt.HasText(want) {
			t.Fatalf("expected %q in container inspector; got texts: %v", want, tt.Texts())
		}
	}

	// Clicking a label value triggers copy-with-feedback for that label.
	if err := tt.Click("Copy label app.tier"); err != nil {
		t.Fatalf("click Copy label app.tier: %v", err)
	}
	tt.Frame()
	if !a.isCopied("label-hc-1-app.tier") {
		t.Fatalf("expected click-to-copy feedback for app.tier label")
	}

	// Offscreen Retina render smoke check.
	if img := ui.Render(a.ViewMain, 1280, 900, 1); img == nil {
		t.Fatalf("expected clean offscreen render with Compose/health/labels UI")
	}

	// Plain container without healthcheck or labels omits Healthcheck and Labels sections cleanly.
	a.selectContainer("plain-1")
	tt.Frame()
	if !tt.HasText("Restart Policy") || !tt.HasText("no") {
		t.Fatalf("expected default Restart Policy 'no' for plain container; got texts: %v", tt.Texts())
	}
	if tt.HasText("Healthcheck") || tt.HasText("Labels") {
		t.Fatalf("expected Healthcheck and Labels sections omitted for plain container; got texts: %v", tt.Texts())
	}
}

func TestExceptionOnlyHealthAndZeroMiddotsAcrossViews(t *testing.T) {
	const mb = 1024 * 1024
	a := New(dokar.EnvPaths{DokarHome: t.TempDir(), Home: t.TempDir()})
	defer a.Stop()

	now := time.Now()
	probeTS := now.Add(-6 * time.Second).UTC().Format(time.RFC3339)
	a.containers = []dokar.ContainerRecord{
		{
			ID:                "healthy-1",
			Name:              "backend-api",
			PID:               os.Getpid(),
			Image:             "alabs-local-backend:latest",
			CreatedUnix:       now.Add(-2 * time.Minute).Unix(),
			MemMiB:            4096,
			VCPUs:             8,
			Status:            "running",
			Ports:             []string{"127.0.0.1:8080->8080/tcp"},
			RestartPolicy:     "unless-stopped",
			RestartCount:      1,
			Labels: map[string]string{
				dokar.LabelComposeProject: "alabs",
				dokar.LabelComposeService: "backend",
			},
			Healthcheck: &dokar.HealthcheckConfig{
				Test:          []string{"CMD-SHELL", "curl -fsS http://127.0.0.1:8080/health"},
				IntervalNS:    int64(10 * time.Second),
				TimeoutNS:     int64(5 * time.Second),
				StartPeriodNS: int64(30 * time.Second),
				Retries:       5,
			},
			Health: &dokar.HealthState{
				Status: "healthy",
				Log: []dokar.HealthLogEntry{
					{Start: probeTS, End: probeTS, ExitCode: 0, Output: "ok"},
				},
			},
		},
		{
			ID:          "starting-1",
			Name:        "db-primary",
			PID:         os.Getpid(),
			Image:       "postgres:16-alpine",
			CreatedUnix: now.Add(-10 * time.Second).Unix(),
			MemMiB:      2048,
			VCPUs:       4,
			Status:      "running",
			Health:      &dokar.HealthState{Status: "starting"},
		},
		{
			ID:           "broken-1",
			Name:         "worker-queue",
			PID:          os.Getpid(),
			Image:        "python:3.12-alpine",
			CreatedUnix:  now.Add(-5 * time.Minute).Unix(),
			MemMiB:       1024,
			VCPUs:        2,
			Status:       "running",
			Health:       &dokar.HealthState{Status: "unhealthy", FailingStreak: 4},
		},
		{
			ID:           "stopped-1",
			Name:         "oneoff-migrate",
			Image:        "alpine:3.21",
			CreatedUnix:  now.Add(-15 * time.Minute).Unix(),
			FinishedUnix: now.Add(-4 * time.Minute).Unix(),
			Status:       "exited",
			ExitCode:     2,
		},
	}
	a.metrics = dokar.MetricsSnapshot{
		ByContainer: map[string]dokar.ContainerMetrics{
			"healthy-1": {ContainerID: "healthy-1", PID: os.Getpid(), VCPUs: 8, MemLimit: 4096 * mb, HasSample: true, HasCPUDelta: true, CPUPercent: 1.3, MemBytes: 1331 * mb, MemPercent: 32.5},
		},
		Aggregate: dokar.AggregateMetrics{
			RunningCount:  3,
			SampledCount:  1,
			TotalCPUPct:   1.3,
			TotalMemBytes: 1331 * mb,
			TotalMemLimit: 4096 * mb,
		},
	}
	a.imageStore = dokar.ImageStoreSummary{
		Images: []dokar.ImageRecord{
			{CanonicalRef: "docker.io/library/alpine:3.21", DisplayName: "alpine", DisplayRef: "alpine:3.21", Tag: "3.21", TotalDiskBytes: 8_000_000, RunningCount: 1, UsedBy: []dokar.ContainerRecord{a.containers[0]}},
			{CanonicalRef: "docker.io/library/nginx:alpine", DisplayName: "nginx", DisplayRef: "nginx:alpine", Tag: "alpine", TotalDiskBytes: 24_000_000},
		},
		TotalDiskBytes: 32_000_000,
		UnusedCount:    1,
	}
	a.selectedImageRef = a.imageStore.Images[0].CanonicalRef
	a.volumes = []dokar.VolumeRecord{
		{Name: "pgdata", Driver: "local", DiskBytes: 48_000_000, UsedBy: []dokar.VolumeUsageRef{{Container: a.containers[1], Destination: "/var/lib/postgresql/data"}}},
		{Name: "unused-vol", Driver: "local", DiskBytes: 4_000_000},
	}
	a.selectedVolumeName = "pgdata"
	a.networks = []dokar.NetworkRecord{
		{ID: "bridge", Name: "bridge", Driver: "bridge", Builtin: true},
		{ID: "appnet", Name: "appnet", Driver: "bridge", Subnet: "172.20.0.0/16", Gateway: "172.20.0.1", Containers: []dokar.NetworkContainerEndpoint{{Container: a.containers[0], IPv4Address: "172.20.0.2", Aliases: []string{"api", "backend"}}}},
	}
	a.selectedNetworkName = "appnet"
	a.snapshots = []dokar.SnapshotRecord{
		{Info: dokar.SnapshotInfo{Name: "warm-backend", Source: "alabs-local-backend:latest", MemMiB: 4096, VCPUs: 8}, DiskBytes: 120_000_000},
		{Info: dokar.SnapshotInfo{Name: "warm-db", Source: "postgres:16-alpine", MemMiB: 2048, VCPUs: 4}, DiskBytes: 90_000_000},
	}
	a.selectedSnapshotName = "warm-backend"
	a.storageScanning = true
	a.storageScanned = true
	a.storageUsage = dokar.StorageUsage{
		TotalBytes: 256_000_000,
		Images:     dokar.StorageCategory{Bytes: 128_000_000, ItemCount: 2},
		Volumes:    dokar.StorageCategory{Bytes: 52_000_000, ItemCount: 2},
	}

	assertZeroMiddots := func(label string, texts []string) {
		t.Helper()
		for _, txt := range texts {
			if strings.Contains(txt, "\u00b7") {
				t.Fatalf("%s rendered forbidden middot separator in %q (all texts: %v)", label, txt, texts)
			}
		}
	}

	a.selectContainer("healthy-1")
	tt := ui.NewTester(a.ViewMain, 1280, 1200)
	tt.Frame()
	assertZeroMiddots("containers-healthy", tt.Texts())

	// 1. Healthy container has zero lowercase "healthy" row pills, renders "Running (healthy)" in Status,
	// and renders structured 4-column Healthcheck schedule + plain "Healthy" text ONLY in Healthcheck State.
	healthyCount := 0
	for _, txt := range tt.Texts() {
		if txt == "healthy" {
			t.Fatalf("healthy container must not render 'healthy' row pill; texts: %v", tt.Texts())
		}
		if txt == "Healthy" {
			healthyCount++
		}
	}
	if healthyCount != 1 {
		t.Fatalf("expected 'Healthy' exactly once (plain text in Healthcheck card State, zero pills in header/overview); got %d in %v", healthyCount, tt.Texts())
	}
	for _, want := range []string{"Running (healthy)", "8 vCPU", "4.0 GB", "Interval", "10s", "Timeout", "5s", "Start Period", "30s", "Retries", "5", "unhealthy", "starting", "exit 2"} {
		if !tt.HasText(want) {
			t.Fatalf("expected %q in healthy container view; got texts: %v", want, tt.Texts())
		}
	}

	// 2. Check all pages, bulk views, Command Palette, Run sheet, and Menu Bar popover for zero middots.
	for _, pg := range []struct {
		name string
		page int
	}{
		{"images", PageImages},
		{"volumes", PageVolumes},
		{"networks", PageNetworks},
		{"snapshots", PageSnapshots},
		{"settings", PageSettings},
	} {
		a.page = pg.page
		tt.Frame()
		assertZeroMiddots("page-"+pg.name, tt.Texts())
	}

	// Bulk selection across containers, images, volumes, networks, snapshots.
	a.page = PageContainers
	a.selectAllVisibleContainers()
	tt.Frame()
	assertZeroMiddots("bulk-containers", tt.Texts())
	a.exitContainerMultiSelect()

	a.page = PageImages
	a.selectAllVisibleImages()
	tt.Frame()
	assertZeroMiddots("bulk-images", tt.Texts())
	a.exitImageMultiSelect()

	a.page = PageVolumes
	a.selectAllVisibleVolumes()
	tt.Frame()
	assertZeroMiddots("bulk-volumes", tt.Texts())
	a.exitVolumeMultiSelect()

	a.page = PageNetworks
	a.selectAllVisibleNetworks()
	tt.Frame()
	assertZeroMiddots("bulk-networks", tt.Texts())
	a.exitNetworkMultiSelect()

	a.page = PageSnapshots
	a.selectAllVisibleSnapshots()
	tt.Frame()
	assertZeroMiddots("bulk-snapshots", tt.Texts())
	a.exitSnapshotMultiSelect()

	// Command Palette
	a.page = PageContainers
	a.openPalette()
	tt.Frame()
	assertZeroMiddots("command-palette", tt.Texts())
	a.closePalette()

	// Run sheet from snapshot
	a.openRunFromSnapshotSheet(a.snapshots[0])
	tt.Frame()
	assertZeroMiddots("run-sheet-snapshot", tt.Texts())
	a.runSheetOpen = false

	// Menu Bar Popover
	pt := ui.NewTester(a.ViewPopover, 344, 300)
	pt.Frame()
	assertZeroMiddots("popover", pt.Texts())
}

func TestDesignSystemInlineConfirmAndSettingsErrorBanner(t *testing.T) {
	a := newMultiSelectTestApp(t)

	tt := ui.NewTester(a.ViewMain, 1280, 800)

	// 1. Containers inline delete confirmation: toolbar Remove opens confirmStrip (Cancel first, Stop & Remove second).
	a.page = PageContainers
	a.selectContainer("c-api") // running container "api"
	tt.Frame()
	if err := tt.Click("Remove"); err != nil {
		t.Fatalf("click container Remove: %v", err)
	}
	tt.Advance(200 * time.Millisecond)
	if a.confirmDeleteContainerID != "c-api" {
		t.Fatalf("expected confirmDeleteContainerID=%q after toolbar Remove, got %q", "c-api", a.confirmDeleteContainerID)
	}
	if !tt.HasText("Cancel") || !tt.HasText("Stop & Remove") {
		t.Fatalf("expected inline confirmStrip with Cancel and Stop & Remove; got texts: %v", tt.Texts())
	}
	cancelRect, okCancel := tt.Find("Cancel")
	confirmRect, okConfirm := tt.Find("Stop & Remove")
	if !okCancel || !okConfirm {
		t.Fatalf("expected both Cancel and Stop & Remove buttons in confirmStrip (okCancel=%v okConfirm=%v)", okCancel, okConfirm)
	}
	if cancelRect.X >= confirmRect.X {
		t.Fatalf("expected Cancel (X=%.1f) to be placed left of Stop & Remove (X=%.1f)", cancelRect.X, confirmRect.X)
	}
	if err := tt.Click("Cancel"); err != nil {
		t.Fatalf("click container delete Cancel: %v", err)
	}
	tt.Frame()
	if a.confirmDeleteContainerID != "" {
		t.Fatalf("expected Cancel to clear confirmDeleteContainerID, got %q", a.confirmDeleteContainerID)
	}

	// Stopped container inline delete confirmation uses "Remove Container" and clears on Esc.
	a.selectContainer("c-migrate") // stopped container "migrate"
	tt.Frame()
	if err := tt.Click("Remove"); err != nil {
		t.Fatalf("click stopped container Remove: %v", err)
	}
	tt.Frame()
	if a.confirmDeleteContainerID != "c-migrate" || !tt.HasText("Remove Container") {
		t.Fatalf("expected stopped container confirmStrip with Remove Container; got id=%q texts=%v", a.confirmDeleteContainerID, tt.Texts())
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.confirmDeleteContainerID != "" {
		t.Fatalf("expected Esc to clear confirmDeleteContainerID, got %q", a.confirmDeleteContainerID)
	}

	// 2. Images inline delete confirmation: toolbar Delete image opens confirmStrip (Cancel first, Remove Image second).
	a.switchPage(PageImages)
	tt.Frame()
	wantImg := a.selectedImageRef
	if err := tt.Click("Delete image"); err != nil {
		t.Fatalf("click Delete image: %v", err)
	}
	tt.Advance(200 * time.Millisecond)
	if a.confirmDeleteImageID != wantImg {
		t.Fatalf("expected confirmDeleteImageID=%q after toolbar Delete image, got %q", wantImg, a.confirmDeleteImageID)
	}
	imgCancelRect, okIC := tt.Find("Cancel")
	imgConfirmRect, okIR := tt.Find("Remove Image")
	if !okIC || !okIR {
		t.Fatalf("expected Cancel and Remove Image in image confirmStrip (okIC=%v okIR=%v)", okIC, okIR)
	}
	if imgCancelRect.X >= imgConfirmRect.X {
		t.Fatalf("expected image confirm Cancel (X=%.1f) left of Remove Image (X=%.1f)", imgCancelRect.X, imgConfirmRect.X)
	}
	if err := tt.Click("Cancel"); err != nil {
		t.Fatalf("click image delete Cancel: %v", err)
	}
	tt.Frame()
	if a.confirmDeleteImageID != "" {
		t.Fatalf("expected Cancel to clear confirmDeleteImageID, got %q", a.confirmDeleteImageID)
	}

	// 3. Universal error banner renders in empty Containers/Images states and during live pull.
	a.errorBanner = "daemonless runtime error test"
	savedContainers := a.containers
	a.containers = nil
	a.selectedContainerID = ""
	a.switchPage(PageContainers)
	tt.Frame()
	if !tt.HasText("daemonless runtime error test") || !tt.HasText("Dismiss") {
		t.Fatalf("expected error banner in empty Containers inspector; texts: %v", tt.Texts())
	}
	a.containers = savedContainers

	savedImages := a.imageStore.Images
	a.imageStore.Images = nil
	a.selectedImageRef = ""
	a.switchPage(PageImages)
	tt.Frame()
	if !tt.HasText("daemonless runtime error test") {
		t.Fatalf("expected error banner in empty Images inspector; texts: %v", tt.Texts())
	}
	p := dokar.NewPullProgress("err-pull", "alpine:3.21", time.Now())
	a.pulls = []*pullJob{{id: "err-pull", progress: p}}
	a.selectedPullID = "err-pull"
	tt.Frame()
	if !tt.HasText("daemonless runtime error test") {
		t.Fatalf("expected error banner in live pull inspector; texts: %v", tt.Texts())
	}
	a.pulls = nil
	a.selectedPullID = ""
	a.imageStore.Images = savedImages
	a.errorBanner = ""

	// 4. Settings error banner (settingsError) vs neutral notice (settingsNotice) + Cancel-first confirmStrip.
	a.showSettingsWindow()
	a.settingsError = "shim symlink permission denied"
	a.settingsNotice = "Checked CLI, guest assets, and storage usage."
	a.storageScanned = true
	a.storageUsage = dokar.StorageUsage{
		DataDir: a.dataDir,
		Volumes: dokar.StorageCategory{Bytes: 4096},
	}
	a.storageConfirm = storageCleanupVolumes
	tt.Advance(200 * time.Millisecond)
	if !tt.HasText("shim symlink permission denied") || !tt.HasText("Dismiss") || !tt.HasText("Checked CLI, guest assets, and storage usage.") {
		t.Fatalf("expected both settingsError banner and settingsNotice in Settings; texts: %v", tt.Texts())
	}
	setCancelRect, okSC := tt.Find("Cancel")
	setConfirmRect, okSR := tt.Find("Confirm Prune Volumes")
	if !okSC || !okSR {
		t.Fatalf("expected Cancel and Confirm Prune Volumes in Settings confirmStrip (okSC=%v okSR=%v)", okSC, okSR)
	}
	if setCancelRect.X >= setConfirmRect.X {
		t.Fatalf("expected Settings confirm Cancel (X=%.1f) left of Confirm Prune Volumes (X=%.1f)", setCancelRect.X, setConfirmRect.X)
	}
	if err := tt.Click("Dismiss"); err != nil {
		t.Fatalf("click Settings error Dismiss: %v", err)
	}
	tt.Frame()
	if a.settingsError != "" {
		t.Fatalf("expected Dismiss to clear settingsError, got %q", a.settingsError)
	}
	if a.settingsNotice == "" {
		t.Fatalf("expected dismissing settingsError to preserve settingsNotice")
	}

	// 5. Verify zero em dashes across rendered UI frames.
	for _, pg := range []int{PageContainers, PageImages, PageVolumes, PageNetworks, PageSnapshots, PageSettings} {
		a.page = pg
		tt.Frame()
		for _, txt := range tt.Texts() {
			if strings.Contains(txt, "\u2014") {
				t.Fatalf("page %d rendered forbidden em dash in text %q", pg, txt)
			}
		}
	}
}

func TestLinuxAMD64ExceptionOnlyBadgesInspectorAndSheets(t *testing.T) {
	a := New(dokar.EnvPaths{DokarHome: t.TempDir(), Home: t.TempDir()})
	defer a.Stop()

	now := time.Now()
	a.containers = []dokar.ContainerRecord{
		{
			ID:          "arm-ctr-1",
			Name:        "native-web",
			PID:         os.Getpid(),
			Image:       "alpine:3.21",
			Platform:    "linux/arm64",
			CreatedUnix: now.Add(-2 * time.Minute).Unix(),
			MemMiB:      512,
			VCPUs:       2,
			Status:      "running",
		},
		{
			ID:          "amd-ctr-2",
			Name:        "legacy-x86",
			PID:         os.Getpid(),
			Image:       "legacy/tool:1.0",
			Platform:    "linux/amd64",
			CreatedUnix: now.Add(-1 * time.Minute).Unix(),
			MemMiB:      1024,
			VCPUs:       2,
			Status:      "running",
		},
	}
	a.imageStore = dokar.ImageStoreSummary{
		Images: []dokar.ImageRecord{
			{
				CanonicalRef:   "registry-1.docker.io/library/alpine:3.21",
				DisplayName:    "alpine",
				DisplayRef:     "alpine:3.21",
				Tag:            "3.21",
				ManifestDigest: "sha256:1111111111111111",
				Architecture:   "arm64",
				Platform:       "linux/arm64",
				TotalDiskBytes: 8_000_000,
				Config:         dokar.ImageConfig{OS: "linux", Architecture: "arm64"},
			},
			{
				CanonicalRef:   "registry-1.docker.io/legacy/tool:1.0",
				DisplayName:    "legacy/tool",
				DisplayRef:     "legacy/tool:1.0",
				Tag:            "1.0",
				ManifestDigest: "sha256:2222222222222222",
				Architecture:   "amd64",
				Platform:       "linux/amd64",
				TotalDiskBytes: 42_000_000,
				Config:         dokar.ImageConfig{OS: "linux", Architecture: "amd64"},
			},
		},
		TotalDiskBytes: 50_000_000,
	}

	assertCleanTypography := func(label string, texts []string) {
		t.Helper()
		for _, txt := range texts {
			if strings.Contains(txt, "\u00b7") {
				t.Fatalf("%s rendered forbidden middot in %q", label, txt)
			}
			if strings.Contains(txt, "\u2014") {
				t.Fatalf("%s rendered forbidden em dash in %q", label, txt)
			}
		}
	}
	countExact := func(texts []string, target string) int {
		n := 0
		for _, txt := range texts {
			if txt == target {
				n++
			}
		}
		return n
	}

	tt := ui.NewTester(a.ViewMain, 1280, 900)

	// 1. Containers list & inspector: exception-only amd64 badge (zero arm64 badges) + full Platform in Info card
	a.page = PageContainers
	a.selectContainer("arm-ctr-1")
	tt.Frame()
	assertCleanTypography("containers-arm64", tt.Texts())
	if got := countExact(tt.Texts(), "arm64"); got != 0 {
		t.Fatalf("native arm64 container must not emit arm64 badge spam, got %d in %v", got, tt.Texts())
	}
	if got := countExact(tt.Texts(), "amd64"); got != 1 {
		t.Fatalf("expected exactly 1 amd64 row badge in containers list, got %d in %v", got, tt.Texts())
	}
	if !tt.HasText("Platform") || !tt.HasText("linux/arm64") {
		t.Fatalf("expected native container Info card to show Platform linux/arm64; texts: %v", tt.Texts())
	}

	a.selectContainer("amd-ctr-2")
	tt.Frame()
	assertCleanTypography("containers-amd64", tt.Texts())
	if !tt.HasText("linux/amd64 (Rosetta 2)") {
		t.Fatalf("expected amd64 container Info card to show linux/amd64 (Rosetta 2); texts: %v", tt.Texts())
	}

	// 2. Images list & inspector: exception-only amd64 badge + full Platform in Image Info card
	a.page = PageImages
	a.selectImage(a.imageStore.Images[0].CanonicalRef)
	tt.Frame()
	assertCleanTypography("images-arm64", tt.Texts())
	if got := countExact(tt.Texts(), "arm64"); got != 0 {
		t.Fatalf("native arm64 image must not emit arm64 badge spam, got %d in %v", got, tt.Texts())
	}
	if got := countExact(tt.Texts(), "amd64"); got != 1 {
		t.Fatalf("expected exactly 1 amd64 row badge in images list, got %d in %v", got, tt.Texts())
	}
	if !tt.HasText("Platform") || !tt.HasText("linux/arm64") {
		t.Fatalf("expected arm64 image inspector to show Platform linux/arm64; texts: %v", tt.Texts())
	}

	a.selectImage(a.imageStore.Images[1].CanonicalRef)
	tt.Frame()
	assertCleanTypography("images-amd64", tt.Texts())
	if !tt.HasText("linux/amd64 (Rosetta 2)") {
		t.Fatalf("expected amd64 image inspector to show linux/amd64 (Rosetta 2); texts: %v", tt.Texts())
	}

	// 3. Pull Image sheet: Platform row with Auto (default), arm64, amd64
	a.openPullSheet("python:3.12")
	tt.Frame()
	assertCleanTypography("pull-sheet", tt.Texts())
	if a.pullSheetPlatform != "" {
		t.Fatalf("expected pull sheet default platform to be Auto (''), got %q", a.pullSheetPlatform)
	}
	if !tt.HasText("Platform") || !tt.HasText("Auto") || !tt.HasText("arm64") || !tt.HasText("amd64") {
		t.Fatalf("expected Platform picker chips in Pull sheet; texts: %v", tt.Texts())
	}
	if err := tt.Click("Platform amd64"); err != nil {
		t.Fatalf("click Platform amd64 in Pull sheet: %v", err)
	}
	tt.Frame()
	if a.pullSheetPlatform != "linux/amd64" {
		t.Fatalf("expected pullSheetPlatform=linux/amd64, got %q", a.pullSheetPlatform)
	}
	if err := tt.Click("Platform arm64"); err != nil {
		t.Fatalf("click Platform arm64 in Pull sheet: %v", err)
	}
	tt.Frame()
	if a.pullSheetPlatform != "linux/arm64" {
		t.Fatalf("expected pullSheetPlatform=linux/arm64, got %q", a.pullSheetPlatform)
	}
	if err := tt.Click("Platform Auto"); err != nil {
		t.Fatalf("click Platform Auto in Pull sheet: %v", err)
	}
	tt.Frame()
	if a.pullSheetPlatform != "" {
		t.Fatalf("expected pullSheetPlatform='' after clicking Auto, got %q", a.pullSheetPlatform)
	}
	a.pullSheetOpen = false
	tt.Advance(350 * time.Millisecond)

	// 4. Run Container sheet: Platform row (Auto default for arm64, linux/amd64 pre-selected for amd64 image)
	a.openRunSheet("legacy/tool:1.0")
	tt.Advance(350 * time.Millisecond)
	assertCleanTypography("run-sheet-amd64", tt.Texts())
	if a.runPlatform != "linux/amd64" {
		t.Fatalf("expected Run sheet for amd64-only image to default to linux/amd64, got %q", a.runPlatform)
	}
	if !tt.HasText("--platform linux/amd64") {
		// Live CLI preview contains full command string; verify substring in texts.
		foundPreview := false
		for _, txt := range tt.Texts() {
			if strings.Contains(txt, "--platform linux/amd64") {
				foundPreview = true
				break
			}
		}
		if !foundPreview {
			t.Fatalf("expected Run sheet CLI preview to include --platform linux/amd64; texts: %v", tt.Texts())
		}
	}
	if err := tt.Click("Platform Auto"); err != nil {
		t.Fatalf("click Platform Auto in Run sheet: %v", err)
	}
	tt.Frame()
	if a.runPlatform != "" {
		t.Fatalf("expected runPlatform='' after clicking Auto, got %q", a.runPlatform)
	}
	for _, txt := range tt.Texts() {
		if strings.Contains(txt, "--platform") {
			t.Fatalf("expected Auto Run sheet preview to omit --platform, found %q", txt)
		}
	}
	if err := tt.Click("Platform arm64"); err != nil {
		t.Fatalf("click Platform arm64 in Run sheet: %v", err)
	}
	tt.Frame()
	if a.runPlatform != "linux/arm64" {
		t.Fatalf("expected runPlatform=linux/arm64, got %q", a.runPlatform)
	}
	a.runSheetOpen = false
}