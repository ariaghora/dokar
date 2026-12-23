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
				FontSize(textCaption).
				FontWeight(500).
				TextColor(colSecondary).
				FontFeatures("tnum").
				SingleLine()

			ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
				allSelected := visibleCount > 0 && allVisibleSelected
				if ghostButtonSized(c.Key(keyPrefix+"-select-all"), "Select All", colSecondary, controlSm, visibleCount == 0 || allSelected || busy).
					Tooltip("Select all visible items (⌘A)").
					Clicked() && onSelectAll != nil {
					onSelectAll()
				}

				if ghostButtonSized(c.Key(keyPrefix+"-clear-sel"), "Clear", colMuted, controlSm, busy).
					Tooltip("Exit selection (Esc)").
					Clicked() && onClear != nil {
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
					liveSpinner(c.Key("bulk-spin"), 13, 1.5, colProgress)
					ui.Text(c, op.statusLine()).FontSize(textBody).FontWeight(500).TextColor(colText).FontFeatures("tnum").SingleLine()
				})
				ui.Textf(c, "%d / %d", op.completed, op.total).FontSize(textCaption).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
			})
			progressBar(c, 4, op.progressPct(), false, colProgress)
			if op.current != "" {
				ui.Text(c, op.current).FontSize(textCaption).FontWeight(400).TextColor(colMuted).SingleLine()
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

	var breakdownParts []string
	if runningCount > 0 {
		breakdownParts = append(breakdownParts, fmt.Sprintf("%d running", runningCount))
	}
	if stoppedCount > 0 {
		breakdownParts = append(breakdownParts, fmt.Sprintf("%d stopped", stoppedCount))
	}

	busy := a.isBusy()

	// 48px Bulk Inspector Toolbar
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
				ui.Textf(c, "%d containers selected", len(selected)).
					FontSize(textBody).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
				inlineTokenRow(c, textCaption, colMuted, breakdownParts...)
			})

			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				if ghostButtonSized(c.Key("bulk-c-clear"), "Clear selection", colMuted, controlMd, busy).
					Tooltip("Exit multi-select (Esc)").
					Clicked() {
					a.exitContainerMultiSelect()
				}
			})
		})

	if a.errorBanner != "" {
		a.viewErrorBanner(c)
	}

	ui.Scroll(c.Key("bulk-containers-scroll")).
		Grow(1).
		Padding(20, 24, 24, 24).
		Gap(16).
		Transition(inspectorEnterTransition(c)).
		Children(func() {
			if a.bulk != nil && a.bulk.page == PageContainers {
				viewBulkProgressCard(c, a.bulk)
			}

			// Bulk Actions Card
			groupSection(c, "Bulk Actions", func() {
				ui.Row(c).
					FillWidth().
					Padding(14, 16).
					Gap(8).
					Wrap().
					AlignItems(ui.Center).
					Children(func() {
						startLbl := fmt.Sprintf("Start (%d)", stoppedCount)
						if neutralButton(c.Key("bulk-c-start"), iconPlay, startLbl, controlMd, stoppedCount == 0 || busy).
							Tooltip(fmt.Sprintf("Start %d stopped containers", stoppedCount)).
							Clicked() {
							a.bulkStartContainers(selected)
						}

						stopLbl := fmt.Sprintf("Stop (%d)", runningCount)
						if neutralButton(c.Key("bulk-c-stop"), iconSquare, stopLbl, controlMd, runningCount == 0 || busy).
							Tooltip(fmt.Sprintf("Stop %d running containers", runningCount)).
							Clicked() {
							a.bulkStopContainers(selected)
						}

						restartLbl := fmt.Sprintf("Restart (%d)", len(selected))
						if neutralButton(c.Key("bulk-c-restart"), iconRotateCW, restartLbl, controlMd, len(selected) == 0 || busy).
							Tooltip(fmt.Sprintf("Restart %d selected containers", len(selected))).
							Clicked() {
							a.bulkRestartContainers(selected)
						}

						ui.Spacer(c)

						deleteLbl := fmt.Sprintf("Delete (%d)", len(selected))
						if dangerChipButtonSized(c.Key("bulk-c-delete"), iconTrash, deleteLbl, controlMd, len(selected) == 0 || busy).
							Tooltip(fmt.Sprintf("Delete %d selected containers", len(selected))).
							Clicked() {
							a.containerBulkDeleteConfirm = true
						}
					})

				// Safe delete confirmation strip (protects running containers from accidental removal)
				if a.containerBulkDeleteConfirm {
					var warn string
					switch {
					case runningCount > 0 && stoppedCount > 0:
						warn = fmt.Sprintf("Selection includes %d running and %d stopped containers. Force-deleting will stop and permanently remove running containers.", runningCount, stoppedCount)
					case runningCount > 0:
						warn = fmt.Sprintf("Force-delete %d running containers? They will be stopped and permanently removed.", runningCount)
					default:
						warn = fmt.Sprintf("Permanently delete %d stopped containers? Container state and logs will be removed.", stoppedCount)
					}
					confirmLbl := fmt.Sprintf("Delete %d Containers", len(selected))
					if runningCount > 0 {
						confirmLbl = fmt.Sprintf("Force Delete All (%d)", len(selected))
					}
					if runningCount > 0 && stoppedCount > 0 {
						ui.Column(c.Key("bulk-c-del-confirm-strip")).
							FillWidth().
							Padding(12, 16).
							Gap(10).
							Background(colDangerSurface).
							BorderWidth(1, 0, 0, 0).
							BorderColor(colDangerLine).
							Transition(confirmStripTransition(c)).
							Children(func() {
								ui.Text(c, warn).FontSize(textSmall).TextColor(colSecondary)
								ui.Row(c).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
									if neutralButton(c.Key("bulk-c-del-cancel"), nil, "Cancel", controlMd, busy).Clicked() {
										a.containerBulkDeleteConfirm = false
									}
									if neutralButton(c.Key("bulk-c-del-stopped"), nil, fmt.Sprintf("Delete %d Stopped Only", stoppedCount), controlMd, busy).Clicked() {
										a.bulkRemoveContainers(selected, false)
									}
									if dangerButton(c.Key("bulk-c-del-confirm"), confirmLbl, controlMd, busy).Clicked() {
										a.bulkRemoveContainers(selected, true)
									}
								})
							})
					} else {
						confirmStrip(
							c.Key("bulk-c-del-confirm-strip"),
							warn,
							"Cancel",
							confirmLbl,
							busy,
							func() { a.containerBulkDeleteConfirm = false },
							func() { a.bulkRemoveContainers(selected, true) },
						)
					}
				}
			})

			// Selected Containers List Card
			groupSection(c, "Selected Containers", func() {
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
							nameEl := ui.Text(c, r.Name).FontSize(textBody).FontWeight(500).TextColor(colText).SingleLine()
							if nameEl.Truncated() {
								nameEl.Tooltip(r.Name)
							}
							img := r.Image
							if img == "" {
								img = "alpine"
							}
							ui.Text(c, img).FontSize(textCaption).FontWeight(400).TextColor(colMuted).SingleLine()
						})

						ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
							if running {
								switch r.HealthStatus() {
								case "unhealthy":
									uiBadge(c.Key("bulk-health-"+r.ID), "unhealthy", badgeDanger)
								case "starting":
									uiBadge(c.Key("bulk-health-"+r.ID), "starting", badgeWarning)
								default:
									ui.Text(c, "Running").FontSize(textCaption).FontWeight(400).TextColor(colSecondary).SingleLine()
								}
							} else if r.ExitCode != 0 {
								uiBadge(c.Key("bulk-exit-"+r.ID), fmt.Sprintf("exit %d", r.ExitCode), badgeDanger)
							} else {
								ui.Text(c, "Stopped").FontSize(textCaption).FontWeight(400).TextColor(colMuted).SingleLine()
							}

							if iconButtonSized(c.Key("bulk-c-desel-"+r.ID), iconClose, iconBtnSm, colDim, "Remove "+r.Name+" from selection", busy, 0).
								Tooltip("Remove from selection").
								Clicked() {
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

	usageParts := []string{fmt.Sprintf("%s total", dokar.FormatBytes(totalBytes))}
	if unusedCount > 0 {
		usageParts = append(usageParts, fmt.Sprintf("%d unused", unusedCount))
	}
	if inUseCount > 0 {
		usageParts = append(usageParts, fmt.Sprintf("%d in use", inUseCount))
	}

	busy := a.isBusy()

	// 48px Bulk Inspector Toolbar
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
				ui.Textf(c, "%d images selected", len(selected)).
					FontSize(textBody).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
				inlineTokenRow(c, textCaption, colMuted, usageParts...)
			})

			ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
				if ghostButtonSized(c.Key("bulk-i-clear"), "Clear selection", colMuted, controlMd, busy).
					Tooltip("Exit multi-select (Esc)").
					Clicked() {
					a.exitImageMultiSelect()
				}
			})
		})

	if a.errorBanner != "" {
		a.viewErrorBanner(c)
	}

	ui.Scroll(c.Key("bulk-images-scroll")).
		Grow(1).
		Padding(20, 24, 24, 24).
		Gap(16).
		Transition(inspectorEnterTransition(c)).
		Children(func() {
			if a.bulk != nil && a.bulk.page == PageImages {
				viewBulkProgressCard(c, a.bulk)
			}

			// Bulk Actions Card
			groupSection(c, "Bulk Actions", func() {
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
							if dangerChipButtonSized(c.Key("bulk-i-delete-unused"), iconTrash, delUnusedLbl, controlMd, unusedCount == 0 || busy).
								Tooltip(fmt.Sprintf("Delete %d unused images", unusedCount)).
								Clicked() {
								a.imageBulkDeleteConfirm = true
								a.imageBulkDeleteForce = false
							}

							if inUseCount > 0 {
								forceLbl := fmt.Sprintf("Force Delete All (%d)", len(selected))
								if unusedCount == 0 {
									forceLbl = fmt.Sprintf("Force Delete (%d)", len(selected))
								}
								if neutralButton(c.Key("bulk-i-force-delete"), nil, forceLbl, controlMd, busy).
									Tooltip(fmt.Sprintf("Force-delete all %d selected images including %d in use", len(selected), inUseCount)).
									Clicked() {
									a.imageBulkDeleteConfirm = true
									a.imageBulkDeleteForce = true
								}
							}
						})

						if unusedBytes > 0 {
							ui.Textf(c, "Reclaims ~%s", dokar.FormatBytes(unusedBytes)).
								FontSize(textCaption).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
						}
					})

				// Confirmation strip (explicit warning when in-use images are included)
				if a.imageBulkDeleteConfirm {
					var warn string
					if a.imageBulkDeleteForce {
						warn = fmt.Sprintf("Force-delete all %d selected images? %d of them are referenced by existing containers (cached OCI blobs and ext2 rootfs will be removed via dokar rmi -f).", len(selected), inUseCount)
					} else if inUseCount > 0 {
						warn = fmt.Sprintf("Delete %d unused images (~%s)? The %d in-use images will be skipped.", unusedCount, dokar.FormatBytes(unusedBytes), inUseCount)
					} else {
						warn = fmt.Sprintf("Permanently delete %d cached images (~%s)?", unusedCount, dokar.FormatBytes(unusedBytes))
					}
					confirmLbl := fmt.Sprintf("Delete %d Images", unusedCount)
					if a.imageBulkDeleteForce {
						confirmLbl = fmt.Sprintf("Force Delete %d Images", len(selected))
					} else if inUseCount > 0 {
						confirmLbl = fmt.Sprintf("Delete %d Unused", unusedCount)
					}
					confirmStrip(
						c.Key("bulk-i-del-confirm-strip"),
						warn,
						"Cancel",
						confirmLbl,
						busy,
						func() {
							a.imageBulkDeleteConfirm = false
							a.imageBulkDeleteForce = false
						},
						func() {
							a.bulkRemoveImages(selected, a.imageBulkDeleteForce)
						},
					)
				}
			})

			// Selected Images List Card
			groupSection(c, "Selected Images", func() {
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
							refEl := ui.Text(c, rec.DisplayRef).FontSize(textBody).FontWeight(500).TextColor(colText).SingleLine()
							if refEl.Truncated() {
								refEl.Tooltip(rec.DisplayRef)
							}
							if inUse {
								names := make([]string, 0, len(rec.UsedBy))
								for _, cont := range rec.UsedBy {
									names = append(names, cont.Name)
								}
								ui.Text(c, "Used by "+strings.Join(names, ", ")).FontSize(textCaption).FontWeight(400).TextColor(colMuted).SingleLine()
							} else {
								ui.Text(c, "Unused").FontSize(textCaption).FontWeight(400).TextColor(colDim).SingleLine()
							}
						})

						ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
							ui.Text(c, dokar.FormatBytes(rec.TotalDiskBytes)).
								FontSize(textCaption).FontWeight(400).TextColor(colSecondary).FontFeatures("tnum").SingleLine()

							if inUse {
								uiBadge(c.Key("bulk-i-inuse-"+rec.CanonicalRef), "In Use", badgeNeutral)
							} else {
								ui.Text(c, "Unused").FontSize(textCaption).FontWeight(400).TextColor(colDim).SingleLine()
							}

							if iconButtonSized(c.Key("bulk-i-desel-"+rec.CanonicalRef), iconClose, iconBtnSm, colDim, "Remove "+rec.DisplayRef+" from selection", busy, 0).
								Tooltip("Remove from selection").
								Clicked() {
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

	summaryParts := []string{fmt.Sprintf("%s total", dokar.FormatStorageBytes(totalBytes))}
	if unusedCount > 0 {
		summaryParts = append(summaryParts, fmt.Sprintf("%d unused", unusedCount))
	}
	if inUseCount > 0 {
		summaryParts = append(summaryParts, fmt.Sprintf("%d in use", inUseCount))
	}

	busy := a.isBusy()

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
				ui.Textf(c, "%d volumes selected", len(selected)).
					FontSize(textBody).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
				inlineTokenRow(c, textCaption, colMuted, summaryParts...)
			})
			if ghostButtonSized(c.Key("bulk-v-clear"), "Clear selection", colMuted, controlMd, busy).
				Tooltip("Exit multi-select (Esc)").
				Clicked() {
				a.exitVolumeMultiSelect()
			}
		})

	if a.errorBanner != "" {
		a.viewErrorBanner(c)
	}

	ui.Scroll(c.Key("bulk-volumes-scroll")).
		Grow(1).
		Padding(20, 24, 24, 24).
		Gap(16).
		Transition(inspectorEnterTransition(c)).
		Children(func() {
			if a.bulk != nil && a.bulk.page == PageVolumes {
				viewBulkProgressCard(c, a.bulk)
			}

			groupSection(c, "Bulk Actions", func() {
				ui.Row(c).FillWidth().Padding(14, 16).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
					if unusedCount > 0 {
						lbl := fmt.Sprintf("Delete Unused (%d)", unusedCount)
						if inUseCount == 0 {
							lbl = fmt.Sprintf("Delete (%d)", unusedCount)
						}
						if dangerChipButtonSized(c.Key("bulk-v-delete-unused"), iconTrash, lbl, controlMd, busy).
							Clicked() {
							a.volumeBulkDeleteConfirm = true
							a.volumeBulkDeleteForce = false
						}
					}
					if inUseCount > 0 {
						if dangerChipButtonSized(c.Key("bulk-v-force-delete"), iconTrash, fmt.Sprintf("Force Delete All (%d)", len(selected)), controlMd, busy).
							Clicked() {
							a.volumeBulkDeleteConfirm = true
							a.volumeBulkDeleteForce = true
						}
					}
				})

				if a.volumeBulkDeleteConfirm {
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
					confirmLbl := fmt.Sprintf("Delete %d Unused", unusedCount)
					if a.volumeBulkDeleteForce {
						confirmLbl = fmt.Sprintf("Force Delete All (%d)", len(selected))
					}
					confirmStrip(
						c.Key("bulk-v-del-confirm-strip"),
						warn,
						"Cancel",
						confirmLbl,
						busy,
						func() {
							a.volumeBulkDeleteConfirm = false
							a.volumeBulkDeleteForce = false
						},
						func() {
							a.bulkRemoveVolumes(selected, a.volumeBulkDeleteForce)
						},
					)
				}
			})

			groupSection(c, "Selected Volumes", func() {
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
							nameEl := ui.Text(c, v.Name).FontSize(textBody).FontWeight(500).TextColor(colText).SingleLine()
							if nameEl.Truncated() {
								nameEl.Tooltip(v.Name)
							}
							if v.InUse() {
								unit := "containers"
								if len(v.UsedBy) == 1 {
									unit = "container"
								}
								inlineTokenRow(c, textCaption, colMuted, "In Use", fmt.Sprintf("%d %s", len(v.UsedBy), unit))
							} else {
								ui.Text(c, "Unused").FontSize(textCaption).TextColor(colMuted).SingleLine()
							}
						})
						ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
							ui.Text(c, dokar.FormatStorageBytes(v.DiskBytes)).FontSize(textCaption).TextColor(colMuted).FontFeatures("tnum").SingleLine()
							if iconButtonSized(c.Key("bulk-v-desel-"+v.Name), iconClose, iconBtnSm, colDim, "Remove "+v.Name+" from selection", busy, 0).
								Tooltip("Remove from selection").
								Clicked() {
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
	busy := a.isBusy()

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
				ui.Textf(c, "%d networks selected", len(selected)).
					FontSize(textBody).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
				inlineTokenRow(c, textCaption, colMuted, parts...)
			})
			if ghostButtonSized(c.Key("bulk-n-clear"), "Clear selection", colMuted, controlMd, busy).
				Tooltip("Exit multi-select (Esc)").
				Clicked() {
				a.exitNetworkMultiSelect()
			}
		})

	if a.errorBanner != "" {
		a.viewErrorBanner(c)
	}

	ui.Scroll(c.Key("bulk-networks-scroll")).
		Grow(1).
		Padding(20, 24, 24, 24).
		Gap(16).
		Transition(inspectorEnterTransition(c)).
		Children(func() {
			if a.bulk != nil && a.bulk.page == PageNetworks {
				viewBulkProgressCard(c, a.bulk)
			}

			groupSection(c, "Bulk Actions", func() {
				ui.Row(c).FillWidth().Padding(14, 16).Gap(10).Wrap().AlignItems(ui.Center).Children(func() {
					lbl := fmt.Sprintf("Delete Removable (%d)", removableCount)
					if builtinCount == 0 && inUseCount == 0 {
						lbl = fmt.Sprintf("Delete (%d)", removableCount)
					}
					if dangerChipButtonSized(c.Key("bulk-n-delete"), iconTrash, lbl, controlMd, removableCount == 0 || busy).
						Clicked() {
						a.networkBulkDeleteConfirm = true
					}
					if removableCount == 0 {
						ui.Text(c, "Built-in and in-use networks are protected.").FontSize(textSmall).TextColor(colDim)
					}
				})

				if a.networkBulkDeleteConfirm && removableCount > 0 {
					warn := fmt.Sprintf("Permanently delete %d user-defined network(s)?", removableCount)
					if builtinCount > 0 || inUseCount > 0 {
						warn += fmt.Sprintf(" %d protected network(s) will be skipped.", builtinCount+inUseCount)
					}
					confirmStrip(
						c.Key("bulk-n-del-confirm-strip"),
						warn,
						"Cancel",
						fmt.Sprintf("Delete %d Network(s)", removableCount),
						busy,
						func() { a.networkBulkDeleteConfirm = false },
						func() { a.bulkRemoveNetworks(selected) },
					)
				}
			})

			groupSection(c, "Selected Networks", func() {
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
							nameEl := ui.Text(c, n.Name).FontSize(textBody).FontWeight(500).TextColor(colText).SingleLine()
							if nameEl.Truncated() {
								nameEl.Tooltip(n.Name)
							}
							if n.Subnet != "" {
								ui.Text(c, n.Subnet).Font(monoFont).FontSize(textCaption).TextColor(colMuted).FontFeatures("tnum").SingleLine()
							}
						})
						ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
							if n.Driver != "" {
								ui.Text(c, n.Driver).FontSize(textCaption).TextColor(colMuted).SingleLine()
							}
							if n.Builtin {
								uiBadge(c.Key("bulk-n-builtin-"+n.Name), "Built-in", badgeNeutral)
							} else if n.RunningCount > 0 {
								ui.Textf(c, "%d running", n.RunningCount).FontSize(textCaption).TextColor(colMuted).FontFeatures("tnum").SingleLine()
							}
							if iconButtonSized(c.Key("bulk-n-desel-"+n.Name), iconClose, iconBtnSm, colDim, "Remove "+n.Name+" from selection", busy, 0).
								Tooltip("Remove from selection").
								Clicked() {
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
		Padding(0, inspectorToolbarPadX).
		Gap(12).
		Justify(ui.SpaceBetween).
		AlignItems(ui.Center).
		BorderWidth(0, 0, 1, 0).
		BorderColor(colHairline).
		DragWindow().
		Children(func() {
			ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(0).Children(func() {
				ui.Textf(c, "%d snapshots selected", len(selected)).
					FontSize(textBody).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
				ui.Textf(c, "%s total on disk", dokar.FormatStorageBytes(totalBytes)).
					FontSize(textCaption).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
			})
			if ghostButtonSized(c.Key("bulk-s-clear"), "Clear selection", colMuted, controlMd, busy).
				Tooltip("Exit multi-select (Esc)").
				Clicked() {
				a.exitSnapshotMultiSelect()
			}
		})

	if a.errorBanner != "" {
		a.viewErrorBanner(c)
	}

	ui.Scroll(c.Key("bulk-snapshots-scroll")).
		Grow(1).
		Padding(20, 24, 24, 24).
		Gap(16).
		Transition(inspectorEnterTransition(c)).
		Children(func() {
			if a.bulk != nil && a.bulk.page == PageSnapshots {
				viewBulkProgressCard(c, a.bulk)
			}

			groupSection(c, "Bulk Actions", func() {
				ui.Row(c).FillWidth().Padding(14, 16).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
					if dangerChipButtonSized(c.Key("bulk-s-delete"), iconTrash, fmt.Sprintf("Delete (%d)", len(selected)), controlMd, len(selected) == 0 || busy).
						Clicked() {
						a.snapshotBulkDeleteConfirm = true
					}
				})

				if a.snapshotBulkDeleteConfirm {
					confirmStrip(
						c.Key("bulk-s-del-confirm-strip"),
						fmt.Sprintf("Permanently delete %d snapshots (%s)? Saved memory and rootfs bundles will be removed.", len(selected), dokar.FormatStorageBytes(totalBytes)),
						"Cancel",
						fmt.Sprintf("Delete %d Snapshots", len(selected)),
						busy,
						func() { a.snapshotBulkDeleteConfirm = false },
						func() { a.bulkRemoveSnapshots(selected) },
					)
				}
			})

			groupSection(c, "Selected Snapshots", func() {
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
							nameEl := ui.Text(c, s.Info.Name).FontSize(textBody).FontWeight(500).TextColor(colText).SingleLine()
							if nameEl.Truncated() {
								nameEl.Tooltip(s.Info.Name)
							}
							inlineTokenRow(c, textCaption, colMuted,
								s.EffectiveSource(),
								dokar.FormatMemLimitMiB(s.EffectiveMemMiB()))
						})
						ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
							ui.Text(c, dokar.FormatStorageBytes(s.DiskBytes)).FontSize(textCaption).TextColor(colMuted).FontFeatures("tnum").SingleLine()
							if iconButtonSized(c.Key("bulk-s-desel-"+s.Info.Name), iconClose, iconBtnSm, colDim, "Remove "+s.Info.Name+" from selection", busy, 0).
								Tooltip("Remove from selection").
								Clicked() {
								a.deselectSnapshot(s.Info.Name)
							}
						})
					})
				}
			})
		})
}
