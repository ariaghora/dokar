package app

import (
	"fmt"
	"sort"
	"strings"
	"unicode"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

var iconPaletteLogs = lucideIcon("1.6", "M4 6L20 6M4 12L16 12M4 18L12 18")

func (a *App) anyNonPaletteSheetOpen() bool {
	return a.runSheetOpen || a.pullSheetOpen || a.volumeSheetOpen || a.networkSheetOpen || a.snapshotSheetOpen
}

// jumpToContainerTab navigates directly to a container and opens a specific inspector tab (Info/Logs/Shell).
func (a *App) jumpToContainerTab(id string, tab int) {
	if id == "" {
		return
	}
	a.jumpToContainer(id)
	a.setContainerTab(tab)
}

// setContainerTab switches the active Containers inspector tab and attaches the embedded shell if needed.
func (a *App) setContainerTab(tab int) {
	if tab < TabInfo || tab > TabTerminal {
		return
	}
	a.containerTab = tab
	if tab == TabTerminal {
		if rec := a.selectedContainer(); rec != nil && rec.IsRunning() {
			a.ensureEmbeddedTerminal(*rec)
		}
	}
}

// jumpToImage switches to Images and selects a single local image cleanly.
func (a *App) jumpToImage(canonicalRef string) {
	if canonicalRef == "" {
		return
	}
	a.switchPage(PageImages)
	a.selectedPullID = ""
	a.selectedImageRefs = nil
	a.imageBulkDeleteConfirm = false
	a.imageBulkDeleteForce = false
	a.selectedImageRef = canonicalRef
	a.imageAnchorRef = canonicalRef
}

// jumpToVolume switches to Volumes and selects a single volume cleanly.
func (a *App) jumpToVolume(name string) {
	if name == "" {
		return
	}
	a.switchPage(PageVolumes)
	a.selectedVolumeNames = nil
	a.volumeBulkDeleteConfirm = false
	a.volumeBulkDeleteForce = false
	a.selectedVolumeName = name
	a.volumeAnchorName = name
}

// jumpToNetwork switches to Networks and selects a single network cleanly.
func (a *App) jumpToNetwork(name string) {
	if name == "" {
		return
	}
	a.switchPage(PageNetworks)
	a.selectedNetworkNames = nil
	a.networkBulkDeleteConfirm = false
	a.selectedNetworkName = name
	a.networkAnchorName = name
}

// jumpToSnapshot switches to Snapshots and selects a single snapshot cleanly.
func (a *App) jumpToSnapshot(name string) {
	if name == "" {
		return
	}
	a.switchPage(PageSnapshots)
	a.selectedSnapshotNames = nil
	a.snapshotBulkDeleteConfirm = false
	a.selectedSnapshotName = name
	a.snapshotAnchorName = name
}

// openStorageSettings opens Settings and scrolls the Storage breakdown section into view.
func (a *App) openStorageSettings() {
	a.settingsScrollToStorage = true
	a.showSettingsWindow()
}

// refreshAll triggers an immediate live state reload across all sections (and storage on Settings).
func (a *App) refreshAll() {
	a.TriggerRefresh()
	a.refreshResourcesAsync()
	if a.page == PageSettings {
		a.envStatus = dokar.CheckEnvironment(a.env)
		a.refreshStorageUsageAsync()
	}
	a.invalidateAll()
}

// openPalette opens the Cmd+K Command Palette with fresh query state and focused input.
func (a *App) openPalette() {
	if a.anyNonPaletteSheetOpen() {
		return
	}
	a.paletteOpen = true
	a.paletteQuery = ""
	a.palettePrevQuery = ""
	a.paletteActiveIdx = 0
	a.paletteScrollToSel = false
	a.paletteInputHandle.Focus()
}

// closePalette dismisses the Cmd+K Command Palette and resets transient query state.
func (a *App) closePalette() {
	a.paletteOpen = false
	a.paletteQuery = ""
	a.palettePrevQuery = ""
	a.paletteActiveIdx = 0
	a.paletteScrollToSel = false
}

// togglePalette opens or closes the Cmd+K Command Palette when no other modal sheet is active.
func (a *App) togglePalette() {
	if a.paletteOpen {
		a.closePalette()
		return
	}
	if a.anyNonPaletteSheetOpen() {
		return
	}
	a.openPalette()
}

type paletteCategory int

const (
	paletteCatActions paletteCategory = iota
	paletteCatNavigation
	paletteCatContainers
	paletteCatImages
	paletteCatVolumes
	paletteCatNetworks
	paletteCatSnapshots
)

func (cat paletteCategory) label() string {
	switch cat {
	case paletteCatActions:
		return "Actions"
	case paletteCatNavigation:
		return "Navigation"
	case paletteCatContainers:
		return "Containers"
	case paletteCatImages:
		return "Images"
	case paletteCatVolumes:
		return "Volumes"
	case paletteCatNetworks:
		return "Networks"
	case paletteCatSnapshots:
		return "Snapshots"
	default:
		return "Commands"
	}
}

type paletteCommand struct {
	ID       string
	Category paletteCategory
	Title    string
	Subtitle string
	Meta     []string
	MetaCol  ui.Color
	Keywords string
	Icon     *ui.SVG
	Badge    string
	BadgeCol ui.Color
	Shortcut string
	Priority int
	run      func()
}

type scoredPaletteCommand struct {
	cmd   paletteCommand
	score int
	order int
}

// buildPaletteCommands constructs the live index of searchable actions, navigation targets,
// and runtime resources (containers, images, volumes, networks, snapshots).
func (a *App) buildPaletteCommands() []paletteCommand {
	var cmds []paletteCommand

	// 1. Global Actions
	sidebarSub := "Hide navigation sidebar"
	if a.sidebarCollapsed {
		sidebarSub = "Show navigation sidebar"
	}
	cmds = append(cmds,
		paletteCommand{
			ID:       "action-run-container",
			Category: paletteCatActions,
			Title:    "Run Container",
			Subtitle: "Launch a new ephemeral or persistent container",
			Keywords: "run new container launch create start vm",
			Icon:     iconPlus,
			Shortcut: "⌘N",
			Priority: 50,
			run:      func() { a.openRunSheet("") },
		},
		paletteCommand{
			ID:       "action-pull-image",
			Category: paletteCatActions,
			Title:    "Pull Image",
			Subtitle: "Download an OCI image from a registry",
			Keywords: "pull image download oci registry docker hub ghcr",
			Icon:     iconArrowDown,
			Priority: 48,
			run:      func() { a.openPullSheet("") },
		},
		paletteCommand{
			ID:       "action-refresh",
			Category: paletteCatActions,
			Title:    "Refresh",
			Subtitle: "Reload containers, images, volumes, networks, and snapshots",
			Keywords: "refresh reload sync update poll",
			Icon:     iconRotateCW,
			Shortcut: "⌘R",
			Priority: 45,
			run:      func() { a.refreshAll() },
		},
		paletteCommand{
			ID:       "action-toggle-sidebar",
			Category: paletteCatActions,
			Title:    "Toggle Sidebar",
			Subtitle: sidebarSub,
			Keywords: "sidebar toggle collapse expand hide show rail",
			Icon:     iconPanelLeft,
			Shortcut: "⌘\\",
			Priority: 42,
			run:      func() { a.sidebarCollapsed = !a.sidebarCollapsed },
		},
		paletteCommand{
			ID:       "action-open-storage",
			Category: paletteCatActions,
			Title:    "Open Storage Settings",
			Subtitle: "Inspect $DOKAR_HOME usage and prune unused data",
			Keywords: "storage settings disk usage prune clean cache build volumes",
			Icon:     iconHardDrive,
			Priority: 44,
			run:      func() { a.openStorageSettings() },
		},
		paletteCommand{
			ID:       "action-create-volume",
			Category: paletteCatActions,
			Title:    "Create Volume",
			Subtitle: "Create a persistent named volume",
			Keywords: "create new volume storage",
			Icon:     iconDatabase,
			Priority: 30,
			run: func() {
				a.switchPage(PageVolumes)
				a.openVolumeSheet()
			},
		},
		paletteCommand{
			ID:       "action-create-network",
			Category: paletteCatActions,
			Title:    "Create Network",
			Subtitle: "Create a custom bridge network",
			Keywords: "create new network bridge subnet",
			Icon:     iconNetwork,
			Priority: 29,
			run: func() {
				a.switchPage(PageNetworks)
				a.openNetworkSheet()
			},
		},
		paletteCommand{
			ID:       "action-create-snapshot",
			Category: paletteCatActions,
			Title:    "Create Snapshot",
			Subtitle: "Capture a warm VM state snapshot",
			Keywords: "create new snapshot capture warm",
			Icon:     iconCamera,
			Priority: 28,
			run: func() {
				a.switchPage(PageSnapshots)
				a.openSnapshotSheet("")
			},
		},
	)

	// 2. Navigation
	navContainersSub := "0 containers"
	if len(a.containers) > 0 {
		navContainersSub = fmt.Sprintf("%d running of %d", len(a.runningContainers()), len(a.containers))
	}
	cmds = append(cmds,
		paletteCommand{
			ID:       "nav-containers",
			Category: paletteCatNavigation,
			Title:    "Containers",
			Subtitle: navContainersSub,
			Keywords: "go to switch section containers ps list",
			Icon:     iconBox,
			Shortcut: "⌘1",
			Priority: 38,
			run:      func() { a.switchPage(PageContainers) },
		},
		paletteCommand{
			ID:       "nav-images",
			Category: paletteCatNavigation,
			Title:    "Images",
			Subtitle: fmt.Sprintf("%d local", len(a.imageStore.Images)),
			Keywords: "go to switch section images oci store",
			Icon:     iconLayers,
			Shortcut: "⌘2",
			Priority: 37,
			run:      func() { a.switchPage(PageImages) },
		},
		paletteCommand{
			ID:       "nav-volumes",
			Category: paletteCatNavigation,
			Title:    "Volumes",
			Subtitle: fmt.Sprintf("%d volumes", len(a.volumes)),
			Keywords: "go to switch section volumes storage",
			Icon:     iconDatabase,
			Shortcut: "⌘3",
			Priority: 36,
			run:      func() { a.switchPage(PageVolumes) },
		},
		paletteCommand{
			ID:       "nav-networks",
			Category: paletteCatNavigation,
			Title:    "Networks",
			Subtitle: fmt.Sprintf("%d networks", len(a.networks)),
			Keywords: "go to switch section networks bridge",
			Icon:     iconNetwork,
			Shortcut: "⌘4",
			Priority: 35,
			run:      func() { a.switchPage(PageNetworks) },
		},
		paletteCommand{
			ID:       "nav-snapshots",
			Category: paletteCatNavigation,
			Title:    "Snapshots",
			Subtitle: fmt.Sprintf("%d snapshots", len(a.snapshots)),
			Keywords: "go to switch section snapshots warm",
			Icon:     iconCamera,
			Shortcut: "⌘5",
			Priority: 34,
			run:      func() { a.switchPage(PageSnapshots) },
		},
		paletteCommand{
			ID:       "nav-settings",
			Category: paletteCatNavigation,
			Title:    "Settings",
			Subtitle: "CLI shim, defaults, guest assets, and storage",
			Keywords: "go to switch section settings preferences config",
			Icon:     iconSettings,
			Shortcut: "⌘,",
			Priority: 33,
			run:      func() { a.showSettingsWindow() },
		},
	)

	// 3. Containers (jump to Info, Open Shell, Open Logs, Start / Stop / Restart)
	for _, rec := range a.orderedContainers() {
		c := rec
		img := c.Image
		if img == "" {
			img = "alpine"
		}
		running := c.IsRunning()
		isSelected := a.page == PageContainers && !a.isContainerMultiSelect() && a.selectedContainerID == c.ID

		var statusMeta []string
		var statusMetaCol ui.Color
		if running {
			switch c.HealthStatus() {
			case "unhealthy":
				statusMeta = []string{"Unhealthy"}
				statusMetaCol = colDanger
			case "starting":
				statusMeta = []string{"Starting"}
				statusMetaCol = colHealthStarting
			}
		} else if c.ExitCode != 0 {
			statusMeta = []string{fmt.Sprintf("exit %d", c.ExitCode)}
			statusMetaCol = colDanger
		} else {
			statusMeta = []string{"Exited"}
			statusMetaCol = colDim
		}

		infoShortcut := ""
		logsShortcut := ""
		shellShortcut := ""
		if isSelected {
			infoShortcut = "⌘⇧I"
			logsShortcut = "⌘⇧L"
			shellShortcut = "⌘⇧T"
		}

		cmds = append(cmds,
			paletteCommand{
				ID:       "container-info-" + c.ID,
				Category: paletteCatContainers,
				Title:    c.Name,
				Subtitle: img,
				Meta:     statusMeta,
				MetaCol:  statusMetaCol,
				Keywords: strings.Join([]string{c.Name, c.ID, img, c.Command, "container", "info", "inspect", "jump"}, " "),
				Icon:     iconBox,
				Badge:    "Info",
				BadgeCol: colMuted,
				Shortcut: infoShortcut,
				Priority: 42,
				run:      func() { a.jumpToContainerTab(c.ID, TabInfo) },
			},
			paletteCommand{
				ID:       "container-shell-" + c.ID,
				Category: paletteCatContainers,
				Title:    "Open Shell: " + c.Name,
				Subtitle: img,
				Keywords: strings.Join([]string{"open shell", "shell", "terminal", "exec", "sh", "bash", "attach", c.Name, c.ID, img}, " "),
				Icon:     iconTerminal,
				Badge:    "Shell",
				BadgeCol: colMuted,
				Shortcut: shellShortcut,
				Priority: 26,
				run:      func() { a.jumpToContainerTab(c.ID, TabTerminal) },
			},
			paletteCommand{
				ID:       "container-logs-" + c.ID,
				Category: paletteCatContainers,
				Title:    "Open Logs: " + c.Name,
				Subtitle: img,
				Keywords: strings.Join([]string{"open logs", "logs", "stdout", "stderr", "tail", "output", c.Name, c.ID, img}, " "),
				Icon:     iconPaletteLogs,
				Badge:    "Logs",
				BadgeCol: colMuted,
				Shortcut: logsShortcut,
				Priority: 25,
				run:      func() { a.jumpToContainerTab(c.ID, TabLogs) },
			},
		)

		if running {
			cmds = append(cmds,
				paletteCommand{
					ID:       "container-stop-" + c.ID,
					Category: paletteCatContainers,
					Title:    "Stop: " + c.Name,
					Subtitle: img,
					Keywords: strings.Join([]string{"stop", "halt", "kill", "container", c.Name, c.ID, img}, " "),
					Icon:     iconSquare,
					Badge:    "Stop",
					BadgeCol: colMuted,
					Priority: 22,
					run: func() {
						if !a.isBusy() {
							a.stopContainer(c.ID)
						}
					},
				},
				paletteCommand{
					ID:       "container-restart-" + c.ID,
					Category: paletteCatContainers,
					Title:    "Restart: " + c.Name,
					Subtitle: img,
					Keywords: strings.Join([]string{"restart", "reboot", "reload", "container", c.Name, c.ID, img}, " "),
					Icon:     iconRotateCW,
					Badge:    "Restart",
					BadgeCol: colMuted,
					Priority: 20,
					run: func() {
						if !a.isBusy() {
							a.restartContainer(c)
						}
					},
				},
			)
		} else {
			cmds = append(cmds,
				paletteCommand{
					ID:       "container-start-" + c.ID,
					Category: paletteCatContainers,
					Title:    "Start: " + c.Name,
					Subtitle: img,
					Keywords: strings.Join([]string{"start", "boot", "resume", "container", c.Name, c.ID, img}, " "),
					Icon:     iconPlay,
					Badge:    "Start",
					BadgeCol: colMuted,
					Priority: 23,
					run: func() {
						if !a.isBusy() {
							a.jumpToContainerTab(c.ID, TabInfo)
							a.startContainer(c)
						}
					},
				},
			)
		}
	}

	// 4. Images (jump to image, Run container from image)
	for _, imgRec := range a.orderedImages() {
		img := imgRec
		label := img.DisplayRef
		if label == "" {
			label = img.CanonicalRef
		}
		sizeText := dokar.FormatStorageBytes(int64(img.TotalDiskBytes))
		badge := "Image"
		if len(img.UsedBy) > 0 {
			badge = "In Use"
		}
		cmds = append(cmds,
			paletteCommand{
				ID:       "image-jump-" + img.CanonicalRef,
				Category: paletteCatImages,
				Title:    label,
				Subtitle: sizeText,
				Keywords: strings.Join([]string{label, img.CanonicalRef, img.DisplayName, img.Tag, img.Repository, "image", "inspect", "jump"}, " "),
				Icon:     iconLayers,
				Badge:    badge,
				BadgeCol: colMuted,
				Priority: 36,
				run:      func() { a.jumpToImage(img.CanonicalRef) },
			},
			paletteCommand{
				ID:       "image-run-" + img.CanonicalRef,
				Category: paletteCatImages,
				Title:    "Run Container from " + label,
				Subtitle: sizeText,
				Keywords: strings.Join([]string{"run", "launch", "create", "container", "from image", label, img.DisplayName, img.Tag}, " "),
				Icon:     iconPlay,
				Badge:    "Run",
				BadgeCol: colMuted,
				Priority: 21,
				run:      func() { a.openRunSheet(label) },
			},
		)
	}

	// 5. Volumes (jump to volume)
	for _, volRec := range a.volumes {
		v := volRec
		badge := "Unused"
		if len(v.UsedBy) > 0 {
			badge = "In Use"
		}
		cmds = append(cmds, paletteCommand{
			ID:       "volume-jump-" + v.Name,
			Category: paletteCatVolumes,
			Title:    v.Name,
			Subtitle: dokar.FormatStorageBytes(v.DiskBytes),
			Keywords: strings.Join([]string{v.Name, v.Driver, v.Mountpoint, "volume", "storage", "jump"}, " "),
			Icon:     iconDatabase,
			Badge:    badge,
			BadgeCol: colMuted,
			Priority: 32,
			run:      func() { a.jumpToVolume(v.Name) },
		})
	}

	// 6. Networks (jump to network)
	for _, netRec := range a.networks {
		n := netRec
		sub := n.Subnet
		if sub == "" {
			sub = n.Driver
		}
		badge := "Network"
		if n.Builtin {
			badge = "Built-in"
		}
		cmds = append(cmds, paletteCommand{
			ID:       "network-jump-" + n.Name,
			Category: paletteCatNetworks,
			Title:    n.Name,
			Subtitle: sub,
			Keywords: strings.Join([]string{n.Name, n.ID, n.Subnet, n.Gateway, n.Driver, "network", "bridge", "jump"}, " "),
			Icon:     iconNetwork,
			Badge:    badge,
			BadgeCol: colMuted,
			Priority: 32,
			run:      func() { a.jumpToNetwork(n.Name) },
		})
	}

	// 7. Snapshots (jump to snapshot, Warm-run from snapshot)
	for _, snapRec := range a.snapshots {
		s := snapRec
		memLabel := dokar.FormatMemLimitMiB(s.EffectiveMemMiB())
		cmds = append(cmds,
			paletteCommand{
				ID:       "snapshot-jump-" + s.Info.Name,
				Category: paletteCatSnapshots,
				Title:    s.Info.Name,
				Subtitle: s.EffectiveSource(),
				Meta:     []string{memLabel},
				Keywords: strings.Join([]string{s.Info.Name, s.EffectiveSource(), "snapshot", "vm", "jump"}, " "),
				Icon:     iconCamera,
				Badge:    "Snapshot",
				BadgeCol: colMuted,
				Priority: 34,
				run:      func() { a.jumpToSnapshot(s.Info.Name) },
			},
			paletteCommand{
				ID:       "snapshot-warmrun-" + s.Info.Name,
				Category: paletteCatSnapshots,
				Title:    "Warm-run from Snapshot: " + s.Info.Name,
				Subtitle: s.EffectiveSource(),
				Meta:     []string{memLabel, fmt.Sprintf("%d vCPU", s.EffectiveVCPUs())},
				Keywords: strings.Join([]string{"warm-run", "warm run", "launch", "restore", "from snapshot", "run", s.Info.Name, s.EffectiveSource()}, " "),
				Icon:     iconPlay,
				Badge:    "Warm-run",
				BadgeCol: colSecondary,
				Priority: 28,
				run:      func() { a.openRunFromSnapshotSheet(s) },
			},
		)
	}

	return cmds
}

// filteredPaletteCommands filters and ranks all palette commands against query.
// Empty queries preserve natural category order; non-empty queries rank strictly by fuzzy/substring relevance.
func (a *App) filteredPaletteCommands(query string) []paletteCommand {
	all := a.buildPaletteCommands()
	return filterAndRankPaletteCommands(all, query)
}

func filterAndRankPaletteCommands(cmds []paletteCommand, query string) []paletteCommand {
	q := strings.TrimSpace(strings.ToLower(query))
	if q == "" {
		return cmds
	}

	scored := make([]scoredPaletteCommand, 0, len(cmds))
	for i, cmd := range cmds {
		if score, ok := fuzzyMatchCommand(q, cmd); ok {
			scored = append(scored, scoredPaletteCommand{
				cmd:   cmd,
				score: score,
				order: i,
			})
		}
	}

	sort.SliceStable(scored, func(i, j int) bool {
		if scored[i].score != scored[j].score {
			return scored[i].score > scored[j].score
		}
		if scored[i].cmd.Category != scored[j].cmd.Category {
			return scored[i].cmd.Category < scored[j].cmd.Category
		}
		return scored[i].order < scored[j].order
	})

	out := make([]paletteCommand, len(scored))
	for i, s := range scored {
		out[i] = s.cmd
	}
	return out
}

// fuzzyMatchCommand scores a normalized (lowercase, trimmed) query against a command's
// title, subtitle, category label, and keywords. Multi-token space-separated queries require
// every token to match at least one searchable field.
func fuzzyMatchCommand(query string, cmd paletteCommand) (int, bool) {
	if query == "" {
		return cmd.Priority, true
	}

	title := strings.ToLower(cmd.Title)
	sub := strings.ToLower(cmd.Subtitle)
	cat := strings.ToLower(cmd.Category.label())
	kw := strings.ToLower(cmd.Keywords)
	combined := title + " " + sub + " " + cat + " " + kw

	tokens := strings.Fields(query)
	if len(tokens) == 0 {
		return cmd.Priority, true
	}

	total := cmd.Priority
	for _, tok := range tokens {
		best := -1
		if s, ok := scoreTokenAgainstField(tok, title); ok {
			weighted := s + 160
			if weighted > best {
				best = weighted
			}
		}
		if sub != "" {
			if s, ok := scoreTokenAgainstField(tok, sub); ok {
				weighted := (s * 65) / 100
				if weighted > best {
					best = weighted
				}
			}
		}
		if kw != "" {
			if s, ok := scoreTokenAgainstField(tok, kw); ok {
				weighted := (s * 55) / 100
				if weighted > best {
					best = weighted
				}
			}
		}
		if s, ok := scoreTokenAgainstField(tok, cat); ok {
			weighted := (s * 45) / 100
			if weighted > best {
				best = weighted
			}
		}
		if best < 0 {
			// Fallback to full combined fuzzy subsequence for cross-field acronyms/tokens.
			if s, ok := scoreTokenAgainstField(tok, combined); ok {
				best = (s * 35) / 100
			} else {
				return 0, false
			}
		}
		total += best
	}

	// Extra boost when the entire query matches the title directly as a contiguous or fuzzy sequence.
	if len(tokens) > 1 {
		if s, ok := scoreTokenAgainstField(query, title); ok {
			total += s / 2
		}
	}

	return total, true
}

func isPaletteWordBoundary(prev rune) bool {
	return prev == ' ' || prev == '-' || prev == '_' || prev == ':' || prev == '/' || prev == '.' || prev == '(' || prev == '['
}

// scoreTokenAgainstField computes a relevance score for lowercase token against lowercase field.
// Higher scores indicate closer matches: exact > prefix > word-boundary substring > substring > fuzzy subsequence.
func scoreTokenAgainstField(token, field string) (int, bool) {
	if token == "" {
		return 0, true
	}
	if field == "" {
		return 0, false
	}

	// 1. Exact match
	if field == token {
		return 1200, true
	}

	// 2. Prefix match
	if strings.HasPrefix(field, token) {
		score := 950 - len(field)
		if score < 760 {
			score = 760
		}
		return score, true
	}

	// 3. Contiguous substring match (word-boundary preferred)
	if idx := strings.Index(field, token); idx >= 0 {
		boundary := idx == 0
		if !boundary {
			prev := rune(field[idx-1])
			boundary = isPaletteWordBoundary(prev)
		}
		base := 520
		if boundary {
			base = 720
		}
		score := base - idx*2 - len(field)/4
		if score < 300 {
			score = 300
		}
		return score, true
	}

	// 4. Fuzzy ordered rune subsequence match
	qRunes := []rune(token)
	fRunes := []rune(field)
	if len(qRunes) > len(fRunes) {
		return 0, false
	}

	qi := 0
	score := 260
	prevMatch := -1
	firstMatch := -1
	for fi, fr := range fRunes {
		if qi >= len(qRunes) {
			break
		}
		if unicode.ToLower(fr) == qRunes[qi] {
			if firstMatch < 0 {
				firstMatch = fi
			}
			if prevMatch >= 0 {
				gap := fi - prevMatch - 1
				if gap == 0 {
					score += 36 // consecutive characters
				} else {
					score -= gap * 4
				}
			}
			if fi == 0 || isPaletteWordBoundary(fRunes[fi-1]) {
				score += 44 // acronym / word-start match
			}
			prevMatch = fi
			qi++
		}
	}
	if qi < len(qRunes) {
		return 0, false
	}

	score -= firstMatch * 2
	score -= len(fRunes) / 3
	if score < 10 {
		score = 10
	}
	return score, true
}

func (a *App) executePaletteCommand(cmd paletteCommand) {
	a.closePalette()
	if cmd.run != nil {
		cmd.run()
	}
}

func (a *App) stepPaletteSelectionForQuery(query string, delta int) {
	if query != a.palettePrevQuery {
		a.palettePrevQuery = query
		a.paletteActiveIdx = 0
	}
	items := a.filteredPaletteCommands(query)
	if len(items) == 0 {
		a.paletteActiveIdx = 0
		return
	}
	n := len(items)
	next := ((a.paletteActiveIdx+delta)%n + n) % n
	a.paletteActiveIdx = next
	a.paletteScrollToSel = true
}

// viewCommandPalette renders the native Raycast/Spotlight-style Cmd+K overlay.
func (a *App) viewCommandPalette(c *ui.Context) {
	ui.DialogBase(c, &a.paletteOpen, func(backdrop, panel ui.Element) {
		// Composed sheet entrance/exit motion (sheetSpring + sheetDimAnim backdrop dim + ReduceMotion fallback).
		applyModalSheetMotion(c, backdrop, panel)
		backdrop.
			Justify(ui.Start).
			AlignItems(ui.Center).
			Padding(76, 24, 24, 24)

		panel.
			Key("command-palette-panel").
			Width(560).
			MaxHeight(456).
			Padding(0).
			Gap(0).
			Radius(radiusPane).
			Background(colPane).
			Border(1, colPaneLine).
			Clip().
			Shadow(0, 24, 64, 0, ui.RGBA(0, 0, 0, 0.64))

		// Pressing ⌘K while the palette is open toggles it closed cleanly.
		if panel.Shortcut(ui.Cmd, ui.KeyK) || c.Shortcut(ui.Cmd, ui.KeyK) {
			a.closePalette()
			return
		}

		// Reset selection to top when query changes.
		if a.paletteQuery != a.palettePrevQuery {
			a.palettePrevQuery = a.paletteQuery
			a.paletteActiveIdx = 0
			a.paletteScrollToSel = true
		}

		items := a.filteredPaletteCommands(a.paletteQuery)
		if len(items) == 0 {
			a.paletteActiveIdx = 0
		} else if a.paletteActiveIdx >= len(items) {
			a.paletteActiveIdx = len(items) - 1
		} else if a.paletteActiveIdx < 0 {
			a.paletteActiveIdx = 0
		}

		// Full keyboard navigation (↑/↓ and Ctrl+N/Ctrl+P) with wrapping.
		moveDown := panel.Shortcut(0, ui.KeyDown) || panel.Shortcut(ui.Ctrl, ui.KeyN) ||
			c.Shortcut(0, ui.KeyDown) || c.Shortcut(ui.Ctrl, ui.KeyN)
		moveUp := panel.Shortcut(0, ui.KeyUp) || panel.Shortcut(ui.Ctrl, ui.KeyP) ||
			c.Shortcut(0, ui.KeyUp) || c.Shortcut(ui.Ctrl, ui.KeyP)

		if len(items) > 0 {
			if moveDown {
				a.paletteActiveIdx = (a.paletteActiveIdx + 1) % len(items)
				a.paletteScrollToSel = true
			} else if moveUp {
				a.paletteActiveIdx = (a.paletteActiveIdx - 1 + len(items)) % len(items)
				a.paletteScrollToSel = true
			}
		}

		// 1. Search Input Header (52px)
		var submitted bool
		ui.Row(c).
			FillWidth().
			Height(52).
			Padding(0, 14, 0, 16).
			Gap(10).
			AlignItems(ui.Center).
			BorderWidth(0, 0, 1, 0).
			BorderColor(colHairline).
			Children(func() {
				ui.Icon(c, iconSearch).Size(16, 16).TextColor(colMuted).Shrink(0)
				in := ui.TextInputBase(c.Key("palette-input"), &a.paletteQuery).
					Bind(&a.paletteInputHandle).
					Grow(1).
					Height(30).
					Padding(4, 0).
					FontSize(14).
					TextColor(colText).
					Placeholder("Type a command or search containers, images, snapshots…").
					AutoFocus().
					Label("Command Palette Search")
				// Intercept macOS Emacs Ctrl+N / Ctrl+P before TextInput consumes them.
				in.OnTextKey(func(k ui.TextKey) bool {
					if k.Mods == ui.Ctrl && k.Key == ui.KeyN {
						a.stepPaletteSelectionForQuery(k.Text(), 1)
						return true
					}
					if k.Mods == ui.Ctrl && k.Key == ui.KeyP {
						a.stepPaletteSelectionForQuery(k.Text(), -1)
						return true
					}
					return false
				})
				if in.Submitted() {
					submitted = true
				}
				if a.paletteQuery != "" {
					if iconButton(c.Key("palette-clear"), iconClose, 14, colMuted, "Clear search").Clicked() {
						a.paletteQuery = ""
						a.paletteActiveIdx = 0
						a.paletteInputHandle.Focus()
					}
				}
				paletteKeycap(c, "Esc")
			})

		// Also allow Enter even if focus moved off the input within the palette.
		if !submitted && (panel.Shortcut(0, ui.KeyEnter) || c.Shortcut(0, ui.KeyEnter)) {
			submitted = true
		}
		if submitted && len(items) > 0 && a.paletteActiveIdx >= 0 && a.paletteActiveIdx < len(items) {
			a.executePaletteCommand(items[a.paletteActiveIdx])
			return
		}

		// 2. Results List (scrollable, with glideSpring active & hover backdrop)
		if len(items) == 0 {
			ui.Column(c).
				FillWidth().
				Height(180).
				Center().
				Padding(24).
				Gap(6).
				Children(func() {
					ui.Text(c, "No matching commands").FontSize(13.5).FontWeight(500).TextColor(colMuted)
					ui.Text(c, "Try searching by container, image, volume, network, snapshot, or action.").
						FontSize(12).
						TextColor(colDim)
				})
		} else {
			ui.Scroll(c.Key("palette-results-scroll")).
				FillWidth().
				MaxHeight(368).
				Padding(6, 8, 8, 8).
				Children(func() {
					listCol := ui.Column(c.Key("palette-results-rows")).FillWidth().Gap(2)
					a.paletteGlide.column(c, listCol, paletteRowGlideLook(), func(r *rowGlideSet) {
						var lastCat paletteCategory = -1
						for idx, item := range items {
							cmd := item
							active := idx == a.paletteActiveIdx

							if cmd.Category != lastCat {
								topPad := float32(8)
								if idx == 0 {
									topPad = 2
								}
								ui.Row(c.Key(fmt.Sprintf("pcat-%d-%d", cmd.Category, idx))).
									FillWidth().
									Padding(topPad, 10, 4, 10).
									Children(func() {
										ui.Text(c, cmd.Category.label()).
											FontSize(11).
											FontWeight(500).
											TextColor(colDim).
											SingleLine()
									})
								lastCat = cmd.Category
							}

							row := ui.ButtonBase(c.Key("pcmd-" + cmd.ID)).
								FillWidth().
								Height(36).
								Padding(0, 10).
								Gap(10).
								Radius(radiusSm).
								AlignItems(ui.Center).
								Cursor(ui.CursorPointer).
								Label(cmd.Title)
							r.track(row)
							if active {
								r.mark(cmd.ID, row)
								if a.paletteScrollToSel {
									a.paletteScrollToSel = false
									if c.Preferences().ReduceMotion {
										row.ScrollIntoView(ui.ScrollIntoViewOptions{Block: ui.ScrollNearest})
									} else {
										row.ScrollIntoView(ui.ScrollIntoViewOptions{Block: ui.ScrollNearest, Animation: &ui.Smooth})
									}
								}
							}

							icTarget := colIconMuted
							titleTarget := colSecondary
							titleWeight := 400
							if active {
								icTarget = colText
								titleTarget = colText
								titleWeight = 500
							} else if row.Hovered() {
								icTarget = colSecondary
								titleTarget = colText
							}
							icCol := row.AnimateColor("pic", icTarget, hoverColorAnim)
							titleCol := row.AnimateColor("ptxt", titleTarget, hoverColorAnim)

							row.Children(func() {
								if cmd.Icon != nil {
									ui.Icon(c, cmd.Icon).Size(15, 15).TextColor(icCol).Shrink(0)
								}
								ui.Row(c).Grow(1).Shrink(1).MinWidth(0).Gap(8).AlignItems(ui.Center).Children(func() {
									ui.Text(c, cmd.Title).
										FontSize(13).
										FontWeight(titleWeight).
										TextColor(titleCol).
										SingleLine().
										Shrink(0)
									if cmd.Subtitle != "" {
										ui.Text(c, cmd.Subtitle).
											Grow(1).
											Shrink(1).
											MinWidth(0).
											FontSize(11.5).
											FontWeight(400).
											TextColor(colMuted).
											SingleLine()
									}
								})

								// Right-aligned trailing metadata, action badge, and/or shortcut keycap
								if len(cmd.Meta) > 0 || cmd.Badge != "" || cmd.Shortcut != "" {
									ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
										if len(cmd.Meta) > 0 {
											mCol := cmd.MetaCol
											if mCol == (ui.Color{}) {
												mCol = colDim
											}
											inlineTokenRow(c, 11, mCol, cmd.Meta...)
										}
										if cmd.Badge != "" {
											bCol := cmd.BadgeCol
											if bCol == (ui.Color{}) {
												bCol = colMuted
											}
											ui.Row(c).
												Height(20).
												Padding(0, 6).
												Radius(5).
												AlignItems(ui.Center).
												Background(colGroup).
												Border(1, colGroupLine).
												Children(func() {
													ui.Text(c, cmd.Badge).
														FontSize(10.5).
														FontWeight(500).
														TextColor(bCol).
														FontFeatures("tnum").
														SingleLine()
												})
										}
										if cmd.Shortcut != "" {
											paletteKeycap(c, cmd.Shortcut)
										}
									})
								}
							})

							if r.clicked(row) {
								a.executePaletteCommand(cmd)
							}
						}
					})
				})
		}

		// 3. Quiet Footer Legend (34px)
		ui.Row(c).
			FillWidth().
			Height(34).
			Padding(0, 14).
			Justify(ui.SpaceBetween).
			AlignItems(ui.Center).
			Background(colGroup).
			BorderWidth(1, 0, 0, 0).
			BorderColor(colHairline).
			Children(func() {
				ui.Row(c).Gap(12).AlignItems(ui.Center).Children(func() {
					paletteHint(c, "↑↓", "Navigate")
					paletteHint(c, "↵", "Run")
					paletteHint(c, "Esc", "Close")
				})
				countLabel := fmt.Sprintf("%d commands", len(items))
				if strings.TrimSpace(a.paletteQuery) != "" {
					if len(items) == 1 {
						countLabel = "1 match"
					} else {
						countLabel = fmt.Sprintf("%d matches", len(items))
					}
				}
				ui.Text(c, countLabel).FontSize(11).TextColor(colDim).FontFeatures("tnum").SingleLine()
			})
	})
}

func paletteKeycap(c *ui.Context, text string) {
	ui.Row(c).
		Height(20).
		Padding(0, 6).
		Radius(5).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Background(colChip).
		Border(1, colChipLine).
		Shrink(0).
		Children(func() {
			ui.Text(c, text).
				FontSize(10.5).
				FontWeight(500).
				TextColor(colSecondary).
				SingleLine()
		})
}

func paletteHint(c *ui.Context, key, desc string) {
	ui.Row(c).Gap(5).AlignItems(ui.Center).Children(func() {
		paletteKeycap(c, key)
		ui.Text(c, desc).FontSize(11).TextColor(colDim).SingleLine()
	})
}
