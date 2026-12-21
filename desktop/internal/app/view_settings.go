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

					if quietButton(c.Key("settings-recheck"), "Re-check").Clicked() {
						a.envStatus = dokar.CheckEnvironment(a.env)
						a.settingsNotice = "Checked CLI and guest assets."
					}
				})

			ui.Scroll(c.Key("settings-scroll")).
				Grow(1).
				Padding(20, 24, 28, 24).
				Gap(16).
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
								ui.Column(c).
									FillWidth().
									Padding(12, 16).
									Gap(8).
									Background(ui.Hex("#20181A")).
									BorderWidth(1, 0, 0, 0).
									BorderColor(ui.Hex("#3F282E")).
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
								ui.Column(c).
									FillWidth().
									Padding(12, 16).
									Gap(8).
									Background(ui.Hex("#20181A")).
									BorderWidth(1, 0, 0, 0).
									BorderColor(ui.Hex("#3F282E")).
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
							groupCustomRow(c, "Default vCPUs", false, func() {
								ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
									in := ui.TextInput(c.Key("pref-vcpu"), &a.settingsVCPUsText).
										Width(76).
										Height(30).
										Font(monoFont).
										FontSize(12).
										Label("Default vCPUs")
									ui.Text(c, "1–16").FontSize(11.5).TextColor(colDim)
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
									ui.Text(c, "MiB (min 32)").FontSize(11.5).TextColor(colDim)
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

						// 4. Storage ($DOKAR_HOME + Reveal in Finder)
						groupSection(c, "Storage", func() {
							groupCustomRow(c, "$DOKAR_HOME", false, func() {
								ui.Row(c).Gap(12).AlignItems(ui.Center).Children(func() {
									ui.Text(c, a.dataDir).Font(monoFont).FontSize(12).TextColor(colText).Selectable().SingleLine()
									if quietButton(c, "Reveal in Finder").Clicked() {
										a.revealInFinder(a.dataDir)
									}
								})
							})
						})

						if a.settingsNotice != "" {
							ui.Text(c, a.settingsNotice).FontSize(12).TextColor(colSecondary)
						}
					})
				})
		})
}