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
	PageSettings   = 2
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

	// Multi-selection state (independent for Containers and Images)
	selectedContainerIDs       map[string]bool
	containerAnchorID          string
	containerBulkDeleteConfirm bool
	selectedImageRefs          map[string]bool
	imageAnchorRef             string
	imageBulkDeleteConfirm     bool
	imageBulkDeleteForce       bool

	// Live async bulk operation state
	bulk       *bulkOp
	bulkCancel context.CancelFunc

	// Optional dispatch hook (nil in production -> mygo.RunOnMain; injectable in tests)
	dispatchFn func(func())

	// Live backend snapshot
	containers       []dokar.ContainerRecord
	imageStore       dokar.ImageStoreSummary
	lastFingerprint  string

	// Feedback
	busyAction   string
	errorBanner  string
	copiedLabel  string
	copiedUntil  time.Time

	// Quiet filter (Cmd+F or type-to-filter)
	filterOpen   bool
	filterQuery  string
	filterHandle ui.Handle

	// Container Logs
	tailer         *dokar.LogTailer
	logContainerID string
	logFilter      string
	logScroll      ui.ScrollState
	logFollow      bool
	lastLogCount   int

	// Container Shell (embedded PTY + external terminal fallback)
	term            *terminal.Terminal
	termContainerID string
	termErr         string
	termStarting    bool

	// Images pull modal sheet (06) & concurrent live pull jobs (05)
	pullSheetOpen  bool
	pullSheetRef   string
	pullSheetError string
	pulls          []*pullJob
	selectedPullID string
	pullSeq        int
	animTick       int

	// Run Container Sheet (04 & 07)
	runSheetOpen    bool
	runMoreOpen     bool
	runSubmitting   bool
	runCancel       context.CancelFunc
	runPullProgress *dokar.PullProgress
	runError        string
	runImage        string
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
	settingsVCPUsText           string
	settingsMemText             string

	// Settings → Storage
	storageUsage      dokar.StorageUsage
	storageScanned    bool
	storageScanning   bool
	storageScanSeq    int
	storageConfirm    storageCleanupKind
	storageBusyAction string
	storageOpCancel   context.CancelFunc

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
	envStatus   dokar.EnvironmentStatus
	fingerprint string
}

func (a *App) readSnapshot() snapshot {
	containers, _ := dokar.ListContainers(a.dataDir)
	imgStore, _ := dokar.LoadImageStore(a.dataDir, containers)
	envStatus := dokar.CheckEnvironment(a.env)

	var fp strings.Builder
	for _, c := range containers {
		fmt.Fprintf(&fp, "c:%s:%s:%d:%d:%s|", c.ID, c.Status, c.PID, c.ExitCode, c.LogPath)
	}
	for _, img := range imgStore.Images {
		fmt.Fprintf(&fp, "i:%s:%d:%d:%d|", img.CanonicalRef, img.TotalDiskBytes, img.RunningCount, len(img.UsedBy))
	}
	fmt.Fprintf(&fp, "e:%v:%v:%d:%d", envStatus.HasKernel, envStatus.HasInitrd, envStatus.Shim.State, envStatus.CLILink)

	return snapshot{
		containers:  containers,
		imageStore:  imgStore,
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
	a.envStatus = snap.envStatus
	a.lastFingerprint = snap.fingerprint
	a.client.Binary = snap.envStatus.BinaryPath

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
					if a.hasActivePulls() || a.runSubmitting || a.bulk != nil {
						a.animTick++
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
	a.runCommand = ""
	a.runPorts = ""
	a.runMounts = ""
	a.runRootfsMode = int(dokar.RootfsEphemeral)
	a.runName = ""
	a.runVCPUs = strconv.Itoa(a.prefs.DefaultVCPUs)
	a.runMemMiB = strconv.Itoa(a.prefs.DefaultMemoryMiB)
	a.runEnv = ""
}

func (a *App) currentRunSpec() dokar.RunSpec {
	vcpus, _ := strconv.Atoi(strings.TrimSpace(a.runVCPUs))
	mem, _ := strconv.Atoi(strings.TrimSpace(a.runMemMiB))
	return dokar.RunSpec{
		Image:      strings.TrimSpace(a.runImage),
		Command:    strings.TrimSpace(a.runCommand),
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
	if spec.Image == "" {
		a.runError = "Enter an image name or OCI reference (for example, alpine)."
		return
	}
	a.runSubmitting = true
	a.runError = ""
	a.errorBanner = ""

	if !dokar.IsImageCached(spec.Image, a.imageStore) {
		prog := dokar.NewPullProgress("run-pull", spec.Image, time.Now())
		a.runPullProgress = &prog
	} else {
		a.runPullProgress = nil
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Minute)
	a.runCancel = cancel

	go func() {
		defer cancel()
		id, err := a.client.RunDetachedWithProgress(ctx, spec, func(ev dokar.PullEvent) {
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

func (a *App) openPullSheet(prefill string) {
	a.pullSheetOpen = true
	a.pullSheetRef = prefill
	a.pullSheetError = ""
}

func (a *App) submitPullSheet() {
	ref := strings.TrimSpace(a.pullSheetRef)
	if ref == "" {
		a.pullSheetError = "Enter an image name or OCI reference (for example, python)."
		return
	}
	a.pullSheetOpen = false
	a.pullSheetRef = ""
	a.pullSheetError = ""
	a.startPull(ref)
}

func (a *App) startPull(ref string) {
	ref = strings.TrimSpace(ref)
	if ref == "" {
		return
	}
	a.pullSeq++
	id := fmt.Sprintf("pull-%d", a.pullSeq)
	ctx, cancel := context.WithCancel(context.Background())
	job := &pullJob{
		id:       id,
		progress: dokar.NewPullProgress(id, ref, time.Now()),
		cancel:   cancel,
	}
	// Newest pull appears at top of Pulling section.
	a.pulls = append([]*pullJob{job}, a.pulls...)
	a.page = PageImages
	a.selectedPullID = id
	a.errorBanner = ""

	go func() {
		defer cancel()
		err := a.client.PullJSON(ctx, ref, func(ev dokar.PullEvent) {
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
	for _, j := range a.pulls {
		if j.id == id {
			ref = j.progress.RefInput
			break
		}
	}
	a.removePullJob(id)
	if ref != "" {
		a.startPull(ref)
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

func (a *App) openExternalTerminal(containerRef string) {
	bin := a.client.Binary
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

	bin := a.client.Binary
	if bin == "" {
		bin = dokar.ResolveBinary(a.env)
	}
	if bin == "" {
		a.termStarting = false
		a.termErr = "dokar CLI binary not found."
		return
	}

	cid := rec.ID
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
			Command:  []string{bin, "exec", "-it", cid, "/bin/sh"},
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
			a.settingsNotice = fmt.Sprintf("%s failed: %s", storageCleanupTitle(kind), err.Error())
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
		return fmt.Sprintf("%s — freed %s.", title, dokar.FormatStorageBytes(freed))
	}
	if reclaimed := parseReclaimedFromCLIOutput(cliOut); reclaimed != "" {
		return fmt.Sprintf("%s — reclaimed %s.", title, reclaimed)
	}
	return fmt.Sprintf("%s — no unused space to reclaim.", title)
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
