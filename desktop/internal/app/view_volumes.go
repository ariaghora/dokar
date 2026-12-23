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
							if iconButtonSized(c.Key("expand-sidebar-vol"), iconPanelLeft, iconBtnMd, colMuted, "Show Sidebar", false, 0).Clicked() {
								a.sidebarCollapsed = false
							}
						}
						ui.Column(c).Gap(0).Children(func() {
							ui.Text(c, "Volumes").FontSize(textBody).FontWeight(600).TextColor(colText).SingleLine()
							inlineTokenRow(c, textCaption, colMuted,
								fmt.Sprintf("%d local", len(a.volumes)),
								dokar.FormatStorageBytes(totalBytes))
						})
					})

					ui.Row(c).Gap(4).AlignItems(ui.Center).Children(func() {
						searchCol := colMuted
						if a.filterOpen {
							searchCol = colText
						}
						if iconButtonSized(c.Key("volumes-search"), iconSearch, iconBtnMd, searchCol, "Filter Volumes (⌘F)", false, 0).Clicked() {
							a.filterOpen = !a.filterOpen
							if a.filterOpen {
								a.filterHandle.Focus()
							} else {
								a.filterQuery = ""
							}
						}
						if iconButtonSized(c.Key("volumes-new"), iconPlus, iconBtnMd, colSecondary, "Create Volume (⌘N)", false, 0).Clicked() {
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
						ui.Text(c, "No matching volumes").FontSize(textBody).TextColor(colMuted)
					} else {
						ui.Text(c, "No named volumes").FontSize(textBody).FontWeight(500).TextColor(colMuted)
						if ghostButtonSized(c.Key("empty-volume-hint"), "+ Create volume…", colDim, controlSm, false).
							Label("Create volume").Clicked() {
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
						inlineTokenRow(c, textCaption, colMuted,
							fmt.Sprintf("%d unused", unusedCount),
							dokar.FormatStorageBytes(unusedBytes))
					} else {
						ui.Textf(c, "%s on disk", dokar.FormatStorageBytes(totalBytes)).
							FontSize(textCaption).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					}
					pruneDisabled := unusedCount == 0 || a.isBusy()
					if ghostButtonSized(c.Key("volumes-footer-prune"), "Prune", colSecondary, controlSm, pruneDisabled).Clicked() {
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
			nameEl := ui.Text(c, vol.Name).FontSize(textBody).FontWeight(fw).TextColor(nameCol).SingleLine()
			if nameEl.Truncated() {
				nameEl.Tooltip(vol.Name)
			}
			if inUse {
				unit := "containers"
				if len(vol.UsedBy) == 1 {
					unit = "container"
				}
				ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, "In Use").FontSize(textCaption).FontWeight(400).TextColor(subCol).SingleLine()
					inlineDivider(c)
					ui.Textf(c, "%d %s", len(vol.UsedBy), unit).FontSize(textCaption).FontWeight(400).TextColor(subCol).FontFeatures("tnum").SingleLine()
				})
			} else {
				ui.Text(c, "Unused").FontSize(textCaption).FontWeight(400).TextColor(subCol).SingleLine()
			}
		})

		ui.Text(c, dokar.FormatStorageBytes(vol.DiskBytes)).
			FontSize(textCaption).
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
				if a.errorBanner != "" {
					a.viewErrorBanner(c)
				}
				ui.Column(c).Grow(1).Center().Gap(8).Padding(32).Children(func() {
					ui.Text(c, "No volume selected").FontSize(textBody).FontWeight(500).TextColor(colMuted)
					ui.Text(c, "Create a persistent local volume with ⌘N or mount one with -v name:/path.").FontSize(textSmall).TextColor(colDim)
					ui.Box(c).Height(6)
					if primaryButton(c, "Create Volume", controlLg, false).Clicked() {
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
				Padding(0, inspectorToolbarPadX).
				Gap(12).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				BorderWidth(0, 0, 1, 0).
				BorderColor(colHairline).
				DragWindow().
				Children(func() {
					ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(0).Children(func() {
						nameEl := ui.Text(c, vol.Name).FontSize(textBody).FontWeight(600).TextColor(colText).SingleLine()
						if nameEl.Truncated() {
							nameEl.Tooltip(vol.Name)
						}
						if vol.InUse() {
							unit := "containers"
							if len(vol.UsedBy) == 1 {
								unit = "container"
							}
							inlineTokenRow(c, textCaption, colMuted,
								"In Use",
								fmt.Sprintf("%d %s", len(vol.UsedBy), unit),
								dokar.FormatStorageBytes(vol.DiskBytes))
						} else {
							inlineTokenRow(c, textCaption, colMuted, "Unused", dokar.FormatStorageBytes(vol.DiskBytes))
						}
					})

					ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
						if a.busyAction != "" {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
								liveSpinner(c.Key("vol-busy-spin"), 12, 1.4, colProgress)
								ui.Text(c, a.busyAction).FontSize(textCaption).TextColor(colMuted).SingleLine()
							})
						}
						if neutralButton(c.Key("vol-toolbar-reveal"), nil, "Reveal in Finder", controlMd, false).Clicked() {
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
					groupCustomRow(c, "Disk Size", true, func() {
						ui.Text(c, dokar.FormatStorageBytes(vol.DiskBytes)).
							FontSize(textBody).FontWeight(400).TextColor(colText).FontFeatures("tnum").SingleLine().Selectable()
					})
					createdStr := "Unknown"
					if vol.CreatedUnix > 0 {
						createdStr = time.Unix(vol.CreatedUnix, 0).Format("Jan 2, 2006 15:04")
					} else if vol.CreatedAt != "" {
						createdStr = vol.CreatedAt
					}
					groupKVRow(c, "Created", createdStr, false, true)
					groupCustomRow(c, "Mountpoint", true, func() {
						ui.Row(c).Grow(1).Shrink(1).MinWidth(0).Gap(8).Justify(ui.End).AlignItems(ui.Center).Children(func() {
							mpEl := ui.Text(c, vol.Mountpoint).Shrink(1).MinWidth(0).Font(monoFont).FontSize(textSmall).TextColor(colText).SingleLine().Selectable()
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
							if iconButtonSized(c.Key("vol-copy-mp-"+vol.Name), ic, iconBtnSm, icCol, tip, false, 0).Clicked() {
								a.copyWithFeedback("vol-mp-"+vol.Name, vol.Mountpoint)
							}
						})
					})
				})

				// 2. Used By Card
				groupSection(c, "Used By", func() {
					if len(vol.UsedBy) == 0 {
						ui.Row(c).FillWidth().MinHeight(44).Padding(8, 16).AlignItems(ui.Center).Children(func() {
							ui.Text(c, "Not mounted by any container.").FontSize(textSmall).TextColor(colDim)
						})
					} else {
						ui.Column(c).FillWidth().Padding(4).Gap(2).Children(func() {
							for _, ref := range vol.UsedBy {
								r := ref
								row := ui.ButtonBase(c.Key("vol-usedby-" + r.Container.ID)).
									FillWidth().
									Height(48).
									Padding(0, 12).
									Gap(12).
									Radius(radiusSm).
									Justify(ui.SpaceBetween).
									AlignItems(ui.Center).
									Cursor(ui.CursorPointer).
									Label("Open container " + r.Container.Name).
									Tooltip("Jump to " + r.Container.Name + " in Containers")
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
								applyButtonPress(c, row, pressChip, false)
								row.Children(func() {
									ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
										cNameEl := ui.Text(c, r.Container.Name).FontSize(textBody).FontWeight(500).TextColor(colText).SingleLine()
										if cNameEl.Truncated() {
											cNameEl.Tooltip(r.Container.Name)
										}
										dst := r.Destination
										if r.ReadOnly {
											dst += " (read-only)"
										}
										dstEl := ui.Text(c, dst).Font(monoFont).FontSize(textCaption).TextColor(colMuted).SingleLine()
										if dstEl.Truncated() {
											dstEl.Tooltip(dst)
										}
									})
									ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
										stateLbl := "Stopped"
										stateCol := colDim
										if r.Container.IsRunning() {
											stateLbl = "Running"
											stateCol = colSecondary
										}
										ui.Text(c, stateLbl).FontSize(textCaption).TextColor(stateCol).SingleLine()
										ui.Icon(c, iconArrowUR).Size(12, 12).TextColor(icCol)
									})
								})
								if row.Clicked() {
									a.jumpToContainer(r.Container.ID)
								}
							}
						})
					}
				})

				// 3. Actions Card
				groupSection(c, "Actions", func() {
					ui.Row(c).FillWidth().Padding(14, 16).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
						if dangerChipButtonSized(c.Key("vol-remove-btn"), iconTrash, "Remove Volume", controlMd, busy).Clicked() {
							a.volumeDeleteConfirm = true
							a.volumePruneConfirm = false
						}
						if unusedCount > 0 {
							if neutralButton(c.Key("vol-prune-btn"), nil, fmt.Sprintf("Prune Unused (%d)", unusedCount), controlMd, busy).Clicked() {
								a.volumePruneConfirm = true
								a.volumeDeleteConfirm = false
							}
						}
					})

					if a.volumeDeleteConfirm {
						warn := fmt.Sprintf("Permanently remove volume '%s' (%s)? Data under _data cannot be recovered.", vol.Name, dokar.FormatStorageBytes(vol.DiskBytes))
						confirmLbl := "Remove Volume"
						if vol.RunningCount > 0 {
							warn = fmt.Sprintf("Volume '%s' is mounted by %d running container(s). Force-removing will delete its backing directory immediately.", vol.Name, vol.RunningCount)
							confirmLbl = "Force Remove"
						}
						confirmStrip(
							c.Key("vol-del-confirm-strip"),
							warn,
							"Cancel",
							confirmLbl,
							busy,
							func() { a.volumeDeleteConfirm = false },
							func() { a.removeVolume(vol.Name, vol.RunningCount > 0) },
						)
					}

					if a.volumePruneConfirm && unusedCount > 0 {
						confirmStrip(
							c.Key("vol-prune-confirm-strip"),
							fmt.Sprintf("Remove all %d unused local volumes? Data in unused volumes will be permanently deleted.", unusedCount),
							"Cancel",
							fmt.Sprintf("Prune %d Unused", unusedCount),
							busy,
							func() { a.volumePruneConfirm = false },
							func() { a.pruneUnusedVolumes() },
						)
					}
				})
			})
		})
}

// viewVolumeSheet renders the Create Volume modal sheet.
func (a *App) viewVolumeSheet(c *ui.Context) {
	ui.DialogBase(c, &a.volumeSheetOpen, func(backdrop, panel ui.Element) {
		applyModalSheetMotion(c, backdrop, panel)
		shadowSheet.apply(panel.
			Width(sheetSmallWidth).
			Padding(0).
			Gap(0).
			Radius(radiusPane).
			Background(colPane).
			Border(1, colPaneLine).
			Clip())

		ui.Row(c).
			FillWidth().
			Height(48).
			Padding(0, 12, 0, 20).
			Justify(ui.SpaceBetween).
			AlignItems(ui.Center).
			BorderWidth(0, 0, 1, 0).
			BorderColor(colHairline).
			Children(func() {
				ui.Text(c, "Create Volume").FontSize(textSheetTitle).FontWeight(600).TextColor(colText)
				if iconButtonSized(c.Key("vol-sheet-close"), iconClose, iconBtnMd, colMuted, "Close", false, 0).Clicked() {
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
					ui.Text(c, preview).Grow(1).Font(monoFont).FontSize(textCaption).TextColor(colMuted).SingleLine()
				})

			sheetErrorBanner(c, a.volumeSheetError)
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
				if neutralButton(c.Key("vol-sheet-cancel"), nil, "Cancel", controlLg, false).Clicked() {
					a.volumeSheetOpen = false
				}
				lbl := "Create"
				if a.volumeSheetSubmitting {
					lbl = "Creating…"
				}
				if primaryButton(c.Key("vol-sheet-submit"), lbl, controlLg, a.volumeSheetSubmitting || trimmed == "").Clicked() {
					a.submitVolumeSheet()
				}
			})
	})
}
