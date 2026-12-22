package app

import (
	"fmt"
	"strconv"
	"strings"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// ViewSettings renders Settings in a standalone frame (used by unit tests and previews).
func (a *App) ViewSettings(c *ui.Context) {
	c.SetTheme(dokarTheme())
	ui.Row(c).Fill().Background(colWindow).Padding(8).Children(func() {
		a.viewSettingsIsland(c)
	})
}

// viewSettingsIsland renders the Settings floating island inside the main 3-island shell.
func (a *App) viewSettingsIsland(c *ui.Context) {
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
			// 48px Toolbar
			leftPad := float32(20)
			if a.sidebarCollapsed {
				leftPad = 12
			}
			ui.Row(c).
				FillWidth().
				Height(48).
				Padding(0, 16, 0, leftPad).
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
							if iconButton(c.Key("expand-sidebar-set"), iconPanelLeft, 16, colIconMuted, "Show Sidebar").Clicked() {
								a.sidebarCollapsed = false
							}
						}
						ui.Text(c, "Settings").FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
					})

					recheckBtn := ui.ButtonBase(c.Key("settings-recheck")).
						Height(28).
						Padding(0, 12).
						Gap(6).
						Radius(radiusSm).
						AlignItems(ui.Center).
						Justify(ui.Center).
						Cursor(ui.CursorPointer).
						Label("Re-check")
					rBg := colChip
					rBorder := colChipLine
					if recheckBtn.Pressed() {
						rBg = colPaneLine
						rBorder = colFocusRing
					} else if recheckBtn.Hovered() {
						rBg = colChipHover
						rBorder = colFocusRing
					}
					recheckBtn.Background(recheckBtn.AnimateColor("bg", rBg, buttonColorAnim(recheckBtn))).
						Border(1, recheckBtn.AnimateColor("border", rBorder, hoverColorAnim))
					applyButtonPress(c, recheckBtn, pressChip, false)
					recheckBtn.Children(func() {
						ic := ui.Icon(c.Key("recheck-ic"), iconRotateCW).Size(12, 12).TextColor(colSecondary)
						if !c.Preferences().ReduceMotion {
							if deg := ic.AnimateTo("spin", a.spinDegrees("settings-recheck"), refreshSpinAnim); deg != 0 {
								ic.Rotate(deg)
							}
						}
						ui.Text(c, "Re-check").FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
					})
					if recheckBtn.Clicked() {
						a.triggerSpin("settings-recheck")
						a.envStatus = dokar.CheckEnvironment(a.env)
						a.refreshStorageUsageAsync()
						a.settingsNotice = "Checked CLI, guest assets, and storage usage."
					}
				})

			ui.Scroll(c.Key("settings-scroll")).
				Grow(1).
				Padding(20, 24, 28, 24).
				Gap(16).
				Transition(inspectorEnterTransition(c)).
				Children(func() {
					ui.Column(c).FillWidth().MaxWidth(760).Gap(16).Children(func() {
						// 1. Docker CLI Shim (strict non-clobber guardrails)
						groupSection(c, "Docker CLI Shim", func() {
							shim := a.envStatus.Shim
							installed := shim.State == dokar.ShimInstalledByDokar
							conflict := shim.State == dokar.ShimConflictNonDokar

							ui.Row(c).FillWidth().MinHeight(52).Padding(10, 16).Gap(16).AlignItems(ui.Center).Children(func() {
								ui.Column(c).Grow(1).Gap(2).Children(func() {
									ui.Text(c, "Use dokar for the docker command").FontSize(13).FontWeight(500).TextColor(colText)
									var desc string
									switch shim.State {
									case dokar.ShimInstalledByDokar:
										desc = fmt.Sprintf("Installed: %s → %s", shim.ShimPath, shim.LinkTarget)
									case dokar.ShimConflictNonDokar:
										desc = fmt.Sprintf("Existing non-dokar binary found at %s", shim.ShimPath)
									default:
										desc = fmt.Sprintf("Creates symlink %s → dokar", shim.ShimPath)
									}
									ui.Text(c, desc).Font(monoFont).FontSize(11).TextColor(colMuted)
								})

								if !conflict {
									val := installed
									if ui.Switch(c.Key("shim-switch"), &val).Label("Docker CLI shim").Changed() {
										var err error
										if val {
											err = dokar.InstallDockerShim(a.envStatus.BinDir, dokar.BundledBinaryPath(), false)
										} else {
											err = dokar.UninstallDockerShim(a.envStatus.BinDir)
										}
										a.envStatus = dokar.CheckEnvironment(a.env)
										if err != nil {
											a.settingsNotice = err.Error()
										} else if val {
											a.settingsNotice = "Installed docker CLI shim."
										} else {
											a.settingsNotice = "Removed docker CLI shim."
										}
									}
								}
							})

							if conflict {
								ui.Column(c.Key("shim-conflict-strip")).
									FillWidth().
									Padding(12, 16).
									Gap(8).
									Background(ui.Hex("#20181A")).
									BorderWidth(1, 0, 0, 0).
									BorderColor(ui.Hex("#3F282E")).
									Transition(confirmStripTransition(c)).
									Children(func() {
										ui.Text(c, "Dokar will not overwrite an existing non-dokar docker binary automatically.").FontSize(12).TextColor(colSecondary)
										if !a.settingsShimConflictConfirm {
											if quietButton(c, "Replace existing docker binary…").Clicked() {
												a.settingsShimConflictConfirm = true
											}
										} else {
											ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
												if primaryCTA(c, "Confirm Replace").Height(28).Clicked() {
													err := dokar.InstallDockerShim(a.envStatus.BinDir, dokar.BundledBinaryPath(), true)
													a.envStatus = dokar.CheckEnvironment(a.env)
													a.settingsShimConflictConfirm = false
													if err != nil {
														a.settingsNotice = err.Error()
													} else {
														a.settingsNotice = "Replaced docker with dokar shim."
													}
												}
												if quietButton(c, "Cancel").Clicked() {
													a.settingsShimConflictConfirm = false
												}
											})
										}
									})
							}
						})

						// 2. CLI & Guest Assets
						groupSection(c, "CLI & Guest Assets", func() {
							binDesc := a.envStatus.BinaryPath
							if binDesc == "" {
								binDesc = "Not found"
							} else if a.envStatus.BinaryBundled {
								binDesc += " (bundled)"
							}
							groupKVRow(c, "dokar CLI", binDesc, true, false)

							pathTxt := "In PATH (" + a.envStatus.BinDir + ")"
							if !a.envStatus.BinDirInPath {
								pathTxt = "Not in PATH — add " + a.envStatus.BinDir
							}
							groupKVRow(c, "Shell PATH", pathTxt, true, true)

							if a.envStatus.BundledBinary != "" {
								groupCustomRow(c, "CLI Link", true, func() {
									ui.Row(c).Gap(10).AlignItems(ui.Center).Children(func() {
										cliLinkTxt := "Not linked"
										switch a.envStatus.CLILink {
										case dokar.CLILinkedToBundle:
											cliLinkTxt = "Linked (" + a.envStatus.BinDir + "/dokar)"
										case dokar.CLILinkConflict:
											cliLinkTxt = "Existing binary at " + a.envStatus.BinDir + "/dokar"
										}
										ui.Text(c, cliLinkTxt).Font(monoFont).FontSize(12).TextColor(colText).SingleLine()
										if a.envStatus.CLILink == dokar.CLILinkNotInstalled {
											if quietButton(c, "Link CLI").Clicked() {
												if err := dokar.LinkBundledCLI(a.envStatus.BinDir, a.envStatus.BundledBinary, false); err != nil {
													a.settingsNotice = err.Error()
												} else {
													a.envStatus = dokar.CheckEnvironment(a.env)
													a.settingsNotice = "Linked " + a.envStatus.BinDir + "/dokar."
												}
											}
										}
									})
								})
							}

							if a.envStatus.BundledBinary != "" && a.envStatus.CLILink == dokar.CLILinkConflict {
								ui.Column(c.Key("cli-conflict-strip")).
									FillWidth().
									Padding(12, 16).
									Gap(8).
									Background(ui.Hex("#20181A")).
									BorderWidth(1, 0, 0, 0).
									BorderColor(ui.Hex("#3F282E")).
									Transition(confirmStripTransition(c)).
									Children(func() {
										ui.Text(c, "Dokar will not overwrite an existing dokar binary automatically.").FontSize(12).TextColor(colSecondary)
										if !a.settingsCLIConflictConfirm {
											if quietButton(c, "Replace existing dokar CLI…").Clicked() {
												a.settingsCLIConflictConfirm = true
											}
										} else {
											ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
												if primaryCTA(c, "Confirm Replace").Height(28).Clicked() {
													err := dokar.LinkBundledCLI(a.envStatus.BinDir, a.envStatus.BundledBinary, true)
													a.envStatus = dokar.CheckEnvironment(a.env)
													a.settingsCLIConflictConfirm = false
													if err != nil {
														a.settingsNotice = err.Error()
													} else {
														a.settingsNotice = "Linked " + a.envStatus.BinDir + "/dokar to Dokar.app."
													}
												}
												if quietButton(c, "Cancel").Clicked() {
													a.settingsCLIConflictConfirm = false
												}
											})
										}
									})
							}

							assetState := func(ok bool) string {
								if ok {
									return "Ready"
								}
								return "Missing"
							}
							groupKVRow(c, "Guest Kernel", assetState(a.envStatus.HasKernel), false, true)
							groupKVRow(c, "Initramfs", assetState(a.envStatus.HasInitrd), false, true)
						})

						// 3. Defaults (vCPU, Memory, External Terminal)
						groupSection(c, "Defaults", func() {
							autoVCPUs := dokar.DefaultVCPUs()
							autoMemMiB := dokar.DefaultMemoryMiB()
							groupCustomRow(c, "Default vCPUs", false, func() {
								ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
									in := ui.TextInput(c.Key("pref-vcpu"), &a.settingsVCPUsText).
										Width(76).
										Height(30).
										Font(monoFont).
										FontSize(12).
										Label("Default vCPUs")
									ui.Text(c, fmt.Sprintf("1–16 (auto: %d)", autoVCPUs)).FontSize(11.5).TextColor(colDim)
									if in.Changed() || in.Submitted() {
										if n, err := strconv.Atoi(strings.TrimSpace(a.settingsVCPUsText)); err == nil && n >= 1 && n <= 16 {
											a.prefs.DefaultVCPUs = n
											_ = dokar.SavePreferences(a.dataDir, a.prefs)
										}
									}
								})
							})

							groupCustomRow(c, "Default Memory", true, func() {
								ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
									in := ui.TextInput(c.Key("pref-mem"), &a.settingsMemText).
										Width(88).
										Height(30).
										Font(monoFont).
										FontSize(12).
										Label("Default Memory MiB")
									ui.Text(c, fmt.Sprintf("MiB (min 32, auto: %d)", autoMemMiB)).FontSize(11.5).TextColor(colDim)
									if in.Changed() || in.Submitted() {
										if n, err := strconv.Atoi(strings.TrimSpace(a.settingsMemText)); err == nil && n >= 32 {
											a.prefs.DefaultMemoryMiB = n
											_ = dokar.SavePreferences(a.dataDir, a.prefs)
										}
									}
								})
							})

							groupCustomRow(c, "External Terminal", true, func() {
								if ui.Select(c.Key("pref-term"), &a.prefs.PreferredTerminal, dokar.SupportedTerminals).
									Width(160).
									Label("Preferred External Terminal").
									Changed() {
									_ = dokar.SavePreferences(a.dataDir, a.prefs)
								}
							})
						})

						// 4. Storage ($DOKAR_HOME breakdown + cleanup controls)
						a.viewSettingsStorageSection(c)

						if a.settingsNotice != "" {
							ui.Text(c, a.settingsNotice).FontSize(12).TextColor(colSecondary)
						}
					})
				})
		})
}

type storageRowSpec struct {
	key         string
	label       string
	subtitle    string
	countText   string
	bytes       int64
	swatch      ui.Color
	actionKind  storageCleanupKind
	actionText  string
	actionLabel string
}

type storageBarSegment struct {
	key   string
	bytes int64
	color ui.Color
}

func (a *App) viewSettingsStorageSection(c *ui.Context) {
	if !a.storageScanned && !a.storageScanning {
		a.refreshStorageUsageAsync()
	}

	usage := a.storageUsage
	busy := a.isBusy()

	imageCount := usage.Images.ItemCount
	if imageCount == 0 && len(a.imageStore.Images) > 0 {
		imageCount = len(a.imageStore.Images)
	}

	rows := []storageRowSpec{
		{
			key:         "images",
			label:       "Images",
			subtitle:    "Local OCI images & rootfs",
			countText:   formatStorageCount(imageCount, "image", "images"),
			bytes:       usage.Images.Bytes,
			swatch:      colStorageImages,
			actionKind:  storageCleanupImages,
			actionText:  "Prune Unused…",
			actionLabel: "Prune Unused Images",
		},
		{
			key:         "build-cache",
			label:       "Build Cache",
			subtitle:    "Cached layer mounts & build steps",
			countText:   formatStorageCount(usage.BuildCache.ItemCount, "item", "items"),
			bytes:       usage.BuildCache.Bytes,
			swatch:      colStorageBuildCache,
			actionKind:  storageCleanupBuildCache,
			actionText:  "Clear…",
			actionLabel: "Clear Build Cache",
		},
		{
			key:         "volumes",
			label:       "Volumes",
			subtitle:    "Persistent named volumes",
			countText:   formatStorageCount(usage.Volumes.ItemCount, "volume", "volumes"),
			bytes:       usage.Volumes.Bytes,
			swatch:      colStorageVolumes,
			actionKind:  storageCleanupVolumes,
			actionText:  "Prune Unused…",
			actionLabel: "Prune Unused Volumes",
		},
		{
			key:         "containers",
			label:       "Containers",
			subtitle:    "Stopped & persistent container data",
			countText:   formatStorageCount(usage.Containers.ItemCount, "container", "containers"),
			bytes:       usage.Containers.Bytes,
			swatch:      colStorageContainers,
			actionKind:  storageCleanupContainers,
			actionText:  "Prune Stopped…",
			actionLabel: "Prune Stopped Containers",
		},
	}
	if usage.Snapshots.Bytes > 0 || usage.Snapshots.ItemCount > 0 {
		rows = append(rows, storageRowSpec{
			key:       "snapshots",
			label:     "Snapshots",
			subtitle:  "Saved VM state snapshots",
			countText: formatStorageCount(usage.Snapshots.ItemCount, "snapshot", "snapshots"),
			bytes:     usage.Snapshots.Bytes,
			swatch:    colStorageSnapshots,
		})
	}
	if usage.Other.Bytes > 0 {
		rows = append(rows, storageRowSpec{
			key:      "other",
			label:    "Other",
			subtitle: "Networks, preferences, and local files",
			bytes:    usage.Other.Bytes,
			swatch:   colStorageOther,
		})
	}

	storageWrap := ui.Column(c.Key("settings-storage-section")).FillWidth()
	if a.settingsScrollToStorage {
		a.settingsScrollToStorage = false
		if c.Preferences().ReduceMotion {
			storageWrap.ScrollIntoView(ui.ScrollIntoViewOptions{Block: ui.ScrollStart})
		} else {
			storageWrap.ScrollIntoView(ui.ScrollIntoViewOptions{Block: ui.ScrollStart, Animation: &ui.Smooth})
		}
	}

	storageWrap.Children(func() {
		groupSection(c, "Storage", func() {
		// Top row: $DOKAR_HOME location, total allocated usage, and Reveal in Finder
		ui.Row(c).
			FillWidth().
			MinHeight(52).
			Padding(10, 16).
			Gap(12).
			Justify(ui.SpaceBetween).
			AlignItems(ui.Center).
			Children(func() {
				ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
					ui.Text(c, "$DOKAR_HOME").FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
					pathTxt := ui.Text(c, a.dataDir).Font(monoFont).FontSize(11.5).TextColor(colMuted).Selectable().SingleLine()
					if pathTxt.Truncated() {
						pathTxt.Tooltip(a.dataDir)
					}
				})

				ui.Row(c).Gap(12).AlignItems(ui.Center).Shrink(0).Children(func() {
					switch {
					case a.storageScanning && !a.storageScanned:
						ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
							liveSpinner(c.Key("storage-scan-spin"), 12, 1.4, colMuted)
							ui.Text(c, "Calculating…").FontSize(12).TextColor(colMuted).SingleLine()
						})
					case a.storageScanning:
						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							liveSpinner(c.Key("storage-scan-spin"), 12, 1.4, colMuted)
							ui.Text(c, dokar.FormatStorageBytes(usage.TotalBytes)).
								Font(monoFont).FontSize(12).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
							ui.Text(c, "Calculating…").FontSize(11.5).TextColor(colDim).SingleLine()
						})
					default:
						ui.Text(c, dokar.FormatStorageBytes(usage.TotalBytes)).
							Font(monoFont).FontSize(13).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine()
					}
					if quietButton(c.Key("storage-reveal"), "Reveal in Finder").Clicked() {
						a.revealInFinder(a.dataDir)
					}
				})
			})

		// Subtle segmented storage usage bar
		ui.Box(c).
			FillWidth().
			Padding(10, 16).
			BorderWidth(1, 0, 0, 0).
			BorderColor(colHairline).
			Children(func() {
				renderStorageSegmentedBar(c, usage)
			})

		// Category breakdown rows
		for _, row := range rows {
			r := row
			ui.Row(c.Key("storage-row-"+r.key)).
				FillWidth().
				MinHeight(52).
				Padding(9, 16).
				Gap(12).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				BorderWidth(1, 0, 0, 0).
				BorderColor(colHairline).
				Children(func() {
					ui.Row(c).Grow(1).MinWidth(0).Gap(10).AlignItems(ui.Center).Children(func() {
						ui.Box(c).Size(7, 7).Radius(2).Background(r.swatch).Shrink(0)
						ui.Column(c).Grow(1).MinWidth(0).Gap(2).Children(func() {
							ui.Row(c).Gap(8).AlignItems(ui.Baseline).Children(func() {
								ui.Text(c, r.label).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
								if r.countText != "" {
									ui.Text(c, r.countText).FontSize(11.5).TextColor(colDim).FontFeatures("tnum").SingleLine()
								}
							})
							ui.Text(c, r.subtitle).FontSize(11.5).TextColor(colMuted).SingleLine()
						})
					})

					ui.Row(c).Gap(12).AlignItems(ui.Center).Shrink(0).Children(func() {
						szCol := colText
						if r.bytes == 0 {
							szCol = colDim
						}
						ui.Text(c, dokar.FormatStorageBytes(r.bytes)).
							Font(monoFont).FontSize(12).TextColor(szCol).FontFeatures("tnum").SingleLine()

						if r.actionKind != storageCleanupNone {
							disabled := r.bytes == 0 || busy
							if quietActionButton(c.Key("storage-act-"+r.key), r.actionText, r.actionLabel, disabled).Clicked() {
								a.storageConfirm = r.actionKind
							}
						}
					})
				})

			if r.actionKind != storageCleanupNone && a.storageConfirm == r.actionKind {
				a.viewStorageConfirmStrip(c, r.actionKind, busy)
			}
		}

		// Footer row: Prune Unused Data… (dokar system prune -f; preserves named volumes)
		ui.Row(c).
			FillWidth().
			MinHeight(48).
			Padding(10, 16).
			Gap(12).
			Justify(ui.SpaceBetween).
			AlignItems(ui.Center).
			BorderWidth(1, 0, 0, 0).
			BorderColor(colHairline).
			Children(func() {
				if a.storageBusyAction != "" {
					ui.Row(c).Grow(1).Gap(6).AlignItems(ui.Center).Children(func() {
						liveSpinner(c.Key("storage-busy-spin"), 12, 1.4, colSecondary)
						ui.Text(c, a.storageBusyAction).FontSize(12).TextColor(colSecondary).SingleLine()
					})
				} else {
					ui.Text(c, "Stopped containers, unused images, and build cache. Named volumes are preserved.").
						FontSize(11.5).TextColor(colMuted).Grow(1)
				}
				disabled := busy || (a.storageScanned && usage.TotalBytes == 0)
				if quietActionButton(c.Key("storage-prune-system"), "Prune Unused Data…", "Prune Unused Data", disabled).Clicked() {
					a.storageConfirm = storageCleanupSystem
				}
			})

		if a.storageConfirm == storageCleanupSystem {
			a.viewStorageConfirmStrip(c, storageCleanupSystem, busy)
		}
		})
	})
}

func (a *App) viewStorageConfirmStrip(c *ui.Context, kind storageCleanupKind, busy bool) {
	msg, confirmLabel := storageCleanupConfirmationCopy(kind)
	ui.Column(c.Key("storage-confirm-strip-"+string(kind))).
		FillWidth().
		Padding(12, 16).
		Gap(8).
		Background(ui.Hex("#20181A")).
		BorderWidth(1, 0, 0, 0).
		BorderColor(ui.Hex("#3F282E")).
		Transition(confirmStripTransition(c)).
		Children(func() {
			ui.Text(c, msg).FontSize(12).TextColor(colSecondary)
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				if primaryCTA(c.Key("storage-confirm-"+string(kind)), confirmLabel).Height(28).Disabled(busy).Clicked() {
					a.startStorageCleanup(kind)
				}
				if quietButton(c.Key("storage-cancel-"+string(kind)), "Cancel").Disabled(busy).Clicked() {
					a.storageConfirm = storageCleanupNone
				}
			})
		})
}

func storageCleanupConfirmationCopy(kind storageCleanupKind) (msg, confirmLabel string) {
	switch kind {
	case storageCleanupImages:
		return "Removes dangling OCI images and orphaned image cache artifacts via dokar image prune -f. Images referenced by containers are preserved.", "Confirm Prune"
	case storageCleanupBuildCache:
		return "Clears build step cache metadata and persistent RUN --mount=type=cache directories via dokar builder prune -a -f. Images and named volumes are preserved.", "Confirm Clear"
	case storageCleanupVolumes:
		return "Permanently deletes local named volumes not mounted by any container via dokar volume prune -f. Volumes currently used by containers are preserved.", "Confirm Prune Volumes"
	case storageCleanupContainers:
		return "Removes all stopped containers along with their writable layers and logs via dokar container prune -f. Running containers and named volumes are preserved.", "Confirm Prune"
	case storageCleanupSystem:
		return "Removes stopped containers, dangling image artifacts, and build step cache via dokar system prune -f. Named volumes are preserved.", "Confirm Prune"
	default:
		return "", "Confirm"
	}
}

func renderStorageSegmentedBar(c *ui.Context, usage dokar.StorageUsage) {
	raw := []storageBarSegment{
		{key: "images", bytes: usage.Images.Bytes, color: colStorageImages},
		{key: "build-cache", bytes: usage.BuildCache.Bytes, color: colStorageBuildCache},
		{key: "volumes", bytes: usage.Volumes.Bytes, color: colStorageVolumes},
		{key: "containers", bytes: usage.Containers.Bytes, color: colStorageContainers},
		{key: "snapshots", bytes: usage.Snapshots.Bytes, color: colStorageSnapshots},
		{key: "other", bytes: usage.Other.Bytes, color: colStorageOther},
	}

	var total int64
	for _, seg := range raw {
		if seg.bytes > 0 {
			total += seg.bytes
		}
	}

	targets := make([]float32, len(raw))
	if total > 0 {
		const minPct = 1.5
		var sum float64
		pcts := make([]float64, len(raw))
		for i, seg := range raw {
			if seg.bytes <= 0 {
				continue
			}
			p := float64(seg.bytes) * 100.0 / float64(total)
			if p < minPct {
				p = minPct
			}
			pcts[i] = p
			sum += p
		}
		scale := 100.0 / sum
		for i, p := range pcts {
			targets[i] = float32(p * scale)
		}
	}

	ui.Row(c).FillWidth().Height(6).Radius(3).Clip().Background(colHairline).Gap(1).Children(func() {
		for i, seg := range raw {
			box := ui.Box(c.Key("storage-seg-"+seg.key)).FillHeight().Background(seg.color)
			w := box.AnimateTo("pct", targets[i], progressBarAnim)
			if w > 0.01 {
				box.WidthPercent(w)
			} else {
				box.Width(0)
			}
		}
	})
}

func formatStorageCount(n int, singular, plural string) string {
	if n <= 0 {
		return ""
	}
	if n == 1 {
		return "1 " + singular
	}
	return fmt.Sprintf("%d %s", n, plural)
}

func quietActionButton(c *ui.Context, text, a11yLabel string, disabled bool) ui.Element {
	b := ui.ButtonBase(c).
		Height(26).
		Padding(0, 10).
		Radius(radiusSm).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Disabled(disabled).
		Label(a11yLabel)
	bg := colChip
	border := colChipLine
	tcTarget := colText
	if disabled {
		tcTarget = colDim
	} else {
		b.Cursor(ui.CursorPointer)
		if b.Pressed() {
			bg = colPaneLine
			border = colFocusRing
		} else if b.Hovered() {
			bg = colChipHover
			border = colFocusRing
		}
	}
	if !disabled {
		b.Background(b.AnimateColor("bg", bg, buttonColorAnim(b))).
			Border(1, b.AnimateColor("border", border, hoverColorAnim))
		applyButtonPress(c, b, pressChip, false)
	} else {
		b.Background(bg).Border(1, border)
	}
	tc := b.AnimateColor("fg", tcTarget, hoverColorAnim)
	b.Children(func() {
		ui.Text(c, text).FontSize(12).FontWeight(500).TextColor(tc).SingleLine()
	})
	return b
}