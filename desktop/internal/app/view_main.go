package app

import (
	"fmt"
	"unicode"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
)

// ViewMain builds the 3-island floating macOS window matching design/dokar-desktop.design.json.
func (a *App) ViewMain(c *ui.Context) {
	c.SetTheme(dokarTheme())

	// Command Palette trigger (⌘K) opens whenever no modal sheet is open (closing is handled inside the palette dialog).
	if !a.anyModalSheetOpen() && c.Shortcut(ui.Cmd, ui.KeyK) {
		a.openPalette()
	}

	termActive := a.isTerminalActive(c)
	textFocused := c.FocusTakesText()

	// Global keyboard shortcuts (when no modal sheet is open)
	if !a.anyModalSheetOpen() {
		if !termActive && c.Shortcut(ui.Cmd, ui.KeyN) {
			switch a.page {
			case PageImages:
				a.openPullSheet("")
			case PageVolumes:
				a.openVolumeSheet()
			case PageNetworks:
				a.openNetworkSheet()
			case PageSnapshots:
				a.openSnapshotSheet("")
			default:
				a.openRunSheet("")
			}
		}
		if !termActive && c.Shortcut(ui.Cmd, ui.KeyF) && a.page != PageSettings {
			if a.filterOpen && a.filterQuery == "" {
				a.filterOpen = false
			} else {
				a.filterOpen = true
				a.filterHandle.Focus()
			}
		}
		if c.Shortcut(ui.Cmd, ui.KeyComma) || c.Shortcut(ui.Cmd, ui.Key6) {
			a.showSettingsWindow()
		}
		if c.Shortcut(ui.Cmd, ui.Key1) {
			a.switchPage(PageContainers)
		}
		if c.Shortcut(ui.Cmd, ui.Key2) {
			a.switchPage(PageImages)
		}
		if c.Shortcut(ui.Cmd, ui.Key3) {
			a.switchPage(PageVolumes)
		}
		if c.Shortcut(ui.Cmd, ui.Key4) {
			a.switchPage(PageNetworks)
		}
		if c.Shortcut(ui.Cmd, ui.Key5) {
			a.switchPage(PageSnapshots)
		}
		if !termActive && c.Shortcut(ui.Cmd, ui.KeyR) {
			a.refreshAll()
		}
		if a.page == PageContainers && !a.isContainerMultiSelect() && a.selectedContainer() != nil {
			if c.Shortcut(ui.Cmd|ui.Shift, ui.KeyI) {
				a.setContainerTab(TabInfo)
			}
			if c.Shortcut(ui.Cmd|ui.Shift, ui.KeyL) {
				a.setContainerTab(TabLogs)
			}
			if c.Shortcut(ui.Cmd|ui.Shift, ui.KeyT) {
				a.setContainerTab(TabTerminal)
			}
		}
		if c.Shortcut(ui.Cmd, ui.KeyBackslash) {
			a.sidebarCollapsed = !a.sidebarCollapsed
		}
		if !textFocused && !termActive {
			onContainersList := a.page == PageContainers && (a.isContainerMultiSelect() || a.containerTab != TabTerminal)
			onImagesList := a.page == PageImages
			onVolumesList := a.page == PageVolumes
			onNetworksList := a.page == PageNetworks
			onSnapshotsList := a.page == PageSnapshots

			if c.Shortcut(ui.Cmd, ui.KeyA) {
				switch {
				case onContainersList:
					a.selectAllVisibleContainers()
				case onImagesList:
					a.selectAllVisibleImages()
				case onVolumesList:
					a.selectAllVisibleVolumes()
				case onNetworksList:
					a.selectAllVisibleNetworks()
				case onSnapshotsList:
					a.selectAllVisibleSnapshots()
				}
			}
			if c.Shortcut(0, ui.KeyUp) {
				switch {
				case onContainersList:
					a.stepContainerSelection(-1, false)
				case onImagesList:
					a.stepImageSelection(-1, false)
				case onVolumesList:
					a.stepVolumeSelection(-1, false)
				case onNetworksList:
					a.stepNetworkSelection(-1, false)
				case onSnapshotsList:
					a.stepSnapshotSelection(-1, false)
				}
			}
			if c.Shortcut(0, ui.KeyDown) {
				switch {
				case onContainersList:
					a.stepContainerSelection(1, false)
				case onImagesList:
					a.stepImageSelection(1, false)
				case onVolumesList:
					a.stepVolumeSelection(1, false)
				case onNetworksList:
					a.stepNetworkSelection(1, false)
				case onSnapshotsList:
					a.stepSnapshotSelection(1, false)
				}
			}
			if c.Shortcut(ui.Shift, ui.KeyUp) {
				switch {
				case onContainersList:
					a.stepContainerSelection(-1, true)
				case onImagesList:
					a.stepImageSelection(-1, true)
				case onVolumesList:
					a.stepVolumeSelection(-1, true)
				case onNetworksList:
					a.stepNetworkSelection(-1, true)
				case onSnapshotsList:
					a.stepSnapshotSelection(-1, true)
				}
			}
			if c.Shortcut(ui.Shift, ui.KeyDown) {
				switch {
				case onContainersList:
					a.stepContainerSelection(1, true)
				case onImagesList:
					a.stepImageSelection(1, true)
				case onVolumesList:
					a.stepVolumeSelection(1, true)
				case onNetworksList:
					a.stepNetworkSelection(1, true)
				case onSnapshotsList:
					a.stepSnapshotSelection(1, true)
				}
			}
		}
		// Never swallow Escape while the user is interacting with the embedded Shell terminal.
		if (!termActive || (a.filterOpen && a.filterHandle.Focused(c))) && c.Shortcut(0, ui.KeyEscape) {
			if a.filterOpen && textFocused {
				a.filterOpen = false
				a.filterQuery = ""
			} else if a.page == PageContainers && (a.confirmDeleteContainerID != "" || a.containerBulkDeleteConfirm) {
				a.confirmDeleteContainerID = ""
				a.containerBulkDeleteConfirm = false
			} else if a.page == PageContainers && a.isContainerMultiSelect() {
				a.exitContainerMultiSelect()
			} else if a.page == PageImages && (a.confirmDeleteImageID != "" || a.imageBulkDeleteConfirm) {
				a.confirmDeleteImageID = ""
				a.imageBulkDeleteConfirm = false
				a.imageBulkDeleteForce = false
			} else if a.page == PageImages && a.isImageMultiSelect() {
				a.exitImageMultiSelect()
			} else if a.page == PageVolumes && (a.volumeDeleteConfirm || a.volumePruneConfirm || a.volumeBulkDeleteConfirm) {
				a.volumeDeleteConfirm = false
				a.volumePruneConfirm = false
				a.volumeBulkDeleteConfirm = false
				a.volumeBulkDeleteForce = false
			} else if a.page == PageVolumes && a.isVolumeMultiSelect() {
				a.exitVolumeMultiSelect()
			} else if a.page == PageNetworks && (a.networkDeleteConfirm || a.networkPruneConfirm || a.networkBulkDeleteConfirm) {
				a.networkDeleteConfirm = false
				a.networkPruneConfirm = false
				a.networkBulkDeleteConfirm = false
			} else if a.page == PageNetworks && a.isNetworkMultiSelect() {
				a.exitNetworkMultiSelect()
			} else if a.page == PageSnapshots && (a.snapshotDeleteConfirm || a.snapshotBulkDeleteConfirm) {
				a.snapshotDeleteConfirm = false
				a.snapshotBulkDeleteConfirm = false
			} else if a.page == PageSnapshots && a.isSnapshotMultiSelect() {
				a.exitSnapshotMultiSelect()
			} else if a.filterOpen {
				a.filterOpen = false
				a.filterQuery = ""
			}
		}
	}

	// Outer window canvas (#121215) with 8px padding and 8px gaps between floating islands.
	root := ui.Row(c).
		Fill().
		Background(colWindow).
		Padding(8).
		Gap(8).
		AlignItems(ui.Stretch)

	// Type-to-filter: typing printable characters while no text input/terminal is focused
	// opens the quiet list filter without requiring a permanent noisy search box.
	root.HandleInput(func(ev ui.InputEvent) bool {
		if a.anyModalSheetOpen() || a.page == PageSettings {
			return false
		}
		if a.page == PageContainers && a.containerTab == TabTerminal {
			return false
		}
		if ev.Kind == ui.InputText && ev.Mods&(ui.Cmd|ui.Ctrl|ui.Alt) == 0 && len(ev.Text) > 0 {
			r := []rune(ev.Text)[0]
			if unicode.IsPrint(r) && !unicode.IsSpace(r) {
				a.filterOpen = true
				a.filterQuery += ev.Text
				a.filterHandle.Focus()
				return true
			}
		}
		return false
	})

	root.Children(func() {
		if !a.sidebarCollapsed {
			a.viewSidebarIsland(c)
		}
		switch a.page {
		case PageContainers:
			a.viewContainersListIsland(c)
			a.viewContainerInspectorIsland(c)
		case PageImages:
			a.viewImagesListIsland(c)
			a.viewImageInspectorIsland(c)
		case PageVolumes:
			a.viewVolumesListIsland(c)
			a.viewVolumeInspectorIsland(c)
		case PageNetworks:
			a.viewNetworksListIsland(c)
			a.viewNetworkInspectorIsland(c)
		case PageSnapshots:
			a.viewSnapshotsListIsland(c)
			a.viewSnapshotInspectorIsland(c)
		case PageSettings:
			a.viewSettingsIsland(c)
		}
	})

	// Modal sheets & Command Palette
	a.viewRunSheet(c)
	a.viewPullSheet(c)
	a.viewVolumeSheet(c)
	a.viewNetworkSheet(c)
	a.viewSnapshotSheet(c)
	a.viewCommandPalette(c)

	// Keep background poller state synchronized with any interactive UI transitions.
	a.syncPollState()
}

// isTerminalActive reports whether an embedded Shell PTY currently owns interaction on the Containers view.
func (a *App) isTerminalActive(c *ui.Context) bool {
	if a.page != PageContainers || a.isContainerMultiSelect() || a.containerTab != TabTerminal {
		return false
	}
	if a.termHandle.Focused(c) {
		return true
	}
	return a.term != nil && a.termContainerID == a.selectedContainerID && !a.filterHandle.Focused(c)
}

// viewSidebarIsland renders Island 1 (180px left navigation rail) matching design/dokar-desktop.design.json.
// Covers all real dokar features: Containers, Images, Volumes, Networks, Snapshots, and Settings.
func (a *App) viewSidebarIsland(c *ui.Context) {
	ui.Column(c).
		Width(180).
		Shrink(0).
		FillHeight().
		Background(colPane).
		Border(1, colPaneLine).
		Radius(radiusPane).
		Clip().
		Padding(0, 8, 8, 8).
		Gap(4).
		Children(func() {
			// Window Controls row (48px tall): macOS traffic-light safe area on left, sidebar toggle on right.
			ui.Row(c).
				FillWidth().
				Height(48).
				Padding(0, 4, 0, 8).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				DragWindow().
				Children(func() {
					// Reserve space for native macOS traffic lights (positioned at X=24, Y=26).
					ui.Box(c).Width(60).Height(12)
					if iconButtonSized(c.Key("sidebar-toggle"), iconPanelLeft, iconBtnMd, colMuted, "Toggle Sidebar", false, 0).Clicked() {
						a.sidebarCollapsed = true
					}
				})

			// Quiet Command Palette search affordance (⌘K)
			a.viewSidebarPaletteTrigger(c)

			// Navigation rail with shared gliding hover backdrop (glideSpring) and active indicator (pillSpring).
			navCol := ui.Column(c.Key("sidebar-nav")).FillWidth().Grow(1).Padding(4, 0, 0, 0)
			a.sidebarGlide.column(c, navCol, sidebarRowGlideLook(), func(r *rowGlideSet) {
				ui.Column(c).FillWidth().Gap(4).Children(func() {
					runningCount := len(a.runningContainers())
					badge := ""
					if runningCount > 0 {
						badge = fmt.Sprintf("%d", runningCount)
					}
					a.viewNavItem(c.Key("nav-containers"), r, PageContainers, "Containers", iconBox, iconBoxBold, badge, a.page == PageContainers, func() {
						a.switchPage(PageContainers)
					})
					a.viewNavItem(c.Key("nav-images"), r, PageImages, "Images", iconLayers, iconLayersB, "", a.page == PageImages, func() {
						a.switchPage(PageImages)
					})
					a.viewNavItem(c.Key("nav-volumes"), r, PageVolumes, "Volumes", iconDatabase, iconDatabaseB, "", a.page == PageVolumes, func() {
						a.switchPage(PageVolumes)
					})
					a.viewNavItem(c.Key("nav-networks"), r, PageNetworks, "Networks", iconNetwork, iconNetworkB, "", a.page == PageNetworks, func() {
						a.switchPage(PageNetworks)
					})
					a.viewNavItem(c.Key("nav-snapshots"), r, PageSnapshots, "Snapshots", iconCamera, iconCameraB, "", a.page == PageSnapshots, func() {
						a.switchPage(PageSnapshots)
					})
				})

				ui.Spacer(c)

				// Bottom-pinned Settings row
				a.viewNavItem(c.Key("nav-settings"), r, PageSettings, "Settings", iconSettings, iconSettingsB, "", a.page == PageSettings, func() {
					a.showSettingsWindow()
				})
			})
		})
}

func (a *App) viewSidebarPaletteTrigger(c *ui.Context) {
	btn := ui.ButtonBase(c.Key("sidebar-palette-trigger")).
		FillWidth().
		Height(30).
		Padding(0, 8).
		Gap(8).
		Radius(radiusSm).
		AlignItems(ui.Center).
		Cursor(ui.CursorPointer).
		Label("Command Palette").
		Tooltip("Open Command Palette (⌘K)")

	bg := colGroup
	border := colGroupLine
	icCol := colMuted
	txtCol := colMuted
	if btn.Pressed() {
		bg = colRowActive
		border = colChipHoverLine
		icCol = colText
		txtCol = colText
	} else if btn.Hovered() {
		bg = colRowHover
		border = colChipLine
		icCol = colSecondary
		txtCol = colSecondary
	}
	anim := buttonColorAnim(btn)
	btn.Background(btn.AnimateColor("bg", bg, anim)).
		Border(1, btn.AnimateColor("border", border, anim))
	ic := btn.AnimateColor("ic", icCol, hoverColorAnim)
	txt := btn.AnimateColor("txt", txtCol, hoverColorAnim)
	applyButtonPress(c, btn, pressChip, false)

	btn.Children(func() {
		ui.Icon(c, iconSearch).Size(14, 14).TextColor(ic)
		ui.Text(c, "Search…").Grow(1).FontSize(textSmall).FontWeight(400).TextColor(txt).SingleLine()
		uiKeycap(c, "⌘K")
	})

	if btn.Clicked() {
		a.openPalette()
	}
}

func (a *App) viewNavItem(c *ui.Context, r *rowGlideSet, navKey int, label string, icon, activeIcon *ui.SVG, countBadge string, active bool, onClick func()) {
	row := ui.ButtonBase(c).
		FillWidth().
		Height(32).
		Padding(0, 8).
		Gap(8).
		Radius(radiusSm).
		AlignItems(ui.Center).
		Cursor(ui.CursorPointer).
		Label(label)
	r.track(row)
	if active {
		r.mark(navKey, row)
	}

	ic := icon
	icTarget := colMuted
	txtTarget := colSecondary
	fw := 400
	if active {
		ic = activeIcon
		icTarget = colText
		txtTarget = colText
		fw = 500
	} else if row.Hovered() {
		icTarget = colSecondary
		txtTarget = colText
	}
	icCol := row.AnimateColor("nav-ic", icTarget, hoverColorAnim)
	txtCol := row.AnimateColor("nav-txt", txtTarget, hoverColorAnim)

	row.Children(func() {
		ui.Icon(c, ic).Size(16, 16).TextColor(icCol)
		ui.Text(c, label).Grow(1).FontSize(textBody).FontWeight(fw).TextColor(txtCol).SingleLine()
		if countBadge != "" {
			bcTarget := colMuted
			if active {
				bcTarget = colSecondary
			}
			bc := row.AnimateColor("nav-badge", bcTarget, hoverColorAnim)
			ui.Text(c, countBadge).FontSize(textCaption).FontWeight(400).TextColor(bc).FontFeatures("tnum").SingleLine()
		}
	})
	if r.clicked(row) && onClick != nil {
		onClick()
	}
}

func (a *App) viewListFilterBar(c *ui.Context, placeholder string) {
	ui.Row(c.Key("list-filter-bar")).
		FillWidth().
		Padding(8, 10, 8, 10).
		Gap(6).
		AlignItems(ui.Center).
		BorderWidth(0, 0, 1, 0).
		BorderColor(colHairline).
		Transition(filterBarTransition(c)).
		Children(func() {
			ui.TextInput(c.Key("list-filter"), &a.filterQuery).
				Bind(&a.filterHandle).
				Grow(1).
				Height(30).
				FontSize(textSmall).
				Placeholder(placeholder).
				Label(placeholder)
			if iconButtonSized(c.Key("close-filter"), iconClose, iconBtnSm, colMuted, "Close filter", false, 0).Clicked() {
				a.filterOpen = false
				a.filterQuery = ""
			}
		})
}

func (a *App) viewErrorBanner(c *ui.Context) {
	viewIslandErrorBanner(c.Key("error-banner"), a.errorBanner, func() {
		a.errorBanner = ""
	})
}

// viewIslandErrorBanner renders the universal error slot at the top of any island body
// (empty states, inspectors, pull view, and Settings) using unified danger tokens.
func viewIslandErrorBanner(c *ui.Context, msg string, onDismiss func()) {
	if msg == "" {
		return
	}
	ui.Row(c).
		FillWidth().
		Shrink(0).
		Padding(8, 16).
		Gap(10).
		AlignItems(ui.Center).
		Background(colDangerSurface).
		BorderWidth(0, 0, 1, 0).
		BorderColor(colDangerLine).
		Transition(confirmStripTransition(c)).
		Children(func() {
			ui.Text(c, msg).Grow(1).FontSize(textSmall).TextColor(colDanger).Selectable()
			if onDismiss != nil {
				if ghostButtonSized(c.Key("dismiss"), "Dismiss", colMuted, controlSm, false).Clicked() {
					onDismiss()
				}
			}
		})
}

// buildAppMenu installs the native macOS menu bar for Dokar.app.
func (a *App) buildAppMenu() *mygo.Menu {
	return mygo.NewMenu([]*mygo.MenuItem{
		{
			Label: "Dokar",
			Submenu: []*mygo.MenuItem{
				{Role: mygo.RoleAbout},
				mygo.Separator(),
				{
					Label:       "Settings…",
					Accelerator: "CmdOrCtrl+,",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showSettingsWindow()
					},
				},
				mygo.Separator(),
				{Role: mygo.RoleHide},
				{Role: mygo.RoleHideOthers},
				{Role: mygo.RoleUnhide},
				mygo.Separator(),
				{Role: mygo.RoleQuit},
			},
		},
		{
			Label: "File",
			Submenu: []*mygo.MenuItem{
				{
					Label:       "Command Palette…",
					Accelerator: "CmdOrCtrl+K",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showMainWindow()
						a.togglePalette()
						a.invalidateMain()
					},
				},
				{
					Label:       "New…",
					Accelerator: "CmdOrCtrl+N",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showMainWindow()
						if a.anyModalSheetOpen() {
							return
						}
						switch a.page {
						case PageImages:
							a.openPullSheet("")
						case PageVolumes:
							a.openVolumeSheet()
						case PageNetworks:
							a.openNetworkSheet()
						case PageSnapshots:
							a.openSnapshotSheet("")
						default:
							a.openRunSheet("")
						}
						a.invalidateMain()
					},
				},
				mygo.Separator(),
				{Role: mygo.RoleClose},
			},
		},
		{Role: mygo.RoleEditMenu},
		{
			Label: "View",
			Submenu: []*mygo.MenuItem{
				{
					Label:       "Containers",
					Accelerator: "CmdOrCtrl+1",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showMainWindow()
						if a.anyModalSheetOpen() {
							return
						}
						a.switchPage(PageContainers)
						a.invalidateMain()
					},
				},
				{
					Label:       "Images",
					Accelerator: "CmdOrCtrl+2",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showMainWindow()
						if a.anyModalSheetOpen() {
							return
						}
						a.switchPage(PageImages)
						a.invalidateMain()
					},
				},
				{
					Label:       "Volumes",
					Accelerator: "CmdOrCtrl+3",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showMainWindow()
						if a.anyModalSheetOpen() {
							return
						}
						a.switchPage(PageVolumes)
						a.invalidateMain()
					},
				},
				{
					Label:       "Networks",
					Accelerator: "CmdOrCtrl+4",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showMainWindow()
						if a.anyModalSheetOpen() {
							return
						}
						a.switchPage(PageNetworks)
						a.invalidateMain()
					},
				},
				{
					Label:       "Snapshots",
					Accelerator: "CmdOrCtrl+5",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showMainWindow()
						if a.anyModalSheetOpen() {
							return
						}
						a.switchPage(PageSnapshots)
						a.invalidateMain()
					},
				},
				{
					Label:       "Settings",
					Accelerator: "CmdOrCtrl+6",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showMainWindow()
						if a.anyModalSheetOpen() {
							return
						}
						a.showSettingsWindow()
						a.invalidateMain()
					},
				},
				mygo.Separator(),
				{
					Label:       "Container Info",
					Accelerator: "CmdOrCtrl+Shift+I",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						if a.anyModalSheetOpen() || a.page != PageContainers || a.isContainerMultiSelect() || a.selectedContainer() == nil {
							return
						}
						a.setContainerTab(TabInfo)
						a.invalidateMain()
					},
				},
				{
					Label:       "Container Logs",
					Accelerator: "CmdOrCtrl+Shift+L",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						if a.anyModalSheetOpen() || a.page != PageContainers || a.isContainerMultiSelect() || a.selectedContainer() == nil {
							return
						}
						a.setContainerTab(TabLogs)
						a.invalidateMain()
					},
				},
				{
					Label:       "Container Shell",
					Accelerator: "CmdOrCtrl+Shift+T",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						if a.anyModalSheetOpen() || a.page != PageContainers || a.isContainerMultiSelect() || a.selectedContainer() == nil {
							return
						}
						a.setContainerTab(TabTerminal)
						a.invalidateMain()
					},
				},
				mygo.Separator(),
				{
					Label:       "Refresh",
					Accelerator: "CmdOrCtrl+R",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						if a.anyModalSheetOpen() {
							return
						}
						a.refreshAll()
					},
				},
				mygo.Separator(),
				{
					Label:       "Toggle Sidebar",
					Accelerator: "CmdOrCtrl+\\",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						if a.anyModalSheetOpen() {
							return
						}
						a.sidebarCollapsed = !a.sidebarCollapsed
						a.invalidateMain()
					},
				},
				mygo.Separator(),
				{Role: mygo.RoleToggleFullScreen},
			},
		},
		{Role: mygo.RoleWindowMenu},
	})
}
