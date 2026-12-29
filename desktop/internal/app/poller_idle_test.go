package app

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/dokar/desktop/internal/dokar"
)

func newTempDokarEnv(t *testing.T) (dokar.EnvPaths, string) {
	t.Helper()
	dir := t.TempDir()
	env := dokar.EnvPaths{
		DokarHome: dir,
		Home:      dir,
	}
	return env, dir
}

func writeTestContainerJSON(t *testing.T, dataDir string, rec dokar.ContainerRecord) {
	t.Helper()
	cdir := dokar.ContainersDir(dataDir)
	if err := os.MkdirAll(cdir, 0o755); err != nil {
		t.Fatal(err)
	}
	raw, err := json.Marshal(rec)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(cdir, rec.ID+".json"), raw, 0o644); err != nil {
		t.Fatal(err)
	}
}

func TestVolumeAndSnapshotFastRefreshPreservesCachedDiskBytes(t *testing.T) {
	env, dataDir := newTempDokarEnv(t)

	// Seed a volume with real data on disk.
	volData := filepath.Join(dataDir, "volumes", "pgdata", "_data")
	if err := os.MkdirAll(volData, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(volData, "db.bin"), make([]byte, 32*1024), 0o644); err != nil {
		t.Fatal(err)
	}

	// Seed a snapshot with real data on disk.
	snapDir := filepath.Join(dataDir, "snapshots", "warm-db")
	if err := os.MkdirAll(snapDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(snapDir, "info.json"), []byte(`{"name":"warm-db","source":"postgres:16","created_unix":1700000100,"mem_mib":512,"vcpus":2}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(snapDir, "mem.raw"), make([]byte, 48*1024), 0o644); err != nil {
		t.Fatal(err)
	}

	// On startup (PageContainers), fast metadata loading must NOT walk DiskBytes.
	a := New(env)
	if len(a.volumes) != 1 || a.volumes[0].DiskBytes != 0 || a.volumes[0].DiskMeasured {
		t.Fatalf("expected unmeasured volume on initial PageContainers load, got %+v", a.volumes)
	}
	if len(a.snapshots) != 1 || a.snapshots[0].DiskBytes != 0 || a.snapshots[0].DiskMeasured {
		t.Fatalf("expected unmeasured snapshot on initial PageContainers load, got %+v", a.snapshots)
	}

	// Switching to PageVolumes measures volume DiskBytes (synchronously when dispatchFn is nil).
	a.switchPage(PageVolumes)
	if a.volumes[0].DiskBytes <= 0 || !a.volumes[0].DiskMeasured {
		t.Fatalf("expected measured volume DiskBytes on PageVolumes, got %+v", a.volumes[0])
	}
	measuredVolBytes := a.volumes[0].DiskBytes
	// Snapshots should still be untouched because we didn't open Snapshots.
	if a.snapshots[0].DiskBytes != 0 {
		t.Fatalf("expected snapshots to remain unmeasured while on PageVolumes, got %+v", a.snapshots[0])
	}

	// Subsequent fast metadata refreshes MUST preserve cached volume DiskBytes (never flicker to 0).
	a.syncRefreshNow()
	if a.volumes[0].DiskBytes != measuredVolBytes || !a.volumes[0].DiskMeasured {
		t.Fatalf("fast refresh flickered volume DiskBytes: got %d (measured=%v), want %d",
			a.volumes[0].DiskBytes, a.volumes[0].DiskMeasured, measuredVolBytes)
	}

	// Switching to PageSnapshots measures snapshot DiskBytes and preserves across fast refreshes.
	a.switchPage(PageSnapshots)
	if a.snapshots[0].DiskBytes <= 0 || !a.snapshots[0].DiskMeasured {
		t.Fatalf("expected measured snapshot DiskBytes on PageSnapshots, got %+v", a.snapshots[0])
	}
	measuredSnapBytes := a.snapshots[0].DiskBytes
	a.syncRefreshNow()
	if a.snapshots[0].DiskBytes != measuredSnapBytes || !a.snapshots[0].DiskMeasured {
		t.Fatalf("fast refresh flickered snapshot DiskBytes: got %d, want %d",
			a.snapshots[0].DiskBytes, measuredSnapBytes)
	}
}

func TestPollerHiddenWindowIdleGating(t *testing.T) {
	env, dataDir := newTempDokarEnv(t)
	writeTestContainerJSON(t, dataDir, dokar.ContainerRecord{
		ID:           "c-stopped",
		Name:         "idle-box",
		Image:        "alpine:latest",
		Status:       "exited",
		FinishedUnix: time.Now().Add(-5 * time.Minute).Unix(),
	})

	a := New(env)
	var mainMu sync.Mutex
	var dispatches atomic.Int64
	var invalidations atomic.Int64
	var pollTicks atomic.Int64

	a.dispatchFn = func(fn func()) {
		dispatches.Add(1)
		mainMu.Lock()
		defer mainMu.Unlock()
		fn()
	}
	a.onInvalidate = func() {
		invalidations.Add(1)
	}
	a.onPollTick = func() {
		pollTicks.Add(1)
	}

	// Hide all windows (menu-bar-only idle mode) BEFORE starting poller.
	mainMu.Lock()
	a.setMainVisible(false)
	a.setPopoverVisible(false)
	mainMu.Unlock()

	a.StartPoller()
	defer a.Stop()

	// Wait 1.2s — previously this would trigger ~5 logTick dispatches + ~2 stateTick dispatches!
	time.Sleep(1200 * time.Millisecond)
	if got := pollTicks.Load(); got != 0 {
		t.Fatalf("expected 0 poll ticks while all windows are hidden, got %d", got)
	}
	if got := dispatches.Load(); got != 0 {
		t.Fatalf("expected 0 main-thread dispatches while hidden, got %d", got)
	}
	if got := invalidations.Load(); got != 0 {
		t.Fatalf("expected 0 UI invalidations while hidden, got %d", got)
	}

	// Showing the main window should immediately wake the poller and refresh once.
	mainMu.Lock()
	a.showMainWindow()
	mainMu.Unlock()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && pollTicks.Load() == 0 {
		time.Sleep(20 * time.Millisecond)
	}
	if pollTicks.Load() == 0 {
		t.Fatal("expected immediate poll after showMainWindow()")
	}
	if invalidations.Load() == 0 {
		t.Fatal("expected UI invalidation after showMainWindow() refresh")
	}
}

func TestPollerVisibleStoppedIdleZeroInvalidations(t *testing.T) {
	env, dataDir := newTempDokarEnv(t)
	writeTestContainerJSON(t, dataDir, dokar.ContainerRecord{
		ID:           "c-stopped-1",
		Name:         "stopped-api",
		Image:        "alpine:latest",
		Status:       "exited",
		FinishedUnix: time.Now().Add(-10 * time.Minute).Unix(),
	})

	a := New(env)
	var mainMu sync.Mutex
	var dispatches atomic.Int64
	var invalidations atomic.Int64

	a.dispatchFn = func(fn func()) {
		dispatches.Add(1)
		mainMu.Lock()
		defer mainMu.Unlock()
		fn()
	}
	a.onInvalidate = func() {
		invalidations.Add(1)
	}

	mainMu.Lock()
	a.page = PageContainers
	a.containerTab = TabInfo
	a.setMainVisible(true)
	mainMu.Unlock()

	a.StartPoller()
	defer a.Stop()

	// Seed poller with one explicit refresh, then reset counters and observe steady visible idle.
	a.TriggerRefresh()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) && dispatches.Load() == 0 {
		time.Sleep(20 * time.Millisecond)
	}
	time.Sleep(100 * time.Millisecond)
	dispatches.Store(0)
	invalidations.Store(0)

	// Wait past one full idle state poll interval (2.5s) -> must produce ZERO dispatches & ZERO invalidations!
	time.Sleep(2800 * time.Millisecond)
	if got := dispatches.Load(); got != 0 {
		t.Fatalf("expected 0 steady-state idle dispatches for stopped containers on Info tab, got %d", got)
	}
	if got := invalidations.Load(); got != 0 {
		t.Fatalf("expected 0 steady-state idle invalidations for stopped containers on Info tab, got %d", got)
	}
}

func TestPollerBackgroundLogTailingGatedAndRaceSafe(t *testing.T) {
	env, dataDir := newTempDokarEnv(t)
	logPath := filepath.Join(dataDir, "run", "logs", "c-live.log")
	if err := os.MkdirAll(filepath.Dir(logPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(logPath, []byte("initial line\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	writeTestContainerJSON(t, dataDir, dokar.ContainerRecord{
		ID:          "c-live",
		Name:        "live-worker",
		Image:       "alpine:latest",
		Status:      "running",
		PID:         os.Getpid(),
		CreatedUnix: time.Now().Add(-5 * time.Minute).Unix(),
		LogPath:     logPath,
	})

	a := New(env)
	var mainMu sync.Mutex
	var invalidations atomic.Int64

	a.dispatchFn = func(fn func()) {
		mainMu.Lock()
		defer mainMu.Unlock()
		fn()
	}
	a.onInvalidate = func() {
		invalidations.Add(1)
	}

	// Start on Info tab: log tailer must NOT poll or invalidate on log changes while on Info.
	mainMu.Lock()
	a.page = PageContainers
	a.containerTab = TabInfo
	a.setMainVisible(true)
	mainMu.Unlock()

	a.StartPoller()
	defer a.Stop()

	time.Sleep(350 * time.Millisecond)
	mainMu.Lock()
	linesOnInfo := a.tailer.VisibleLines("")
	mainMu.Unlock()
	if len(linesOnInfo) != 0 {
		t.Fatalf("expected log tailer not to poll while on Info tab, got lines=%v", linesOnInfo)
	}

	// Switch to Logs tab -> background poller loads initial log line and invalidates.
	invalidations.Store(0)
	mainMu.Lock()
	a.setContainerTab(TabLogs)
	mainMu.Unlock()

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mainMu.Lock()
		lines := a.tailer.VisibleLines("")
		mainMu.Unlock()
		if len(lines) == 1 && lines[0] == "initial line" {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	mainMu.Lock()
	lines := a.tailer.VisibleLines("")
	mainMu.Unlock()
	if len(lines) != 1 || lines[0] != "initial line" {
		t.Fatalf("expected initial log line after switching to TabLogs, got %v", lines)
	}

	// Append a new log line -> background poller picks it up and invalidates.
	f, err := os.OpenFile(logPath, os.O_APPEND|os.O_WRONLY, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = f.WriteString("second line\n")
	_ = f.Close()

	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		mainMu.Lock()
		lines = a.tailer.VisibleLines("")
		mainMu.Unlock()
		if len(lines) == 2 {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if len(lines) != 2 || lines[1] != "second line" {
		t.Fatalf("expected second log line from background tailer, got %v", lines)
	}
	if invalidations.Load() == 0 {
		t.Fatal("expected invalidation when new log bytes arrived")
	}
}

func TestInfoUptimeKeyOnlyChangesWhenFormattedDurationChanges(t *testing.T) {
	base := time.Unix(1700000000, 0)
	stopped := []dokar.ContainerRecord{{
		ID:           "s1",
		Status:       "exited",
		FinishedUnix: base.Add(-10 * time.Second).Unix(),
	}}
	if _, ok := infoUptimeKey(stopped, "s1", base); ok {
		t.Fatal("stopped container should not produce a live uptime key")
	}

	running := []dokar.ContainerRecord{{
		ID:          "r1",
		Status:      "running",
		PID:         os.Getpid(),
		CreatedUnix: base.Add(-5 * time.Minute).Unix(),
	}}
	k1, ok1 := infoUptimeKey(running, "r1", base)
	k2, ok2 := infoUptimeKey(running, "r1", base.Add(15*time.Second))
	k3, ok3 := infoUptimeKey(running, "r1", base.Add(65*time.Second))
	if !ok1 || !ok2 || !ok3 {
		t.Fatal("expected valid uptime keys for running container")
	}
	if k1 != k2 {
		t.Fatalf("expected unchanged uptime key within same minute (5m), got %q vs %q", k1, k2)
	}
	if k1 == k3 {
		t.Fatalf("expected uptime key to advance after crossing minute boundary, got %q", k3)
	}
}
