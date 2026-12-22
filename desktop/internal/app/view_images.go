package app

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// viewImagesListIsland renders Island 2 (296px Image List) matching 02 — Images and
// 05 — Images — Pulling in design/dokar-desktop.design.json.
func (a *App) viewImagesListIsland(c *ui.Context) {
	q := strings.TrimSpace(strings.ToLower(a.filterQuery))
	var filteredPulls []*pullJob
	for _, job := range a.pulls {
		if q != "" {
			hay := strings.ToLower(job.progress.RefInput + " " + job.progress.CanonicalRef)
			if !strings.Contains(hay, q) {
				continue
			}
		}
		filteredPulls = append(filteredPulls, job)
	}
	used, unused := a.splitFilteredImages(a.filterQuery)
	visibleLocalCount := len(used) + len(unused)

	ui.Column(c).
		Width(296).
		Shrink(0).
		FillHeight().
		Background(colPaneAlt).
		Border(1, colPaneLine).
		Radius(radiusPane).
		Clip().
		Children(func() {
			// 48px Images Header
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
							if iconButton(c.Key("expand-sidebar-img"), iconPanelLeft, 16, colIconMuted, "Show Sidebar").Clicked() {
								a.sidebarCollapsed = false
							}
						}
						ui.Column(c).Gap(0).Children(func() {
							ui.Text(c, "Images").FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
							if len(a.pulls) > 0 {
								inlineTokenRow(c, 11, colMuted,
									fmt.Sprintf("%d pulling", len(a.pulls)),
									fmt.Sprintf("%d local", len(a.imageStore.Images)))
							} else {
								inlineTokenRow(c, 11, colMuted,
									fmt.Sprintf("%d local", len(a.imageStore.Images)),
									dokar.FormatBytes(a.imageStore.TotalDiskBytes))
							}
						})
					})

					ui.Row(c).Gap(4).AlignItems(ui.Center).Children(func() {
						searchCol := colMuted
						if a.filterOpen {
							searchCol = colText
						}
						if iconButton(c.Key("images-search"), iconSearch, 16, searchCol, "Filter Images (⌘F)").Clicked() {
							a.filterOpen = !a.filterOpen
							if a.filterOpen {
								a.filterHandle.Focus()
							} else {
								a.filterQuery = ""
							}
						}
						if iconButton(c.Key("images-pull"), iconPlus, 16, colSecondary, "Pull Image (⌘N)").Clicked() {
							a.openPullSheet("")
						}
					})
				})

			if a.filterOpen {
				a.viewListFilterBar(c, "Filter images…")
			}

			if len(filteredPulls) == 0 && len(used) == 0 && len(unused) == 0 {
				ui.Column(c).Grow(1).Center().Padding(24).Gap(6).Children(func() {
					if q != "" {
						ui.Text(c, "No matching images").FontSize(13).TextColor(colMuted)
					} else {
						ui.Text(c, "No cached OCI images").FontSize(13).FontWeight(500).TextColor(colMuted)
						hint := ui.ButtonBase(c).Padding(4, 10).Radius(radiusSm).Cursor(ui.CursorPointer).Label("Pull an image")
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
							ui.Text(c, "+ Pull image…").FontSize(12).TextColor(fgCol)
						})
						if hint.Clicked() {
							a.openPullSheet("")
						}
					}
				})
			} else {
				ui.Scroll(c.Key("images-list")).Grow(1).Padding(8, 8, 8, 8).Children(func() {
					listCol := ui.Column(c.Key("images-rows")).FillWidth().Gap(4)
					a.imagesGlide.column(c, listCol, listRowGlideLook(), func(r *rowGlideSet) {
						if len(filteredPulls) > 0 {
							ui.Row(c).FillWidth().Padding(4, 12, 4, 12).AlignItems(ui.Center).Children(func() {
								ui.Text(c, "Pulling").FontSize(11).FontWeight(500).TextColor(colMuted).SingleLine()
							})
							for _, job := range filteredPulls {
								a.viewPullingRow(c, r, job)
							}
						}

						if len(used) > 0 || len(unused) > 0 {
							wrap := ui.Column(c).FillWidth().Gap(4)
							if len(filteredPulls) > 0 {
								wrap.Padding(8, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
							}
							wrap.Children(func() {
								if len(filteredPulls) > 0 {
									ui.Row(c).FillWidth().Padding(4, 12, 4, 12).AlignItems(ui.Center).Children(func() {
										ui.Text(c, "Local").FontSize(11).FontWeight(500).TextColor(colMuted).SingleLine()
									})
								}
								for _, img := range used {
									a.viewImageRow(c, r, img, false)
								}
								if len(unused) > 0 {
									uWrap := ui.Column(c).FillWidth().Gap(4)
									if len(used) > 0 {
										uWrap.Padding(8, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
									}
									uWrap.Children(func() {
										for _, img := range unused {
											a.viewImageRow(c, r, img, true)
										}
									})
								}
							})
						}
					})
				})
			}

			// 40px Storage / Prune Footer matching frames 02 & 05 in design/dokar-desktop.design.json
			if a.isImageMultiSelect() {
				viewSelectionFooter(
					c,
					"images",
					a.selectedImageCount(),
					visibleLocalCount,
					a.allVisibleImagesSelected(),
					a.isBusy(),
					a.selectAllVisibleImages,
					a.exitImageMultiSelect,
				)
			}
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
					if len(a.pulls) > 0 && a.imageStore.UnusedCount == 0 {
						ui.Textf(c, "%s on disk", dokar.FormatBytesDecimal(a.imageStore.TotalDiskBytes)).
							FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
						ui.Text(c, "linux/arm64").FontSize(11).FontWeight(400).TextColor(colDim).SingleLine()
					} else {
						ui.Textf(c, "%s unused", dokar.FormatBytes(a.imageStore.ReclaimableBytes)).
							FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
						pruneDisabled := a.imageStore.UnusedCount == 0 || a.isBusy()
						pruneBtn := ui.ButtonBase(c.Key("prune-images")).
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
							a.pruneUnusedImages()
						}
					}
				})
		})
}

func (a *App) viewPullingRow(c *ui.Context, r *rowGlideSet, job *pullJob) {
	p := job.progress
	selected := a.selectedPullID == job.id
	cancelClicked := false

	row := ui.Column(c.Key("pull-row-" + job.id)).
		FillWidth().
		Padding(12).
		Gap(8).
		Radius(radiusSm).
		Cursor(ui.CursorPointer)
	r.track(row)
	if selected {
		r.mark("pull:"+job.id, row)
	}
	rowHot := row.Hovered() || selected

	row.Children(func() {
		// Top line: image ref + right-aligned tabular % + x cancel button
		ui.Row(c).FillWidth().Gap(8).Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
			ui.Row(c).Grow(1).Shrink(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
				if !job.done && p.Phase != dokar.PullPhaseError {
					liveSpinner(c.Key("pull-row-spin-"+job.id), 11, 1.3, colSecondary)
				}
				refEl := ui.Text(c, p.RefInput).Grow(1).Shrink(1).MinWidth(0).FontSize(13).FontWeight(400).TextColor(colText).SingleLine()
				if refEl.Truncated() {
					refEl.Tooltip(p.RefInput)
				}
			})
			ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
				if p.Phase == dokar.PullPhaseError {
					ui.Text(c, "Failed").FontSize(11).FontWeight(500).TextColor(colDanger).SingleLine()
				} else if p.HasDeterminate {
					pct := int(math.Round(p.OverallPct))
					ui.Textf(c, "%d%%", pct).FontSize(11).FontWeight(500).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
				}
				xTip := "Cancel pull"
				if p.Phase == dokar.PullPhaseError {
					xTip = "Dismiss failed pull"
				}
				xBtn := ui.ButtonBase(c.Key("cancel-pull-" + job.id)).
					Size(20, 20).
					Radius(4).
					AlignItems(ui.Center).
					Justify(ui.Center).
					Cursor(ui.CursorPointer).
					Label(xTip).
					Tooltip(xTip)
				xBg := ui.Transparent
				xFg := colDim
				if selected {
					xFg = colMuted
				}
				if xBtn.Pressed() {
					xBg = colPaneLine
					xFg = colText
				} else if xBtn.Hovered() {
					xBg = colChip
					xFg = colText
				}
				visTarget := float32(0.55)
				if rowHot || xBtn.Hovered() {
					visTarget = 1.0
				}
				xBtn.Background(xBtn.AnimateColor("bg", xBg, buttonColorAnim(xBtn))).
					Opacity(xBtn.AnimateTo("vis", visTarget, hoverFadeAnim))
				xCol := xBtn.AnimateColor("fg", xFg, hoverColorAnim)
				applyButtonPress(c, xBtn, pressSmall, false)
				xBtn.Children(func() {
					ui.Icon(c, iconCloseBold).Size(12, 12).TextColor(xCol)
				})
				if xBtn.Clicked() {
					cancelClicked = true
				}
			})
		})

		// 4px rounded graphical progress bar
		if p.Phase == dokar.PullPhaseError {
			progressBar(c, 4, max(p.OverallPct, 8), false, colDanger)
		} else if !p.HasDeterminate {
			progressBar(c, 4, 0, true, colLayerCached)
		} else {
			progressBar(c, 4, p.OverallPct, false, colAccent)
		}

		// Single non-clipping status line
		statusCol := colMuted
		if p.Phase == dokar.PullPhaseResolve {
			statusCol = colDim
		} else if p.Phase == dokar.PullPhaseError {
			statusCol = colDanger
		}
		if p.Phase == dokar.PullPhaseDownload && p.BytesTotal > 0 && p.SpeedBPS >= 1000 {
			ui.Row(c).FillWidth().Gap(8).Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
				ui.Text(c, dokar.FormatBytesPairCompact(p.BytesDone, p.BytesTotal)).
					FontSize(11).FontWeight(400).TextColor(statusCol).FontFeatures("tnum").SingleLine()
				ui.Text(c, dokar.FormatSpeedDecimal(p.SpeedBPS)).
					FontSize(11).FontWeight(400).TextColor(colDim).FontFeatures("tnum").SingleLine().Shrink(0)
			})
		} else {
			stText := p.CompactStatusLine()
			stEl := ui.Text(c, stText).FillWidth().FontSize(11).FontWeight(400).TextColor(statusCol).FontFeatures("tnum").SingleLine()
			if stEl.Truncated() {
				stEl.Tooltip(stText)
			}
		}
	})

	if cancelClicked {
		if p.Phase == dokar.PullPhaseError {
			a.dismissPull(job.id)
		} else {
			a.cancelPull(job.id)
		}
		return
	}
	if r.clicked(row) {
		a.selectedPullID = job.id
		a.selectedImageRefs = nil
		a.imageBulkDeleteConfirm = false
		a.imageBulkDeleteForce = false
	}
}

func (a *App) viewImageRow(c *ui.Context, r *rowGlideSet, img dokar.ImageRecord, unused bool) {
	selected := a.isImageSelected(img.CanonicalRef)
	row := ui.Row(c.Key(img.CanonicalRef)).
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
		r.mark("img:"+img.CanonicalRef, row)
	}

	repoTarget := colText
	fw := 500
	if selected {
		fw = 600
	} else if unused {
		repoTarget = colMuted
	}
	repoCol := row.AnimateColor("repo", repoTarget, hoverColorAnim)

	subTarget := colMuted
	if unused && !selected {
		subTarget = colDim
	}
	subCol := row.AnimateColor("sub", subTarget, hoverColorAnim)

	szTarget := colMuted
	if selected {
		szTarget = colSecondary
	}
	szCol := row.AnimateColor("sz", szTarget, hoverColorAnim)

	row.Children(func() {
		ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
			repoEl := ui.Text(c, img.DisplayName).FontSize(13).FontWeight(fw).TextColor(repoCol).SingleLine()
			if repoEl.Truncated() {
				repoEl.Tooltip(img.DisplayRef)
			}

			tagText := img.Tag
			if tagText == "" {
				tagText = "latest"
			}
			if unused && !selected {
				ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, tagText).Shrink(1).MinWidth(0).FontSize(11).FontWeight(400).TextColor(subCol).SingleLine()
					inlineDivider(c)
					ui.Text(c, "Unused").FontSize(11).FontWeight(400).TextColor(colDim).SingleLine().Shrink(0)
				})
			} else if img.RunningCount > 0 {
				ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, tagText).Shrink(1).MinWidth(0).FontSize(11).FontWeight(400).TextColor(subCol).SingleLine()
					inlineDivider(c)
					ui.Textf(c, "%d running", img.RunningCount).FontSize(11).FontWeight(400).TextColor(colSecondary).FontFeatures("tnum").SingleLine().Shrink(0)
				})
			} else {
				ui.Text(c, tagText).FontSize(11).FontWeight(400).TextColor(subCol).FontFeatures("tnum").SingleLine()
			}
		})

		ui.Text(c, dokar.FormatBytes(img.TotalDiskBytes)).
			FontSize(11).FontWeight(400).TextColor(szCol).FontFeatures("tnum").SingleLine()
	})

	if r.clicked(row) {
		a.handleImageRowClick(img.CanonicalRef, row.ClickModifiers())
	}
}

// viewImageInspectorIsland renders Island 3 (Image or Live Pull Inspector) matching frames 02 & 05.
func (a *App) viewImageInspectorIsland(c *ui.Context) {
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
			if job := a.selectedPull(); job != nil {
				a.viewPullInspectorContent(c, job)
				return
			}

			if a.isImageMultiSelect() {
				a.viewImagesBulkInspector(c)
				return
			}

			img := a.selectedImage()
			if img == nil {
				ui.Column(c).Grow(1).Center().Gap(8).Padding(32).Children(func() {
					ui.Text(c, "No OCI image selected").FontSize(14).FontWeight(500).TextColor(colMuted)
					ui.Text(c, "Pull an OCI image with + or run a container with ⌘N.").FontSize(12.5).TextColor(colDim)
					ui.Box(c).Height(6)
					if primaryCTA(c, "Pull Image…").Clicked() {
						a.openPullSheet("")
					}
				})
				return
			}

			// 48px Image Detail Toolbar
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
					ui.Text(c, img.DisplayRef).Grow(1).FontSize(13).FontWeight(600).TextColor(colText).SingleLine()

					ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
						if a.busyAction != "" {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
								liveSpinner(c.Key("img-busy-spin"), 12, 1.4, colMuted)
								ui.Text(c, a.busyAction).FontSize(11.5).TextColor(colMuted).SingleLine()
							})
						}
						if iconChipButton(c.Key("img-run"), iconPlay, "Run").Clicked() {
							a.openRunSheet(img.DisplayRef)
						}
						if iconButton(c.Key("img-delete"), iconTrash, 16, colMuted, "Delete image").Disabled(a.isBusy()).Clicked() {
							a.removeImage(img.CanonicalRef)
						}
					})
				})

			if a.errorBanner != "" {
				a.viewErrorBanner(c)
			}

			plat := "linux/arm64"
			if img.Config.OS != "" && img.Config.Architecture != "" {
				plat = img.Config.OS + "/" + img.Config.Architecture
			}

			ui.Scroll(c.Key("img-detail-"+img.CanonicalRef)).Grow(1).Padding(20, 24, 24, 24).Gap(16).Transition(inspectorEnterTransition(c)).Children(func() {
				// 1. Image Overview Group
				groupCard(c, func() {
					groupKVRow(c, "Digest", img.ManifestDigest, true, false)
					groupKVRow(c, "Architecture", plat, false, true)
					groupKVRow(c, "Size", dokar.FormatBytes(img.TotalDiskBytes), false, true)
					groupCustomRow(c, "Used by", true, func() {
						if len(img.UsedBy) == 0 {
							ui.Text(c, "Unused").FontSize(13).TextColor(colDim)
							return
						}
						ui.Row(c).Wrap().Gap(6).Justify(ui.End).AlignItems(ui.Center).Children(func() {
							for _, cont := range img.UsedBy {
								cRec := cont
								btn := ui.ButtonBase(c.Key("usedby-" + cRec.ID)).
									Padding(3, 8).
									Gap(5).
									Radius(6).
									AlignItems(ui.Center).
									Cursor(ui.CursorPointer).
									Label("Open logs for " + cRec.Name).
									Tooltip("Jump to " + cRec.Name + " logs")
								bBg := colChip
								bBorder := colChipLine
								bIc := colMuted
								if btn.Pressed() {
									bBg = colPaneLine
									bBorder = colFocusRing
									bIc = colText
								} else if btn.Hovered() {
									bBg = colChipHover
									bBorder = colFocusRing
									bIc = colText
								}
								btn.Background(btn.AnimateColor("bg", bBg, buttonColorAnim(btn))).
									Border(1, btn.AnimateColor("border", bBorder, hoverColorAnim))
								icCol := btn.AnimateColor("ic", bIc, hoverColorAnim)
								applyButtonPress(c, btn, pressChip, false)
								btn.Children(func() {
									tc := colText
									if !cRec.IsRunning() {
										tc = colSecondary
									}
									ui.Text(c, cRec.Name).FontSize(12).FontWeight(500).TextColor(tc).SingleLine()
									ui.Icon(c, iconArrowUR).Size(11, 11).TextColor(icCol)
								})
								if btn.Clicked() {
									a.page = PageContainers
									a.selectContainer(cRec.ID)
									a.containerTab = TabLogs
								}
							}
						})
					})
				})

				// 2. Dokar Disk Breakdown Group (OCI blobs vs materialized ext2 cache)
				groupSection(c, "Disk breakdown", func() {
					total := img.TotalDiskBytes
					blobsPct := float32(100)
					rootfsPct := float32(0)
					if total > 0 {
						blobsPct = float32(img.BlobsBytes) * 100 / float32(total)
						rootfsPct = 100 - blobsPct
					}
					ui.Box(c).FillWidth().Padding(12, 16).Children(func() {
						ui.Row(c).FillWidth().Height(6).Radius(3).Clip().Background(colHairline).Gap(1).Children(func() {
							bBox := ui.Box(c.Key("img-bar-blobs")).FillHeight().Background(colBarBlobs)
							bw := bBox.AnimateTo("pct", blobsPct, progressBarAnim)
							if bw > 0.01 {
								bBox.WidthPercent(bw)
							} else {
								bBox.Width(0)
							}
							rBox := ui.Box(c.Key("img-bar-rootfs")).FillHeight().Background(colBarRootfs)
							rw := rBox.AnimateTo("pct", rootfsPct, progressBarAnim)
							if rw > 0.01 {
								rBox.WidthPercent(rw)
							} else {
								rBox.Width(0)
							}
						})
					})
					groupCustomRow(c, "OCI Blobs", true, func() {
						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							ui.Box(c).Size(7, 7).Radius(2).Background(colBarBlobs)
							ui.Text(c, dokar.FormatBytes(img.BlobsBytes)).FontSize(13).TextColor(colText).FontFeatures("tnum")
						})
					})
					rootfsVal := "Not materialized yet"
					if img.RootfsCached {
						rootfsVal = dokar.FormatBytes(img.RootfsBytes)
					}
					groupCustomRow(c, "ext2 Cache", true, func() {
						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							ui.Box(c).Size(7, 7).Radius(2).Background(colBarRootfs)
							ui.Text(c, rootfsVal).FontSize(13).TextColor(colText).FontFeatures("tnum")
						})
					})
				})

				// 3. Image Config Group
				groupCard(c, func() {
					ep := "—"
					if len(img.Config.Entrypoint) > 0 {
						ep = strings.Join(img.Config.Entrypoint, " ")
					}
					cmdStr := "—"
					if len(img.Config.Cmd) > 0 {
						cmdStr = strings.Join(img.Config.Cmd, " ")
					}
					wd := img.Config.WorkingDir
					if wd == "" {
						wd = "/"
					}
					groupKVRow(c, "Entrypoint", ep, true, false)
					groupKVRow(c, "Command", cmdStr, true, true)
					groupKVRow(c, "Workdir", wd, true, true)
					if img.Config.User != "" {
						groupKVRow(c, "User", img.Config.User, true, true)
					}
					if len(img.Config.Env) > 0 {
						for i, e := range img.Config.Env {
							k, v, hasEq := strings.Cut(e, "=")
							if hasEq {
								groupKVRow(c.Key(fmt.Sprintf("img-env-%d", i)), k, v, true, true)
							} else {
								groupKVRow(c.Key(fmt.Sprintf("img-env-%d", i)), "Env", e, true, true)
							}
						}
					}
				})

				// 4. Layers Table Section
				if len(img.Layers) > 0 {
					groupSection(c, "Layers", func() {
						ui.Row(c).FillWidth().Height(36).Padding(0, 16).Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
							ui.Text(c, "Layer").FontSize(11).FontWeight(500).TextColor(colMuted)
							ui.Text(c, "Size").FontSize(11).FontWeight(500).TextColor(colMuted)
						})
						for i, layer := range img.Layers {
							ui.Row(c.Key(fmt.Sprintf("layer-%d", i))).
								FillWidth().
								Height(40).
								Padding(0, 16).
								Gap(12).
								Justify(ui.SpaceBetween).
								AlignItems(ui.Center).
								BorderWidth(1, 0, 0, 0).
								BorderColor(colHairline).
								Children(func() {
									ui.Text(c, layer.Digest).Grow(1).Font(monoFont).FontSize(12).TextColor(colText).SingleLine().Selectable()
									ui.Text(c, dokar.FormatBytes(layer.SizeBytes)).FontSize(13).TextColor(colMuted).FontFeatures("tnum").SingleLine()
								})
						}
					})
				}
			})
		})
}

// viewPullInspectorContent renders the right-pane live pull inspector matching 05 — Images — Pulling.
func (a *App) viewPullInspectorContent(c *ui.Context, job *pullJob) {
	p := job.progress
	isErr := p.Phase == dokar.PullPhaseError

	// 48px Pull Detail Toolbar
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
				ui.Text(c, p.RefInput).FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
				fromLbl := "Pulling from " + p.RegistryLabel
				if isErr {
					fromLbl = "Pull failed from " + p.RegistryLabel
				}
				inlineTokenRow(c, 11, colMuted, fromLbl, "linux/arm64")
			})

			ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
				if isErr {
					if quietButton(c.Key("pull-dismiss"), "Dismiss").Clicked() {
						a.dismissPull(job.id)
					}
					if primaryCTA(c.Key("pull-retry"), "Retry").Height(28).Padding(0, 12).Clicked() {
						a.retryPull(job.id)
					}
				} else {
					cancelBtn := ui.ButtonBase(c.Key("pull-inspector-cancel")).
						Height(28).
						Padding(0, 12).
						Radius(radiusSm).
						AlignItems(ui.Center).
						Justify(ui.Center).
						Cursor(ui.CursorPointer).
						Label("Cancel")
					cBg := colChip
					cBorder := colChipLine
					cFg := colSecondary
					if cancelBtn.Pressed() {
						cBg = colPaneLine
						cBorder = colFocusRing
						cFg = colText
					} else if cancelBtn.Hovered() {
						cBg = colChipHover
						cBorder = colFocusRing
						cFg = colText
					}
					cancelBtn.Background(cancelBtn.AnimateColor("bg", cBg, buttonColorAnim(cancelBtn))).
						Border(1, cancelBtn.AnimateColor("border", cBorder, hoverColorAnim))
					tc := cancelBtn.AnimateColor("fg", cFg, hoverColorAnim)
					applyButtonPress(c, cancelBtn, pressChip, false)
					cancelBtn.Children(func() {
						ui.Text(c, "Cancel").FontSize(13).FontWeight(500).TextColor(tc).SingleLine()
					})
					if cancelBtn.Clicked() {
						a.cancelPull(job.id)
					}
				}
			})
		})

	// Pull Inspector Body
	ui.Scroll(c.Key("pull-detail-" + job.id)).Grow(1).Padding(20, 24, 24, 24).Gap(20).Transition(inspectorEnterTransition(c)).Children(func() {
		// 1. Overall Progress Card (#16161A, radius 12, 1px #25252B)
		groupCard(c, func() {
			ui.Column(c).FillWidth().Padding(16).Gap(12).Children(func() {
				// Top row: Phase Heading + Overall Percent
				ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Baseline).Children(func() {
					headingCol := colText
					if isErr {
						headingCol = colDanger
					}
					ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
						if !job.done && !isErr {
							liveSpinner(c.Key("pull-insp-spin-"+job.id), 13, 1.5, colAccent)
						}
						ui.Text(c, p.PhaseHeading()).FontSize(13).FontWeight(600).TextColor(headingCol).SingleLine()
					})
					if isErr {
						ui.Text(c, "Error").FontSize(13).FontWeight(500).TextColor(colDanger).SingleLine()
					} else if p.HasDeterminate {
						ui.Textf(c, "%d%%", int(math.Round(p.OverallPct))).
							FontSize(15).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
					} else {
						ui.Text(c, "—").FontSize(15).FontWeight(600).TextColor(colDim).SingleLine()
					}
				})

				// 8px Overall Progress Track
				if isErr {
					progressBar(c, 8, max(p.OverallPct, 6), false, colDanger)
				} else if !p.HasDeterminate {
					progressBar(c, 8, 0, true, colLayerCached)
				} else {
					progressBar(c, 8, p.OverallPct, false, colAccent)
				}

				// 3-Phase Stepper: 1. Resolve > 2. Download > 3. Build rootfs
				ui.Row(c).FillWidth().Gap(12).AlignItems(ui.Center).Children(func() {
					resolveState := stepActive
					downloadState := stepPending
					rootfsState := stepPending
					switch p.Phase {
					case dokar.PullPhaseDownload:
						resolveState = stepDone
						downloadState = stepActive
					case dokar.PullPhaseBuildRootfs:
						resolveState = stepDone
						downloadState = stepDone
						rootfsState = stepActive
					case dokar.PullPhaseDone:
						resolveState = stepDone
						downloadState = stepDone
						rootfsState = stepDone
					}
					viewPullPhaseStep(c, "1. Resolve", iconCheckBold, resolveState)
					ui.Icon(c, iconChevronR).Size(12, 12).TextColor(colDim)
					viewPullPhaseStep(c, "2. Download", iconArrowDown, downloadState)
					ui.Icon(c, iconChevronR).Size(12, 12).TextColor(colDim)
					viewPullPhaseStep(c, "3. Build rootfs", iconHardDrive, rootfsState)
				})
			})

			// 40px Hairline-Separated Telemetry Row
			ui.Row(c).
				FillWidth().
				Height(40).
				Padding(0, 16).
				Gap(12).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				BorderWidth(1, 0, 0, 0).
				BorderColor(colHairline).
				Children(func() {
					ui.Row(c).Gap(20).AlignItems(ui.Center).Children(func() {
						if p.BytesTotal > 0 {
							ui.Text(c, dokar.FormatBytesPairOf(p.BytesDone, p.BytesTotal)).
								FontSize(11).FontWeight(500).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
						} else {
							ui.Text(c, p.StatusNote).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
						}
						if p.SpeedBPS >= 1000 && p.Phase == dokar.PullPhaseDownload {
							ui.Text(c, dokar.FormatSpeedDecimal(p.SpeedBPS)).
								FontSize(11).FontWeight(400).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
						}
						if cur, tot := p.ActiveLayerDisplay(); tot > 0 {
							if p.Phase == dokar.PullPhaseBuildRootfs && p.StatusNote != "" {
								ui.Text(c, p.StatusNote).FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
							} else {
								ui.Textf(c, "Layer %d of %d", cur, tot).
									FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
							}
						}
					})
					elapsed := time.Since(p.StartedAt)
					if job.done {
						elapsed = p.UpdatedAt.Sub(p.StartedAt)
					}
					ui.Text(c, dokar.FormatElapsedMMSS(elapsed)).
						FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
				})
		})

		// Error detail card if failed
		if isErr && p.Error != "" {
			groupCard(c, func() {
				ui.Row(c).FillWidth().Padding(12, 16).Gap(12).AlignItems(ui.Center).Children(func() {
					ui.Text(c, p.Error).Grow(1).FontSize(12.5).TextColor(colDanger).Selectable()
				})
			})
		}

		// 2. Layers Card (Digest | Progress | Status across all 5 layer states)
		groupSection(c, "Layers", func() {
			ui.Row(c).FillWidth().Height(36).Padding(0, 16).Gap(16).AlignItems(ui.Center).Children(func() {
				ui.Text(c, "Digest").Width(96).Shrink(0).FontSize(11).FontWeight(500).TextColor(colDim).SingleLine()
				ui.Text(c, "Progress").Grow(1).FontSize(11).FontWeight(500).TextColor(colDim).SingleLine()
				ui.Row(c).Width(132).Shrink(0).Justify(ui.End).Children(func() {
					ui.Text(c, "Status").FontSize(11).FontWeight(500).TextColor(colDim).SingleLine()
				})
			})

			if len(p.Layers) == 0 {
				ui.Row(c).FillWidth().Height(40).Padding(0, 16).AlignItems(ui.Center).BorderWidth(1, 0, 0, 0).BorderColor(colHairline).Children(func() {
					msg := "Waiting for manifest descriptors…"
					if isErr {
						msg = "No layers downloaded."
					}
					ui.Text(c, msg).FontSize(12).TextColor(colDim).SingleLine()
				})
				return
			}

			for i, l := range p.Layers {
				layer := l
				ui.Row(c.Key(fmt.Sprintf("pull-layer-%d-%s", i, layer.ShortDigest))).
					FillWidth().
					Height(40).
					Padding(0, 16).
					Gap(16).
					AlignItems(ui.Center).
					BorderWidth(1, 0, 0, 0).
					BorderColor(colHairline).
					Children(func() {
						dig := layer.ShortDigest
						if dig == "" {
							dig = fmt.Sprintf("layer-%d", i+1)
						}
						ui.Text(c, dig).Width(96).Shrink(0).Font(monoFont).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()

						// Per-layer 4px progress bar
						ui.Box(c).Grow(1).Shrink(1).MinWidth(0).Children(func() {
							switch layer.Status {
							case dokar.LayerCached:
								progressBar(c, 4, 100, false, colLayerCached)
							case dokar.LayerDone:
								progressBar(c, 4, 100, false, colLayerDone)
							case dokar.LayerVerifying:
								progressBar(c, 4, 100, false, colLayerVerify)
							case dokar.LayerDownloading:
								progressBar(c, 4, layer.Fraction()*100, false, colAccent)
							default: // LayerQueued
								progressBar(c, 4, 0, false, colAccent)
							}
						})

						// Right-aligned tabular status
						stState, stSize, stCol, stWeight := formatLayerStatus(layer)
						ui.Row(c).Width(132).Shrink(0).Gap(6).Justify(ui.End).AlignItems(ui.Center).Children(func() {
							ui.Text(c, stState).FontSize(11).FontWeight(stWeight).TextColor(stCol).FontFeatures("tnum").SingleLine()
							if stSize != "" {
								inlineDivider(c)
								ui.Text(c, stSize).FontSize(11).FontWeight(400).TextColor(stCol).FontFeatures("tnum").SingleLine()
							}
						})
					})
			}
		})
	})
}

type pullStepState int

const (
	stepPending pullStepState = iota
	stepActive
	stepDone
)

func viewPullPhaseStep(c *ui.Context, label string, activeIcon *ui.SVG, st pullStepState) {
	row := ui.Row(c.Key("step-" + label)).Gap(4).AlignItems(ui.Center)
	ic := activeIcon
	icTarget := colDim
	txtTarget := colDim
	fw := 400
	switch st {
	case stepDone:
		ic = iconCheckBold
		icTarget = colSecondary
		txtTarget = colSecondary
		fw = 500
	case stepActive:
		icTarget = colAccent
		txtTarget = colText
		fw = 600
	}
	icCol := row.AnimateColor("ic", icTarget, hoverColorAnim)
	txtCol := row.AnimateColor("txt", txtTarget, hoverColorAnim)
	row.Children(func() {
		ui.Icon(c, ic).Size(12, 12).TextColor(icCol)
		ui.Text(c, label).FontSize(11).FontWeight(fw).TextColor(txtCol).SingleLine()
	})
}

func formatLayerStatus(l dokar.LayerProgress) (state, size string, col ui.Color, fw int) {
	switch l.Status {
	case dokar.LayerCached:
		if l.BytesTotal > 0 {
			return "Cached", dokar.FormatBytesDecimal(l.BytesTotal), colDim, 400
		}
		return "Cached", "", colDim, 400
	case dokar.LayerDone:
		sz := l.BytesDone
		if sz == 0 {
			sz = l.BytesTotal
		}
		if sz > 0 {
			return "Done", dokar.FormatBytesDecimal(sz), colMuted, 400
		}
		return "Done", "", colMuted, 400
	case dokar.LayerVerifying:
		sz := l.BytesDone
		if sz == 0 {
			sz = l.BytesTotal
		}
		if sz > 0 {
			return "Verifying", dokar.FormatBytesDecimal(sz), colSecondary, 400
		}
		return "Verifying…", "", colSecondary, 400
	case dokar.LayerDownloading:
		if l.BytesTotal > 0 {
			return dokar.FormatBytesPairCompact(l.BytesDone, l.BytesTotal), "", colText, 500
		}
		return dokar.FormatBytesDecimal(l.BytesDone), "", colText, 500
	default: // LayerQueued
		if l.BytesTotal > 0 {
			return "Queued", dokar.FormatBytesDecimal(l.BytesTotal), colDim, 400
		}
		return "Queued", "", colDim, 400
	}
}