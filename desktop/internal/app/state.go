package app

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

const (
	PageContainers = 0
	PageImages     = 1
	PageVolumes    = 2
	PageNetworks   = 3
	PageSnapshots  = 4
	PageSettings   = 5
)

const (
	TabInfo     = 0
	TabLogs     = 1
	TabTerminal = 2
)

type storageCleanupKind string

const (
	storageCleanupNone       storageCleanupKind = ""
	storageCleanupImages     storageCleanupKind = "images"
	storageCleanupBuildCache storageCleanupKind = "build-cache"
	storageCleanupVolumes    storageCleanupKind = "volumes"
	storageCleanupContainers storageCleanupKind = "containers"
	storageCleanupSystem     storageCleanupKind = "system"
)

const (
	// Adaptive visible polling cadences (stopped completely when all windows are hidden).
	activeStatePollInterval = 1000 * time.Millisecond
	idleStatePollInterval   = 2500 * time.Millisecond
	metricsPollInterval     = 1750 * time.Millisecond
	logPollInterval         = 250 * time.Millisecond
	pullElapsedPollInterval = 1000 * time.Millisecond
	diskUsageCacheTTL       = 45 * time.Second
)

// pollUIState mirrors main-thread UI state read by the background poller goroutine.
type pollUIState struct {
	mainVisible              bool
	popoverVisible           bool
	settingsVisible          bool
	page                     int
	containerTab             int
	selectedContainerID      string
	selectedContainerRunning bool
	hasRunningContainers     bool
	hasActivePulls           bool
	hasBusyAction            bool
	runSheetOpen             bool
	tailer                   *dokar.LogTailer
	tailerContainerID        string
	copiedUntil              time.Time
}

// pullJob represents one concurrent in-flight or failed OCI image pull.
type pullJob struct {
	id       string
	progress dokar.PullProgress
	cancel   context.CancelFunc
	done     bool
}

// App owns all UI state, background refresh workers, and live backend handles.
// All fields are mutated exclusively on the main thread (via window.Update or
// mygo.RunOnMain), except refreshCh which triggers immediate background polls.
type App struct {
	env       dokar.EnvPaths
	dataDir   string
	client    *dokar.Client
	prefs     dokar.Preferences
	envStatus dokar.EnvironmentStatus

	mainWin     *mygo.Window
	settingsWin *mygo.Window
	popoverWin  *mygo.Window
	tray        *mygo.Tray
	quitting    bool

	// Navigation
	page                int
	sidebarCollapsed    bool
	selectedContainerID string
	containerTab        int
	selectedImageRef    string
	selectedVolumeName  string
	selectedNetworkName string
	selectedSnapshotName string

	// Multi-selection state (independent per list page)
	selectedContainerIDs       map[string]bool
	containerAnchorID          string
	collapsedStacks            map[string]bool
	confirmDeleteContainerID   string
	containerBulkDeleteConfirm bool
	selectedImageRefs          map[string]bool
	imageAnchorRef             string
	confirmDeleteImageID       string
	imageBulkDeleteConfirm     bool
	imageBulkDeleteForce       bool
	selectedVolumeNames        map[string]bool
	volumeAnchorName           string
	volumeDeleteConfirm        bool
	volumePruneConfirm         bool
	volumeBulkDeleteConfirm    bool
	volumeBulkDeleteForce      bool
	selectedNetworkNames       map[string]bool
	networkAnchorName          string
	networkDeleteConfirm       bool
	networkPruneConfirm        bool
	networkBulkDeleteConfirm   bool
	selectedSnapshotNames      map[string]bool
	snapshotAnchorName         string
	snapshotDeleteConfirm      bool
	snapshotBulkDeleteConfirm  bool

	// Live async bulk operation state
	bulk       *bulkOp
	bulkCancel context.CancelFunc

	// Optional dispatch hook (nil in production -> mygo.RunOnMain; injectable in tests)
	dispatchFn func(func())

	// Optional test hooks (nil in production)
	mainVisibleOverride *bool
	onInvalidate        func()
	onPollTick          func()

	// Live backend snapshot
	containers         []dokar.ContainerRecord
	imageStore         dokar.ImageStoreSummary
	volumes            []dokar.VolumeRecord
	networks           []dokar.NetworkRecord
	snapshots          []dokar.SnapshotRecord
	metricsCollector   *dokar.MetricsCollector
	metrics            dokar.MetricsSnapshot
	imageStoreCache    *dokar.ImageStoreCache
	resourceRefreshSeq int
	lastFingerprint    string

	// Cached recursive DiskBytes measurements for Volumes & Snapshots (computed lazily when page is visible)
	volumeDiskCache        map[string]dokar.DiskUsage
	volumeDiskMeasuredAt   time.Time
	volumeDiskScanning     bool
	volumeDiskSeq          int
	snapshotDiskCache      map[string]dokar.DiskUsage
	snapshotDiskMeasuredAt time.Time
	snapshotDiskScanning   bool
	snapshotDiskSeq        int

	// Window visibility state (main-thread mirrored into pollState for background poller)
	mainVisible     bool
	popoverVisible  bool
	settingsVisible bool

	// Feedback
	busyAction   string
	errorBanner  string
	copiedLabel  string
	copiedUntil  time.Time

	// Quiet filter (Cmd+F or type-to-filter)
	filterOpen   bool
	filterQuery  string
	filterHandle ui.Handle

	// Command Palette (Cmd+K)
	paletteOpen        bool
	paletteQuery       string
	palettePrevQuery   string
	paletteActiveIdx   int
	paletteScrollToSel bool
	paletteInputHandle ui.Handle
	paletteGlide       rowGlideList

	// Container Logs
	tailer         *dokar.LogTailer
	logContainerID string
	logFilter      string
	logScroll      ui.ScrollState
	logFollow      bool
	lastLogCount   int

	// Container Shell (embedded PTY + external terminal fallback)
	term            *terminal.Terminal
	termHandle      ui.Handle
	termContainerID string
	termErr         string
	termStarting    bool

	// Images pull modal sheet (06) & concurrent live pull jobs (05)
	pullSheetOpen     bool
	pullSheetRef      string
	pullSheetPlatform string
	pullSheetError    string
	pulls          []*pullJob
	selectedPullID string
	pullSeq        int

	// Create Volume Sheet
	volumeSheetOpen       bool
	volumeSheetName       string
	volumeSheetError      string
	volumeSheetSubmitting bool

	// Create Network Sheet
	networkSheetOpen       bool
	networkSheetName       string
	networkSheetSubnet     string
	networkSheetGateway    string
	networkSheetError      string
	networkSheetSubmitting bool

	// Create Snapshot Sheet
	snapshotSheetOpen       bool
	snapshotSheetTarget     string
	snapshotSheetName       string
	snapshotSheetError      string
	snapshotSheetSubmitting bool

	// Run Container Sheet (04 & 07)
	runSheetOpen        bool
	runMoreOpen         bool
	runSubmitting       bool
	runCancel           context.CancelFunc
	runPullProgress     *dokar.PullProgress
	runError            string
	runImage            string
	runPlatform         string
	runFromSnapshot     string
	runFromSnapshotMeta *dokar.SnapshotRecord
	runCommand      string
	runPorts        string
	runMounts       string
	runRootfsMode   int
	runName         string
	runVCPUs        string
	runMemMiB       string
	runEnv          string

	// Settings
	settingsShimConflictConfirm bool
	settingsCLIConflictConfirm  bool
	settingsNotice              string
	settingsError               string
	settingsVCPUsText           string
	settingsMemText             string

	// Settings → Storage
	storageUsage            dokar.StorageUsage
	storageScanned          bool
	storageScanning         bool
	storageScanSeq          int
	storageConfirm          storageCleanupKind
	storageBusyAction       string
	storageOpCancel         context.CancelFunc
	settingsScrollToStorage bool

	// Composed UI motion trackers (main-thread only)
	sidebarGlide     rowGlideList
	containersGlide  rowGlideList
	imagesGlide      rowGlideList
	volumesGlide     rowGlideList
	networksGlide    rowGlideList
	snapshotsGlide   rowGlideList
	popoverListGlide rowGlideList
	popoverMenuGlide rowGlideList
	spinRevisions    map[string]int

	// Poller coordination & cross-goroutine state
	pollMu           sync.RWMutex
	pollState        pollUIState
	tailerResetEpoch atomic.Uint64
	pollerRunning    atomic.Bool
	pendingFullEnv   atomic.Bool

	wakeCh    chan struct{}
	refreshCh chan struct{}
	stopOnce  sync.Once
	stopCh    chan struct{}
}

// New initializes application state from the live host environment.
func New(env dokar.EnvPaths) *App {
	dataDir := dokar.ResolveDataDir(env)
	prefs := dokar.LoadPreferences(dataDir)

	a := &App{
		env:               env,
		dataDir:           dataDir,
		client:            dokar.NewClient(env),
		prefs:             prefs,
		envStatus:         dokar.CheckEnvironment(env),
		metricsCollector:  dokar.NewMetricsCollector(),
		imageStoreCache:   dokar.NewImageStoreCache(),
		volumeDiskCache:   make(map[string]dokar.DiskUsage),
		snapshotDiskCache: make(map[string]dokar.DiskUsage),
		mainVisible:       true,
		logFollow:         true,
		settingsVCPUsText: strconv.Itoa(prefs.DefaultVCPUs),
		settingsMemText:   strconv.Itoa(prefs.DefaultMemoryMiB),
		wakeCh:            make(chan struct{}, 1),
		refreshCh:         make(chan struct{}, 1),
		stopCh:            make(chan struct{}),
	}
	a.syncRefreshNow()
	a.syncPollState()
	return a
}

// TriggerRefresh asks the background poller to reload state immediately.
func (a *App) TriggerRefresh() {
	a.tailerResetEpoch.Add(1)
	select {
	case a.refreshCh <- struct{}{}:
	default:
	}
}

func (a *App) signalPollerWake() {
	if a.wakeCh == nil {
		return
	}
	select {
	case a.wakeCh <- struct{}{}:
	default:
	}
}

func (a *App) isMainVisible() bool {
	if a.mainVisibleOverride != nil {
		return *a.mainVisibleOverride
	}
	if a.mainWin != nil {
		return a.mainWin.IsVisible() && !a.mainWin.IsMinimized()
	}
	return a.mainVisible
}

func (a *App) isPopoverVisible() bool {
	if a.popoverWin != nil {
		return a.popoverWin.IsVisible()
	}
	return a.popoverVisible
}

func (a *App) isSettingsVisible() bool {
	if a.settingsWin != nil {
		return a.settingsWin.IsVisible()
	}
	return a.settingsVisible
}

func (a *App) setMainVisible(visible bool) {
	a.mainVisible = visible
	a.syncPollState()
}

func (a *App) setPopoverVisible(visible bool) {
	a.popoverVisible = visible
	a.syncPollState()
}

// syncPollState snapshots main-thread UI state for the background poller and wakes
// it whenever visibility, active tab/page, running state, or active jobs change.
func (a *App) syncPollState() {
	sel := a.selectedContainer()
	selRunning := sel != nil && sel.IsRunning()
	hasRunning := false
	for i := range a.containers {
		if a.containers[i].IsRunning() {
			hasRunning = true
			break
		}
	}
	var copiedUntil time.Time
	if a.copiedLabel != "" {
		copiedUntil = a.copiedUntil
	}
	next := pollUIState{
		mainVisible:              a.isMainVisible(),
		popoverVisible:           a.isPopoverVisible(),
		settingsVisible:          a.isSettingsVisible(),
		page:                     a.page,
		containerTab:             a.containerTab,
		selectedContainerID:      a.selectedContainerID,
		selectedContainerRunning: selRunning,
		hasRunningContainers:     hasRunning,
		hasActivePulls:           a.hasActivePulls(),
		hasBusyAction:            a.isBusy(),
		runSheetOpen:             a.runSheetOpen,
		tailer:                   a.tailer,
		tailerContainerID:        a.logContainerID,
		copiedUntil:              copiedUntil,
	}

	a.pollMu.Lock()
	prev := a.pollState
	changed := prev != next
	if changed {
		a.pollState = next
	}
	a.pollMu.Unlock()

	if changed {
		if next.containerTab == TabLogs && (prev.containerTab != TabLogs || prev.tailer != next.tailer || prev.selectedContainerID != next.selectedContainerID) {
			a.tailerResetEpoch.Add(1)
		}
		a.signalPollerWake()
	}
}

func (a *App) readPollUIState() pollUIState {
	a.pollMu.RLock()
	ps := a.pollState
	a.pollMu.RUnlock()
	return ps
}

// Stop shuts down background polling and any embedded PTY cleanly.
func (a *App) Stop() {
	a.stopOnce.Do(func() {
		close(a.stopCh)
		for _, j := range a.pulls {
			if j.cancel != nil {
				j.cancel()
			}
		}
		if a.runCancel != nil {
			a.runCancel()
		}
		if a.bulkCancel != nil {
			a.bulkCancel()
		}
		if a.storageOpCancel != nil {
			a.storageOpCancel()
		}
		a.closeTerminal()
	})
}

type snapshot struct {
	containers    []dokar.ContainerRecord
	imageStore    dokar.ImageStoreSummary
	volumes       []dokar.VolumeRecord
	networks      []dokar.NetworkRecord
	snapshots     []dokar.SnapshotRecord
	metrics       dokar.MetricsSnapshot
	envStatus     dokar.EnvironmentStatus
	hasImages     bool
	hasVolumes    bool
	hasNetworks   bool
	hasSnapshots  bool
	hasMetrics    bool
	hasEnv        bool
	containersFP  string
	imagesFP      string
	volumesFP     string
	networksFP    string
	snapshotsFP   string
	envFP         string
	fingerprint   string
}

type snapshotOptions struct {
	loadImages    bool
	loadVolumes   bool
	loadNetworks  bool
	loadSnapshots bool
	loadEnv       bool
	sampleMetrics bool
}

func containersFingerprint(containers []dokar.ContainerRecord) string {
	var fp strings.Builder
	for _, c := range containers {
		latestHealthTS := ""
		latestHealthExit := 0
		if l := c.LatestHealthLog(); l != nil {
			latestHealthTS = l.End + l.Start
			latestHealthExit = l.ExitCode
		}
		fmt.Fprintf(&fp, "c:%s:%s:%d:%d:%s:%s:%d:%s:%d:%s:%d:%s|",
			c.ID, c.Status, c.PID, c.ExitCode, c.LogPath,
			c.HealthStatus(), c.HealthFailingStreak(), latestHealthTS, latestHealthExit,
			c.RestartPolicyLabel(), c.RestartCount, c.ComposeProject())
	}
	return fp.String()
}

func imagesFingerprint(imgStore dokar.ImageStoreSummary) string {
	var fp strings.Builder
	for _, img := range imgStore.Images {
		fmt.Fprintf(&fp, "i:%s:%d:%d:%d|", img.CanonicalRef, img.TotalDiskBytes, img.RunningCount, len(img.UsedBy))
	}
	return fp.String()
}

func volumesFingerprint(volumes []dokar.VolumeRecord) string {
	var fp strings.Builder
	for _, v := range volumes {
		fmt.Fprintf(&fp, "v:%s:%d:%d:%d:%d|", v.Name, v.CreatedUnix, v.DiskBytes, v.RunningCount, len(v.UsedBy))
	}
	return fp.String()
}

func networksFingerprint(networks []dokar.NetworkRecord) string {
	var fp strings.Builder
	for _, n := range networks {
		fmt.Fprintf(&fp, "n:%s:%s:%s:%d:%d|", n.ID, n.Name, n.Subnet, n.RunningCount, len(n.Containers))
	}
	return fp.String()
}

func snapshotsFingerprint(snapshots []dokar.SnapshotRecord) string {
	var fp strings.Builder
	for _, s := range snapshots {
		fmt.Fprintf(&fp, "s:%s:%d:%d:%d|", s.Info.Name, s.DiskBytes, s.Info.CreatedUnix, s.Info.MemMiB)
	}
	return fp.String()
}

func envFingerprint(envStatus dokar.EnvironmentStatus) string {
	return fmt.Sprintf("e:%v:%v:%d:%d:%s", envStatus.HasKernel, envStatus.HasInitrd, envStatus.Shim.State, envStatus.CLILink, envStatus.BinaryPath)
}

// readSnapshot loads fast metadata across all resource categories without
// recursive DiskBytes filesystem walks or redundant CheckEnvironment probes.
func (a *App) readSnapshot() snapshot {
	containers, _ := dokar.ListContainers(a.dataDir)
	return a.readSnapshotWith(containers, snapshotOptions{
		loadImages:    true,
		loadVolumes:   true,
		loadNetworks:  true,
		loadSnapshots: true,
		loadEnv:       false,
		sampleMetrics: true,
	})
}

func (a *App) readSnapshotWith(containers []dokar.ContainerRecord, opts snapshotOptions) snapshot {
	snap := snapshot{
		containers:   containers,
		containersFP: containersFingerprint(containers),
	}
	if opts.loadImages {
		if a.imageStoreCache != nil {
			snap.imageStore, _ = a.imageStoreCache.Load(a.dataDir, containers)
		} else {
			snap.imageStore, _ = dokar.LoadImageStore(a.dataDir, containers)
		}
		snap.hasImages = true
		snap.imagesFP = imagesFingerprint(snap.imageStore)
	}
	if opts.loadVolumes {
		snap.volumes, _ = dokar.LoadVolumesFast(a.dataDir, containers)
		snap.hasVolumes = true
		snap.volumesFP = volumesFingerprint(snap.volumes)
	}
	if opts.loadNetworks {
		snap.networks, _ = dokar.LoadNetworks(a.dataDir, containers)
		snap.hasNetworks = true
		snap.networksFP = networksFingerprint(snap.networks)
	}
	if opts.loadSnapshots {
		snap.snapshots, _ = dokar.LoadSnapshotsFast(a.dataDir)
		snap.hasSnapshots = true
		snap.snapshotsFP = snapshotsFingerprint(snap.snapshots)
	}
	if opts.loadEnv {
		snap.envStatus = dokar.CheckEnvironment(a.env)
		snap.hasEnv = true
		snap.envFP = envFingerprint(snap.envStatus)
	}
	if opts.sampleMetrics && a.metricsCollector != nil {
		snap.metrics = a.metricsCollector.Sample(containers)
		snap.hasMetrics = true
	}

	snap.fingerprint = snap.containersFP + snap.imagesFP + snap.volumesFP + snap.networksFP + snap.snapshotsFP + snap.envFP
	return snap
}

func (a *App) syncRefreshNow() {
	snap := a.readSnapshot()
	a.applySnapshot(snap)
}

func (a *App) mergeVolumeDiskCache(volumes []dokar.VolumeRecord) []dokar.VolumeRecord {
	if a.volumeDiskCache == nil {
		a.volumeDiskCache = make(map[string]dokar.DiskUsage)
	}
	live := make(map[string]struct{}, len(volumes))
	for i := range volumes {
		name := volumes[i].Name
		live[name] = struct{}{}
		if volumes[i].DiskMeasured {
			a.volumeDiskCache[name] = dokar.DiskUsage{
				Bytes:     volumes[i].DiskBytes,
				FileCount: volumes[i].FileCount,
			}
		} else if cached, ok := a.volumeDiskCache[name]; ok {
			volumes[i].DiskBytes = cached.Bytes
			volumes[i].FileCount = cached.FileCount
			volumes[i].DiskMeasured = true
		}
	}
	for name := range a.volumeDiskCache {
		if _, ok := live[name]; !ok {
			delete(a.volumeDiskCache, name)
		}
	}
	return volumes
}

func (a *App) mergeSnapshotDiskCache(snapshots []dokar.SnapshotRecord) []dokar.SnapshotRecord {
	if a.snapshotDiskCache == nil {
		a.snapshotDiskCache = make(map[string]dokar.DiskUsage)
	}
	live := make(map[string]struct{}, len(snapshots))
	for i := range snapshots {
		name := snapshots[i].Info.Name
		live[name] = struct{}{}
		if snapshots[i].DiskMeasured {
			a.snapshotDiskCache[name] = dokar.DiskUsage{
				Bytes:     snapshots[i].DiskBytes,
				FileCount: snapshots[i].FileCount,
			}
		} else if cached, ok := a.snapshotDiskCache[name]; ok {
			snapshots[i].DiskBytes = cached.Bytes
			snapshots[i].FileCount = cached.FileCount
			snapshots[i].DiskMeasured = true
		}
	}
	for name := range a.snapshotDiskCache {
		if _, ok := live[name]; !ok {
			delete(a.snapshotDiskCache, name)
		}
	}
	return snapshots
}

func (a *App) invalidateVolumeDiskCache() {
	a.volumeDiskMeasuredAt = time.Time{}
	a.volumeDiskSeq++
	a.volumeDiskScanning = false
}

func (a *App) invalidateSnapshotDiskCache() {
	a.snapshotDiskMeasuredAt = time.Time{}
	a.snapshotDiskSeq++
	a.snapshotDiskScanning = false
}

// maybeRefreshVolumeDiskUsage asynchronously computes recursive on-disk volume sizes
// only when the Volumes page is visible and the cached measurements have expired.
func (a *App) maybeRefreshVolumeDiskUsage(force bool) {
	if a.page != PageVolumes || !a.isMainVisible() {
		return
	}
	if a.volumeDiskScanning {
		return
	}
	if !force && !a.volumeDiskMeasuredAt.IsZero() && time.Since(a.volumeDiskMeasuredAt) < diskUsageCacheTTL {
		return
	}
	a.volumeDiskSeq++
	seq := a.volumeDiskSeq
	dataDir := a.dataDir

	applyMeasured := func(measured map[string]dokar.DiskUsage) {
		a.volumeDiskScanning = false
		a.volumeDiskMeasuredAt = time.Now()
		if a.volumeDiskCache == nil {
			a.volumeDiskCache = make(map[string]dokar.DiskUsage, len(measured))
		}
		for k := range a.volumeDiskCache {
			if _, ok := measured[k]; !ok {
				delete(a.volumeDiskCache, k)
			}
		}
		for k, u := range measured {
			a.volumeDiskCache[k] = u
		}
		changed := false
		for i := range a.volumes {
			if u, ok := measured[a.volumes[i].Name]; ok {
				if a.volumes[i].DiskBytes != u.Bytes || a.volumes[i].FileCount != u.FileCount || !a.volumes[i].DiskMeasured {
					a.volumes[i].DiskBytes = u.Bytes
					a.volumes[i].FileCount = u.FileCount
					a.volumes[i].DiskMeasured = true
					changed = true
				}
			}
		}
		if changed {
			a.invalidateMain()
		}
	}

	if !a.canDispatchAsync() {
		applyMeasured(dokar.MeasureVolumesDiskUsage(dataDir))
		return
	}
	a.volumeDiskScanning = true
	go func() {
		measured := dokar.MeasureVolumesDiskUsage(dataDir)
		a.dispatch(func() {
			if seq != a.volumeDiskSeq {
				return
			}
			applyMeasured(measured)
		})
	}()
}

// maybeRefreshSnapshotDiskUsage asynchronously computes recursive on-disk snapshot sizes
// only when the Snapshots page is visible and the cached measurements have expired.
func (a *App) maybeRefreshSnapshotDiskUsage(force bool) {
	if a.page != PageSnapshots || !a.isMainVisible() {
		return
	}
	if a.snapshotDiskScanning {
		return
	}
	if !force && !a.snapshotDiskMeasuredAt.IsZero() && time.Since(a.snapshotDiskMeasuredAt) < diskUsageCacheTTL {
		return
	}
	a.snapshotDiskSeq++
	seq := a.snapshotDiskSeq
	dataDir := a.dataDir

	applyMeasured := func(measured map[string]dokar.DiskUsage) {
		a.snapshotDiskScanning = false
		a.snapshotDiskMeasuredAt = time.Now()
		if a.snapshotDiskCache == nil {
			a.snapshotDiskCache = make(map[string]dokar.DiskUsage, len(measured))
		}
		for k := range a.snapshotDiskCache {
			if _, ok := measured[k]; !ok {
				delete(a.snapshotDiskCache, k)
			}
		}
		for k, u := range measured {
			a.snapshotDiskCache[k] = u
		}
		changed := false
		for i := range a.snapshots {
			if u, ok := measured[a.snapshots[i].Info.Name]; ok {
				if a.snapshots[i].DiskBytes != u.Bytes || a.snapshots[i].FileCount != u.FileCount || !a.snapshots[i].DiskMeasured {
					a.snapshots[i].DiskBytes = u.Bytes
					a.snapshots[i].FileCount = u.FileCount
					a.snapshots[i].DiskMeasured = true
					changed = true
				}
			}
		}
		if changed {
			a.invalidateMain()
		}
	}

	if !a.canDispatchAsync() {
		applyMeasured(dokar.MeasureSnapshotsDiskUsage(dataDir))
		return
	}
	a.snapshotDiskScanning = true
	go func() {
		measured := dokar.MeasureSnapshotsDiskUsage(dataDir)
		a.dispatch(func() {
			if seq != a.snapshotDiskSeq {
				return
			}
			applyMeasured(measured)
		})
	}()
}

func (a *App) applySnapshot(snap snapshot) {
	a.containers = snap.containers
	if snap.hasImages {
		a.imageStore = snap.imageStore
	}
	if snap.hasVolumes {
		a.volumes = a.mergeVolumeDiskCache(snap.volumes)
	}
	if snap.hasNetworks {
		a.networks = snap.networks
	}
	if snap.hasSnapshots {
		a.snapshots = a.mergeSnapshotDiskCache(snap.snapshots)
	}
	if snap.hasMetrics {
		a.metrics = snap.metrics
	}
	if snap.hasEnv {
		a.envStatus = snap.envStatus
		a.client.SetBinary(snap.envStatus.BinaryPath)
	}
	a.lastFingerprint = snap.fingerprint

	// Keep container selection valid; auto-select first container if none selected.
	validContainers := make(map[string]struct{}, len(a.containers))
	for _, c := range a.containers {
		validContainers[c.ID] = struct{}{}
	}
	if len(a.selectedContainerIDs) > 0 {
		for id := range a.selectedContainerIDs {
			if _, ok := validContainers[id]; !ok {
				delete(a.selectedContainerIDs, id)
			}
		}
		if len(a.selectedContainerIDs) == 0 {
			a.selectedContainerIDs = nil
			a.containerBulkDeleteConfirm = false
		} else if len(a.selectedContainerIDs) == 1 {
			for id := range a.selectedContainerIDs {
				a.selectedContainerID = id
			}
			a.selectedContainerIDs = nil
			a.containerBulkDeleteConfirm = false
		}
	}
	if a.containerAnchorID != "" {
		if _, ok := validContainers[a.containerAnchorID]; !ok {
			a.containerAnchorID = ""
		}
	}
	if a.selectedContainerID != "" {
		if _, ok := validContainers[a.selectedContainerID]; !ok {
			a.selectedContainerID = ""
			a.closeTerminal()
		}
	}
	if a.confirmDeleteContainerID != "" {
		if _, ok := validContainers[a.confirmDeleteContainerID]; !ok || a.confirmDeleteContainerID != a.selectedContainerID {
			a.confirmDeleteContainerID = ""
		}
	}
	if a.selectedContainerID == "" && len(a.selectedContainerIDs) > 0 {
		for _, c := range a.orderedContainers() {
			if a.selectedContainerIDs[c.ID] {
				a.selectedContainerID = c.ID
				break
			}
		}
	}
	if a.selectedContainerID == "" && len(a.containers) > 0 {
		a.selectContainer(a.containers[0].ID)
	} else if sel := a.selectedContainer(); sel != nil {
		a.ensureTailerFor(sel)
	}

	// Keep image selection valid.
	validImages := make(map[string]struct{}, len(a.imageStore.Images))
	for _, img := range a.imageStore.Images {
		validImages[img.CanonicalRef] = struct{}{}
	}
	if len(a.selectedImageRefs) > 0 {
		for ref := range a.selectedImageRefs {
			if _, ok := validImages[ref]; !ok {
				delete(a.selectedImageRefs, ref)
			}
		}
		if len(a.selectedImageRefs) == 0 {
			a.selectedImageRefs = nil
			a.imageBulkDeleteConfirm = false
			a.imageBulkDeleteForce = false
		} else if len(a.selectedImageRefs) == 1 {
			for ref := range a.selectedImageRefs {
				a.selectedImageRef = ref
			}
			a.selectedImageRefs = nil
			a.imageBulkDeleteConfirm = false
			a.imageBulkDeleteForce = false
		}
	}
	if a.imageAnchorRef != "" {
		if _, ok := validImages[a.imageAnchorRef]; !ok {
			a.imageAnchorRef = ""
		}
	}
	if a.selectedImageRef != "" {
		if _, ok := validImages[a.selectedImageRef]; !ok {
			a.selectedImageRef = ""
		}
	}
	if a.confirmDeleteImageID != "" {
		if _, ok := validImages[a.confirmDeleteImageID]; !ok || a.confirmDeleteImageID != a.selectedImageRef {
			a.confirmDeleteImageID = ""
		}
	}
	if a.selectedImageRef == "" && len(a.selectedImageRefs) > 0 {
		for _, img := range a.orderedImages() {
			if a.selectedImageRefs[img.CanonicalRef] {
				a.selectedImageRef = img.CanonicalRef
				break
			}
		}
	}
	if a.selectedImageRef == "" && len(a.imageStore.Images) > 0 {
		a.selectedImageRef = a.imageStore.Images[0].CanonicalRef
	}

	// Keep volume selection valid.
	validVolumes := make(map[string]struct{}, len(a.volumes))
	for _, v := range a.volumes {
		validVolumes[v.Name] = struct{}{}
	}
	if len(a.selectedVolumeNames) > 0 {
		for name := range a.selectedVolumeNames {
			if _, ok := validVolumes[name]; !ok {
				delete(a.selectedVolumeNames, name)
			}
		}
		if len(a.selectedVolumeNames) == 0 {
			a.selectedVolumeNames = nil
			a.volumeBulkDeleteConfirm = false
			a.volumeBulkDeleteForce = false
		} else if len(a.selectedVolumeNames) == 1 {
			for name := range a.selectedVolumeNames {
				a.selectedVolumeName = name
			}
			a.selectedVolumeNames = nil
			a.volumeBulkDeleteConfirm = false
			a.volumeBulkDeleteForce = false
		}
	}
	if a.volumeAnchorName != "" {
		if _, ok := validVolumes[a.volumeAnchorName]; !ok {
			a.volumeAnchorName = ""
		}
	}
	if a.selectedVolumeName != "" {
		if _, ok := validVolumes[a.selectedVolumeName]; !ok {
			a.selectedVolumeName = ""
			a.volumeDeleteConfirm = false
		}
	}
	if a.selectedVolumeName == "" && len(a.selectedVolumeNames) > 0 {
		for _, v := range a.volumes {
			if a.selectedVolumeNames[v.Name] {
				a.selectedVolumeName = v.Name
				break
			}
		}
	}
	if a.selectedVolumeName == "" && len(a.volumes) > 0 {
		a.selectedVolumeName = a.volumes[0].Name
	}

	// Keep network selection valid.
	validNetworks := make(map[string]struct{}, len(a.networks))
	for _, n := range a.networks {
		validNetworks[n.Name] = struct{}{}
	}
	if len(a.selectedNetworkNames) > 0 {
		for name := range a.selectedNetworkNames {
			if _, ok := validNetworks[name]; !ok {
				delete(a.selectedNetworkNames, name)
			}
		}
		if len(a.selectedNetworkNames) == 0 {
			a.selectedNetworkNames = nil
			a.networkBulkDeleteConfirm = false
		} else if len(a.selectedNetworkNames) == 1 {
			for name := range a.selectedNetworkNames {
				a.selectedNetworkName = name
			}
			a.selectedNetworkNames = nil
			a.networkBulkDeleteConfirm = false
		}
	}
	if a.networkAnchorName != "" {
		if _, ok := validNetworks[a.networkAnchorName]; !ok {
			a.networkAnchorName = ""
		}
	}
	if a.selectedNetworkName != "" {
		if _, ok := validNetworks[a.selectedNetworkName]; !ok {
			a.selectedNetworkName = ""
			a.networkDeleteConfirm = false
		}
	}
	if a.selectedNetworkName == "" && len(a.selectedNetworkNames) > 0 {
		for _, n := range a.networks {
			if a.selectedNetworkNames[n.Name] {
				a.selectedNetworkName = n.Name
				break
			}
		}
	}
	if a.selectedNetworkName == "" && len(a.networks) > 0 {
		a.selectedNetworkName = a.networks[0].Name
	}

	// Keep snapshot selection valid.
	validSnapshots := make(map[string]struct{}, len(a.snapshots))
	for _, s := range a.snapshots {
		validSnapshots[s.Info.Name] = struct{}{}
	}
	if len(a.selectedSnapshotNames) > 0 {
		for name := range a.selectedSnapshotNames {
			if _, ok := validSnapshots[name]; !ok {
				delete(a.selectedSnapshotNames, name)
			}
		}
		if len(a.selectedSnapshotNames) == 0 {
			a.selectedSnapshotNames = nil
			a.snapshotBulkDeleteConfirm = false
		} else if len(a.selectedSnapshotNames) == 1 {
			for name := range a.selectedSnapshotNames {
				a.selectedSnapshotName = name
			}
			a.selectedSnapshotNames = nil
			a.snapshotBulkDeleteConfirm = false
		}
	}
	if a.snapshotAnchorName != "" {
		if _, ok := validSnapshots[a.snapshotAnchorName]; !ok {
			a.snapshotAnchorName = ""
		}
	}
	if a.selectedSnapshotName != "" {
		if _, ok := validSnapshots[a.selectedSnapshotName]; !ok {
			a.selectedSnapshotName = ""
			a.snapshotDeleteConfirm = false
		}
	}
	if a.selectedSnapshotName == "" && len(a.selectedSnapshotNames) > 0 {
		for _, s := range a.snapshots {
			if a.selectedSnapshotNames[s.Info.Name] {
				a.selectedSnapshotName = s.Info.Name
				break
			}
		}
	}
	if a.selectedSnapshotName == "" && len(a.snapshots) > 0 {
		a.selectedSnapshotName = a.snapshots[0].Info.Name
	}
	a.syncPollState()
}

func anyContainerRunning(containers []dokar.ContainerRecord) bool {
	for i := range containers {
		if containers[i].IsRunning() {
			return true
		}
	}
	return false
}

func infoUptimeKey(containers []dokar.ContainerRecord, selectedID string, now time.Time) (string, bool) {
	if selectedID == "" {
		return "", false
	}
	for i := range containers {
		if containers[i].ID == selectedID {
			c := containers[i]
			if !c.IsRunning() {
				return "", false
			}
			dur := c.StatusDuration(now)
			healthAge := ""
			if l := c.LatestHealthLog(); l != nil {
				if ts, ok := l.Timestamp(); ok && now.After(ts) {
					healthAge = dokar.FormatDurationShort(now.Sub(ts))
				}
			}
			return c.ID + "|" + dur + "|" + healthAge, true
		}
	}
	return "", false
}

func stopTimer(t **time.Timer) {
	if *t != nil {
		(*t).Stop()
		*t = nil
	}
}

func resetTimer(t **time.Timer, d time.Duration) {
	if d <= 0 {
		d = time.Millisecond
	}
	if *t == nil {
		*t = time.NewTimer(d)
		return
	}
	(*t).Reset(d)
}

func timerC(t *time.Timer) <-chan time.Time {
	if t == nil {
		return nil
	}
	return t.C
}

// StartPoller observes $DOKAR_HOME state and active container logs using
// visibility-gated adaptive timers. When all windows are hidden (menu-bar-only
// mode), all periodic timers are paused to eliminate idle CPU and wakeups.
func (a *App) StartPoller() {
	if !a.pollerRunning.CompareAndSwap(false, true) {
		return
	}
	a.syncPollState()
	go func() {
		defer a.pollerRunning.Store(false)

		var (
			stateTimer *time.Timer
			logTimer   *time.Timer
			pullTimer  *time.Timer
			copyTimer  *time.Timer
		)
		defer func() {
			stopTimer(&stateTimer)
			stopTimer(&logTimer)
			stopTimer(&pullTimer)
			stopTimer(&copyTimer)
		}()

		var (
			pollerInit        bool
			prevContainersFP  string
			prevImagesFP      string
			prevVolumesFP     string
			prevNetworksFP    string
			prevSnapshotsFP   string
			prevEnvFP         string
			prevMetricsAt     time.Time
			prevHadRunning    bool
			prevUptimeKey     string
			prevUptimeTracked bool
			lastTailer        *dokar.LogTailer
			lastTailerEpoch   uint64
			tailerStoppedDone bool
		)

		armTimers := func(ps pollUIState, now time.Time) {
			visible := ps.mainVisible || ps.popoverVisible || ps.settingsVisible
			if !visible {
				stopTimer(&stateTimer)
				stopTimer(&logTimer)
				stopTimer(&pullTimer)
				stopTimer(&copyTimer)
				return
			}

			// Adaptive state poll cadence: faster when active, relaxed when stopped/idle.
			stateInterval := idleStatePollInterval
			if ps.hasRunningContainers || ps.hasActivePulls || ps.hasBusyAction {
				stateInterval = activeStatePollInterval
			}
			if stateTimer == nil {
				resetTimer(&stateTimer, stateInterval)
			}

			// Background log tailing: only when main window is visible on Containers -> Logs.
			epoch := a.tailerResetEpoch.Load()
			if ps.tailer != lastTailer || epoch != lastTailerEpoch {
				lastTailer = ps.tailer
				lastTailerEpoch = epoch
				tailerStoppedDone = false
			}
			wantLogPoll := ps.mainVisible &&
				ps.page == PageContainers &&
				ps.containerTab == TabLogs &&
				ps.tailer != nil &&
				(ps.selectedContainerRunning || !tailerStoppedDone)
			if wantLogPoll {
				if logTimer == nil {
					d := logPollInterval
					if !ps.selectedContainerRunning {
						d = time.Millisecond // one-shot read for stopped container logs
					}
					resetTimer(&logTimer, d)
				}
			} else {
				stopTimer(&logTimer)
			}

			// Elapsed MM:SS pull telemetry ticker: 1 Hz only while main window displays active pulls.
			wantPullTick := ps.mainVisible && ps.hasActivePulls && (ps.page == PageImages || ps.runSheetOpen)
			if wantPullTick {
				if pullTimer == nil {
					resetTimer(&pullTimer, pullElapsedPollInterval)
				}
			} else {
				stopTimer(&pullTimer)
			}

			// One-shot timer to clear "Copied" feedback badge without keeping a periodic loop alive.
			if !ps.copiedUntil.IsZero() {
				rem := ps.copiedUntil.Sub(now)
				if rem <= 0 {
					rem = time.Millisecond
				}
				resetTimer(&copyTimer, rem)
			} else {
				stopTimer(&copyTimer)
			}
		}

		runStatePoll := func(forceFull bool) {
			ps := a.readPollUIState()
			visible := ps.mainVisible || ps.popoverVisible || ps.settingsVisible
			if !forceFull && !visible {
				return
			}
			if a.onPollTick != nil {
				a.onPollTick()
			}
			now := time.Now()
			containers, _ := dokar.ListContainers(a.dataDir)
			cFP := containersFingerprint(containers)
			containersChanged := forceFull || !pollerInit || cFP != prevContainersFP
			hasRunning := anyContainerRunning(containers)

			loadEnv := a.pendingFullEnv.Swap(false)
			metricsVisible := ps.mainVisible || ps.popoverVisible
			metricsDue := hasRunning && metricsVisible && (forceFull || prevMetricsAt.IsZero() || now.Sub(prevMetricsAt) >= metricsPollInterval)
			metricsClear := !hasRunning && prevHadRunning

			opts := snapshotOptions{
				loadImages:    forceFull || !pollerInit || ps.page == PageImages || containersChanged,
				loadVolumes:   forceFull || !pollerInit || ps.page == PageVolumes || containersChanged,
				loadNetworks:  forceFull || !pollerInit || ps.page == PageNetworks || containersChanged,
				loadSnapshots: forceFull || !pollerInit || ps.page == PageSnapshots,
				loadEnv:       loadEnv,
				sampleMetrics: metricsDue || metricsClear,
			}
			snap := a.readSnapshotWith(containers, opts)

			dataChanged := containersChanged
			prevContainersFP = snap.containersFP
			if snap.hasImages {
				if !pollerInit || snap.imagesFP != prevImagesFP {
					dataChanged = true
				}
				prevImagesFP = snap.imagesFP
			}
			if snap.hasVolumes {
				if !pollerInit || snap.volumesFP != prevVolumesFP {
					dataChanged = true
				}
				prevVolumesFP = snap.volumesFP
			}
			if snap.hasNetworks {
				if !pollerInit || snap.networksFP != prevNetworksFP {
					dataChanged = true
				}
				prevNetworksFP = snap.networksFP
			}
			if snap.hasSnapshots {
				if !pollerInit || snap.snapshotsFP != prevSnapshotsFP {
					dataChanged = true
				}
				prevSnapshotsFP = snap.snapshotsFP
			}
			if snap.hasEnv {
				if !pollerInit || snap.envFP != prevEnvFP {
					dataChanged = true
				}
				prevEnvFP = snap.envFP
			}
			pollerInit = true

			metricsNeedRedraw := false
			if snap.hasMetrics {
				prevMetricsAt = now
				if metricsClear {
					metricsNeedRedraw = true
				} else if hasRunning {
					metricsNeedRedraw = ps.popoverVisible || (ps.mainVisible && ps.page == PageContainers)
				}
			}
			prevHadRunning = hasRunning

			// Refresh running container uptime text on Info ONLY when visible, running,
			// and the formatted relative duration string actually changed.
			uptimeChanged := false
			if ps.mainVisible && ps.page == PageContainers && ps.containerTab == TabInfo {
				if key, ok := infoUptimeKey(containers, ps.selectedContainerID, now); ok {
					if prevUptimeTracked && key != prevUptimeKey {
						uptimeChanged = true
					}
					prevUptimeKey = key
					prevUptimeTracked = true
				} else {
					prevUptimeKey = ""
					prevUptimeTracked = false
				}
			} else {
				prevUptimeKey = ""
				prevUptimeTracked = false
			}

			// Poll active container logs off the main thread on explicit refresh if Logs is open.
			logChanged := false
			if forceFull && ps.mainVisible && ps.page == PageContainers && ps.containerTab == TabLogs && ps.tailer != nil {
				if lch, _ := ps.tailer.Poll(); lch {
					logChanged = true
				}
			}

			if forceFull || dataChanged || metricsNeedRedraw || uptimeChanged || logChanged {
				a.dispatch(func() {
					if forceFull || dataChanged || snap.hasMetrics {
						a.applySnapshot(snap)
					}
					if a.page == PageVolumes {
						a.maybeRefreshVolumeDiskUsage(false)
					} else if a.page == PageSnapshots {
						a.maybeRefreshSnapshotDiskUsage(false)
					}
					if forceFull || dataChanged || metricsNeedRedraw {
						a.invalidateAll()
					} else {
						a.invalidateMain()
					}
				})
			}
		}

		armTimers(a.readPollUIState(), time.Now())

		for {
			select {
			case <-a.stopCh:
				return
			case <-a.wakeCh:
				ps := a.readPollUIState()
				// Re-evaluate timer cadence immediately when visibility/activity changes.
				stopTimer(&stateTimer)
				armTimers(ps, time.Now())
			case <-a.refreshCh:
				runStatePoll(true)
				stopTimer(&stateTimer)
				armTimers(a.readPollUIState(), time.Now())
			case <-timerC(stateTimer):
				stateTimer = nil
				runStatePoll(false)
				armTimers(a.readPollUIState(), time.Now())
			case <-timerC(logTimer):
				logTimer = nil
				ps := a.readPollUIState()
				if ps.mainVisible && ps.page == PageContainers && ps.containerTab == TabLogs && ps.tailer != nil {
					changed, _ := ps.tailer.Poll()
					if changed {
						a.dispatch(func() {
							a.invalidateMain()
						})
					} else if !ps.selectedContainerRunning {
						tailerStoppedDone = true
					}
				}
				armTimers(a.readPollUIState(), time.Now())
			case <-timerC(pullTimer):
				pullTimer = nil
				ps := a.readPollUIState()
				if ps.mainVisible && ps.hasActivePulls && (ps.page == PageImages || ps.runSheetOpen) {
					a.dispatch(func() {
						if a.hasActivePulls() {
							a.invalidateMain()
						}
					})
				}
				armTimers(a.readPollUIState(), time.Now())
			case <-timerC(copyTimer):
				copyTimer = nil
				a.dispatch(func() {
					if a.copiedLabel != "" && !time.Now().Before(a.copiedUntil) {
						a.copiedLabel = ""
						a.syncPollState()
						a.invalidateMain()
					}
				})
				armTimers(a.readPollUIState(), time.Now())
			}
		}
	}()
}

func (a *App) dispatch(fn func()) {
	if a.dispatchFn != nil {
		a.dispatchFn(fn)
		return
	}
	if a.mainWin != nil {
		mygo.RunOnMain(fn)
	}
}

func (a *App) invalidateMain() {
	if a.mainWin != nil && a.mainWin.IsVisible() && !a.mainWin.IsMinimized() {
		a.mainWin.Invalidate()
	}
	if a.onInvalidate != nil && a.isMainVisible() {
		a.onInvalidate()
	}
}

func (a *App) invalidateAll() {
	mainVis := a.isMainVisible()
	if a.mainWin != nil && a.mainWin.IsVisible() && !a.mainWin.IsMinimized() {
		a.mainWin.Invalidate()
	}
	if a.onInvalidate != nil && (mainVis || a.isPopoverVisible() || a.isSettingsVisible()) {
		a.onInvalidate()
	}
	if a.popoverWin != nil && a.popoverWin.IsVisible() {
		a.popoverWin.Invalidate()
	}
	if a.settingsWin != nil && a.settingsWin.IsVisible() {
		a.settingsWin.Invalidate()
	}
}

func (a *App) selectedContainer() *dokar.ContainerRecord {
	for i := range a.containers {
		if a.containers[i].ID == a.selectedContainerID {
			return &a.containers[i]
		}
	}
	return nil
}

func (a *App) selectedImage() *dokar.ImageRecord {
	for i := range a.imageStore.Images {
		if a.imageStore.Images[i].CanonicalRef == a.selectedImageRef {
			return &a.imageStore.Images[i]
		}
	}
	return nil
}

func (a *App) selectedVolume() *dokar.VolumeRecord {
	for i := range a.volumes {
		if a.volumes[i].Name == a.selectedVolumeName {
			return &a.volumes[i]
		}
	}
	return nil
}

func (a *App) selectedNetwork() *dokar.NetworkRecord {
	for i := range a.networks {
		if a.networks[i].Name == a.selectedNetworkName {
			return &a.networks[i]
		}
	}
	return nil
}

func (a *App) selectedSnapshot() *dokar.SnapshotRecord {
	for i := range a.snapshots {
		if a.snapshots[i].Info.Name == a.selectedSnapshotName {
			return &a.snapshots[i]
		}
	}
	return nil
}

func (a *App) anyModalSheetOpen() bool {
	return a.paletteOpen || a.anyNonPaletteSheetOpen()
}

// switchPage transitions to a sidebar section, resets transient filters/confirmations,
// and triggers an async background refresh so disk sizes and live metadata stay fresh.
func (a *App) switchPage(page int) {
	a.page = page
	a.filterQuery = ""
	a.filterOpen = false
	a.confirmDeleteContainerID = ""
	a.confirmDeleteImageID = ""
	a.volumeDeleteConfirm = false
	a.volumePruneConfirm = false
	a.networkDeleteConfirm = false
	a.networkPruneConfirm = false
	a.snapshotDeleteConfirm = false
	a.syncPollState()
	a.refreshResourcesAsync()
	if page == PageVolumes {
		a.maybeRefreshVolumeDiskUsage(false)
	} else if page == PageSnapshots {
		a.maybeRefreshSnapshotDiskUsage(false)
	}
}

// refreshResourcesAsync reloads volumes/networks/snapshots/containers off the UI thread
// with sequence-guarded main-thread delivery.
func (a *App) refreshResourcesAsync() {
	a.resourceRefreshSeq++
	seq := a.resourceRefreshSeq
	if !a.canDispatchAsync() {
		return
	}
	go func() {
		snap := a.readSnapshot()
		a.dispatch(func() {
			if seq != a.resourceRefreshSeq {
				return
			}
			a.applySnapshot(snap)
			a.invalidateAll()
		})
	}()
}

// jumpToContainer navigates directly from Volumes/Networks/Images to a container in Containers.
func (a *App) jumpToContainer(id string) {
	if id == "" {
		return
	}
	a.page = PageContainers
	a.filterQuery = ""
	a.filterOpen = false
	a.selectedContainerIDs = nil
	a.confirmDeleteContainerID = ""
	a.containerBulkDeleteConfirm = false
	for _, rec := range a.containers {
		if rec.ID == id {
			if proj := rec.ComposeProject(); proj != "" && a.collapsedStacks != nil {
				delete(a.collapsedStacks, proj)
			}
			break
		}
	}
	a.selectContainer(id)
	a.containerAnchorID = id
}

func (a *App) isStackCollapsed(project string) bool {
	if project == "" || a.collapsedStacks == nil {
		return false
	}
	return a.collapsedStacks[project]
}

func (a *App) toggleStackCollapsed(project string) {
	if project == "" {
		return
	}
	if a.collapsedStacks == nil {
		a.collapsedStacks = make(map[string]bool)
	}
	if a.collapsedStacks[project] {
		delete(a.collapsedStacks, project)
	} else {
		a.collapsedStacks[project] = true
	}
}

func (a *App) selectedPull() *pullJob {
	if a.selectedPullID == "" {
		return nil
	}
	for _, j := range a.pulls {
		if j.id == a.selectedPullID {
			return j
		}
	}
	return nil
}

func (a *App) hasActivePulls() bool {
	for _, j := range a.pulls {
		if !j.done {
			return true
		}
	}
	return false
}

func (a *App) selectContainer(id string) {
	if a.selectedContainerID != id {
		a.selectedContainerID = id
		a.confirmDeleteContainerID = ""
		a.containerTab = TabInfo
		a.logFilter = ""
		a.logFollow = true
		a.logScroll = ui.ScrollState{}
		a.lastLogCount = 0
		a.closeTerminal()
	}
	if rec := a.selectedContainer(); rec != nil {
		a.ensureTailerFor(rec)
	}
	a.syncPollState()
}

// selectImage selects a single local image by canonical ref and clears any pending delete confirm.
func (a *App) selectImage(ref string) {
	if a.selectedImageRef != ref {
		a.selectedImageRef = ref
		a.confirmDeleteImageID = ""
	}
}

func (a *App) ensureTailerFor(rec *dokar.ContainerRecord) {
	if rec == nil {
		a.tailer = nil
		a.logContainerID = ""
		a.syncPollState()
		return
	}
	if a.tailer != nil && a.logContainerID == rec.ID && a.tailer.Path() == rec.LogPath {
		return
	}
	a.logContainerID = rec.ID
	tailer := dokar.NewLogTailer(rec.LogPath)
	a.tailer = tailer
	a.tailerResetEpoch.Add(1)
	a.syncPollState()
	if a.containerTab == TabLogs {
		a.kickTailerPoll(tailer)
	}
}

// kickTailerPoll ensures newly attached/opened logs load promptly without blocking the AppKit main thread.
func (a *App) kickTailerPoll(tailer *dokar.LogTailer) {
	if tailer == nil {
		return
	}
	if a.pollerRunning.Load() {
		a.tailerResetEpoch.Add(1)
		a.signalPollerWake()
		return
	}
	if !a.canDispatchAsync() {
		_, _ = tailer.Poll()
		return
	}
	go func() {
		if changed, _ := tailer.Poll(); changed {
			a.dispatch(func() {
				a.invalidateMain()
			})
		}
	}()
}

func (a *App) copyWithFeedback(key, text string) {
	if text == "" {
		return
	}
	if a.mainWin != nil {
		mygo.Clipboard.WriteText(text)
	}
	a.copiedLabel = key
	a.copiedUntil = time.Now().Add(1500 * time.Millisecond)
	a.syncPollState()
}

func (a *App) isCopied(key string) bool {
	return a.copiedLabel == key && time.Now().Before(a.copiedUntil)
}

// defaultPlatformForImageRef returns "linux/amd64" when ref matches only cached amd64 image(s),
// and "" (Auto) for native arm64, multi-arch, or uncached refs.
func (a *App) defaultPlatformForImageRef(ref string) string {
	trimmed := strings.TrimSpace(ref)
	if trimmed == "" {
		return ""
	}
	norm := dokar.NormalizeImageRef(trimmed)
	hasAMD64 := false
	hasARM64 := false
	for _, img := range a.imageStore.Images {
		if (norm.CanonicalRef != "" && img.CanonicalRef == norm.CanonicalRef) || dokar.ContainerMatchesImage(trimmed, img) {
			if img.IsAMD64() {
				hasAMD64 = true
			} else {
				hasARM64 = true
			}
		}
	}
	if hasAMD64 && !hasARM64 {
		return "linux/amd64"
	}
	return ""
}

// openRunSheet opens the Run Container sheet (Cmd+N), optionally pre-filled with an image.
func (a *App) openRunSheet(prefillImage string) {
	if a.runCancel != nil {
		a.runCancel()
		a.runCancel = nil
	}
	a.runSheetOpen = true
	a.runMoreOpen = false
	a.runSubmitting = false
	a.runPullProgress = nil
	a.runError = ""
	a.runImage = prefillImage
	a.runPlatform = a.defaultPlatformForImageRef(prefillImage)
	a.runFromSnapshot = ""
	a.runFromSnapshotMeta = nil
	a.runCommand = ""
	a.runPorts = ""
	a.runMounts = ""
	a.runRootfsMode = int(dokar.RootfsEphemeral)
	a.runName = ""
	a.runVCPUs = strconv.Itoa(a.prefs.DefaultVCPUs)
	a.runMemMiB = strconv.Itoa(a.prefs.DefaultMemoryMiB)
	a.runEnv = ""
}

// openRunFromSnapshotSheet opens the Run Container sheet pre-wired to `--from-snapshot`.
func (a *App) openRunFromSnapshotSheet(snap dokar.SnapshotRecord) {
	if a.runCancel != nil {
		a.runCancel()
		a.runCancel = nil
	}
	snapCopy := snap
	a.runSheetOpen = true
	a.runMoreOpen = false
	a.runSubmitting = false
	a.runPullProgress = nil
	a.runError = ""
	a.runFromSnapshot = snap.Info.Name
	a.runFromSnapshotMeta = &snapCopy
	a.runImage = snap.EffectiveSource()
	a.runPlatform = ""
	a.runCommand = ""
	a.runPorts = ""
	a.runMounts = ""
	a.runRootfsMode = int(dokar.RootfsEphemeral)
	a.runName = ""
	a.runVCPUs = strconv.Itoa(int(snap.EffectiveVCPUs()))
	a.runMemMiB = strconv.Itoa(int(snap.EffectiveMemMiB()))
	a.runEnv = ""
}

func (a *App) currentRunSpec() dokar.RunSpec {
	vcpus, _ := strconv.Atoi(strings.TrimSpace(a.runVCPUs))
	mem, _ := strconv.Atoi(strings.TrimSpace(a.runMemMiB))
	return dokar.RunSpec{
		Image:        strings.TrimSpace(a.runImage),
		Platform:     strings.TrimSpace(a.runPlatform),
		FromSnapshot: strings.TrimSpace(a.runFromSnapshot),
		Command:      strings.TrimSpace(a.runCommand),
		Ports:      strings.TrimSpace(a.runPorts),
		Mounts:     strings.TrimSpace(a.runMounts),
		RootfsMode: dokar.RootfsMode(a.runRootfsMode),
		Name:       strings.TrimSpace(a.runName),
		VCPUs:      vcpus,
		MemoryMiB:  mem,
		Env:        a.runEnv,
		Detached:   true,
	}
}

func (a *App) submitRunSheet() {
	spec := a.currentRunSpec()
	fromSnap := spec.FromSnapshot != ""
	if !fromSnap && spec.Image == "" {
		a.runError = "Enter an image name or OCI reference (for example, alpine)."
		return
	}
	a.runSubmitting = true
	a.runError = ""
	a.errorBanner = ""

	if !fromSnap && !dokar.IsImageCachedForPlatform(spec.Image, spec.Platform, a.imageStore) {
		prog := dokar.NewPullProgress("run-pull", spec.Image, time.Now())
		prog.Platform = spec.Platform
		a.runPullProgress = &prog
	} else {
		a.runPullProgress = nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Minute)
	a.runCancel = cancel

	go func() {
		defer cancel()
		var (
			id  string
			err error
		)
		if fromSnap {
			id, err = a.client.RunDetached(ctx, spec)
		} else {
			id, err = a.client.RunDetachedWithProgress(ctx, spec, func(ev dokar.PullEvent) {
				now := time.Now()
				a.dispatch(func() {
					if !a.runSubmitting {
						return
					}
					if a.runPullProgress == nil {
						prog := dokar.NewPullProgress("run-pull", spec.Image, now)
						a.runPullProgress = &prog
					}
					a.runPullProgress.Apply(ev, now)
					a.invalidateMain()
				})
			})
		}
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.runSubmitting = false
			a.runCancel = nil
			a.runPullProgress = nil
			if err != nil {
				if errors.Is(err, context.Canceled) {
					a.invalidateMain()
					return
				}
				a.runError = err.Error()
				a.invalidateMain()
				return
			}
			a.runSheetOpen = false
			a.runFromSnapshot = ""
			a.runFromSnapshotMeta = nil
			a.page = PageContainers
			a.applySnapshot(snap)
			if id != "" {
				a.selectContainer(id)
			}
			a.containerTab = TabLogs
			if a.tailer != nil {
				a.kickTailerPoll(a.tailer)
			}
			a.invalidateAll()
		})
	}()
}

func (a *App) cancelRunSheet() {
	if a.runCancel != nil {
		a.runCancel()
		a.runCancel = nil
	}
	a.runSubmitting = false
	a.runPullProgress = nil
	a.runError = ""
	a.invalidateMain()
}

func (a *App) stopContainer(id string) {
	a.busyAction = "Stopping…"
	a.errorBanner = ""
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		err := a.client.Stop(ctx, id)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			if a.termContainerID == id {
				a.closeTerminal()
			}
			a.applySnapshot(snap)
			a.invalidateAll()
		})
	}()
}

func (a *App) restartContainer(rec dokar.ContainerRecord) {
	a.busyAction = "Restarting…"
	a.errorBanner = ""
	if a.termContainerID == rec.ID {
		a.closeTerminal()
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
		defer cancel()
		err := a.client.Restart(ctx, rec.ID)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.applySnapshot(snap)
			if err == nil {
				a.selectContainer(rec.ID)
				a.tailerResetEpoch.Add(1)
				a.signalPollerWake()
			}
			a.invalidateAll()
		})
	}()
}

func (a *App) startContainer(rec dokar.ContainerRecord) {
	a.busyAction = "Starting…"
	a.errorBanner = ""
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
		defer cancel()
		err := a.client.Start(ctx, rec.ID)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.applySnapshot(snap)
			if err == nil {
				a.selectContainer(rec.ID)
				a.tailerResetEpoch.Add(1)
				a.signalPollerWake()
			}
			a.invalidateAll()
		})
	}()
}

func (a *App) removeContainer(rec dokar.ContainerRecord) {
	a.busyAction = "Removing…"
	a.errorBanner = ""
	a.confirmDeleteContainerID = ""
	if a.termContainerID == rec.ID {
		a.closeTerminal()
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		err := a.client.Remove(ctx, rec.ID, rec.IsRunning())
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.applySnapshot(snap)
			a.invalidateAll()
		})
	}()
}

func (a *App) stackContainers(project string) []dokar.ContainerRecord {
	if project == "" {
		return nil
	}
	var out []dokar.ContainerRecord
	for _, rec := range a.orderedContainers() {
		if rec.ComposeProject() == project {
			out = append(out, rec)
		}
	}
	return out
}

func (a *App) startComposeStack(project string) {
	if a.isBusy() || project == "" {
		return
	}
	recs := a.stackContainers(project)
	if len(recs) == 0 {
		return
	}
	if dokar.HasComposeProjectState(a.dataDir, project) {
		a.runComposeStackAction(project, "Starting stack…", false, 2*time.Minute, func(ctx context.Context) error {
			return a.client.ComposeStart(ctx, project)
		})
		return
	}
	a.bulkStartContainers(recs)
}

func (a *App) stopComposeStack(project string) {
	if a.isBusy() || project == "" {
		return
	}
	recs := a.stackContainers(project)
	if len(recs) == 0 {
		return
	}
	if dokar.HasComposeProjectState(a.dataDir, project) {
		a.runComposeStackAction(project, "Stopping stack…", true, 45*time.Second, func(ctx context.Context) error {
			return a.client.ComposeStop(ctx, project)
		})
		return
	}
	a.bulkStopContainers(recs)
}

func (a *App) restartComposeStack(project string) {
	if a.isBusy() || project == "" {
		return
	}
	recs := a.stackContainers(project)
	if len(recs) == 0 {
		return
	}
	if dokar.HasComposeProjectState(a.dataDir, project) {
		a.runComposeStackAction(project, "Restarting stack…", true, 2*time.Minute, func(ctx context.Context) error {
			return a.client.ComposeRestart(ctx, project)
		})
		return
	}
	a.bulkRestartContainers(recs)
}

func (a *App) runComposeStackAction(project, busyLabel string, closeTerm bool, timeout time.Duration, fn func(context.Context) error) {
	a.busyAction = busyLabel
	a.errorBanner = ""
	if closeTerm && a.termContainerID != "" {
		for _, rec := range a.stackContainers(project) {
			if rec.ID == a.termContainerID {
				a.closeTerminal()
				break
			}
		}
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		err := fn(ctx)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.applySnapshot(snap)
			a.invalidateAll()
		})
	}()
}

func (a *App) openPullSheet(prefill string) {
	a.pullSheetOpen = true
	a.pullSheetRef = prefill
	a.pullSheetPlatform = ""
	a.pullSheetError = ""
}

func (a *App) submitPullSheet() {
	ref := strings.TrimSpace(a.pullSheetRef)
	if ref == "" {
		a.pullSheetError = "Enter an image name or OCI reference (for example, python)."
		return
	}
	platform := strings.TrimSpace(a.pullSheetPlatform)
	a.pullSheetOpen = false
	a.pullSheetRef = ""
	a.pullSheetPlatform = ""
	a.pullSheetError = ""
	a.startPull(ref, platform)
}

func (a *App) startPull(ref, platform string) {
	ref = strings.TrimSpace(ref)
	if ref == "" {
		return
	}
	platform = strings.TrimSpace(platform)
	a.pullSeq++
	id := fmt.Sprintf("pull-%d", a.pullSeq)
	ctx, cancel := context.WithCancel(context.Background())
	prog := dokar.NewPullProgress(id, ref, time.Now())
	prog.Platform = platform
	job := &pullJob{
		id:       id,
		progress: prog,
		cancel:   cancel,
	}
	// Newest pull appears at top of Pulling section.
	a.pulls = append([]*pullJob{job}, a.pulls...)
	a.page = PageImages
	a.selectedPullID = id
	a.errorBanner = ""
	a.syncPollState()

	go func() {
		defer cancel()
		err := a.client.PullJSONWithPlatform(ctx, ref, platform, func(ev dokar.PullEvent) {
			now := time.Now()
			a.dispatch(func() {
				if job.done {
					return
				}
				job.progress.Apply(ev, now)
				a.invalidateMain()
			})
		})
		if errors.Is(err, context.Canceled) {
			return
		}
		snap := a.readSnapshot()
		a.dispatch(func() {
			if err != nil {
				job.done = true
				job.progress.Phase = dokar.PullPhaseError
				job.progress.Error = err.Error()
				a.invalidateMain()
				return
			}
			wasSelected := a.selectedPullID == job.id
			canon := job.progress.CanonicalRef
			digest := job.progress.ManifestDigest
			a.removePullJob(job.id)
			a.applySnapshot(snap)
			if wasSelected {
				a.selectedPullID = ""
				for _, img := range a.imageStore.Images {
					if (canon != "" && img.CanonicalRef == canon) || (digest != "" && img.ManifestDigest == digest) {
						a.selectedImageRef = img.CanonicalRef
						break
					}
				}
			}
			a.invalidateAll()
		})
	}()
}

func (a *App) removePullJob(id string) {
	for i, j := range a.pulls {
		if j.id == id {
			a.pulls = append(a.pulls[:i], a.pulls[i+1:]...)
			break
		}
	}
	if a.selectedPullID == id {
		if len(a.pulls) > 0 {
			a.selectedPullID = a.pulls[0].id
		} else {
			a.selectedPullID = ""
		}
	}
}

func (a *App) cancelPull(id string) {
	for _, j := range a.pulls {
		if j.id == id {
			j.done = true
			if j.cancel != nil {
				j.cancel()
			}
			break
		}
	}
	a.removePullJob(id)
	a.syncPollState()
	a.invalidateMain()
}

func (a *App) retryPull(id string) {
	ref := ""
	platform := ""
	for _, j := range a.pulls {
		if j.id == id {
			ref = j.progress.RefInput
			platform = j.progress.Platform
			break
		}
	}
	a.removePullJob(id)
	if ref != "" {
		a.startPull(ref, platform)
	}
	a.invalidateMain()
}

func (a *App) dismissPull(id string) {
	a.removePullJob(id)
	a.syncPollState()
	a.invalidateMain()
}

func (a *App) removeImage(canonicalRef string) {
	a.busyAction = "Deleting image…"
	a.errorBanner = ""
	a.confirmDeleteImageID = ""
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		err := a.client.RemoveImage(ctx, canonicalRef)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.applySnapshot(snap)
			a.invalidateAll()
		})
	}()
}

func (a *App) pruneUnusedImages() {
	if a.imageStore.UnusedCount == 0 {
		return
	}
	summary := a.imageStore
	a.busyAction = "Pruning unused images…"
	a.errorBanner = ""
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
		defer cancel()
		_, err := a.client.PruneUnusedImages(ctx, summary)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.applySnapshot(snap)
			a.invalidateAll()
		})
	}()
}

// =============================================================================
// Volumes, Networks, and Snapshots mutations
// =============================================================================

func (a *App) openVolumeSheet() {
	a.volumeSheetOpen = true
	a.volumeSheetName = ""
	a.volumeSheetError = ""
	a.volumeSheetSubmitting = false
}

func (a *App) submitVolumeSheet() {
	if a.volumeSheetSubmitting {
		return
	}
	name := strings.TrimSpace(a.volumeSheetName)
	if name == "" {
		a.volumeSheetError = "Enter a volume name (for example, pgdata)."
		return
	}
	if !dokar.IsValidVolumeName(name) {
		a.volumeSheetError = "Use letters, numbers, '.', '_', or '-' starting with a letter or number."
		return
	}
	a.volumeSheetSubmitting = true
	a.volumeSheetError = ""
	a.errorBanner = ""

	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		created, err := a.client.CreateVolume(ctx, name)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.volumeSheetSubmitting = false
			if err != nil {
				a.volumeSheetError = err.Error()
				a.invalidateMain()
				return
			}
			a.volumeSheetOpen = false
			a.volumeSheetName = ""
			a.invalidateVolumeDiskCache()
			a.applySnapshot(snap)
			if created != "" {
				a.selectedVolumeNames = nil
				a.selectedVolumeName = created
				a.volumeAnchorName = created
			}
			a.maybeRefreshVolumeDiskUsage(true)
			a.invalidateAll()
		})
	}()
}

func (a *App) removeVolume(name string, force bool) {
	if name == "" || a.isBusy() {
		return
	}
	a.volumeDeleteConfirm = false
	a.busyAction = "Removing volume…"
	a.errorBanner = ""
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		err := a.client.RemoveVolume(ctx, name, force)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.invalidateVolumeDiskCache()
			a.applySnapshot(snap)
			a.maybeRefreshVolumeDiskUsage(true)
			a.invalidateAll()
		})
	}()
}

func (a *App) pruneUnusedVolumes() {
	if a.isBusy() {
		return
	}
	a.volumePruneConfirm = false
	a.busyAction = "Pruning unused volumes…"
	a.errorBanner = ""
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
		defer cancel()
		_, err := a.client.PruneVolumes(ctx)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.invalidateVolumeDiskCache()
			a.applySnapshot(snap)
			a.maybeRefreshVolumeDiskUsage(true)
			a.invalidateAll()
		})
	}()
}

func (a *App) openNetworkSheet() {
	a.networkSheetOpen = true
	a.networkSheetName = ""
	a.networkSheetSubnet = ""
	a.networkSheetGateway = ""
	a.networkSheetError = ""
	a.networkSheetSubmitting = false
}

func (a *App) submitNetworkSheet() {
	if a.networkSheetSubmitting {
		return
	}
	name := strings.TrimSpace(a.networkSheetName)
	subnet := strings.TrimSpace(a.networkSheetSubnet)
	gateway := strings.TrimSpace(a.networkSheetGateway)
	if name == "" {
		a.networkSheetError = "Enter a network name (for example, appnet)."
		return
	}
	if !dokar.IsValidNetworkName(name) {
		a.networkSheetError = "Use letters, numbers, '.', '_', or '-' starting with a letter or number."
		return
	}
	if dokar.IsBuiltinNetworkName(name) {
		a.networkSheetError = fmt.Sprintf("'%s' is a built-in network name.", name)
		return
	}
	if gateway != "" && subnet == "" {
		a.networkSheetError = "Gateway requires a subnet CIDR (for example, 172.20.0.0/24)."
		return
	}
	a.networkSheetSubmitting = true
	a.networkSheetError = ""
	a.errorBanner = ""

	opts := dokar.NetworkCreateOptions{
		Name:    name,
		Subnet:  subnet,
		Gateway: gateway,
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		_, err := a.client.CreateNetwork(ctx, opts)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.networkSheetSubmitting = false
			if err != nil {
				a.networkSheetError = err.Error()
				a.invalidateMain()
				return
			}
			a.networkSheetOpen = false
			a.networkSheetName = ""
			a.networkSheetSubnet = ""
			a.networkSheetGateway = ""
			a.applySnapshot(snap)
			a.selectedNetworkNames = nil
			a.selectedNetworkName = name
			a.networkAnchorName = name
			a.invalidateAll()
		})
	}()
}

func (a *App) removeNetwork(name string) {
	if name == "" || dokar.IsBuiltinNetworkName(name) || a.isBusy() {
		return
	}
	a.networkDeleteConfirm = false
	a.busyAction = "Deleting network…"
	a.errorBanner = ""
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		err := a.client.RemoveNetwork(ctx, name)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.applySnapshot(snap)
			a.invalidateAll()
		})
	}()
}

func (a *App) pruneUnusedNetworks() {
	if a.isBusy() {
		return
	}
	a.networkPruneConfirm = false
	a.busyAction = "Pruning unused networks…"
	a.errorBanner = ""
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
		defer cancel()
		_, err := a.client.PruneNetworks(ctx)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.applySnapshot(snap)
			a.invalidateAll()
		})
	}()
}

func (a *App) openSnapshotSheet(prefillTarget string) {
	a.snapshotSheetOpen = true
	a.snapshotSheetError = ""
	a.snapshotSheetSubmitting = false
	if prefillTarget != "" {
		a.snapshotSheetTarget = prefillTarget
	} else {
		running := a.runningContainers()
		if len(running) > 0 {
			a.snapshotSheetTarget = running[0].Name
		} else {
			a.snapshotSheetTarget = ""
		}
	}
	a.snapshotSheetName = ""
}

func (a *App) submitSnapshotSheet() {
	if a.snapshotSheetSubmitting {
		return
	}
	target := strings.TrimSpace(a.snapshotSheetTarget)
	name := strings.TrimSpace(a.snapshotSheetName)
	if target == "" {
		a.snapshotSheetError = "Select a running container or enter an image reference."
		return
	}
	if name == "" {
		a.snapshotSheetError = "Enter a snapshot name (for example, warm-alpine)."
		return
	}
	if !dokar.IsValidSnapshotName(name) {
		a.snapshotSheetError = "Use letters, numbers, '.', '_', or '-' (no '..'), starting with a letter or number."
		return
	}
	a.snapshotSheetSubmitting = true
	a.snapshotSheetError = ""
	a.errorBanner = ""

	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		defer cancel()
		_, err := a.client.CreateSnapshot(ctx, target, name, false)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.snapshotSheetSubmitting = false
			if err != nil {
				a.snapshotSheetError = err.Error()
				a.invalidateMain()
				return
			}
			a.snapshotSheetOpen = false
			a.snapshotSheetName = ""
			a.invalidateSnapshotDiskCache()
			a.applySnapshot(snap)
			a.selectedSnapshotNames = nil
			a.selectedSnapshotName = name
			a.snapshotAnchorName = name
			a.maybeRefreshSnapshotDiskUsage(true)
			a.invalidateAll()
		})
	}()
}

func (a *App) removeSnapshot(name string) {
	if name == "" || a.isBusy() {
		return
	}
	a.snapshotDeleteConfirm = false
	a.busyAction = "Deleting snapshot…"
	a.errorBanner = ""
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		err := a.client.RemoveSnapshot(ctx, name)
		snap := a.readSnapshot()
		a.dispatch(func() {
			a.busyAction = ""
			if err != nil {
				a.errorBanner = err.Error()
			}
			a.invalidateSnapshotDiskCache()
			a.applySnapshot(snap)
			a.maybeRefreshSnapshotDiskUsage(true)
			a.invalidateAll()
		})
	}()
}

func (a *App) openExternalTerminal(containerRef string) {
	bin := a.client.GetBinary()
	if bin == "" {
		bin = dokar.ResolveBinary(a.env)
	}
	dokarHome := ""
	if dokar.NeedsDokarHomeEnv(a.env, a.dataDir) {
		dokarHome = a.dataDir
	}
	if err := dokar.OpenExternalTerminal(a.prefs.PreferredTerminal, bin, containerRef, dokarHome); err != nil {
		a.errorBanner = err.Error()
	}
}

func (a *App) ensureEmbeddedTerminal(rec dokar.ContainerRecord) {
	if !rec.IsRunning() {
		a.closeTerminal()
		return
	}
	if a.term != nil && a.termContainerID == rec.ID {
		return
	}
	if a.termStarting && a.termContainerID == rec.ID {
		return
	}
	a.closeTerminal()
	a.termContainerID = rec.ID
	a.termErr = ""
	a.termStarting = true

	bin := a.client.GetBinary()
	if bin == "" {
		bin = dokar.ResolveBinary(a.env)
	}
	if bin == "" {
		a.termStarting = false
		a.termErr = "dokar CLI binary not found."
		return
	}

	cid, err := dokar.ValidateCLIArg("container ID", rec.ID)
	if err != nil {
		a.termStarting = false
		a.termErr = err.Error()
		return
	}
	var envVars []string
	if dokar.NeedsDokarHomeEnv(a.env, a.dataDir) {
		envVars = append(envVars, "DOKAR_HOME="+a.dataDir)
	}
	go func() {
		termTheme := terminal.DarkTheme()
		termTheme.Background = colTerminal
		termTheme.Foreground = colText
		termTheme.Cursor = colText
		termTheme.Selection = ui.RGBA(206, 27, 80, 0.35)

		t, err := terminal.New(terminal.Options{
			Command:  []string{bin, "exec", "-it", "--", cid, "/bin/sh"},
			Env:      envVars,
			Font:     terminal.Font{Family: monoFont, Size: 12.5},
			Padding:  terminal.Padding{X: 12, Y: 10},
			Theme:    termTheme,
			OnExit: func(code int) {
				a.dispatch(func() {
					a.invalidateMain()
				})
			},
		})
		a.dispatch(func() {
			if a.termContainerID != cid {
				if t != nil {
					_ = t.Close()
				}
				return
			}
			a.termStarting = false
			if err != nil {
				a.termErr = err.Error()
			} else {
				a.term = t
			}
			a.invalidateMain()
		})
	}()
}

func (a *App) closeTerminal() {
	if a.term != nil {
		_ = a.term.Close()
		a.term = nil
	}
	a.termContainerID = ""
	a.termErr = ""
	a.termStarting = false
}

func (a *App) showMainWindow() {
	if a.mainWin != nil {
		a.mainWin.Show()
		a.mainWin.Focus()
	}
	a.setMainVisible(true)
	a.TriggerRefresh()
}

func (a *App) showSettingsWindow() {
	a.envStatus = dokar.CheckEnvironment(a.env)
	a.settingsNotice = ""
	a.settingsError = ""
	a.settingsShimConflictConfirm = false
	a.settingsCLIConflictConfirm = false
	a.storageConfirm = storageCleanupNone
	a.settingsVCPUsText = strconv.Itoa(a.prefs.DefaultVCPUs)
	a.settingsMemText = strconv.Itoa(a.prefs.DefaultMemoryMiB)
	a.page = PageSettings
	a.syncPollState()
	a.refreshStorageUsageAsync()
	a.showMainWindow()
	a.invalidateMain()
}

func (a *App) canDispatchAsync() bool {
	return a.dispatchFn != nil || a.mainWin != nil
}

// refreshStorageUsageAsync scans $DOKAR_HOME disk usage off the UI thread and
// delivers results back via the main-thread dispatcher.
func (a *App) refreshStorageUsageAsync() {
	a.storageScanSeq++
	seq := a.storageScanSeq
	dataDir := a.dataDir

	if !a.canDispatchAsync() {
		a.storageUsage = dokar.ScanStorageUsage(dataDir)
		a.storageScanned = true
		a.storageScanning = false
		return
	}

	a.storageScanning = true
	a.invalidateAll()
	go func() {
		usage := dokar.ScanStorageUsage(dataDir)
		a.dispatch(func() {
			if seq != a.storageScanSeq {
				return
			}
			a.storageUsage = usage
			a.storageScanned = true
			a.storageScanning = false
			a.invalidateAll()
		})
	}()
}

// startStorageCleanup runs a storage prune command asynchronously via the dokar
// CLI, then re-scans storage usage and refreshes live container/image state.
func (a *App) startStorageCleanup(kind storageCleanupKind) {
	if kind == storageCleanupNone || a.isBusy() {
		return
	}

	beforeBytes := a.storageUsage.TotalBytes
	dataDir := a.dataDir
	client := a.client

	a.storageConfirm = storageCleanupNone
	a.settingsNotice = ""
	a.settingsError = ""
	a.storageBusyAction = storageCleanupBusyLabel(kind)
	a.invalidateAll()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	a.storageOpCancel = cancel

	runOp := func() (string, error, dokar.StorageUsage, snapshot) {
		var (
			out string
			err error
		)
		switch kind {
		case storageCleanupImages:
			out, err = client.PruneImages(ctx)
		case storageCleanupBuildCache:
			out, err = client.PruneBuildCache(ctx)
		case storageCleanupVolumes:
			out, err = client.PruneVolumes(ctx)
		case storageCleanupContainers:
			out, err = client.PruneContainers(ctx)
		case storageCleanupSystem:
			out, err = client.PruneSystem(ctx)
		}
		usage := dokar.ScanStorageUsage(dataDir)
		snap := a.readSnapshot()
		return out, err, usage, snap
	}

	finish := func(out string, err error, usage dokar.StorageUsage, snap snapshot) {
		a.storageBusyAction = ""
		a.storageOpCancel = nil
		a.storageScanSeq++
		a.storageUsage = usage
		a.storageScanned = true
		a.storageScanning = false
		if kind == storageCleanupVolumes || kind == storageCleanupSystem {
			a.invalidateVolumeDiskCache()
		}
		if kind == storageCleanupSystem {
			a.invalidateSnapshotDiskCache()
		}
		a.applySnapshot(snap)
		if err != nil {
			a.settingsError = fmt.Sprintf("%s failed: %s", storageCleanupTitle(kind), err.Error())
		} else {
			a.settingsNotice = formatStorageCleanupNotice(kind, beforeBytes, usage.TotalBytes, out)
		}
		a.invalidateAll()
	}

	go func() {
		defer cancel()
		out, err, usage, snap := runOp()
		a.dispatch(func() {
			finish(out, err, usage, snap)
		})
	}()
}

func storageCleanupBusyLabel(kind storageCleanupKind) string {
	switch kind {
	case storageCleanupImages:
		return "Pruning unused images…"
	case storageCleanupBuildCache:
		return "Clearing build cache…"
	case storageCleanupVolumes:
		return "Pruning unused volumes…"
	case storageCleanupContainers:
		return "Pruning stopped containers…"
	case storageCleanupSystem:
		return "Pruning unused data…"
	default:
		return "Cleaning storage…"
	}
}

func storageCleanupTitle(kind storageCleanupKind) string {
	switch kind {
	case storageCleanupImages:
		return "Pruned unused images"
	case storageCleanupBuildCache:
		return "Cleared build cache"
	case storageCleanupVolumes:
		return "Pruned unused volumes"
	case storageCleanupContainers:
		return "Pruned stopped containers"
	case storageCleanupSystem:
		return "Pruned unused data"
	default:
		return "Cleaned storage"
	}
}

func parseReclaimedFromCLIOutput(out string) string {
	for _, line := range strings.Split(out, "\n") {
		trimmed := strings.TrimSpace(line)
		lower := strings.ToLower(trimmed)
		const prefix = "total reclaimed space:"
		if strings.HasPrefix(lower, prefix) {
			val := strings.TrimSpace(trimmed[len(prefix):])
			if val != "" && val != "0 B" && val != "0B" {
				return val
			}
		}
	}
	return ""
}

func formatStorageCleanupNotice(kind storageCleanupKind, beforeBytes, afterBytes int64, cliOut string) string {
	title := storageCleanupTitle(kind)
	if freed := beforeBytes - afterBytes; freed > 0 {
		return fmt.Sprintf("%s: freed %s.", title, dokar.FormatStorageBytes(freed))
	}
	if reclaimed := parseReclaimedFromCLIOutput(cliOut); reclaimed != "" {
		return fmt.Sprintf("%s: reclaimed %s.", title, reclaimed)
	}
	return fmt.Sprintf("%s: no unused space to reclaim.", title)
}

func (a *App) openExternalURL(u string) {
	if u == "" || a.mainWin == nil {
		return
	}
	_ = mygo.Shell.OpenExternal(u)
}

func (a *App) revealInFinder(path string) {
	if path == "" || a.mainWin == nil {
		return
	}
	mygo.Shell.ShowItemInFolder(path)
}

// localImageSuggestions returns quick-pick image suggestions for the Run sheet.
func (a *App) localImageSuggestions() []string {
	seen := make(map[string]struct{})
	var out []string
	for _, img := range a.imageStore.Images {
		if _, ok := seen[img.DisplayRef]; !ok {
			seen[img.DisplayRef] = struct{}{}
			out = append(out, img.DisplayRef)
		}
	}
	return out
}

func (a *App) runningContainers() []dokar.ContainerRecord {
	var out []dokar.ContainerRecord
	for _, c := range a.containers {
		if c.IsRunning() {
			out = append(out, c)
		}
	}
	return out
}
