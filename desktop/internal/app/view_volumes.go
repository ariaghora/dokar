package app

import (
	"fmt"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// viewVolumesListIsland renders Island 2 (296px Volumes List) matching the 3-island design system.
func (a *App) viewVolumesListIsland(c *ui.Context) {
	q := strings.TrimSpace(strings.ToLower(a.filterQuery))
	visible := a.visibleVolumes()

	var totalBytes, unusedBytes int64
	unusedCount := 0
	for _, v := range a.volumes {
		totalBytes += v.DiskBytes
		if !v.InUse() {
			unusedCount++
			unusedBytes += v.DiskBytes
		}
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
							if iconButton(c.Key("expand-sidebar-vol"), iconPanelLeft, 16, colIconMuted, "Show Sidebar").Clicked() {
								a.sidebarCollapsed = false
							}
						}
						ui.Column(c).Gap(0).Children(func() {
							ui.Text(c, "Volumes").FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
							inlineTokenRow(c, 11, colMuted,
								fmt.Sprintf("%d local", len(a.volumes)),
								dokar.FormatStorageBytes(totalBytes))
						})
					})

					ui.Row(c).Gap(4).AlignItems(ui.Center).Children(func() {
						searchCol := colMuted
						if a.filterOpen {
							searchCol = colText
						}
						if iconButton(c.Key("volumes-search"), iconSearch, 16, searchCol, "Filter Volumes (⌘F)").Clicked() {
							a.filterOpen = !a.filterOpen
							if a.filterOpen {
								a.filterHandle.Focus()
							} else {
								a.filterQuery = ""
							}
						}
						if iconButton(c.Key("volumes-new"), iconPlus, 16, colSecondary, "Create Volume (⌘N)").Clicked() {
							a.openVolumeSheet()
						}
					})
				})

			if a.filterOpen {
				a.viewListFilterBar(c, "Filter volumes…")
			}

			if len(visible) == 0 {
				ui.Column(c).Grow(1).Center().Padding(24).Gap(6).Children(func() {
					if q != "" {
						ui.Text(c, "No matching volumes").FontSize(13).TextColor(colMuted)
					} else {
						ui.Text(c, "No named volumes").FontSize(13).FontWeight(500).TextColor(colMuted)
						hint := ui.ButtonBase(c).Padding(4, 10).Radius(radiusSm).Cursor(ui.CursorPointer).Label("Create volume")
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
							ui.Text(c, "+ Create volume…").FontSize(12).TextColor(fgCol)
						})
						if hint.Clicked() {
							a.openVolumeSheet()
						}
					}
				})
			} else {
				ui.Scroll(c.Key("volumes-list")).Grow(1).Padding(8, 8, 12, 8).Children(func() {
					listCol := ui.Column(c.Key("volumes-rows")).FillWidth().Gap(4)
					a.volumesGlide.column(c, listCol, listRowGlideLook(), func(r *rowGlideSet) {
						for _, vol := range visible {
							a.viewVolumeRow(c, r, vol)
						}
					})
				})
			}

			if a.isVolumeMultiSelect() {
				viewSelectionFooter(
					c,
					"volumes",
					a.selectedVolumeCount(),
					len(visible),
					a.allVisibleVolumesSelected(),
					a.isBusy(),
					a.selectAllVisibleVolumes,
					a.exitVolumeMultiSelect,
				)
			}

			// 40px Unused Storage Footer
			ui.Row(c).
				FillWidth().
				Height(40).
				Padding(0, 16).
				Gap(8).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				BorderWidth(1, 0, 0, 0).
				BorderColor(colHairline).
				Children(func() {
					if unusedCount > 0 {
						inlineTokenRow(c, 11, colMuted,
							fmt.Sprintf("%d unused", unusedCount),
							dokar.FormatStorageBytes(unusedBytes))
					} else {
						ui.Textf(c, "%s on disk", dokar.FormatStorageBytes(totalBytes)).
							FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					}
					pruneDisabled := unusedCount == 0 || a.isBusy()
					pruneBtn := ui.ButtonBase(c.Key("volumes-footer-prune")).
						Padding(4, 8).
						Radius(6).
						Cursor(ui.CursorPointer).
						Disabled(pruneDisabled).
						Label("Prune")
					pBg := ui.Transparent
					pFg := colSecondary
					if pruneDisabled {
						pFg = colDim
					} else if pruneBtn.Pressed() {
						pBg = colRowActive
						pFg = colText
					} else if pruneBtn.Hovered() {
						pBg = colRowHover
						pFg = colText
					}
					pruneBtn.Background(pruneBtn.AnimateColor("bg", pBg, buttonColorAnim(pruneBtn)))
					tc := pruneBtn.AnimateColor("fg", pFg, hoverColorAnim)
					applyButtonPress(c, pruneBtn, pressSmall, pruneDisabled)
					pruneBtn.Children(func() {
						ui.Text(c, "Prune").FontSize(13).FontWeight(500).TextColor(tc).SingleLine()
					})
					if pruneBtn.Clicked() {
						a.volumePruneConfirm = true
					}
				})
		})
}

func (a *App) viewVolumeRow(c *ui.Context, r *rowGlideSet, vol dokar.VolumeRecord) {
	selected := a.isVolumeSelected(vol.Name)
	inUse := vol.InUse()

	row := ui.Row(c.Key("vol-" + vol.Name)).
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
		r.mark(vol.Name, row)
	}

	nameTarget := colText
	fw := 500
	if selected {
		fw = 600
	} else if !inUse {
		nameTarget = colSecondary
	}
	nameCol := row.AnimateColor("name", nameTarget, hoverColorAnim)

	subTarget := colDim
	if inUse {
		subTarget = colMuted
	}
	subCol := row.AnimateColor("sub", subTarget, hoverColorAnim)

	sizeTarget := colMuted
	if selected {
		sizeTarget = colSecondary
	}
	sizeCol := row.AnimateColor("sz", sizeTarget, hoverColorAnim)

	row.Children(func() {
		ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
			nameEl := ui.Text(c, vol.Name).FontSize(13).FontWeight(fw).TextColor(nameCol).SingleLine()
			if nameEl.Truncated() {
				nameEl.Tooltip(vol.Name)
			}
			if inUse {
				unit := "containers"
				if len(vol.UsedBy) == 1 {
					unit = "container"
				}
				ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, "In Use").FontSize(11).FontWeight(400).TextColor(subCol).SingleLine()
					inlineDivider(c)
					ui.Textf(c, "%d %s", len(vol.UsedBy), unit).FontSize(11).FontWeight(400).TextColor(subCol).FontFeatures("tnum").SingleLine()
				})
			} else {
				ui.Text(c, "Unused").FontSize(11).FontWeight(400).TextColor(subCol).SingleLine()
			}
		})

		ui.Text(c, dokar.FormatStorageBytes(vol.DiskBytes)).
			Font(monoFont).
			FontSize(11).
			FontWeight(400).
			TextColor(sizeCol).
			FontFeatures("tnum").
			SingleLine().
			Shrink(0)
	})

	if r.clicked(row) {
		a.handleVolumeRowClick(vol.Name, row.ClickModifiers())
	}
}

// viewVolumeInspectorIsland renders Island 3 (Volume Detail Inspector).
func (a *App) viewVolumeInspectorIsland(c *ui.Context) {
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
			if a.isVolumeMultiSelect() {
				a.viewVolumesBulkInspector(c)
				return
			}

			vol := a.selectedVolume()
			if vol == nil {
				ui.Column(c).Grow(1).Center().Gap(8).Padding(32).Children(func() {
					ui.Text(c, "No volume selected").FontSize(14).FontWeight(500).TextColor(colMuted)
					ui.Text(c, "Create a persistent local volume with ⌘N or mount one with -v name:/path.").FontSize(12.5).TextColor(colDim)
					ui.Box(c).Height(6)
					if primaryCTA(c, "Create Volume").Clicked() {
						a.openVolumeSheet()
					}
				})
				return
			}

			unusedCount := 0
			for _, v := range a.volumes {
				if !v.InUse() {
					unusedCount++
				}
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
						nameEl := ui.Text(c, vol.Name).FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
						if nameEl.Truncated() {
							nameEl.Tooltip(vol.Name)
						}
						if vol.InUse() {
							unit := "containers"
							if len(vol.UsedBy) == 1 {
								unit = "container"
							}
							inlineTokenRow(c, 11, colMuted,
								"In Use",
								fmt.Sprintf("%d %s", len(vol.UsedBy), unit),
								dokar.FormatStorageBytes(vol.DiskBytes))
						} else {
							inlineTokenRow(c, 11, colMuted, "Unused", dokar.FormatStorageBytes(vol.DiskBytes))
						}
					})

					ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
						if a.busyAction != "" {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
								liveSpinner(c.Key("vol-busy-spin"), 12, 1.4, colMuted)
								ui.Text(c, a.busyAction).FontSize(11.5).TextColor(colMuted).SingleLine()
							})
						}
						if quietButton(c.Key("vol-toolbar-reveal"), "Reveal in Finder").Clicked() {
							a.revealInFinder(vol.Mountpoint)
						}
					})
				})

			if a.errorBanner != "" {
				a.viewErrorBanner(c)
			}

			ui.Scroll(c.Key("vol-detail-"+vol.Name)).Grow(1).Padding(20, 24, 24, 24).Gap(16).Transition(inspectorEnterTransition(c)).Children(func() {
				// 1. Overview Card
				groupSection(c, "Overview", func() {
					groupKVRow(c, "Name", vol.Name, true, false)
					groupKVRow(c, "Driver", vol.Driver, false, true)
					groupKVRow(c, "Disk Size", dokar.FormatStorageBytes(vol.DiskBytes), true, true)
					createdStr := "—"
					if vol.CreatedUnix > 0 {
						createdStr = time.Unix(vol.CreatedUnix, 0).Format("Jan 2, 2006 15:04")
					} else if vol.CreatedAt != "" {
						createdStr = vol.CreatedAt
					}
					groupKVRow(c, "Created", createdStr, false, true)
					groupCustomRow(c, "Mountpoint", true, func() {
						ui.Row(c).Grow(1).Shrink(1).MinWidth(0).Gap(8).Justify(ui.End).AlignItems(ui.Center).Children(func() {
							mpEl := ui.Text(c, vol.Mountpoint).Shrink(1).MinWidth(0).Font(monoFont).FontSize(12).TextColor(colText).SingleLine().Selectable()
							if mpEl.Truncated() {
								mpEl.Tooltip(vol.Mountpoint)
							}
							ic := iconCopy
							icCol := colMuted
							tip := "Copy path"
							if a.isCopied("vol-mp-"+vol.Name) {
								ic = iconCheck
								icCol = colText
								tip = "Copied"
							}
							if iconButton(c.Key("vol-copy-mp-"+vol.Name), ic, 14, icCol, tip).Clicked() {
								a.copyWithFeedback("vol-mp-"+vol.Name, vol.Mountpoint)
							}
							if quietButton(c.Key("vol-reveal-"+vol.Name), "Reveal in Finder").Height(26).Padding(0, 10).Clicked() {
								a.revealInFinder(vol.Mountpoint)
							}
						})
					})
				})

				// 2. Used By Card
				groupSection(c, "Used By", func() {
					if len(vol.UsedBy) == 0 {
						ui.Row(c).FillWidth().MinHeight(44).Padding(8, 16).AlignItems(ui.Center).Children(func() {
							ui.Text(c, "Not mounted by any container.").FontSize(12.5).TextColor(colDim)
						})
					} else {
						for i, ref := range vol.UsedBy {
							r := ref
							row := ui.ButtonBase(c.Key("vol-usedby-" + r.Container.ID)).
								FillWidth().
								MinHeight(46).
								Padding(8, 16).
								Gap(12).
								Justify(ui.SpaceBetween).
								AlignItems(ui.Center).
								Cursor(ui.CursorPointer).
								Label("Open container " + r.Container.Name).
								Tooltip("Jump to " + r.Container.Name + " in Containers")
							if i > 0 {
								row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
							}
							rBg := ui.Transparent
							icTarget := colMuted
							if row.Pressed() {
								rBg = colRowActive
								icTarget = colText
							} else if row.Hovered() {
								rBg = colRowHover
								icTarget = colText
							}
							row.Background(row.AnimateColor("bg", rBg, buttonColorAnim(row)))
							icCol := row.AnimateColor("ic", icTarget, hoverColorAnim)
							row.Children(func() {
								ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
									ui.Text(c, r.Container.Name).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
									dst := r.Destination
									if r.ReadOnly {
										dst += " (read-only)"
									}
									ui.Text(c, dst).Font(monoFont).FontSize(11).TextColor(colMuted).SingleLine()
								})
								ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
									stateLbl := "Stopped"
									stateCol := colDim
									if r.Container.IsRunning() {
										stateLbl = "Running"
										stateCol = colSecondary
									}
									ui.Text(c, stateLbl).FontSize(11).TextColor(stateCol).SingleLine()
									ui.Icon(c, iconArrowUR).Size(12, 12).TextColor(icCol)
								})
							})
							if row.Clicked() {
								a.jumpToContainer(r.Container.ID)
							}
						}
					}
				})

				// 3. Actions Card
				groupSection(c, "Actions", func() {
					ui.Row(c).FillWidth().Padding(14, 16).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
						if dangerChipButton(c.Key("vol-remove-btn"), iconTrash, "Remove Volume").
							Disabled(busy).
							Clicked() {
							a.volumeDeleteConfirm = true
							a.volumePruneConfirm = false
						}
						if unusedCount > 0 {
							if quietButton(c.Key("vol-prune-btn"), fmt.Sprintf("Prune Unused (%d)", unusedCount)).
								Disabled(busy).
								Clicked() {
								a.volumePruneConfirm = true
								a.volumeDeleteConfirm = false
							}
						}
					})

					if a.volumeDeleteConfirm {
						ui.Column(c.Key("vol-del-confirm-strip")).
							FillWidth().
							Padding(12, 16).
							Gap(10).
							Background(ui.Hex("#20181A")).
							BorderWidth(1, 0, 0, 0).
							BorderColor(ui.Hex("#3F282E")).
							Transition(confirmStripTransition(c)).
							Children(func() {
								warn := fmt.Sprintf("Permanently remove volume '%s' (%s)? Data under _data cannot be recovered.", vol.Name, dokar.FormatStorageBytes(vol.DiskBytes))
								if vol.RunningCount > 0 {
									warn = fmt.Sprintf("Volume '%s' is mounted by %d running container(s). Force-removing will delete its backing directory immediately.", vol.Name, vol.RunningCount)
								}
								ui.Text(c, warn).FontSize(12).TextColor(colSecondary)
								ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
									if quietButton(c.Key("vol-del-cancel"), "Cancel").Disabled(busy).Clicked() {
										a.volumeDeleteConfirm = false
									}
									confirmLbl := "Remove Volume"
									if vol.RunningCount > 0 {
										confirmLbl = "Force Remove"
									}
									if primaryCTA(c.Key("vol-del-confirm"), confirmLbl).Height(28).Disabled(busy).Clicked() {
										a.removeVolume(vol.Name, vol.RunningCount > 0)
									}
								})
							})
					}

					if a.volumePruneConfirm && unusedCount > 0 {
						ui.Column(c.Key("vol-prune-confirm-strip")).
							FillWidth().
							Padding(12, 16).
							Gap(10).
							Background(ui.Hex("#20181A")).
							BorderWidth(1, 0, 0, 0).
							BorderColor(ui.Hex("#3F282E")).
							Transition(confirmStripTransition(c)).
							Children(func() {
								ui.Textf(c, "Remove all %d unused local volumes? Data in unused volumes will be permanently deleted.", unusedCount).
									FontSize(12).TextColor(colSecondary)
								ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
									if quietButton(c.Key("vol-prune-cancel"), "Cancel").Disabled(busy).Clicked() {
										a.volumePruneConfirm = false
									}
									if primaryCTA(c.Key("vol-prune-confirm"), fmt.Sprintf("Prune %d Unused", unusedCount)).
										Height(28).Disabled(busy).Clicked() {
										a.pruneUnusedVolumes()
									}
								})
							})
					}
				})
			})
		})
}

// viewVolumeSheet renders the Create Volume modal sheet.
func (a *App) viewVolumeSheet(c *ui.Context) {
	ui.DialogBase(c, &a.volumeSheetOpen, func(backdrop, panel ui.Element) {
		applyModalSheetMotion(c, backdrop, panel)
		panel.
			Width(480).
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
				ui.Text(c, "Create Volume").FontSize(15).FontWeight(600).TextColor(colText)
				if iconButton(c.Key("vol-sheet-close"), iconClose, 16, colMuted, "Close").Clicked() {
					a.volumeSheetOpen = false
				}
			})

		trimmed := strings.TrimSpace(a.volumeSheetName)
		ui.Column(c).FillWidth().Padding(16, 20, 16, 20).Gap(12).Children(func() {
			groupCard(c, func() {
				sheetFieldRow(c, "Name", false, func() {
					in := sheetTextInput(c, "vol-sheet-name", &a.volumeSheetName, "pgdata, app-cache…", true, true).
						Disabled(a.volumeSheetSubmitting)
					if in.Submitted() && !a.volumeSheetSubmitting {
						a.submitVolumeSheet()
					}
				})
				groupKVRow(c, "Driver", "local", true, true)
			})

			preview := "dokar volume create <name>"
			if trimmed != "" {
				preview = "dokar volume create " + dokar.ShellQuote(trimmed)
			}
			ui.Row(c).
				FillWidth().
				Padding(10, 14).
				Radius(radiusMd).
				Background(colTerminal).
				Border(1, colGroupLine).
				Children(func() {
					ui.Text(c, preview).Grow(1).Font(monoFont).FontSize(11).TextColor(colMuted).SingleLine()
				})

			if a.volumeSheetError != "" {
				ui.Text(c, a.volumeSheetError).FontSize(12).TextColor(colDanger)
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
				if quietButton(c.Key("vol-sheet-cancel"), "Cancel").Height(32).Padding(0, 16).Clicked() {
					a.volumeSheetOpen = false
				}
				lbl := "Create"
				if a.volumeSheetSubmitting {
					lbl = "Creating…"
				}
				if primaryCTA(c.Key("vol-sheet-submit"), lbl).Disabled(a.volumeSheetSubmitting || trimmed == "").Clicked() {
					a.submitVolumeSheet()
				}
			})
	})
}
