package app

import (
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"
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

	// Live backend snapshot
	containers         []dokar.ContainerRecord
	imageStore         dokar.ImageStoreSummary
	volumes            []dokar.VolumeRecord
	networks           []dokar.NetworkRecord
	snapshots          []dokar.SnapshotRecord
	metricsCollector   *dokar.MetricsCollector
	metrics            dokar.MetricsSnapshot
	resourceRefreshSeq int
	lastFingerprint    string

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
		logFollow:         true,
		settingsVCPUsText: strconv.Itoa(prefs.DefaultVCPUs),
		settingsMemText:   strconv.Itoa(prefs.DefaultMemoryMiB),
		refreshCh:         make(chan struct{}, 1),
		stopCh:            make(chan struct{}),
	}
	a.syncRefreshNow()
	return a
}

// TriggerRefresh asks the background poller to reload state immediately.
func (a *App) TriggerRefresh() {
	select {
	case a.refreshCh <- struct{}{}:
	default:
	}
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
	containers  []dokar.ContainerRecord
	imageStore  dokar.ImageStoreSummary
	volumes     []dokar.VolumeRecord
	networks    []dokar.NetworkRecord
	snapshots   []dokar.SnapshotRecord
	metrics     dokar.MetricsSnapshot
	envStatus   dokar.EnvironmentStatus
	fingerprint string
}

func (a *App) readSnapshot() snapshot {
	containers, _ := dokar.ListContainers(a.dataDir)
	imgStore, _ := dokar.LoadImageStore(a.dataDir, containers)
	volumes, _ := dokar.LoadVolumes(a.dataDir, containers)
	networks, _ := dokar.LoadNetworks(a.dataDir, containers)
	snapshots, _ := dokar.LoadSnapshots(a.dataDir)
	envStatus := dokar.CheckEnvironment(a.env)
	var metrics dokar.MetricsSnapshot
	if a.metricsCollector != nil {
		metrics = a.metricsCollector.Sample(containers)
	}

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
	for _, img := range imgStore.Images {
		fmt.Fprintf(&fp, "i:%s:%d:%d:%d|", img.CanonicalRef, img.TotalDiskBytes, img.RunningCount, len(img.UsedBy))
	}
	for _, v := range volumes {
		fmt.Fprintf(&fp, "v:%s:%d:%d:%d|", v.Name, v.DiskBytes, v.RunningCount, len(v.UsedBy))
	}
	for _, n := range networks {
		fmt.Fprintf(&fp, "n:%s:%s:%s:%d:%d|", n.ID, n.Name, n.Subnet, n.RunningCount, len(n.Containers))
	}
	for _, s := range snapshots {
		fmt.Fprintf(&fp, "s:%s:%d:%d:%d|", s.Info.Name, s.DiskBytes, s.Info.CreatedUnix, s.Info.MemMiB)
	}
	fmt.Fprintf(&fp, "e:%v:%v:%d:%d", envStatus.HasKernel, envStatus.HasInitrd, envStatus.Shim.State, envStatus.CLILink)

	return snapshot{
		containers:  containers,
		imageStore:  imgStore,
		volumes:     volumes,
		networks:    networks,
		snapshots:   snapshots,
		metrics:     metrics,
		envStatus:   envStatus,
		fingerprint: fp.String(),
	}
}

func (a *App) syncRefreshNow() {
	snap := a.readSnapshot()
	a.applySnapshot(snap)
}

func (a *App) applySnapshot(snap snapshot) {
	a.containers = snap.containers
	a.imageStore = snap.imageStore
	a.volumes = snap.volumes
	a.networks = snap.networks
	a.snapshots = snap.snapshots
	a.metrics = snap.metrics
	a.envStatus = snap.envStatus
	a.lastFingerprint = snap.fingerprint
	a.client.SetBinary(snap.envStatus.BinaryPath)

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
}

// StartPoller continuously observes $DOKAR_HOME state and active container logs.
func (a *App) StartPoller() {
	go func() {
		stateTick := time.NewTicker(650 * time.Millisecond)
		logTick := time.NewTicker(250 * time.Millisecond)
		defer stateTick.Stop()
		defer logTick.Stop()

		for {
			select {
			case <-a.stopCh:
				return
			case <-a.refreshCh:
				snap := a.readSnapshot()
				a.dispatch(func() {
					a.applySnapshot(snap)
					if a.tailer != nil {
						_, _ = a.tailer.Poll()
					}
					a.invalidateAll()
				})
			case <-stateTick.C:
				snap := a.readSnapshot()
				a.dispatch(func() {
					changed := snap.fingerprint != a.lastFingerprint
					if changed {
						a.applySnapshot(snap)
					} else if snap.metrics.Aggregate.RunningCount > 0 || a.metrics.Aggregate.RunningCount > 0 {
						hadRunning := a.metrics.Aggregate.RunningCount > 0
						a.metrics = snap.metrics
						if hadRunning != (snap.metrics.Aggregate.RunningCount > 0) {
							changed = true
						} else if snap.metrics.Aggregate.RunningCount > 0 {
							if a.page == PageContainers && a.selectedContainer() != nil {
								changed = true
							}
							if a.popoverWin != nil && a.popoverWin.IsVisible() {
								changed = true
							}
						}
					}
					if a.tailer != nil {
						if lch, _ := a.tailer.Poll(); lch {
							changed = true
						}
					}
					// Refresh running uptime text once in a while if on Info.
					if a.page == PageContainers && a.containerTab == TabInfo && len(a.containers) > 0 {
						changed = true
					}
					if a.copiedLabel != "" && time.Now().After(a.copiedUntil) {
						a.copiedLabel = ""
						changed = true
					}
					if changed {
						a.invalidateAll()
					}
				})
			case <-logTick.C:
				a.dispatch(func() {
					needRedraw := false
					if a.tailer != nil {
						if lch, _ := a.tailer.Poll(); lch {
							needRedraw = true
						}
					}
					if a.hasActivePulls() {
						// Keep elapsed MM:SS pull telemetry fresh while live painters animate at 30fps.
						needRedraw = true
					}
					if needRedraw {
						a.invalidateMain()
					}
				})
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
	if a.mainWin != nil {
		a.mainWin.Invalidate()
	}
}

func (a *App) invalidateAll() {
	if a.mainWin != nil {
		a.mainWin.Invalidate()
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
	a.refreshResourcesAsync()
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
		return
	}
	if a.tailer != nil && a.logContainerID == rec.ID && a.tailer.Path() == rec.LogPath {
		return
	}
	a.logContainerID = rec.ID
	a.tailer = dokar.NewLogTailer(rec.LogPath)
	_, _ = a.tailer.Poll()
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
				if a.tailer != nil {
					_, _ = a.tailer.Poll()
				}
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
				if a.tailer != nil {
					_, _ = a.tailer.Poll()
				}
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
			a.applySnapshot(snap)
			if created != "" {
				a.selectedVolumeNames = nil
				a.selectedVolumeName = created
				a.volumeAnchorName = created
			}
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
			a.applySnapshot(snap)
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
			a.applySnapshot(snap)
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
			a.applySnapshot(snap)
			a.selectedSnapshotNames = nil
			a.selectedSnapshotName = name
			a.snapshotAnchorName = name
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
			a.applySnapshot(snap)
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
