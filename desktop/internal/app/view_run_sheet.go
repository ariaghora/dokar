package app

import (
	"fmt"
	"math"
	"strings"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// viewRunSheet renders the 04 — Run Container modal sheet matching design/dokar-desktop.design.json.
func (a *App) viewRunSheet(c *ui.Context) {
	ui.DialogBase(c, &a.runSheetOpen, func(backdrop, panel ui.Element) {
		applyModalSheetMotion(c, backdrop, panel)
		panel.
			Width(600).
			MaxHeight(680).
			Padding(0).
			Gap(0).
			Radius(radiusPane).
			Background(colPane).
			Border(1, colPaneLine).
			Clip().
			Shadow(0, 20, 56, 0, ui.RGBA(0, 0, 0, 0.58))

		fromSnap := strings.TrimSpace(a.runFromSnapshot) != ""

		// 48px Sheet Header
		ui.Row(c).
			FillWidth().
			Height(48).
			Padding(0, 12, 0, 20).
			Justify(ui.SpaceBetween).
			AlignItems(ui.Center).
			BorderWidth(0, 0, 1, 0).
			BorderColor(colHairline).
			Children(func() {
				title := "Run Container"
				if fromSnap {
					title = "Launch from Snapshot"
				}
				ui.Text(c, title).FontSize(15).FontWeight(600).TextColor(colText)
				if iconButton(c.Key("sheet-close"), iconClose, 16, colMuted, "Close").Clicked() {
					if a.runSubmitting {
						a.cancelRunSheet()
					}
					a.runSheetOpen = false
				}
			})

		trimmedImg := strings.TrimSpace(a.runImage)
		imgUncached := !fromSnap && trimmedImg != "" && !dokar.IsImageCached(trimmedImg, a.imageStore)

		// Sheet Body
		ui.Scroll(c.Key("run-sheet-body")).Shrink(1).Padding(16, 20, 16, 20).Gap(12).Children(func() {
			// Group 1: Snapshot / Image & Command
			groupCard(c, func() {
				if fromSnap {
					sheetFieldRow(c, "Snapshot", false, func() {
						ui.Row(c).Grow(1).Gap(8).Justify(ui.SpaceBetween).AlignItems(ui.Center).Children(func() {
							ui.Text(c, a.runFromSnapshot).Font(monoFont).FontSize(12.5).FontWeight(500).TextColor(colText).SingleLine()
							if a.runFromSnapshotMeta != nil {
								inlineTokenRow(c, 11, colMuted,
									a.runFromSnapshotMeta.EffectiveSource(),
									dokar.FormatMemLimitMiB(a.runFromSnapshotMeta.EffectiveMemMiB()),
									fmt.Sprintf("%d vCPU", a.runFromSnapshotMeta.EffectiveVCPUs()))
							}
						})
					})
				} else {
					// Image row (focused immediately, with quiet "Not cached" hint when absent locally)
					sheetFieldRow(c, "Image", false, func() {
						ui.Row(c).Grow(1).Gap(8).AlignItems(ui.Center).Children(func() {
							imgIn := sheetTextInput(c, "run-image", &a.runImage, "alpine, alpine:3.21, nginx:alpine…", false, true).
								Disabled(a.runSubmitting)
							if imgIn.Submitted() && !a.runSubmitting {
								a.submitRunSheet()
							}
							if imgUncached {
								ui.Text(c, "Not cached").FontSize(11).FontWeight(400).TextColor(colDim).SingleLine().Shrink(0)
							}
						})
					})

					// Quick-pick local cached images (quiet inline chips if available)
					suggestions := a.localImageSuggestions()
					if len(suggestions) > 0 {
						ui.Row(c).
							FillWidth().
							Padding(0, 16, 10, 124).
							Gap(6).
							Wrap().
							Children(func() {
								maxShow := min(len(suggestions), 6)
								for _, ref := range suggestions[:maxShow] {
									r := ref
									active := strings.TrimSpace(a.runImage) == r
									chip := ui.ButtonBase(c.Key("pick-" + r)).
										Height(22).
										Padding(0, 8).
										Radius(6).
										Cursor(ui.CursorPointer).
										Label("Use " + r)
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
										ui.Text(c, r).Font(monoFont).FontSize(11).TextColor(tc).SingleLine()
									})
									if chip.Clicked() {
										a.runImage = r
									}
								}
							})
					}
				}

				// Command row
				sheetFieldRow(c, "Command", true, func() {
					cmdIn := sheetTextInput(c, "run-cmd", &a.runCommand, "Optional (e.g. httpd -f -p 80)", false, fromSnap).
						Disabled(a.runSubmitting)
					if cmdIn.Submitted() && !a.runSubmitting {
						a.submitRunSheet()
					}
				})
			})

			// Group 2: Runtime (Rootfs white-pill selector; hidden for snapshots which always restore isolated CoW)
			if !fromSnap {
				groupCard(c, func() {
					ui.Row(c).
						FillWidth().
						MinHeight(48).
						Padding(8, 16).
						Gap(12).
						AlignItems(ui.Center).
						Children(func() {
							ui.Text(c, "Rootfs").Width(96).Shrink(0).FontSize(13).TextColor(colMuted).SingleLine()
							pillTabTrack(c.Key("run-rootfs"), colPane, &a.runRootfsMode, "Ephemeral", "Read-only", "Persistent")
						})
				})
			}

			// Group 3: Ports & Mount
			groupCard(c, func() {
				sheetFieldRow(c, "Ports", false, func() {
					sheetTextInput(c, "run-ports", &a.runPorts, "8080:80", false, false).Disabled(a.runSubmitting)
				})
				if !fromSnap {
					sheetFieldRow(c, "Mount", true, func() {
						sheetTextInput(c, "run-mount", &a.runMounts, "/host/dir:/workspace", false, false).Disabled(a.runSubmitting)
					})
				}
			})

			// More options disclosure (Name, vCPU/Memory for image runs, Env)
			ui.Collapsible(c.Key("run-more"), "More options", &a.runMoreOpen, func() {
				ui.Box(c).FillWidth().Padding(8, 0, 0, 0).Children(func() {
					groupCard(c, func() {
						sheetFieldRow(c, "Name", false, func() {
							sheetTextInput(c, "run-name", &a.runName, "auto-generated", false, false)
						})
						if !fromSnap {
							sheetFieldRow(c, "vCPU", true, func() {
								sheetTextInput(c, "run-vcpus", &a.runVCPUs, fmt.Sprintf("%d", a.prefs.DefaultVCPUs), true, false)
							})
							sheetFieldRow(c, "Memory", true, func() {
								ui.Row(c).Grow(1).Gap(8).AlignItems(ui.Center).Children(func() {
									sheetTextInput(c, "run-mem", &a.runMemMiB, fmt.Sprintf("%d", a.prefs.DefaultMemoryMiB), true, false)
									ui.Text(c, "MiB").FontSize(12).TextColor(colMuted).Shrink(0)
								})
							})
						}
						ui.Row(c).
							FillWidth().
							Padding(10, 16).
							Gap(12).
							AlignItems(ui.Start).
							BorderWidth(1, 0, 0, 0).
							BorderColor(colHairline).
							Children(func() {
								ui.Text(c, "Env").Width(96).Shrink(0).Padding(6, 0, 0, 0).FontSize(13).TextColor(colMuted).SingleLine()
								ui.TextArea(c.Key("run-env"), &a.runEnv).
									Grow(1).
									Height(60).
									Font(monoFont).
									FontSize(12).
									Placeholder("KEY=VALUE (one per line)").
									Label("Environment Variables")
							})
					})
				})
			})

			// Live copyable CLI Preview well (#131317, radius 12, copy icon button)
			preview := dokar.FormatRunCommand(a.currentRunSpec())
			ui.Row(c).
				FillWidth().
				Padding(12, 16).
				Gap(12).
				Radius(radiusMd).
				AlignItems(ui.Center).
				Background(colTerminal).
				Border(1, colGroupLine).
				Children(func() {
					ui.Text(c, preview).Grow(1).Font(monoFont).FontSize(11).LineHeight(1.48).TextColor(colMuted).Selectable()
					ic := iconCopy
					icCol := colMuted
					tip := "Copy command"
					if a.isCopied("sheet-preview") {
						ic = iconCheck
						icCol = colText
						tip = "Copied"
					}
					if iconButton(c.Key("copy-preview"), ic, 14, icCol, tip).Clicked() {
						a.copyWithFeedback("sheet-preview", preview)
					}
				})

			if a.runError != "" {
				ui.Text(c, a.runError).FontSize(12).TextColor(colDanger)
			}
		})

		// Footer: 76px Live Pull Progress Footer (frame 07) while pulling an uncached image,
		// or standard 56px Cancel + Run footer otherwise.
		if a.runSubmitting && a.runPullProgress != nil {
			p := *a.runPullProgress
			ui.Row(c).
				FillWidth().
				Height(76).
				Padding(16, 20, 16, 20).
				Gap(16).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				BorderWidth(1, 0, 0, 0).
				BorderColor(colHairline).
				Children(func() {
					ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(8).Children(func() {
						ui.Row(c).FillWidth().Gap(8).Justify(ui.SpaceBetween).AlignItems(ui.Baseline).Children(func() {
							phaseTitle, phaseDetail := formatRunPullPhaseLabel(p)
							ui.Row(c).Grow(1).Shrink(1).MinWidth(0).Gap(6).AlignItems(ui.Center).Children(func() {
								liveSpinner(c.Key("run-pull-spin"), 12, 1.4, colAccent)
								ui.Text(c, phaseTitle).Shrink(1).MinWidth(0).FontSize(13).FontWeight(400).TextColor(colText).SingleLine()
								if phaseDetail != "" {
									inlineDivider(c)
									ui.Text(c, phaseDetail).FontSize(12).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine().Shrink(0)
								}
							})
							bytesPart, pctPart := formatRunPullMetric(p)
							if bytesPart != "" || pctPart != "" {
								ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
									if bytesPart != "" {
										ui.Text(c, bytesPart).FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
									}
									if bytesPart != "" && pctPart != "" {
										inlineDivider(c)
									}
									if pctPart != "" {
										ui.Text(c, pctPart).FontSize(11).FontWeight(500).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
									}
								})
							}
						})
						if !p.HasDeterminate {
							progressBar(c, 4, 0, true, colLayerCached)
						} else {
							progressBar(c, 4, p.OverallPct, false, colAccent)
						}
					})

					cancelBtn := ui.ButtonBase(c.Key("sheet-cancel-pull")).
						Height(32).
						Padding(0, 16).
						Radius(radiusSm).
						AlignItems(ui.Center).
						Justify(ui.Center).
						Cursor(ui.CursorPointer).
						Shrink(0).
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
						a.cancelRunSheet()
					}
				})
		} else {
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
					cancelBtn := ui.ButtonBase(c.Key("sheet-cancel")).
						Height(32).
						Padding(0, 16).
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
						if a.runSubmitting {
							a.cancelRunSheet()
						} else {
							a.runSheetOpen = false
						}
					}

					runLbl := "Run"
					if fromSnap {
						runLbl = "Launch"
					}
					if a.runSubmitting {
						runLbl = "Starting…"
						if fromSnap {
							runLbl = "Launching…"
						}
					}
					if primaryCTA(c.Key("sheet-run"), runLbl).Disabled(a.runSubmitting || (!fromSnap && trimmedImg == "")).Clicked() {
						a.submitRunSheet()
					}
				})
		}
	})
}

func formatRunPullPhaseLabel(p dokar.PullProgress) (title, detail string) {
	switch p.Phase {
	case dokar.PullPhaseResolve:
		return fmt.Sprintf("Pulling %s", p.RefInput), p.StatusNote
	case dokar.PullPhaseBuildRootfs:
		if p.StatusNote != "" {
			return fmt.Sprintf("Building %s", p.RefInput), p.StatusNote
		}
		return fmt.Sprintf("Building rootfs for %s…", p.RefInput), ""
	case dokar.PullPhaseDone:
		return fmt.Sprintf("Starting %s…", p.RefInput), ""
	default:
		if cur, tot := p.ActiveLayerDisplay(); tot > 0 {
			return fmt.Sprintf("Pulling %s", p.RefInput), fmt.Sprintf("Layer %d of %d", cur, tot)
		}
		return fmt.Sprintf("Pulling %s…", p.RefInput), ""
	}
}

func formatRunPullMetric(p dokar.PullProgress) (bytesPart, pctPart string) {
	if p.HasDeterminate && p.BytesTotal > 0 {
		return dokar.FormatBytesPairCompact(p.BytesDone, p.BytesTotal), fmt.Sprintf("%d%%", int(math.Round(p.OverallPct)))
	}
	if p.HasDeterminate {
		return "", fmt.Sprintf("%d%%", int(math.Round(p.OverallPct)))
	}
	return "", ""
}

func sheetFieldRow(c *ui.Context, label string, topDivider bool, field func()) {
	row := ui.Row(c).
		FillWidth().
		MinHeight(40).
		Padding(6, 16).
		Gap(12).
		AlignItems(ui.Center)
	if topDivider {
		row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
	}
	row.Children(func() {
		ui.Text(c, label).Width(96).Shrink(0).FontSize(13).FontWeight(400).TextColor(colMuted).SingleLine()
		field()
	})
}

func sheetTextInput(c *ui.Context, key string, val *string, placeholder string, mono, autoFocus bool) ui.Element {
	in := ui.TextInputBase(c.Key(key), val).
		Grow(1).
		Height(28).
		Padding(4, 8).
		Radius(radiusSm).
		FontSize(13).
		TextColor(colText).
		Placeholder(placeholder).
		Label(key)
	if mono {
		in.Font(monoFont).FontSize(12.5)
	}
	if autoFocus {
		in.AutoFocus()
	}
	inBg := ui.Transparent
	inBorder := ui.Transparent
	if in.Focused() {
		inBg = colWindow
		inBorder = colFocusRing
	} else if in.Hovered() {
		inBg = ui.Hex("#1A1A1F")
	}
	in.Background(in.AnimateColor("bg", inBg, hoverColorAnim)).
		Border(1, in.AnimateColor("border", inBorder, hoverColorAnim))
	return in
}