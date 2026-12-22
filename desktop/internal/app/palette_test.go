package app

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/plugins/render"
	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

func newPaletteTestApp(t *testing.T) (*App, string) {
	t.Helper()
	dataDir := t.TempDir()
	homeDir := t.TempDir()

	logFile := filepath.Join(dataDir, "cli-calls.log")
	fakeBin := filepath.Join(dataDir, "fake-dokar")
	script := "#!/bin/sh\necho \"$@\" >> " + logFile + "\nexit 0\n"
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	a := New(dokar.EnvPaths{DokarHome: dataDir, Home: homeDir})
	a.client.SetBinary(fakeBin)

	a.containers = []dokar.ContainerRecord{
		{
			ID:          "c-web-111111",
			Name:        "web-api",
			PID:         os.Getpid(),
			Image:       "alpine:3.21",
			Command:     "httpd -f -p 80",
			CreatedUnix: 1700000300,
			MemMiB:      256,
			VCPUs:       2,
			Status:      "running",
			Detached:    true,
		},
		{
			ID:           "c-mig-222222",
			Name:         "migrate-db",
			PID:          0,
			Image:        "postgres:16-alpine",
			Command:      "sh -c 'exit 1'",
			CreatedUnix:  1700000200,
			FinishedUnix: 1700000205,
			MemMiB:       512,
			VCPUs:        2,
			Status:       "exited",
			ExitCode:     1,
			Detached:     true,
		},
	}
	a.selectContainer("c-web-111111")

	a.imageStore = dokar.ImageStoreSummary{
		Images: []dokar.ImageRecord{
			{
				CanonicalRef:   "registry-1.docker.io/library/alpine:3.21",
				DisplayName:    "alpine",
				DisplayRef:     "alpine:3.21",
				Registry:       "registry-1.docker.io",
				Repository:     "library/alpine",
				Tag:            "3.21",
				TotalDiskBytes: 8_400_000,
				UsedBy:         []dokar.ContainerRecord{a.containers[0]},
				RunningCount:   1,
			},
			{
				CanonicalRef:   "registry-1.docker.io/library/postgres:16-alpine",
				DisplayName:    "postgres",
				DisplayRef:     "postgres:16-alpine",
				Registry:       "registry-1.docker.io",
				Repository:     "library/postgres",
				Tag:            "16-alpine",
				TotalDiskBytes: 94_000_000,
			},
		},
		TotalDiskBytes: 102_400_000,
	}
	a.selectedImageRef = a.imageStore.Images[0].CanonicalRef

	a.volumes = []dokar.VolumeRecord{
		{
			Name:      "pgdata",
			Driver:    "local",
			DiskBytes: 24_000_000,
			UsedBy:    []dokar.VolumeUsageRef{{Container: a.containers[0], Destination: "/data"}},
		},
		{
			Name:      "scratch-cache",
			Driver:    "local",
			DiskBytes: 4_000_000,
		},
	}
	a.selectedVolumeName = "pgdata"

	a.networks = []dokar.NetworkRecord{
		{ID: "bridge", Name: "bridge", Driver: "bridge", Builtin: true},
		{ID: "net-app", Name: "appnet", Driver: "bridge", Subnet: "172.20.0.0/24", Gateway: "172.20.0.1"},
	}
	a.selectedNetworkName = "bridge"

	a.snapshots = []dokar.SnapshotRecord{
		{
			Info: dokar.SnapshotInfo{
				Name:   "warm-alpine",
				Source: "alpine:3.21",
				MemMiB: 256,
				VCPUs:  2,
			},
			DiskBytes: 18_000_000,
		},
	}
	a.selectedSnapshotName = "warm-alpine"

	return a, logFile
}

func TestCommandPaletteFuzzySearchAndRanking(t *testing.T) {
	a, _ := newPaletteTestApp(t)
	defer a.Stop()

	// 1. Score hierarchy: exact > prefix > word-boundary substring > substring > fuzzy subsequence
	exact, ok1 := scoreTokenAgainstField("web-api", "web-api")
	prefix, ok2 := scoreTokenAgainstField("web", "web-api")
	boundary, ok3 := scoreTokenAgainstField("api", "web-api")
	sub, ok4 := scoreTokenAgainstField("b-a", "web-api")
	fuzzy, ok5 := scoreTokenAgainstField("wpi", "web-api")
	if !ok1 || !ok2 || !ok3 || !ok4 || !ok5 {
		t.Fatalf("expected all match levels to succeed: %v %v %v %v %v", ok1, ok2, ok3, ok4, ok5)
	}
	if !(exact > prefix && prefix > boundary && boundary > sub && sub > fuzzy) {
		t.Fatalf("unexpected score ordering: exact=%d prefix=%d boundary=%d sub=%d fuzzy=%d",
			exact, prefix, boundary, sub, fuzzy)
	}

	// 2. Empty query includes all categories and preserves natural order
	all := a.filteredPaletteCommands("")
	if len(all) < 20 {
		t.Fatalf("expected rich command index on empty query, got %d", len(all))
	}
	seenCats := map[paletteCategory]bool{}
	for _, cmd := range all {
		seenCats[cmd.Category] = true
	}
	for _, wantCat := range []paletteCategory{
		paletteCatActions,
		paletteCatNavigation,
		paletteCatContainers,
		paletteCatImages,
		paletteCatVolumes,
		paletteCatNetworks,
		paletteCatSnapshots,
	} {
		if !seenCats[wantCat] {
			t.Fatalf("expected category %q in empty palette index", wantCat.label())
		}
	}
	for _, cmd := range all {
		for _, field := range append([]string{cmd.Title, cmd.Subtitle, cmd.Badge}, cmd.Meta...) {
			if strings.Contains(field, "\u00b7") {
				t.Fatalf("palette command %q contains middot separator in %q", cmd.ID, field)
			}
		}
		if cmd.ID == "container-info-c-web-111111" {
			if cmd.Subtitle != "alpine:3.21" || cmd.Badge != "Info" {
				t.Fatalf("expected container-info subtitle to be pure image and Info in trailing badge; got sub=%q badge=%q", cmd.Subtitle, cmd.Badge)
			}
			if len(cmd.Meta) != 0 {
				t.Fatalf("expected quiet running container palette entry with zero noise meta; got %v", cmd.Meta)
			}
		}
	}

	// 3. Targeted fuzzy & multi-token ranking checks across all resource domains
	cases := []struct {
		query  string
		wantID string
	}{
		{query: "web-api", wantID: "container-info-c-web-111111"},
		{query: "wapi", wantID: "container-info-c-web-111111"},
		{query: "shell web", wantID: "container-shell-c-web-111111"},
		{query: "logs web", wantID: "container-logs-c-web-111111"},
		{query: "stop web", wantID: "container-stop-c-web-111111"},
		{query: "restart web", wantID: "container-restart-c-web-111111"},
		{query: "start migrate", wantID: "container-start-c-mig-222222"},
		{query: "run alpine", wantID: "image-run-registry-1.docker.io/library/alpine:3.21"},
		{query: "postgres:16-alpine", wantID: "image-jump-registry-1.docker.io/library/postgres:16-alpine"},
		{query: "pull image", wantID: "action-pull-image"},
		{query: "pgdata", wantID: "volume-jump-pgdata"},
		{query: "appnet", wantID: "network-jump-appnet"},
		{query: "warm-alpine", wantID: "snapshot-jump-warm-alpine"},
		{query: "warm-run warm", wantID: "snapshot-warmrun-warm-alpine"},
		{query: "storage", wantID: "action-open-storage"},
		{query: "toggle sidebar", wantID: "action-toggle-sidebar"},
		{query: "refresh", wantID: "action-refresh"},
	}
	for _, tc := range cases {
		got := a.filteredPaletteCommands(tc.query)
		if len(got) == 0 {
			t.Fatalf("query %q returned 0 results; want top %q", tc.query, tc.wantID)
		}
		if got[0].ID != tc.wantID {
			top := make([]string, 0, min(len(got), 4))
			for _, item := range got[:min(len(got), 4)] {
				top = append(top, item.ID+"("+item.Title+")")
			}
			t.Errorf("query %q ranked %q first; want %q (top: %v)", tc.query, got[0].ID, tc.wantID, top)
		}
	}

	// 4. Non-matching query returns empty slice cleanly
	if none := a.filteredPaletteCommands("zzzz-nonexistent-xyz"); len(none) != 0 {
		t.Fatalf("expected 0 matches for nonsense query, got %d", len(none))
	}
}

func TestCommandPaletteOverlayKeyboardAndExecution(t *testing.T) {
	a, logFile := newPaletteTestApp(t)
	defer a.Stop()

	// Serialized async dispatch queue for deterministic container lifecycle checks.
	mainQueue := make(chan func(), 32)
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

	// 1. Sidebar search affordance (⌘K) opens the Command Palette
	if !tt.HasText("Search…") || !tt.HasText("⌘K") {
		t.Fatalf("expected sidebar Command Palette affordance; got texts: %v", tt.Texts())
	}
	if err := tt.Click("Command Palette"); err != nil {
		t.Fatalf("click sidebar Command Palette trigger: %v", err)
	}
	tt.Frame()
	if !a.paletteOpen {
		t.Fatalf("expected paletteOpen=true after clicking sidebar trigger")
	}
	if !tt.HasText("Actions") || !tt.HasText("Navigation") || !tt.HasText("Run Container") || !tt.HasText("⌘N") {
		t.Fatalf("expected palette categories and actions; got texts: %v", tt.Texts())
	}

	// 2. Esc dismisses palette
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.paletteOpen {
		t.Fatalf("expected Esc to close Command Palette")
	}

	// 3. ⌘K opens and toggles closed cleanly
	tt.Key(ui.Cmd, ui.KeyK)
	tt.Frame()
	if !a.paletteOpen {
		t.Fatalf("expected Cmd+K to open Command Palette")
	}
	tt.Key(ui.Cmd, ui.KeyK)
	tt.Frame()
	if a.paletteOpen {
		t.Fatalf("expected second Cmd+K to toggle Command Palette closed")
	}

	// 4. Backdrop click dismisses palette
	tt.Key(ui.Cmd, ui.KeyK)
	tt.Frame()
	if !a.paletteOpen {
		t.Fatalf("expected palette open before backdrop click")
	}
	tt.ClickAt(12, 12)
	tt.Frame()
	if a.paletteOpen {
		t.Fatalf("expected clicking backdrop to close Command Palette")
	}

	// 5. Keyboard navigation: ↑/↓ and Ctrl+N/Ctrl+P wrap & move active index smoothly
	tt.Key(ui.Cmd, ui.KeyK)
	tt.Frame()
	if a.paletteActiveIdx != 0 {
		t.Fatalf("expected initial paletteActiveIdx=0, got %d", a.paletteActiveIdx)
	}
	tt.Key(0, ui.KeyDown)
	tt.Frame()
	if a.paletteActiveIdx != 1 {
		t.Fatalf("expected KeyDown to move paletteActiveIdx to 1, got %d", a.paletteActiveIdx)
	}
	tt.Key(ui.Ctrl, ui.KeyN)
	tt.Frame()
	if a.paletteActiveIdx != 2 {
		t.Fatalf("expected Ctrl+N to move paletteActiveIdx to 2, got %d", a.paletteActiveIdx)
	}
	tt.Key(ui.Ctrl, ui.KeyP)
	tt.Frame()
	if a.paletteActiveIdx != 1 {
		t.Fatalf("expected Ctrl+P to move paletteActiveIdx to 1, got %d", a.paletteActiveIdx)
	}
	tt.Key(0, ui.KeyUp)
	tt.Frame()
	if a.paletteActiveIdx != 0 {
		t.Fatalf("expected KeyUp to move paletteActiveIdx to 0, got %d", a.paletteActiveIdx)
	}
	// Wrapping up from 0 lands on last item
	totalItems := len(a.filteredPaletteCommands(""))
	tt.Key(0, ui.KeyUp)
	tt.Frame()
	if a.paletteActiveIdx != totalItems-1 {
		t.Fatalf("expected KeyUp from 0 to wrap to %d, got %d", totalItems-1, a.paletteActiveIdx)
	}

	// 6. Typing filters live, resets index to 0, and Enter executes "Open Logs: web-api"
	tt.Type("logs web")
	tt.Frame()
	if a.paletteQuery != "logs web" {
		t.Fatalf("expected auto-focused palette input to capture typed query, got %q", a.paletteQuery)
	}
	if a.paletteActiveIdx != 0 {
		t.Fatalf("expected query change to reset paletteActiveIdx to 0, got %d", a.paletteActiveIdx)
	}
	tt.Key(0, ui.KeyEnter)
	tt.Frame()
	if a.paletteOpen {
		t.Fatalf("expected Enter to close palette after executing command")
	}
	if a.page != PageContainers || a.selectedContainerID != "c-web-111111" || a.containerTab != TabLogs {
		t.Fatalf("expected Open Logs: web-api to jump to container Logs tab, got page=%d id=%q tab=%d",
			a.page, a.selectedContainerID, a.containerTab)
	}

	// 7. Execute Warm-run from Snapshot via palette
	tt.Key(ui.Cmd, ui.KeyK)
	tt.Frame()
	tt.Type("warm-run warm")
	tt.Frame()
	tt.Key(0, ui.KeyEnter)
	tt.Frame()
	if !a.runSheetOpen || a.runFromSnapshot != "warm-alpine" {
		t.Fatalf("expected Warm-run from Snapshot to open Run sheet with warm-alpine; open=%v snap=%q",
			a.runSheetOpen, a.runFromSnapshot)
	}
	a.runSheetOpen = false
	tt.Frame()

	// 8. Execute Jump to Volume, Jump to Network, Jump to Image, Run from Image, Open Pull Sheet, Open Storage Settings, Toggle Sidebar
	runQuery := func(q string) {
		t.Helper()
		tt.Key(ui.Cmd, ui.KeyK)
		tt.Frame()
		tt.Type(q)
		tt.Frame()
		tt.Key(0, ui.KeyEnter)
		tt.Frame()
	}

	runQuery("pgdata")
	if a.page != PageVolumes || a.selectedVolumeName != "pgdata" {
		t.Fatalf("expected jump to volume pgdata, got page=%d vol=%q", a.page, a.selectedVolumeName)
	}

	runQuery("appnet")
	if a.page != PageNetworks || a.selectedNetworkName != "appnet" {
		t.Fatalf("expected jump to network appnet, got page=%d net=%q", a.page, a.selectedNetworkName)
	}

	runQuery("postgres:16-alpine")
	if a.page != PageImages || a.selectedImageRef != "registry-1.docker.io/library/postgres:16-alpine" {
		t.Fatalf("expected jump to postgres image, got page=%d img=%q", a.page, a.selectedImageRef)
	}

	runQuery("run alpine")
	if !a.runSheetOpen || a.runImage != "alpine:3.21" {
		t.Fatalf("expected Run from image to open Run sheet with alpine:3.21, got open=%v img=%q", a.runSheetOpen, a.runImage)
	}
	a.runSheetOpen = false
	tt.Frame()

	runQuery("pull image")
	if !a.pullSheetOpen {
		t.Fatalf("expected Pull Image command to open Pull sheet")
	}
	a.pullSheetOpen = false
	tt.Frame()

	runQuery("open storage settings")
	if a.page != PageSettings {
		t.Fatalf("expected Open Storage Settings to switch to PageSettings, got %d", a.page)
	}

	runQuery("toggle sidebar")
	if !a.sidebarCollapsed {
		t.Fatalf("expected Toggle Sidebar to collapse sidebar")
	}
	runQuery("toggle sidebar")
	if a.sidebarCollapsed {
		t.Fatalf("expected second Toggle Sidebar to expand sidebar")
	}

	// 9. Execute container Stop action via palette and confirm CLI invocation
	runQuery("stop web")
	drainUntil(func() bool { return a.busyAction == "" })
	rawLog, err := os.ReadFile(logFile)
	if err != nil {
		t.Fatalf("read fake dokar log: %v", err)
	}
	if !strings.Contains(string(rawLog), "stop c-web-111111") {
		t.Fatalf("expected fake dokar CLI to receive 'stop c-web-111111'; got:\n%s", string(rawLog))
	}

	// 10. Offscreen still render smoke test with Command Palette open
	a.openPalette()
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
		t.Fatalf("offscreen render failed with Command Palette open: %v", err)
	}
}

func TestKeyboardFirstShortcutsAndGuards(t *testing.T) {
	a, _ := newPaletteTestApp(t)
	defer a.Stop()

	tt := ui.NewTester(a.ViewMain, 1280, 800)
	tt.Frame()

	// 1. Section shortcuts: ⌘1–⌘5, ⌘6, ⌘,
	navChecks := []struct {
		key  ui.Key
		want int
	}{
		{ui.Key2, PageImages},
		{ui.Key3, PageVolumes},
		{ui.Key4, PageNetworks},
		{ui.Key5, PageSnapshots},
		{ui.Key6, PageSettings},
		{ui.Key1, PageContainers},
		{ui.KeyComma, PageSettings},
		{ui.Key1, PageContainers},
	}
	for _, nc := range navChecks {
		tt.Key(ui.Cmd, nc.key)
		tt.Frame()
		if a.page != nc.want {
			t.Fatalf("Cmd+%v: expected page %d, got %d", nc.key, nc.want, a.page)
		}
	}

	// 2. Container inspector tab shortcuts: ⌘⇧I / ⌘⇧L / ⌘⇧T
	tt.Key(ui.Cmd|ui.Shift, ui.KeyL)
	tt.Frame()
	if a.containerTab != TabLogs {
		t.Fatalf("expected Cmd+Shift+L to switch to TabLogs, got %d", a.containerTab)
	}
	tt.Key(ui.Cmd|ui.Shift, ui.KeyT)
	tt.Frame()
	if a.containerTab != TabTerminal {
		t.Fatalf("expected Cmd+Shift+T to switch to TabTerminal, got %d", a.containerTab)
	}
	tt.Key(ui.Cmd|ui.Shift, ui.KeyI)
	tt.Frame()
	if a.containerTab != TabInfo {
		t.Fatalf("expected Cmd+Shift+I to switch to TabInfo, got %d", a.containerTab)
	}

	// Outside Containers view, ⌘⇧L does not mutate containerTab
	tt.Key(ui.Cmd, ui.Key2)
	tt.Frame()
	tt.Key(ui.Cmd|ui.Shift, ui.KeyL)
	tt.Frame()
	if a.containerTab != TabInfo {
		t.Fatalf("expected Cmd+Shift+L outside Containers view to leave containerTab=TabInfo, got %d", a.containerTab)
	}
	tt.Key(ui.Cmd, ui.Key1)
	tt.Frame()

	// 3. Typing inside a focused text input (filter bar) must NEVER be hijacked
	tt.Key(ui.Cmd, ui.KeyF)
	tt.Frame()
	if !a.filterOpen {
		t.Fatalf("expected Cmd+F to open list filter bar")
	}
	tt.Type("web123kl")
	tt.Frame()
	if a.filterQuery != "web123kl" {
		t.Fatalf("expected filter input to receive typed text untouched, got %q", a.filterQuery)
	}
	if a.page != PageContainers || a.paletteOpen {
		t.Fatalf("typing in filter input unexpectedly triggered navigation or palette: page=%d palette=%v", a.page, a.paletteOpen)
	}
	// Arrow down & Cmd+A while filter text input is focused must not alter container selection
	selBefore := a.selectedContainerID
	tt.Key(0, ui.KeyDown)
	tt.Key(ui.Cmd, ui.KeyA)
	tt.Frame()
	if a.selectedContainerID != selBefore || a.isContainerMultiSelect() {
		t.Fatalf("expected list selection untouched while typing in filter bar (sel=%q multi=%v)",
			a.selectedContainerID, a.isContainerMultiSelect())
	}
	// Esc closes focused filter bar
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.filterOpen || a.filterQuery != "" {
		t.Fatalf("expected Esc to dismiss focused filter bar")
	}

	// 4. Guard when embedded terminal (Shell tab) is active
	a.containerTab = TabTerminal
	a.term = &terminal.Terminal{}
	a.termContainerID = a.selectedContainerID
	a.filterOpen = true
	a.filterQuery = "keep-me"
	// Ensure filterHandle is NOT focused; active embedded terminal owns interaction.
	tt.Frame()
	// Unmodified text, arrows, Esc, Cmd+F, Cmd+N, Cmd+A must not hijack active embedded terminal.
	tt.Key(0, ui.KeyDown)
	tt.Key(ui.Cmd, ui.KeyA)
	tt.Key(ui.Cmd, ui.KeyF)
	tt.Key(ui.Cmd, ui.KeyN)
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.runSheetOpen {
		t.Fatalf("expected Cmd+N not to hijack active embedded terminal")
	}
	if a.isContainerMultiSelect() || a.selectedContainerID != selBefore {
		t.Fatalf("expected list shortcuts not to hijack active embedded terminal")
	}
	if !a.filterOpen || a.filterQuery != "keep-me" {
		t.Fatalf("expected Esc not to be swallowed by ViewMain when embedded terminal is active")
	}
	// Explicit inspector tab switch (⌘⇧I) and palette toggle (⌘K) still work cleanly.
	tt.Key(ui.Cmd, ui.KeyK)
	tt.Frame()
	if !a.paletteOpen {
		t.Fatalf("expected Cmd+K to open Command Palette from Shell tab")
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	tt.Key(ui.Cmd|ui.Shift, ui.KeyI)
	tt.Frame()
	if a.containerTab != TabInfo {
		t.Fatalf("expected Cmd+Shift+I to switch from Shell tab back to Info tab")
	}
	a.term = nil
	a.termContainerID = ""

	// 5. Another modal sheet open blocks Cmd+K and section shortcuts
	a.openRunSheet("")
	tt.Frame()
	tt.Key(ui.Cmd, ui.KeyK)
	tt.Key(ui.Cmd, ui.Key3)
	tt.Frame()
	if a.paletteOpen || a.page != PageContainers {
		t.Fatalf("expected modal sheet to block Cmd+K and Cmd+3; palette=%v page=%d", a.paletteOpen, a.page)
	}
	a.runSheetOpen = false
}

func TestCommandPaletteReduceMotionFallback(t *testing.T) {
	a, _ := newPaletteTestApp(t)
	defer a.Stop()

	var checkedTransitions bool
	tt := ui.NewTester(func(c *ui.Context) {
		if c.Preferences().ReduceMotion && !checkedTransitions {
			checkedTransitions = true
			for name, tr := range map[string]ui.ElementTransition{
				"sheetPanel":    sheetPanelTransition(c),
				"sheetBackdrop": sheetBackdropTransition(c),
			} {
				if tr.Enter != nil && (tr.Enter.X != 0 || tr.Enter.Y != 0 || tr.Enter.Scale != 0) {
					t.Errorf("%s kept spatial Enter motion under ReduceMotion: %+v", name, tr.Enter)
				}
				if tr.Exit != nil && (tr.Exit.X != 0 || tr.Exit.Y != 0 || tr.Exit.Scale != 0) {
					t.Errorf("%s kept spatial Exit motion under ReduceMotion: %+v", name, tr.Exit)
				}
			}
		}
		a.ViewMain(c)
	}, 1280, 800)

	tt.SetPreferences(ui.Preferences{ReduceMotion: true})
	tt.Frame()

	tt.Key(ui.Cmd, ui.KeyK)
	tt.Frame()
	tt.Advance(400 * time.Millisecond)

	if !checkedTransitions {
		t.Fatalf("expected ReduceMotion transition checks to run")
	}
	if !a.paletteOpen || !tt.HasText("Run Container") {
		t.Fatalf("expected Command Palette visible under ReduceMotion")
	}
	if tt.FramePending() {
		t.Fatalf("expected Command Palette to settle with zero continuous frames under ReduceMotion")
	}

	// Navigate active row under ReduceMotion and confirm immediate settle
	tt.Key(0, ui.KeyDown)
	tt.Key(ui.Ctrl, ui.KeyN)
	tt.Frame()
	tt.Advance(400 * time.Millisecond)
	if a.paletteActiveIdx != 2 {
		t.Fatalf("expected paletteActiveIdx=2 after navigation under ReduceMotion, got %d", a.paletteActiveIdx)
	}
	if tt.FramePending() {
		t.Fatalf("expected gliding active row backdrop to settle immediately under ReduceMotion")
	}
}
