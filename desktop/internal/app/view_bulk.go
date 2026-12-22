package app

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// viewSelectionFooter renders the compact selection strip at the bottom of the middle list island.
func viewSelectionFooter(c *ui.Context, keyPrefix string, selectedCount, visibleCount int, allVisibleSelected, busy bool, onSelectAll, onClear func()) {
	ui.Row(c.Key(keyPrefix + "-sel-footer")).
		FillWidth().
		Height(40).
		Padding(0, 12).
		Gap(8).
		Justify(ui.SpaceBetween).
		AlignItems(ui.Center).
		BorderWidth(1, 0, 0, 0).
		BorderColor(colHairline).
		Background(colPaneAlt).
		Transition(selectionFooterTransition(c)).
		Children(func() {
			ui.Textf(c, "%d selected", selectedCount).
				FontSize(11).
				FontWeight(500).
				TextColor(colSecondary).
				FontFeatures("tnum").
				SingleLine()

			ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
				allSelected := visibleCount > 0 && allVisibleSelected
				selAllBtn := ui.ButtonBase(c.Key(keyPrefix + "-select-all")).
					Padding(4, 7).
					Radius(6).
					Cursor(ui.CursorPointer).
					Disabled(visibleCount == 0 || allSelected || busy).
					Label("Select All").
					Tooltip("Select all visible items (⌘A)")
				selBg := ui.Transparent
				selFg := colSecondary
				if allSelected || visibleCount == 0 {
					selFg = colDim
				} else if selAllBtn.Pressed() {
					selBg = colRowActive
					selFg = colText
				} else if selAllBtn.Hovered() {
					selBg = colRowHover
					selFg = colText
				}
				selAllBtn.Background(selAllBtn.AnimateColor("bg", selBg, buttonColorAnim(selAllBtn)))
				selCol := selAllBtn.AnimateColor("fg", selFg, hoverColorAnim)
				applyButtonPress(c, selAllBtn, pressSmall, visibleCount == 0 || allSelected || busy)
				selAllBtn.Children(func() {
					ui.Text(c, "Select All").FontSize(12).FontWeight(500).TextColor(selCol).SingleLine()
				})
				if selAllBtn.Clicked() && onSelectAll != nil {
					onSelectAll()
				}

				clearBtn := ui.ButtonBase(c.Key(keyPrefix + "-clear-sel")).
					Padding(4, 7).
					Radius(6).
					Cursor(ui.CursorPointer).
					Disabled(busy).
					Label("Clear").
					Tooltip("Exit selection (Esc)")
				clrBg := ui.Transparent
				clrFg := colMuted
				if clearBtn.Pressed() {
					clrBg = colRowActive
					clrFg = colText
				} else if clearBtn.Hovered() {
					clrBg = colRowHover
					clrFg = colText
				}
				clearBtn.Background(clearBtn.AnimateColor("bg", clrBg, buttonColorAnim(clearBtn)))
				clrCol := clearBtn.AnimateColor("fg", clrFg, hoverColorAnim)
				applyButtonPress(c, clearBtn, pressSmall, busy)
				clearBtn.Children(func() {
					ui.Text(c, "Clear").FontSize(12).FontWeight(500).TextColor(clrCol).SingleLine()
				})
				if clearBtn.Clicked() && onClear != nil {
					onClear()
				}
			})
		})
}

func viewBulkProgressCard(c *ui.Context, op *bulkOp) {
	if op == nil {
		return
	}
	groupCard(c.Key("bulk-progress"), func() {
		ui.Column(c).FillWidth().Padding(14, 16).Gap(8).Children(func() {
			ui.Row(c).FillWidth().Gap(8).Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
					liveSpinner(c.Key("bulk-spin"), 13, 1.5, colSecondary)
					ui.Text(c, op.statusLine()).FontSize(13).FontWeight(500).TextColor(colText).FontFeatures("tnum").SingleLine()
				})
				ui.Textf(c, "%d / %d", op.completed, op.total).FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
			})
			progressBar(c, 4, op.progressPct(), false, colAccent, 0)
			if op.current != "" {
				ui.Text(c, op.current).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
			}
		})
	})
}

// viewContainersBulkInspector renders the right-island Bulk Selection inspector when >= 2 containers are selected.
func (a *App) viewContainersBulkInspector(c *ui.Context) {
	selected := a.selectedContainersInOrder()
	runningCount, stoppedCount := 0, 0
	for _, rec := range selected {
		if rec.IsRunning() {
			runningCount++
		} else {
			stoppedCount++
		}
	}

	var breakdown string
	switch {
	case runningCount > 0 && stoppedCount > 0:
		breakdown = fmt.Sprintf("%d running · %d stopped", runningCount, stoppedCount)
	case runningCount > 0:
		breakdown = fmt.Sprintf("%d running", runningCount)
	default:
		breakdown = fmt.Sprintf("%d stopped", stoppedCount)
	}

	busy := a.isBusy()

	// 48px Bulk Inspector Toolbar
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
				ui.Textf(c, "%d containers selected", len(selected)).
					FontSize(13).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
				ui.Text(c, breakdown).
					FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
			})

			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				if ghostButton(c.Key("bulk-c-clear"), "Clear selection", colMuted).
					Tooltip("Exit multi-select (Esc)").
					Disabled(busy).
					Clicked() {
					a.exitContainerMultiSelect()
				}
			})
		})

	if a.errorBanner != "" {
		a.viewErrorBanner(c)
	}

	ui.Scroll(c.Key("bulk-containers-scroll")).Grow(1).Padding(20, 24, 24, 24).Gap(16).Children(func() {
		if a.bulk != nil && a.bulk.page == PageContainers {
			viewBulkProgressCard(c, a.bulk)
		}

		// Bulk Actions Card
		groupSection(c, "Bulk actions", func() {
			ui.Row(c).
				FillWidth().
				Padding(14, 16).
				Gap(8).
				Wrap().
				AlignItems(ui.Center).
				Children(func() {
					startLbl := fmt.Sprintf("Start (%d)", stoppedCount)
					if iconChipButton(c.Key("bulk-c-start"), iconPlay, startLbl).
						Tooltip(fmt.Sprintf("Start %d stopped containers", stoppedCount)).
						Disabled(stoppedCount == 0 || busy).
						Clicked() {
						a.bulkStartContainers(selected)
					}

					stopLbl := fmt.Sprintf("Stop (%d)", runningCount)
					if iconChipButton(c.Key("bulk-c-stop"), iconSquare, stopLbl).
						Tooltip(fmt.Sprintf("Stop %d running containers", runningCount)).
						Disabled(runningCount == 0 || busy).
						Clicked() {
						a.bulkStopContainers(selected)
					}

					restartLbl := fmt.Sprintf("Restart (%d)", len(selected))
					if iconChipButton(c.Key("bulk-c-restart"), iconRotateCW, restartLbl).
						Tooltip(fmt.Sprintf("Restart %d selected containers", len(selected))).
						Disabled(len(selected) == 0 || busy).
						Clicked() {
						a.bulkRestartContainers(selected)
					}

					ui.Spacer(c)

					deleteLbl := fmt.Sprintf("Delete (%d)", len(selected))
					if dangerChipButton(c.Key("bulk-c-delete"), iconTrash, deleteLbl).
						Tooltip(fmt.Sprintf("Delete %d selected containers", len(selected))).
						Disabled(len(selected) == 0 || busy).
						Clicked() {
						a.containerBulkDeleteConfirm = true
					}
				})

			// Safe delete confirmation strip (protects running containers from accidental removal)
			if a.containerBulkDeleteConfirm {
				ui.Column(c.Key("bulk-c-del-confirm-strip")).
					FillWidth().
					Padding(12, 16).
					Gap(10).
					Background(ui.Hex("#20181A")).
					BorderWidth(1, 0, 0, 0).
					BorderColor(ui.Hex("#3F282E")).
					Transition(confirmStripTransition(c)).
					Children(func() {
						var warn string
						switch {
						case runningCount > 0 && stoppedCount > 0:
							warn = fmt.Sprintf("Selection includes %d running and %d stopped containers. Force-deleting will stop and permanently remove running containers.", runningCount, stoppedCount)
						case runningCount > 0:
							warn = fmt.Sprintf("Force-delete %d running containers? They will be stopped and permanently removed.", runningCount)
						default:
							warn = fmt.Sprintf("Permanently delete %d stopped containers? Container state and logs will be removed.", stoppedCount)
						}
						ui.Text(c, warn).FontSize(12).TextColor(colSecondary)

						ui.Row(c).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
							if quietButton(c.Key("bulk-c-del-cancel"), "Cancel").Disabled(busy).Clicked() {
								a.containerBulkDeleteConfirm = false
							}
							if runningCount > 0 && stoppedCount > 0 {
								if quietButton(c.Key("bulk-c-del-stopped"), fmt.Sprintf("Delete %d Stopped Only", stoppedCount)).
									Disabled(busy).
									Clicked() {
									a.bulkRemoveContainers(selected, false)
								}
							}
							confirmLbl := fmt.Sprintf("Delete %d Containers", len(selected))
							if runningCount > 0 {
								confirmLbl = fmt.Sprintf("Force Delete All (%d)", len(selected))
							}
							if primaryCTA(c.Key("bulk-c-del-confirm"), confirmLbl).
								Height(28).
								Disabled(busy).
								Clicked() {
								a.bulkRemoveContainers(selected, true)
							}
						})
					})
			}
		})

		// Selected Containers List Card
		groupSection(c, "Selected containers", func() {
			for i, rec := range selected {
				r := rec
				running := r.IsRunning()
				row := ui.Row(c.Key("bulk-c-item-" + r.ID)).
					FillWidth().
					MinHeight(46).
					Padding(8, 16).
					Gap(12).
					Justify(ui.SpaceBetween).
					AlignItems(ui.Center)
				if i > 0 {
					row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
				}
				row.Children(func() {
					ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
						nameEl := ui.Text(c, r.Name).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
						if nameEl.Truncated() {
							nameEl.Tooltip(r.Name)
						}
						img := r.Image
						if img == "" {
							img = "alpine"
						}
						ui.Text(c, img).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
					})

					ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
						if running {
							ui.Row(c).
								Padding(2, 8).
								Gap(5).
								Radius(6).
								Background(colChip).
								Border(1, colChipLine).
								AlignItems(ui.Center).
								Children(func() {
									livePulseDot(c.Key("bulk-dot-"+r.ID), colSecondary, 4.5, 9, true)
									ui.Text(c, "Running").FontSize(11).FontWeight(500).TextColor(colText).SingleLine()
								})
						} else if r.ExitCode != 0 {
							ui.Textf(c, "exit %d", r.ExitCode).
								Font(monoFont).FontSize(11).FontWeight(400).TextColor(colDanger).FontFeatures("tnum").SingleLine()
						} else {
							ui.Text(c, "Stopped").FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
						}

						rmBtn := ui.ButtonBase(c.Key("bulk-c-desel-" + r.ID)).
							Size(22, 22).
							Radius(6).
							AlignItems(ui.Center).
							Justify(ui.Center).
							Cursor(ui.CursorPointer).
							Disabled(busy).
							Label("Remove " + r.Name + " from selection").
							Tooltip("Remove from selection")
						rmBg := ui.Transparent
						rmFg := colDim
						if rmBtn.Pressed() {
							rmBg = colRowActive
							rmFg = colText
						} else if rmBtn.Hovered() {
							rmBg = colRowHover
							rmFg = colText
						}
						rmBtn.Background(rmBtn.AnimateColor("bg", rmBg, buttonColorAnim(rmBtn)))
						ic := rmBtn.AnimateColor("ic", rmFg, hoverColorAnim)
						applyButtonPress(c, rmBtn, pressSmall, busy)
						rmBtn.Children(func() {
							ui.Icon(c, iconClose).Size(12, 12).TextColor(ic)
						})
						if rmBtn.Clicked() {
							a.deselectContainer(r.ID)
						}
					})
				})
			}
		})
	})
}

// viewImagesBulkInspector renders the right-island Bulk Selection inspector when >= 2 local images are selected.
func (a *App) viewImagesBulkInspector(c *ui.Context) {
	selected := a.selectedImagesInOrder()
	var totalBytes, unusedBytes uint64
	unusedCount, inUseCount := 0, 0
	for _, img := range selected {
		totalBytes += img.TotalDiskBytes
		if len(img.UsedBy) > 0 {
			inUseCount++
		} else {
			unusedCount++
			unusedBytes += img.TotalDiskBytes
		}
	}

	var usageSummary string
	switch {
	case unusedCount > 0 && inUseCount > 0:
		usageSummary = fmt.Sprintf("%s total · %d unused, %d in use", dokar.FormatBytes(totalBytes), unusedCount, inUseCount)
	case unusedCount > 0:
		usageSummary = fmt.Sprintf("%s total · %d unused", dokar.FormatBytes(totalBytes), unusedCount)
	default:
		usageSummary = fmt.Sprintf("%s total · %d in use", dokar.FormatBytes(totalBytes), inUseCount)
	}

	busy := a.isBusy()

	// 48px Bulk Inspector Toolbar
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
				ui.Textf(c, "%d images selected", len(selected)).
					FontSize(13).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
				ui.Text(c, usageSummary).
					FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
			})

			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				if ghostButton(c.Key("bulk-i-clear"), "Clear selection", colMuted).
					Tooltip("Exit multi-select (Esc)").
					Disabled(busy).
					Clicked() {
					a.exitImageMultiSelect()
				}
			})
		})

	if a.errorBanner != "" {
		a.viewErrorBanner(c)
	}

	ui.Scroll(c.Key("bulk-images-scroll")).Grow(1).Padding(20, 24, 24, 24).Gap(16).Children(func() {
		if a.bulk != nil && a.bulk.page == PageImages {
			viewBulkProgressCard(c, a.bulk)
		}

		// Bulk Actions Card
		groupSection(c, "Bulk actions", func() {
			ui.Row(c).
				FillWidth().
				Padding(14, 16).
				Gap(8).
				Wrap().
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				Children(func() {
					ui.Row(c).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
						delUnusedLbl := fmt.Sprintf("Delete Unused (%d)", unusedCount)
						if inUseCount == 0 {
							delUnusedLbl = fmt.Sprintf("Delete (%d)", unusedCount)
						}
						if dangerChipButton(c.Key("bulk-i-delete-unused"), iconTrash, delUnusedLbl).
							Tooltip(fmt.Sprintf("Delete %d unused images", unusedCount)).
							Disabled(unusedCount == 0 || busy).
							Clicked() {
							a.imageBulkDeleteConfirm = true
							a.imageBulkDeleteForce = false
						}

						if inUseCount > 0 {
							forceLbl := fmt.Sprintf("Force Delete All (%d)", len(selected))
							if unusedCount == 0 {
								forceLbl = fmt.Sprintf("Force Delete (%d)", len(selected))
							}
							if quietButton(c.Key("bulk-i-force-delete"), forceLbl).
								Tooltip(fmt.Sprintf("Force-delete all %d selected images including %d in use", len(selected), inUseCount)).
								Disabled(busy).
								Clicked() {
								a.imageBulkDeleteConfirm = true
								a.imageBulkDeleteForce = true
							}
						}
					})

					if unusedBytes > 0 {
						ui.Textf(c, "Reclaims ~%s", dokar.FormatBytes(unusedBytes)).
							FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					}
				})

			// Confirmation strip (explicit warning when in-use images are included)
			if a.imageBulkDeleteConfirm {
				ui.Column(c.Key("bulk-i-del-confirm-strip")).
					FillWidth().
					Padding(12, 16).
					Gap(10).
					Background(ui.Hex("#20181A")).
					BorderWidth(1, 0, 0, 0).
					BorderColor(ui.Hex("#3F282E")).
					Transition(confirmStripTransition(c)).
					Children(func() {
						var warn string
						if a.imageBulkDeleteForce {
							warn = fmt.Sprintf("Force-delete all %d selected images? %d of them are referenced by existing containers (cached OCI blobs and ext2 rootfs will be removed via dokar rmi -f).", len(selected), inUseCount)
						} else if inUseCount > 0 {
							warn = fmt.Sprintf("Delete %d unused images (~%s)? The %d in-use images will be skipped.", unusedCount, dokar.FormatBytes(unusedBytes), inUseCount)
						} else {
							warn = fmt.Sprintf("Permanently delete %d cached images (~%s)?", unusedCount, dokar.FormatBytes(unusedBytes))
						}
						ui.Text(c, warn).FontSize(12).TextColor(colSecondary)

						ui.Row(c).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
							if quietButton(c.Key("bulk-i-del-cancel"), "Cancel").Disabled(busy).Clicked() {
								a.imageBulkDeleteConfirm = false
								a.imageBulkDeleteForce = false
							}
							confirmLbl := fmt.Sprintf("Delete %d Images", unusedCount)
							if a.imageBulkDeleteForce {
								confirmLbl = fmt.Sprintf("Force Delete %d Images", len(selected))
							} else if inUseCount > 0 {
								confirmLbl = fmt.Sprintf("Delete %d Unused", unusedCount)
							}
							if primaryCTA(c.Key("bulk-i-del-confirm"), confirmLbl).
								Height(28).
								Disabled(busy).
								Clicked() {
								a.bulkRemoveImages(selected, a.imageBulkDeleteForce)
							}
						})
					})
			}
		})

		// Selected Images List Card
		groupSection(c, "Selected images", func() {
			for i, img := range selected {
				rec := img
				inUse := len(rec.UsedBy) > 0
				row := ui.Row(c.Key("bulk-i-item-" + rec.CanonicalRef)).
					FillWidth().
					MinHeight(46).
					Padding(8, 16).
					Gap(12).
					Justify(ui.SpaceBetween).
					AlignItems(ui.Center)
				if i > 0 {
					row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
				}
				row.Children(func() {
					ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
						refEl := ui.Text(c, rec.DisplayRef).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
						if refEl.Truncated() {
							refEl.Tooltip(rec.DisplayRef)
						}
						if inUse {
							names := make([]string, 0, len(rec.UsedBy))
							for _, cont := range rec.UsedBy {
								names = append(names, cont.Name)
							}
							ui.Text(c, "Used by "+strings.Join(names, ", ")).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
						} else {
							ui.Text(c, "Unused").FontSize(11).FontWeight(400).TextColor(colDim).SingleLine()
						}
					})

					ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
						ui.Text(c, dokar.FormatBytes(rec.TotalDiskBytes)).
							FontSize(11).FontWeight(400).TextColor(colSecondary).FontFeatures("tnum").SingleLine()

						if inUse {
							ui.Row(c).
								Padding(2, 8).
								Radius(6).
								Background(colChip).
								Border(1, colChipLine).
								AlignItems(ui.Center).
								Children(func() {
									ui.Text(c, "In use").FontSize(11).FontWeight(500).TextColor(colSecondary).SingleLine()
								})
						} else {
							ui.Text(c, "Unused").FontSize(11).FontWeight(400).TextColor(colDim).SingleLine()
						}

						rmBtn := ui.ButtonBase(c.Key("bulk-i-desel-" + rec.CanonicalRef)).
							Size(22, 22).
							Radius(6).
							AlignItems(ui.Center).
							Justify(ui.Center).
							Cursor(ui.CursorPointer).
							Disabled(busy).
							Label("Remove " + rec.DisplayRef + " from selection").
							Tooltip("Remove from selection")
						rmBg := ui.Transparent
						rmFg := colDim
						if rmBtn.Pressed() {
							rmBg = colRowActive
							rmFg = colText
						} else if rmBtn.Hovered() {
							rmBg = colRowHover
							rmFg = colText
						}
						rmBtn.Background(rmBtn.AnimateColor("bg", rmBg, buttonColorAnim(rmBtn)))
						ic := rmBtn.AnimateColor("ic", rmFg, hoverColorAnim)
						applyButtonPress(c, rmBtn, pressSmall, busy)
						rmBtn.Children(func() {
							ui.Icon(c, iconClose).Size(12, 12).TextColor(ic)
						})
						if rmBtn.Clicked() {
							a.deselectImage(rec.CanonicalRef)
						}
					})
				})
			}
		})
	})
}

// viewVolumesBulkInspector renders the right-island Bulk Selection inspector when >= 2 volumes are selected.
func (a *App) viewVolumesBulkInspector(c *ui.Context) {
	selected := a.selectedVolumesInOrder()
	var totalBytes, unusedBytes int64
	unusedCount, inUseCount, runningMountCount := 0, 0, 0
	for _, v := range selected {
		totalBytes += v.DiskBytes
		if v.InUse() {
			inUseCount++
			if v.RunningCount > 0 {
				runningMountCount++
			}
		} else {
			unusedCount++
			unusedBytes += v.DiskBytes
		}
	}

	var summary string
	switch {
	case unusedCount > 0 && inUseCount > 0:
		summary = fmt.Sprintf("%s total · %d unused, %d in use", dokar.FormatStorageBytes(totalBytes), unusedCount, inUseCount)
	case unusedCount > 0:
		summary = fmt.Sprintf("%s total · %d unused", dokar.FormatStorageBytes(totalBytes), unusedCount)
	default:
		summary = fmt.Sprintf("%s total · %d in use", dokar.FormatStorageBytes(totalBytes), inUseCount)
	}

	busy := a.isBusy()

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
				ui.Textf(c, "%d volumes selected", len(selected)).
					FontSize(13).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
				ui.Text(c, summary).
					FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
			})
			if ghostButton(c.Key("bulk-v-clear"), "Clear selection", colMuted).
				Tooltip("Exit multi-select (Esc)").
				Disabled(busy).
				Clicked() {
				a.exitVolumeMultiSelect()
			}
		})

	if a.errorBanner != "" {
		a.viewErrorBanner(c)
	}

	ui.Scroll(c.Key("bulk-volumes-scroll")).Grow(1).Padding(20, 24, 24, 24).Gap(16).Children(func() {
		if a.bulk != nil && a.bulk.page == PageVolumes {
			viewBulkProgressCard(c, a.bulk)
		}

		groupSection(c, "Bulk actions", func() {
			ui.Row(c).FillWidth().Padding(14, 16).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
				if unusedCount > 0 {
					lbl := fmt.Sprintf("Delete Unused (%d)", unusedCount)
					if inUseCount == 0 {
						lbl = fmt.Sprintf("Delete (%d)", unusedCount)
					}
					if dangerChipButton(c.Key("bulk-v-delete-unused"), iconTrash, lbl).
						Disabled(busy).
						Clicked() {
						a.volumeBulkDeleteConfirm = true
						a.volumeBulkDeleteForce = false
					}
				}
				if inUseCount > 0 {
					if dangerChipButton(c.Key("bulk-v-force-delete"), iconTrash, fmt.Sprintf("Force Delete All (%d)", len(selected))).
						Disabled(busy).
						Clicked() {
						a.volumeBulkDeleteConfirm = true
						a.volumeBulkDeleteForce = true
					}
				}
			})

			if a.volumeBulkDeleteConfirm {
				ui.Column(c.Key("bulk-v-del-confirm-strip")).
					FillWidth().
					Padding(12, 16).
					Gap(10).
					Background(ui.Hex("#20181A")).
					BorderWidth(1, 0, 0, 0).
					BorderColor(ui.Hex("#3F282E")).
					Transition(confirmStripTransition(c)).
					Children(func() {
						var warn string
						if a.volumeBulkDeleteForce {
							if runningMountCount > 0 {
								warn = fmt.Sprintf("Force-delete %d volumes (%s), including %d mounted by running containers? Volume data will be permanently removed.", len(selected), dokar.FormatStorageBytes(totalBytes), runningMountCount)
							} else {
								warn = fmt.Sprintf("Force-delete %d volumes (%s), including %d referenced by containers? Volume data will be permanently removed.", len(selected), dokar.FormatStorageBytes(totalBytes), inUseCount)
							}
						} else {
							warn = fmt.Sprintf("Permanently delete %d unused volumes (%s)? Volume data cannot be recovered.", unusedCount, dokar.FormatStorageBytes(unusedBytes))
						}
						ui.Text(c, warn).FontSize(12).TextColor(colSecondary)

						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							if quietButton(c.Key("bulk-v-del-cancel"), "Cancel").Disabled(busy).Clicked() {
								a.volumeBulkDeleteConfirm = false
								a.volumeBulkDeleteForce = false
							}
							confirmLbl := fmt.Sprintf("Delete %d Unused", unusedCount)
							if a.volumeBulkDeleteForce {
								confirmLbl = fmt.Sprintf("Force Delete All (%d)", len(selected))
							}
							if primaryCTA(c.Key("bulk-v-del-confirm"), confirmLbl).Height(28).Disabled(busy).Clicked() {
								a.bulkRemoveVolumes(selected, a.volumeBulkDeleteForce)
							}
						})
					})
			}
		})

		groupSection(c, "Selected volumes", func() {
			for i, vol := range selected {
				v := vol
				row := ui.Row(c.Key("bulk-v-item-" + v.Name)).
					FillWidth().
					MinHeight(46).
					Padding(8, 16).
					Gap(12).
					Justify(ui.SpaceBetween).
					AlignItems(ui.Center)
				if i > 0 {
					row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
				}
				row.Children(func() {
					ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
						ui.Text(c, v.Name).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
						sub := "Unused"
						if v.InUse() {
							sub = fmt.Sprintf("In Use · %d container(s)", len(v.UsedBy))
						}
						ui.Text(c, sub).FontSize(11).TextColor(colMuted).SingleLine()
					})
					ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
						ui.Text(c, dokar.FormatStorageBytes(v.DiskBytes)).FontSize(11).TextColor(colMuted).FontFeatures("tnum").SingleLine()
						rmBtn := ui.ButtonBase(c.Key("bulk-v-desel-" + v.Name)).
							Size(22, 22).Radius(6).AlignItems(ui.Center).Justify(ui.Center).Cursor(ui.CursorPointer).
							Disabled(busy).Label("Remove " + v.Name + " from selection")
						rmBg := ui.Transparent
						rmFg := colDim
						if rmBtn.Pressed() {
							rmBg = colRowActive
							rmFg = colText
						} else if rmBtn.Hovered() {
							rmBg = colRowHover
							rmFg = colText
						}
						rmBtn.Background(rmBtn.AnimateColor("bg", rmBg, buttonColorAnim(rmBtn)))
						ic := rmBtn.AnimateColor("ic", rmFg, hoverColorAnim)
						applyButtonPress(c, rmBtn, pressSmall, busy)
						rmBtn.Children(func() {
							ui.Icon(c, iconClose).Size(12, 12).TextColor(ic)
						})
						if rmBtn.Clicked() {
							a.deselectVolume(v.Name)
						}
					})
				})
			}
		})
	})
}

// viewNetworksBulkInspector renders the right-island Bulk Selection inspector when >= 2 networks are selected.
func (a *App) viewNetworksBulkInspector(c *ui.Context) {
	selected := a.selectedNetworksInOrder()
	removableCount, builtinCount, inUseCount := 0, 0, 0
	for _, n := range selected {
		switch {
		case n.Builtin:
			builtinCount++
		case n.RunningCount > 0:
			inUseCount++
		default:
			removableCount++
		}
	}

	var parts []string
	if removableCount > 0 {
		parts = append(parts, fmt.Sprintf("%d removable", removableCount))
	}
	if builtinCount > 0 {
		parts = append(parts, fmt.Sprintf("%d built-in", builtinCount))
	}
	if inUseCount > 0 {
		parts = append(parts, fmt.Sprintf("%d in use", inUseCount))
	}
	summary := strings.Join(parts, " · ")
	busy := a.isBusy()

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
				ui.Textf(c, "%d networks selected", len(selected)).
					FontSize(13).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
				ui.Text(c, summary).
					FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
			})
			if ghostButton(c.Key("bulk-n-clear"), "Clear selection", colMuted).
				Tooltip("Exit multi-select (Esc)").
				Disabled(busy).
				Clicked() {
				a.exitNetworkMultiSelect()
			}
		})

	if a.errorBanner != "" {
		a.viewErrorBanner(c)
	}

	ui.Scroll(c.Key("bulk-networks-scroll")).Grow(1).Padding(20, 24, 24, 24).Gap(16).Children(func() {
		if a.bulk != nil && a.bulk.page == PageNetworks {
			viewBulkProgressCard(c, a.bulk)
		}

		groupSection(c, "Bulk actions", func() {
			ui.Row(c).FillWidth().Padding(14, 16).Gap(10).Wrap().AlignItems(ui.Center).Children(func() {
				lbl := fmt.Sprintf("Delete Removable (%d)", removableCount)
				if builtinCount == 0 && inUseCount == 0 {
					lbl = fmt.Sprintf("Delete (%d)", removableCount)
				}
				if dangerChipButton(c.Key("bulk-n-delete"), iconTrash, lbl).
					Disabled(removableCount == 0 || busy).
					Clicked() {
					a.networkBulkDeleteConfirm = true
				}
				if removableCount == 0 {
					ui.Text(c, "Built-in and in-use networks are protected.").FontSize(12).TextColor(colDim)
				}
			})

			if a.networkBulkDeleteConfirm && removableCount > 0 {
				ui.Column(c.Key("bulk-n-del-confirm-strip")).
					FillWidth().
					Padding(12, 16).
					Gap(10).
					Background(ui.Hex("#20181A")).
					BorderWidth(1, 0, 0, 0).
					BorderColor(ui.Hex("#3F282E")).
					Transition(confirmStripTransition(c)).
					Children(func() {
						warn := fmt.Sprintf("Permanently delete %d user-defined network(s)?", removableCount)
						if builtinCount > 0 || inUseCount > 0 {
							warn += fmt.Sprintf(" %d protected network(s) will be skipped.", builtinCount+inUseCount)
						}
						ui.Text(c, warn).FontSize(12).TextColor(colSecondary)
						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							if quietButton(c.Key("bulk-n-del-cancel"), "Cancel").Disabled(busy).Clicked() {
								a.networkBulkDeleteConfirm = false
							}
							if primaryCTA(c.Key("bulk-n-del-confirm"), fmt.Sprintf("Delete %d Network(s)", removableCount)).
								Height(28).Disabled(busy).Clicked() {
								a.bulkRemoveNetworks(selected)
							}
						})
					})
			}
		})

		groupSection(c, "Selected networks", func() {
			for i, netRec := range selected {
				n := netRec
				row := ui.Row(c.Key("bulk-n-item-" + n.Name)).
					FillWidth().
					MinHeight(46).
					Padding(8, 16).
					Gap(12).
					Justify(ui.SpaceBetween).
					AlignItems(ui.Center)
				if i > 0 {
					row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
				}
				row.Children(func() {
					ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
						ui.Text(c, n.Name).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
						sub := n.Driver
						if n.Subnet != "" {
							sub = n.Subnet + " · " + n.Driver
						}
						ui.Text(c, sub).FontSize(11).TextColor(colMuted).SingleLine()
					})
					ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
						if n.Builtin {
							ui.Text(c, "Built-in").FontSize(11).TextColor(colDim).SingleLine()
						} else if n.RunningCount > 0 {
							ui.Textf(c, "%d running", n.RunningCount).FontSize(11).TextColor(colMuted).FontFeatures("tnum").SingleLine()
						}
						rmBtn := ui.ButtonBase(c.Key("bulk-n-desel-" + n.Name)).
							Size(22, 22).Radius(6).AlignItems(ui.Center).Justify(ui.Center).Cursor(ui.CursorPointer).
							Disabled(busy).Label("Remove " + n.Name + " from selection")
						rmBg := ui.Transparent
						rmFg := colDim
						if rmBtn.Pressed() {
							rmBg = colRowActive
							rmFg = colText
						} else if rmBtn.Hovered() {
							rmBg = colRowHover
							rmFg = colText
						}
						rmBtn.Background(rmBtn.AnimateColor("bg", rmBg, buttonColorAnim(rmBtn)))
						ic := rmBtn.AnimateColor("ic", rmFg, hoverColorAnim)
						applyButtonPress(c, rmBtn, pressSmall, busy)
						rmBtn.Children(func() {
							ui.Icon(c, iconClose).Size(12, 12).TextColor(ic)
						})
						if rmBtn.Clicked() {
							a.deselectNetwork(n.Name)
						}
					})
				})
			}
		})
	})
}

// viewSnapshotsBulkInspector renders the right-island Bulk Selection inspector when >= 2 snapshots are selected.
func (a *App) viewSnapshotsBulkInspector(c *ui.Context) {
	selected := a.selectedSnapshotsInOrder()
	var totalBytes int64
	for _, s := range selected {
		totalBytes += s.DiskBytes
	}
	busy := a.isBusy()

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
				ui.Textf(c, "%d snapshots selected", len(selected)).
					FontSize(13).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
				ui.Textf(c, "%s total on disk", dokar.FormatStorageBytes(totalBytes)).
					FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
			})
			if ghostButton(c.Key("bulk-s-clear"), "Clear selection", colMuted).
				Tooltip("Exit multi-select (Esc)").
				Disabled(busy).
				Clicked() {
				a.exitSnapshotMultiSelect()
			}
		})

	if a.errorBanner != "" {
		a.viewErrorBanner(c)
	}

	ui.Scroll(c.Key("bulk-snapshots-scroll")).Grow(1).Padding(20, 24, 24, 24).Gap(16).Children(func() {
		if a.bulk != nil && a.bulk.page == PageSnapshots {
			viewBulkProgressCard(c, a.bulk)
		}

		groupSection(c, "Bulk actions", func() {
			ui.Row(c).FillWidth().Padding(14, 16).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
				if dangerChipButton(c.Key("bulk-s-delete"), iconTrash, fmt.Sprintf("Delete (%d)", len(selected))).
					Disabled(len(selected) == 0 || busy).
					Clicked() {
					a.snapshotBulkDeleteConfirm = true
				}
			})

			if a.snapshotBulkDeleteConfirm {
				ui.Column(c.Key("bulk-s-del-confirm-strip")).
					FillWidth().
					Padding(12, 16).
					Gap(10).
					Background(ui.Hex("#20181A")).
					BorderWidth(1, 0, 0, 0).
					BorderColor(ui.Hex("#3F282E")).
					Transition(confirmStripTransition(c)).
					Children(func() {
						ui.Textf(c, "Permanently delete %d snapshots (%s)? Saved memory and rootfs bundles will be removed.", len(selected), dokar.FormatStorageBytes(totalBytes)).
							FontSize(12).TextColor(colSecondary)
						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							if quietButton(c.Key("bulk-s-del-cancel"), "Cancel").Disabled(busy).Clicked() {
								a.snapshotBulkDeleteConfirm = false
							}
							if primaryCTA(c.Key("bulk-s-del-confirm"), fmt.Sprintf("Delete %d Snapshots", len(selected))).
								Height(28).Disabled(busy).Clicked() {
								a.bulkRemoveSnapshots(selected)
							}
						})
					})
			}
		})

		groupSection(c, "Selected snapshots", func() {
			for i, snapRec := range selected {
				s := snapRec
				row := ui.Row(c.Key("bulk-s-item-" + s.Info.Name)).
					FillWidth().
					MinHeight(46).
					Padding(8, 16).
					Gap(12).
					Justify(ui.SpaceBetween).
					AlignItems(ui.Center)
				if i > 0 {
					row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
				}
				row.Children(func() {
					ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
						ui.Text(c, s.Info.Name).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
						ui.Textf(c, "%s · %d MiB", s.EffectiveSource(), s.EffectiveMemMiB()).
							FontSize(11).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					})
					ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
						ui.Text(c, dokar.FormatStorageBytes(s.DiskBytes)).FontSize(11).TextColor(colMuted).FontFeatures("tnum").SingleLine()
						rmBtn := ui.ButtonBase(c.Key("bulk-s-desel-" + s.Info.Name)).
							Size(22, 22).Radius(6).AlignItems(ui.Center).Justify(ui.Center).Cursor(ui.CursorPointer).
							Disabled(busy).Label("Remove " + s.Info.Name + " from selection")
						rmBg := ui.Transparent
						rmFg := colDim
						if rmBtn.Pressed() {
							rmBg = colRowActive
							rmFg = colText
						} else if rmBtn.Hovered() {
							rmBg = colRowHover
							rmFg = colText
						}
						rmBtn.Background(rmBtn.AnimateColor("bg", rmBg, buttonColorAnim(rmBtn)))
						ic := rmBtn.AnimateColor("ic", rmFg, hoverColorAnim)
						applyButtonPress(c, rmBtn, pressSmall, busy)
						rmBtn.Children(func() {
							ui.Icon(c, iconClose).Size(12, 12).TextColor(ic)
						})
						if rmBtn.Clicked() {
							a.deselectSnapshot(s.Info.Name)
						}
					})
				})
			}
		})
	})
}
