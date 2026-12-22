package app

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// viewSnapshotsListIsland renders Island 2 (296px Snapshots List) matching the 3-island design system.
func (a *App) viewSnapshotsListIsland(c *ui.Context) {
	q := strings.TrimSpace(strings.ToLower(a.filterQuery))
	visible := a.visibleSnapshots()

	var totalBytes int64
	for _, s := range a.snapshots {
		totalBytes += s.DiskBytes
	}

	ui.Column(c).
		Width(296).
		Shrink(0).
		FillHeight().
		Background(colPaneAlt).
		Border(1, colPaneLine).
		Radius(radiusPane).
		Clip().
		Children(func() {
			leftPad := float32(16)
			if a.sidebarCollapsed {
				leftPad = 12
			}
			ui.Row(c).
				FillWidth().
				Height(48).
				Padding(0, 12, 0, leftPad).
				Gap(8).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				BorderWidth(0, 0, 1, 0).
				BorderColor(colHairline).
				DragWindow().
				Children(func() {
					ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
						if a.sidebarCollapsed {
							ui.Box(c).Width(64).Height(12)
							if iconButton(c.Key("expand-sidebar-snap"), iconPanelLeft, 16, colIconMuted, "Show Sidebar").Clicked() {
								a.sidebarCollapsed = false
							}
						}
						ui.Column(c).Gap(0).Children(func() {
							ui.Text(c, "Snapshots").FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
							inlineTokenRow(c, 11, colMuted,
								fmt.Sprintf("%d saved", len(a.snapshots)),
								dokar.FormatStorageBytes(totalBytes))
						})
					})

					ui.Row(c).Gap(4).AlignItems(ui.Center).Children(func() {
						searchCol := colMuted
						if a.filterOpen {
							searchCol = colText
						}
						if iconButton(c.Key("snapshots-search"), iconSearch, 16, searchCol, "Filter Snapshots (⌘F)").Clicked() {
							a.filterOpen = !a.filterOpen
							if a.filterOpen {
								a.filterHandle.Focus()
							} else {
								a.filterQuery = ""
							}
						}
						if iconButton(c.Key("snapshots-new"), iconPlus, 16, colSecondary, "Create Snapshot (⌘N)").Clicked() {
							a.openSnapshotSheet("")
						}
					})
				})

			if a.filterOpen {
				a.viewListFilterBar(c, "Filter snapshots…")
			}

			if len(visible) == 0 {
				ui.Column(c).Grow(1).Center().Padding(24).Gap(6).Children(func() {
					if q != "" {
						ui.Text(c, "No matching snapshots").FontSize(13).TextColor(colMuted)
					} else {
						ui.Text(c, "No VM snapshots").FontSize(13).FontWeight(500).TextColor(colMuted)
						hint := ui.ButtonBase(c).Padding(4, 10).Radius(radiusSm).Cursor(ui.CursorPointer).Label("Create snapshot")
						hintBg := ui.Transparent
						hintFg := colDim
						if hint.Hovered() {
							hintBg = colRowHover
							hintFg = colSecondary
						}
						if hint.Pressed() {
							hintBg = colRowActive
							hintFg = colText
						}
						hint.Background(hint.AnimateColor("bg", hintBg, buttonColorAnim(hint)))
						fgCol := hint.AnimateColor("fg", hintFg, hoverColorAnim)
						applyButtonPress(c, hint, pressChip, false)
						hint.Children(func() {
							ui.Text(c, "+ Create snapshot…").FontSize(12).TextColor(fgCol)
						})
						if hint.Clicked() {
							a.openSnapshotSheet("")
						}
					}
				})
			} else {
				ui.Scroll(c.Key("snapshots-list")).Grow(1).Padding(8, 8, 12, 8).Children(func() {
					listCol := ui.Column(c.Key("snapshots-rows")).FillWidth().Gap(4)
					a.snapshotsGlide.column(c, listCol, listRowGlideLook(), func(r *rowGlideSet) {
						for _, snap := range visible {
							a.viewSnapshotRow(c, r, snap)
						}
					})
				})
			}

			if a.isSnapshotMultiSelect() {
				viewSelectionFooter(
					c,
					"snapshots",
					a.selectedSnapshotCount(),
					len(visible),
					a.allVisibleSnapshotsSelected(),
					a.isBusy(),
					a.selectAllVisibleSnapshots,
					a.exitSnapshotMultiSelect,
				)
			}
		})
}

func (a *App) viewSnapshotRow(c *ui.Context, r *rowGlideSet, snap dokar.SnapshotRecord) {
	selected := a.isSnapshotSelected(snap.Info.Name)

	row := ui.Row(c.Key("snap-" + snap.Info.Name)).
		FillWidth().
		Height(48).
		Padding(0, 12).
		Gap(8).
		Justify(ui.SpaceBetween).
		AlignItems(ui.Center).
		Radius(radiusSm).
		Cursor(ui.CursorPointer)
	r.track(row)
	if selected {
		r.mark(snap.Info.Name, row)
	}

	sizeTarget := colMuted
	if selected {
		sizeTarget = colSecondary
	}
	sizeCol := row.AnimateColor("sz", sizeTarget, hoverColorAnim)

	row.Children(func() {
		ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
			fw := 500
			if selected {
				fw = 600
			}
			nameEl := ui.Text(c, snap.Info.Name).FontSize(13).FontWeight(fw).TextColor(colText).SingleLine()
			if nameEl.Truncated() {
				nameEl.Tooltip(snap.Info.Name)
			}
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
				ui.Text(c, snap.EffectiveSource()).Shrink(1).MinWidth(0).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
				inlineDivider(c)
				ui.Text(c, dokar.FormatMemLimitMiB(snap.EffectiveMemMiB())).FontSize(11).FontWeight(400).TextColor(colDim).FontFeatures("tnum").SingleLine().Shrink(0)
				inlineDivider(c)
				ui.Textf(c, "%d vCPU", snap.EffectiveVCPUs()).FontSize(11).FontWeight(400).TextColor(colDim).FontFeatures("tnum").SingleLine().Shrink(0)
			})
		})

		ui.Text(c, dokar.FormatStorageBytes(snap.DiskBytes)).
			Font(monoFont).
			FontSize(11).
			FontWeight(400).
			TextColor(sizeCol).
			FontFeatures("tnum").
			SingleLine().
			Shrink(0)
	})

	if r.clicked(row) {
		a.handleSnapshotRowClick(snap.Info.Name, row.ClickModifiers())
	}
}

// viewSnapshotInspectorIsland renders Island 3 (Snapshot Detail Inspector).
func (a *App) viewSnapshotInspectorIsland(c *ui.Context) {
	ui.Column(c).
		Grow(1).
		Shrink(1).
		MinWidth(0).
		FillHeight().
		Background(colPane).
		Border(1, colPaneLine).
		Radius(radiusPane).
		Clip().
		Children(func() {
			if a.isSnapshotMultiSelect() {
				a.viewSnapshotsBulkInspector(c)
				return
			}

			snap := a.selectedSnapshot()
			if snap == nil {
				ui.Column(c).Grow(1).Center().Gap(8).Padding(32).Children(func() {
					ui.Text(c, "No snapshot selected").FontSize(14).FontWeight(500).TextColor(colMuted)
					ui.Text(c, "Capture a running container or warm image snapshot with ⌘N.").FontSize(12.5).TextColor(colDim)
					ui.Box(c).Height(6)
					if primaryCTA(c, "Create Snapshot").Clicked() {
						a.openSnapshotSheet("")
					}
				})
				return
			}

			busy := a.isBusy()

			// 48px Toolbar
			ui.Row(c).
				FillWidth().
				Height(48).
				Padding(0, 16).
				Gap(12).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				BorderWidth(0, 0, 1, 0).
				BorderColor(colHairline).
				DragWindow().
				Children(func() {
					ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(0).Children(func() {
						ui.Text(c, snap.Info.Name).FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
						inlineTokenRow(c, 11, colMuted,
							snap.EffectiveSource(),
							dokar.FormatStorageBytes(snap.DiskBytes)+" on disk")
					})

					ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
						if a.busyAction != "" {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
								liveSpinner(c.Key("snap-busy-spin"), 12, 1.4, colMuted)
								ui.Text(c, a.busyAction).FontSize(11.5).TextColor(colMuted).SingleLine()
							})
						}
						if iconChipButton(c.Key("snap-toolbar-launch"), iconPlay, "Launch").Disabled(busy).Clicked() {
							a.openRunFromSnapshotSheet(*snap)
						}
					})
				})

			if a.errorBanner != "" {
				a.viewErrorBanner(c)
			}

			ui.Scroll(c.Key("snap-detail-"+snap.Info.Name)).Grow(1).Padding(20, 24, 24, 24).Gap(16).Transition(inspectorEnterTransition(c)).Children(func() {
				// 1. Overview Card
				groupSection(c, "Overview", func() {
					groupKVRow(c, "Name", snap.Info.Name, true, false)
					sourceLabel := snap.EffectiveSource()
					if snap.Info.SourceKind == "container" {
						sourceLabel += " (container)"
					} else if snap.Info.SourceKind == "image" {
						sourceLabel += " (image)"
					}
					groupKVRow(c, "Source", sourceLabel, false, true)
					if snap.Info.Image != "" && snap.Info.Image != snap.Info.Source {
						groupKVRow(c, "Image", snap.Info.Image, true, true)
					}
					groupCustomRow(c, "Resources", true, func() {
						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							ui.Textf(c, "%d vCPU", snap.EffectiveVCPUs()).FontSize(13).FontWeight(400).TextColor(colText).FontFeatures("tnum").SingleLine()
							inlineDivider(c)
							ui.Text(c, dokar.FormatMemLimitMiB(snap.EffectiveMemMiB())).FontSize(13).FontWeight(400).TextColor(colText).FontFeatures("tnum").SingleLine()
						})
					})
					groupKVRow(c, "Disk Size", dokar.FormatStorageBytes(snap.DiskBytes), true, true)
					createdStr := "—"
					if snap.Info.CreatedUnix > 0 {
						createdStr = time.Unix(snap.Info.CreatedUnix, 0).Format("Jan 2, 2006 15:04")
					}
					groupKVRow(c, "Created", createdStr, false, true)
					groupCustomRow(c, "Path", true, func() {
						ui.Row(c).Grow(1).Shrink(1).MinWidth(0).Gap(8).Justify(ui.End).AlignItems(ui.Center).Children(func() {
							pathEl := ui.Text(c, snap.Path).Shrink(1).MinWidth(0).Font(monoFont).FontSize(12).TextColor(colText).SingleLine().Selectable()
							if pathEl.Truncated() {
								pathEl.Tooltip(snap.Path)
							}
							ic := iconCopy
							icCol := colMuted
							tip := "Copy path"
							if a.isCopied("snap-path-"+snap.Info.Name) {
								ic = iconCheck
								icCol = colText
								tip = "Copied"
							}
							if iconButton(c.Key("snap-copy-path-"+snap.Info.Name), ic, 14, icCol, tip).Clicked() {
								a.copyWithFeedback("snap-path-"+snap.Info.Name, snap.Path)
							}
							if quietButton(c.Key("snap-reveal-"+snap.Info.Name), "Reveal in Finder").Height(26).Padding(0, 10).Clicked() {
								a.revealInFinder(snap.Path)
							}
						})
					})
				})

				// 2. Actions Card
				groupSection(c, "Actions", func() {
					ui.Row(c).FillWidth().Padding(14, 16).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
						if primaryCTA(c.Key("snap-launch-cta"), "Launch from Snapshot").Height(28).Padding(0, 14).Disabled(busy).Clicked() {
							a.openRunFromSnapshotSheet(*snap)
						}
						if dangerChipButton(c.Key("snap-delete-btn"), iconTrash, "Delete Snapshot").Disabled(busy).Clicked() {
							a.snapshotDeleteConfirm = true
						}
					})

					if a.snapshotDeleteConfirm {
						ui.Column(c.Key("snap-del-confirm-strip")).
							FillWidth().
							Padding(12, 16).
							Gap(10).
							Background(ui.Hex("#20181A")).
							BorderWidth(1, 0, 0, 0).
							BorderColor(ui.Hex("#3F282E")).
							Transition(confirmStripTransition(c)).
							Children(func() {
								ui.Textf(c, "Permanently delete snapshot '%s' (%s)? Saved memory and rootfs files will be removed.", snap.Info.Name, dokar.FormatStorageBytes(snap.DiskBytes)).
									FontSize(12).TextColor(colSecondary)
								ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
									if quietButton(c.Key("snap-del-cancel"), "Cancel").Disabled(busy).Clicked() {
										a.snapshotDeleteConfirm = false
									}
									if primaryCTA(c.Key("snap-del-confirm"), "Delete Snapshot").Height(28).Disabled(busy).Clicked() {
										a.removeSnapshot(snap.Info.Name)
									}
								})
							})
					}
				})
			})
		})
}

// viewSnapshotSheet renders the Create Snapshot modal sheet.
func (a *App) viewSnapshotSheet(c *ui.Context) {
	ui.DialogBase(c, &a.snapshotSheetOpen, func(backdrop, panel ui.Element) {
		applyModalSheetMotion(c, backdrop, panel)
		panel.
			Width(520).
			Padding(0).
			Gap(0).
			Radius(radiusPane).
			Background(colPane).
			Border(1, colPaneLine).
			Clip().
			Shadow(0, 20, 56, 0, ui.RGBA(0, 0, 0, 0.58))

		ui.Row(c).
			FillWidth().
			Height(48).
			Padding(0, 12, 0, 20).
			Justify(ui.SpaceBetween).
			AlignItems(ui.Center).
			BorderWidth(0, 0, 1, 0).
			BorderColor(colHairline).
			Children(func() {
				ui.Text(c, "Create Snapshot").FontSize(15).FontWeight(600).TextColor(colText)
				if iconButton(c.Key("snap-sheet-close"), iconClose, 16, colMuted, "Close").Clicked() {
					a.snapshotSheetOpen = false
				}
			})

		running := a.runningContainers()
		trimmedTarget := strings.TrimSpace(a.snapshotSheetTarget)
		trimmedName := strings.TrimSpace(a.snapshotSheetName)

		ui.Column(c).FillWidth().Padding(16, 20, 16, 20).Gap(12).Children(func() {
			groupCard(c, func() {
				sheetFieldRow(c, "Source", false, func() {
					in := sheetTextInput(c, "snap-sheet-target", &a.snapshotSheetTarget, "Running container or image (e.g. alpine)", true, len(running) == 0).
						Disabled(a.snapshotSheetSubmitting)
					if in.Submitted() && !a.snapshotSheetSubmitting {
						a.submitSnapshotSheet()
					}
				})

				if len(running) > 0 {
					ui.Row(c).
						FillWidth().
						Padding(0, 16, 10, 124).
						Gap(6).
						Wrap().
						Children(func() {
							for _, rec := range running {
								r := rec
								active := trimmedTarget == r.Name || trimmedTarget == r.ID
								chip := ui.ButtonBase(c.Key("snap-pick-" + r.ID)).
									Height(24).
									Padding(0, 8).
									Radius(6).
									Cursor(ui.CursorPointer).
									Label("Select " + r.Name)
								cBg := colPane
								cBorder := colChipLine
								cFg := colMuted
								if active {
									cBg = colRowActive
									cBorder = colFocusRing
									cFg = colText
								} else if chip.Pressed() {
									cBg = colRowActive
									cBorder = colFocusRing
									cFg = colText
								} else if chip.Hovered() {
									cBg = colRowHover
									cBorder = colFocusRing
									cFg = colText
								}
								chip.Background(chip.AnimateColor("bg", cBg, buttonColorAnim(chip))).
									Border(1, chip.AnimateColor("border", cBorder, hoverColorAnim))
								tc := chip.AnimateColor("fg", cFg, hoverColorAnim)
								applyButtonPress(c, chip, pressSmall, false)
								chip.Children(func() {
									ui.Text(c, r.Name).Font(monoFont).FontSize(11).TextColor(tc).SingleLine()
								})
								if chip.Clicked() {
									a.snapshotSheetTarget = r.Name
								}
							}
						})
				} else {
					ui.Row(c).FillWidth().Padding(0, 16, 10, 124).Children(func() {
						ui.Text(c, "No running containers. Start one to capture live state, or enter an OCI image (e.g. alpine).").
							FontSize(11.5).TextColor(colDim)
					})
				}

				sheetFieldRow(c, "Name", true, func() {
					in := sheetTextInput(c, "snap-sheet-name", &a.snapshotSheetName, "warm-alpine, pre-migrate…", true, len(running) > 0).
						Disabled(a.snapshotSheetSubmitting)
					if in.Submitted() && !a.snapshotSheetSubmitting {
						a.submitSnapshotSheet()
					}
				})
			})

			tPrev := trimmedTarget
			if tPrev == "" {
				tPrev = "<container_or_image>"
			}
			nPrev := trimmedName
			if nPrev == "" {
				nPrev = "<name>"
			}
			preview := fmt.Sprintf("dokar snapshot create %s %s", dokar.ShellQuote(tPrev), dokar.ShellQuote(nPrev))
			ui.Row(c).
				FillWidth().
				Padding(10, 14).
				Radius(radiusMd).
				Background(colTerminal).
				Border(1, colGroupLine).
				Children(func() {
					ui.Text(c, preview).Grow(1).Font(monoFont).FontSize(11).TextColor(colMuted).SingleLine()
				})

			if a.snapshotSheetError != "" {
				ui.Text(c, a.snapshotSheetError).FontSize(12).TextColor(colDanger)
			}
		})

		ui.Row(c).
			FillWidth().
			Height(56).
			Padding(0, 20).
			Gap(8).
			Justify(ui.End).
			AlignItems(ui.Center).
			BorderWidth(1, 0, 0, 0).
			BorderColor(colHairline).
			Children(func() {
				if quietButton(c.Key("snap-sheet-cancel"), "Cancel").Height(32).Padding(0, 16).Clicked() {
					a.snapshotSheetOpen = false
				}
				lbl := "Create"
				if a.snapshotSheetSubmitting {
					lbl = "Capturing…"
				}
				if primaryCTA(c.Key("snap-sheet-submit"), lbl).Disabled(a.snapshotSheetSubmitting || trimmedTarget == "" || trimmedName == "").Clicked() {
					a.submitSnapshotSheet()
				}
			})
	})
}
