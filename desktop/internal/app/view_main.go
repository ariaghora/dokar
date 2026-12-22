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

	// Global keyboard shortcuts (when Run modal sheet is closed)
	if !a.runSheetOpen && !a.pullSheetOpen {
		if c.Shortcut(ui.Cmd, ui.KeyN) {
			if a.page == PageImages {
				a.openPullSheet("")
			} else {
				a.openRunSheet("")
			}
		}
		if c.Shortcut(ui.Cmd, ui.KeyF) && a.page != PageSettings {
			if a.filterOpen && a.filterQuery == "" {
				a.filterOpen = false
			} else {
				a.filterOpen = true
				a.filterHandle.Focus()
			}
		}
		if c.Shortcut(ui.Cmd, ui.KeyComma) {
			a.showSettingsWindow()
		}
		if c.Shortcut(ui.Cmd, ui.Key1) {
			a.page = PageContainers
		}
		if c.Shortcut(ui.Cmd, ui.Key2) {
			a.page = PageImages
		}
		if c.Shortcut(ui.Cmd, ui.KeyBackslash) {
			a.sidebarCollapsed = !a.sidebarCollapsed
		}
		if !c.FocusTakesText() {
			onContainersList := a.page == PageContainers && (a.isContainerMultiSelect() || a.containerTab != TabTerminal)
			onImagesList := a.page == PageImages

			if c.Shortcut(ui.Cmd, ui.KeyA) {
				if onContainersList {
					a.selectAllVisibleContainers()
				} else if onImagesList {
					a.selectAllVisibleImages()
				}
			}
			if c.Shortcut(0, ui.KeyUp) {
				if onContainersList {
					a.stepContainerSelection(-1, false)
				} else if onImagesList {
					a.stepImageSelection(-1, false)
				}
			}
			if c.Shortcut(0, ui.KeyDown) {
				if onContainersList {
					a.stepContainerSelection(1, false)
				} else if onImagesList {
					a.stepImageSelection(1, false)
				}
			}
			if c.Shortcut(ui.Shift, ui.KeyUp) {
				if onContainersList {
					a.stepContainerSelection(-1, true)
				} else if onImagesList {
					a.stepImageSelection(-1, true)
				}
			}
			if c.Shortcut(ui.Shift, ui.KeyDown) {
				if onContainersList {
					a.stepContainerSelection(1, true)
				} else if onImagesList {
					a.stepImageSelection(1, true)
				}
			}
		}
		if c.Shortcut(0, ui.KeyEscape) {
			if a.filterOpen && c.FocusTakesText() {
				a.filterOpen = false
				a.filterQuery = ""
			} else if a.page == PageContainers && a.containerBulkDeleteConfirm {
				a.containerBulkDeleteConfirm = false
			} else if a.page == PageContainers && a.isContainerMultiSelect() {
				a.exitContainerMultiSelect()
			} else if a.page == PageImages && a.imageBulkDeleteConfirm {
				a.imageBulkDeleteConfirm = false
				a.imageBulkDeleteForce = false
			} else if a.page == PageImages && a.isImageMultiSelect() {
				a.exitImageMultiSelect()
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
		if a.runSheetOpen || a.pullSheetOpen || a.page == PageSettings {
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
		case PageSettings:
			a.viewSettingsIsland(c)
		}
	})

	// Modal sheets (04/07 Run Container, 06 Pull Image)
	a.viewRunSheet(c)
	a.viewPullSheet(c)
}

// viewSidebarIsland renders Island 1 (180px left navigation rail) matching design/dokar-desktop.design.json.
// Trimmed strictly to real dokar features: Containers, Images, and Settings.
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
					if iconButton(c.Key("sidebar-toggle"), iconPanelLeft, 16, colIconMuted, "Toggle Sidebar").Clicked() {
						a.sidebarCollapsed = true
					}
				})

			// Primary navigation items
			ui.Column(c).FillWidth().Padding(4, 0, 0, 0).Gap(4).Children(func() {
				runningCount := len(a.runningContainers())
				badge := ""
				if runningCount > 0 {
					badge = fmt.Sprintf("%d", runningCount)
				}
				a.viewNavItem(c.Key("nav-containers"), "Containers", iconBox, iconBoxBold, badge, a.page == PageContainers, func() {
					a.page = PageContainers
					a.filterQuery = ""
					a.filterOpen = false
				})
				a.viewNavItem(c.Key("nav-images"), "Images", iconLayers, iconLayersB, "", a.page == PageImages, func() {
					a.page = PageImages
					a.filterQuery = ""
					a.filterOpen = false
				})
			})

			ui.Spacer(c)

			// Bottom-pinned Settings row
			a.viewNavItem(c.Key("nav-settings"), "Settings", iconSettings, iconSettingsB, "", a.page == PageSettings, func() {
				a.showSettingsWindow()
			})
		})
}

func (a *App) viewNavItem(c *ui.Context, label string, icon, activeIcon *ui.SVG, countBadge string, active bool, onClick func()) {
	row := ui.ButtonBase(c).
		FillWidth().
		Height(32).
		Padding(0, 8).
		Gap(8).
		Radius(radiusSm).
		AlignItems(ui.Center).
		Cursor(ui.CursorPointer).
		Label(label)
	if active {
		row.Background(colRowActive)
	} else if row.Hovered() {
		row.Background(colRowHover)
	}
	row.Children(func() {
		ic := icon
		icCol := colIconMuted
		txtCol := colSecondary
		fw := 400
		if active {
			ic = activeIcon
			icCol = colText
			txtCol = colText
			fw = 500
		} else if row.Hovered() {
			icCol = colSecondary
			txtCol = colText
		}
		ui.Icon(c, ic).Size(16, 16).TextColor(icCol)
		ui.Text(c, label).Grow(1).FontSize(13).FontWeight(fw).TextColor(txtCol).SingleLine()
		if countBadge != "" {
			bc := colMuted
			if active {
				bc = colSecondary
			}
			ui.Text(c, countBadge).FontSize(11).FontWeight(400).TextColor(bc).FontFeatures("tnum").SingleLine()
		}
	})
	if row.Clicked() && onClick != nil {
		onClick()
	}
}

func (a *App) viewListFilterBar(c *ui.Context, placeholder string) {
	ui.Row(c).
		FillWidth().
		Padding(8, 10, 8, 10).
		Gap(6).
		AlignItems(ui.Center).
		BorderWidth(0, 0, 1, 0).
		BorderColor(colHairline).
		Children(func() {
			ui.TextInput(c.Key("list-filter"), &a.filterQuery).
				Bind(&a.filterHandle).
				Grow(1).
				Height(30).
				FontSize(12).
				Placeholder(placeholder).
				Label(placeholder)
			if iconButton(c.Key("close-filter"), iconClose, 14, colMuted, "Close filter").Clicked() {
				a.filterOpen = false
				a.filterQuery = ""
			}
		})
}

func (a *App) viewErrorBanner(c *ui.Context) {
	ui.Row(c).
		FillWidth().
		Padding(8, 16).
		Gap(10).
		AlignItems(ui.Center).
		Background(ui.Hex("#25171A")).
		BorderWidth(0, 0, 1, 0).
		BorderColor(ui.Hex("#47262E")).
		Children(func() {
			ui.Text(c, a.errorBanner).Grow(1).FontSize(12).TextColor(colDanger).Selectable()
			if ghostButton(c, "Dismiss", colMuted).Height(22).Clicked() {
				a.errorBanner = ""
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
					Label:       "New Container…",
					Accelerator: "CmdOrCtrl+N",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showMainWindow()
						a.openRunSheet("")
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
						a.page = PageContainers
						a.invalidateMain()
					},
				},
				{
					Label:       "Images",
					Accelerator: "CmdOrCtrl+2",
					Click: func(*mygo.MenuItem, *mygo.Window) {
						a.showMainWindow()
						a.page = PageImages
						a.invalidateMain()
					},
				},
				mygo.Separator(),
				{
					Label:       "Toggle Sidebar",
					Accelerator: "CmdOrCtrl+\\",
					Click: func(*mygo.MenuItem, *mygo.Window) {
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
