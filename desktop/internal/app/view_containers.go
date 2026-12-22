package app

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// viewContainersListIsland renders Island 2 (296px Container List) matching design/dokar-desktop.design.json.
func (a *App) viewContainersListIsland(c *ui.Context) {
	q := strings.TrimSpace(strings.ToLower(a.filterQuery))
	totalRunning := 0
	for _, rec := range a.containers {
		if rec.IsRunning() {
			totalRunning++
		}
	}
	running, exited := a.splitFilteredContainers(a.filterQuery)
	visibleCount := len(running) + len(exited)

	ui.Column(c).
		Width(296).
		Shrink(0).
		FillHeight().
		Background(colPaneAlt).
		Border(1, colPaneLine).
		Radius(radiusPane).
		Clip().
		Children(func() {
			// 48px List Header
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
							// Keep clear of traffic lights when sidebar is collapsed
							ui.Box(c).Width(64).Height(12)
							if iconButton(c.Key("expand-sidebar"), iconPanelLeft, 16, colIconMuted, "Show Sidebar").Clicked() {
								a.sidebarCollapsed = false
							}
						}
						ui.Column(c).Gap(0).Children(func() {
							ui.Text(c, "Containers").FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
							ui.Textf(c, "%d running", totalRunning).FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
						})
					})

					ui.Row(c).Gap(4).AlignItems(ui.Center).Children(func() {
						searchCol := colMuted
						if a.filterOpen {
							searchCol = colText
						}
						if iconButton(c.Key("containers-search"), iconSearch, 16, searchCol, "Filter Containers (⌘F)").Clicked() {
							a.filterOpen = !a.filterOpen
							if a.filterOpen {
								a.filterHandle.Focus()
							} else {
								a.filterQuery = ""
							}
						}
						if iconButton(c.Key("containers-new"), iconPlus, 16, colSecondary, "Run Container (⌘N)").Clicked() {
							a.openRunSheet("")
						}
					})
				})

			if a.filterOpen {
				a.viewListFilterBar(c, "Filter containers…")
			}

			if len(running) == 0 && len(exited) == 0 {
				ui.Column(c).Grow(1).Center().Padding(24).Gap(6).Children(func() {
					if q != "" {
						ui.Text(c, "No matching containers").FontSize(13).TextColor(colMuted)
					} else {
						ui.Text(c, "No containers running").FontSize(13).FontWeight(500).TextColor(colMuted)
						hint := ui.ButtonBase(c).Padding(4, 10).Radius(radiusSm).Cursor(ui.CursorPointer).Label("Run a container")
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
						applyButtonPress(c, hint, pressChip, false)
						fgCol := hint.AnimateColor("fg", hintFg, hoverColorAnim)
						hint.Children(func() {
							ui.Text(c, "⌘N to run").FontSize(12).TextColor(fgCol)
						})
						if hint.Clicked() {
							a.openRunSheet("")
						}
					}
				})
			} else {
				ui.Scroll(c.Key("containers-list")).Grow(1).Padding(8, 8, 12, 8).Children(func() {
					listCol := ui.Column(c.Key("containers-rows")).FillWidth().Gap(4)
					a.containersGlide.column(c, listCol, listRowGlideLook(), func(r *rowGlideSet) {
						for _, rec := range running {
							a.viewContainerRow(c, r, rec)
						}
						if len(exited) > 0 {
							exitedWrap := ui.Column(c).FillWidth().Gap(4)
							if len(running) > 0 {
								exitedWrap.Padding(8, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
							}
							exitedWrap.Children(func() {
								for _, rec := range exited {
									a.viewContainerRow(c, r, rec)
								}
							})
						}
					})
				})
			}

			if a.isContainerMultiSelect() {
				viewSelectionFooter(
					c,
					"containers",
					a.selectedContainerCount(),
					visibleCount,
					a.allVisibleContainersSelected(),
					a.isBusy(),
					a.selectAllVisibleContainers,
					a.exitContainerMultiSelect,
				)
			}
		})
}

func (a *App) viewContainerRow(c *ui.Context, r *rowGlideSet, rec dokar.ContainerRecord) {
	selected := a.isContainerSelected(rec.ID)
	running := rec.IsRunning()
	ports := rec.ParsedPorts()

	row := ui.Row(c.Key(rec.ID)).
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
		r.mark(rec.ID, row)
	}

	nameTarget := colText
	fw := 500
	if selected {
		fw = 600
	} else if !running {
		nameTarget = colMuted
	}
	nameCol := row.AnimateColor("name", nameTarget, hoverColorAnim)

	subTarget := colMuted
	if !running && !selected {
		subTarget = colDim
	}
	subCol := row.AnimateColor("sub", subTarget, hoverColorAnim)

	var portClicked bool
	row.Children(func() {
		ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
			ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
				if running {
					livePulseDot(c.Key("dot-"+rec.ID), colSecondary, 4.5, 9, true)
				}
				nameEl := ui.Text(c, rec.Name).Grow(1).Shrink(1).MinWidth(0).FontSize(13).FontWeight(fw).TextColor(nameCol).SingleLine()
				if nameEl.Truncated() {
					nameEl.Tooltip(rec.Name)
				}
			})

			imgLabel := rec.Image
			if imgLabel == "" {
				imgLabel = "alpine"
			}
			ui.Text(c, imgLabel).FontSize(11).FontWeight(400).TextColor(subCol).SingleLine()
		})

		// Right trailing indicator: clickable :port for running/published, or quiet `exit N` for non-zero exits.
		if running && len(ports) > 0 && ports[0].HostPort > 0 {
			pm := ports[0]
			pBtn := ui.ButtonBase(c.Key("port-" + rec.ID)).
				Padding(2, 5).
				Radius(5).
				Cursor(ui.CursorPointer).
				Label("Open " + pm.URL()).
				Tooltip("Open " + pm.URL())
			pBg := ui.Transparent
			pcTarget := colMuted
			if selected {
				pcTarget = colSecondary
			}
			if pBtn.Pressed() {
				pBg = colPaneLine
				pcTarget = colText
			} else if pBtn.Hovered() {
				pBg = colChip
				pcTarget = colText
			}
			pBtn.Background(pBtn.AnimateColor("bg", pBg, buttonColorAnim(pBtn)))
			pc := pBtn.AnimateColor("fg", pcTarget, hoverColorAnim)
			applyButtonPress(c, pBtn, pressSmall, false)
			pBtn.Children(func() {
				t := ui.Text(c, pm.ShortLabel()).FontSize(11).FontWeight(400).TextColor(pc).FontFeatures("tnum").SingleLine()
				if pBtn.Hovered() {
					t.Underline()
				}
			})
			if pBtn.Clicked() {
				portClicked = true
				a.openExternalURL(pm.URL())
			}
		} else if !running && rec.ExitCode != 0 {
			ui.Textf(c, "exit %d", rec.ExitCode).
				Font(monoFont).
				FontSize(11).
				FontWeight(400).
				TextColor(colDanger).
				FontFeatures("tnum").
				SingleLine()
		}
	})

	if !portClicked && r.clicked(row) {
		a.handleContainerRowClick(rec.ID, row.ClickModifiers())
	}
}

// viewContainerInspectorIsland renders Island 3 (Detail Inspector) matching design/dokar-desktop.design.json.
func (a *App) viewContainerInspectorIsland(c *ui.Context) {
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
			if a.isContainerMultiSelect() {
				a.viewContainersBulkInspector(c)
				return
			}

			rec := a.selectedContainer()
			if rec == nil {
				ui.Column(c).Grow(1).Center().Gap(8).Padding(32).Children(func() {
					ui.Text(c, "No container selected").FontSize(14).FontWeight(500).TextColor(colMuted)
					ui.Text(c, "Run a new container with ⌘N or start one from your terminal.").FontSize(12.5).TextColor(colDim)
					ui.Box(c).Height(6)
					if primaryCTA(c, "Run Container").Clicked() {
						a.openRunSheet("")
					}
				})
				return
			}

			a.ensureTailerFor(rec)
			running := rec.IsRunning()

			// 48px Detail Toolbar: Left title, Centered white-pill tabs (Info | Logs | Terminal), Right icon actions.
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
					// Left slot (equal grow to keep pill track centered)
					ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(0).Children(func() {
						nameEl := ui.Text(c, rec.Name).FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
						if nameEl.Truncated() {
							nameEl.Tooltip(rec.Name)
						}
						img := rec.Image
						if img == "" {
							img = "alpine"
						}
						sub := fmt.Sprintf("%s · %d MiB", img, rec.EffectiveMemMiB())
						if running {
							if m, ok := a.metrics.ForContainer(rec.ID); ok && m.HasSample {
								sub = fmt.Sprintf("%s · %s · %s CPU", img, dokar.FormatMemBytes(m.MemBytes), dokar.FormatCPUPercent(m.CPUPercent))
							}
						} else if rec.ExitCode != 0 {
							sub = fmt.Sprintf("%s · exit %d", img, rec.ExitCode)
						} else {
							sub = fmt.Sprintf("%s · exited", img)
						}
						ui.Text(c, sub).FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					})

					// Center slot: Pill Tab Track (Info default | Logs | Terminal)
					ui.Row(c).Shrink(0).AlignItems(ui.Center).Children(func() {
						if pillTabTrack(c.Key("container-tabs"), colTrack, &a.containerTab, "Info", "Logs", "Terminal") {
							if a.containerTab == TabTerminal && running {
								a.ensureEmbeddedTerminal(*rec)
							}
						}
					})

					// Right slot: Monochrome icon-only header actions (matching design)
					ui.Row(c).Grow(1).Shrink(1).MinWidth(0).Gap(4).Justify(ui.End).AlignItems(ui.Center).Children(func() {
						if a.busyAction != "" {
							ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
								liveSpinner(c.Key("c-busy-spin"), 12, 1.4, colMuted)
								ui.Text(c, a.busyAction).FontSize(11.5).TextColor(colMuted).SingleLine()
							})
						}
						if running {
							if iconButtonSpin(c.Key("act-restart"), iconRotateCW, 16, colMuted, "Restart", a.spinDegrees("restart-"+rec.ID)).Disabled(a.isBusy()).Clicked() {
								a.triggerSpin("restart-" + rec.ID)
								a.restartContainer(*rec)
							}
							if iconButton(c.Key("act-stop"), iconSquare, 16, colMuted, "Stop").Disabled(a.isBusy()).Clicked() {
								a.stopContainer(rec.ID)
							}
							if iconButton(c.Key("act-remove"), iconTrash, 16, colMuted, "Remove").Disabled(a.isBusy()).Clicked() {
								a.removeContainer(*rec)
							}
						} else {
							if iconChipButton(c.Key("act-start"), iconPlay, "Start").Tooltip("Start container in place").Disabled(a.isBusy()).Clicked() {
								a.startContainer(*rec)
							}
							if iconButton(c.Key("act-remove"), iconTrash, 16, colMuted, "Remove").Disabled(a.isBusy()).Clicked() {
								a.removeContainer(*rec)
							}
						}
					})
				})

			if a.errorBanner != "" {
				a.viewErrorBanner(c)
			}

			ui.Column(c.Key(fmt.Sprintf("ctab-%s-%d", rec.ID, a.containerTab))).
				Grow(1).
				FillWidth().
				MinHeight(0).
				Transition(inspectorEnterTransition(c)).
				Children(func() {
					switch a.containerTab {
					case TabInfo:
						a.viewContainerInfo(c, *rec)
					case TabLogs:
						a.viewContainerLogs(c, *rec)
					case TabTerminal:
						a.viewContainerTerminal(c, *rec)
					}
				})
		})
}

// viewContainerInfo renders the default Info tab with grouped #16161A radius-12 cards
// matching 01 — Containers in design/dokar-desktop.design.json, backed strictly by real Container_Record fields.
func (a *App) viewContainerInfo(c *ui.Context, rec dokar.ContainerRecord) {
	now := time.Now()
	runCmd := dokar.FormatRunCommand(dokar.RunSpecFromContainer(rec, true))
	ports := rec.ParsedPorts()
	netMode := rec.NetworkMode
	if netMode == "" {
		netMode = "user"
	}
	img := rec.Image
	if img == "" {
		img = "alpine"
	}

	ui.Scroll(c.Key("info-"+rec.ID)).Grow(1).Padding(20, 24, 24, 24).Gap(16).Children(func() {
		// 0. Live Resources Card (running containers only)
		if rec.IsRunning() {
			a.viewContainerLiveResources(c, rec)
		}

		// 1. Runtime Info Group
		groupCard(c, func() {
			groupKVRow(c, "Image", img, false, false)
			groupCustomRow(c, "Status", true, func() {
				ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
					if rec.IsRunning() {
						livePulseDot(c.Key("info-dot-"+rec.ID), colSecondary, 5, 10, true)
					}
					ui.Text(c, rec.StatusSummary(now)).FontSize(13).FontWeight(400).TextColor(colText).SingleLine().Selectable()
				})
			})
			groupKVRow(c, "Rootfs", rec.RootfsModeLabel(), false, true)
			groupKVRow(c, "Resources", fmt.Sprintf("%d vCPU · %d MiB", rec.EffectiveVCPUs(), rec.EffectiveMemMiB()), false, true)
			pidVal := "—"
			if rec.IsRunning() && rec.PID > 0 {
				pidVal = fmt.Sprintf("%d", rec.PID)
			}
			groupKVRow(c, "Host PID", pidVal, true, true)
			groupKVRow(c, "Container ID", rec.ID, true, true)
		})

		// 2. Network Info Group (Ports + IP + Network)
		groupCard(c, func() {
			rowIdx := 0
			if len(ports) == 0 {
				groupKVRow(c, "Port", "None", false, false)
				rowIdx++
			} else {
				for i, pm := range ports {
					p := pm
					lbl := "Port"
					if i > 0 {
						lbl = ""
					}
					groupCustomRow(c.Key(fmt.Sprintf("port-row-%d", i)), lbl, rowIdx > 0, func() {
						link := ui.ButtonBase(c).
							Padding(3, 6).
							Gap(6).
							Radius(6).
							AlignItems(ui.Center).
							Cursor(ui.CursorPointer).
							Label("Open " + p.URL()).
							Tooltip("Open " + p.URL())
						lBg := ui.Transparent
						icTarget := colMuted
						if link.Pressed() {
							lBg = colRowActive
							icTarget = colText
						} else if link.Hovered() {
							lBg = colRowHover
							icTarget = colText
						}
						link.Background(link.AnimateColor("bg", lBg, buttonColorAnim(link)))
						icCol := link.AnimateColor("ic", icTarget, hoverColorAnim)
						applyButtonPress(c, link, pressChip, false)
						link.Children(func() {
							proto := p.Protocol
							if proto == "" {
								proto = "tcp"
							}
							t := ui.Textf(c, "%s/%s", p.DetailLabel(), proto).FontSize(13).TextColor(colText).SingleLine()
							if link.Hovered() {
								t.Underline()
							}
							ui.Icon(c, iconArrowUR).Size(12, 12).TextColor(icCol)
						})
						if link.Clicked() {
							a.openExternalURL(p.URL())
						}
					})
					rowIdx++
				}
			}

			ipVal := "10.0.2.15"
			if netMode == "none" {
				ipVal = "None"
			}
			groupKVRow(c, "IP", ipVal, false, rowIdx > 0)
			groupKVRow(c, "Network", netMode, false, true)
		})

		// 3. Mounts Table Section
		groupSection(c, "Mounts", func() {
			if len(rec.Mounts) == 0 {
				ui.Row(c).FillWidth().Height(40).Padding(0, 16).AlignItems(ui.Center).Children(func() {
					ui.Text(c, "No host mounts").FontSize(13).TextColor(colDim)
				})
				return
			}
			// Table header (h=36)
			ui.Row(c).FillWidth().Height(36).Padding(0, 16).Gap(16).AlignItems(ui.Center).Children(func() {
				ui.Text(c, "Source").Grow(5).Shrink(1).MinWidth(0).FontSize(11).FontWeight(500).TextColor(colMuted).SingleLine()
				ui.Text(c, "Destination").Grow(4).Shrink(1).MinWidth(0).FontSize(11).FontWeight(500).TextColor(colMuted).SingleLine()
				ui.Text(c, "Mode").Width(92).Shrink(0).FontSize(11).FontWeight(500).TextColor(colMuted).SingleLine()
			})
			for i, m := range rec.Mounts {
				mount := m
				mode := "Read-write"
				if mount.ReadOnly {
					mode = "Read-only"
				}
				ui.Row(c.Key(fmt.Sprintf("mount-%d", i))).
					FillWidth().
					MinHeight(40).
					Padding(6, 16).
					Gap(16).
					AlignItems(ui.Center).
					BorderWidth(1, 0, 0, 0).
					BorderColor(colHairline).
					Children(func() {
						srcBtn := ui.ButtonBase(c).
							Grow(5).
							Shrink(1).
							MinWidth(0).
							Padding(2, 4).
							Radius(5).
							Justify(ui.Start).
							AlignItems(ui.Center).
							Cursor(ui.CursorPointer).
							Label("Reveal " + mount.Source + " in Finder").
							Tooltip("Reveal in Finder")
						sBg := ui.Transparent
						if srcBtn.Pressed() {
							sBg = colRowActive
						} else if srcBtn.Hovered() {
							sBg = colRowHover
						}
						srcBtn.Background(srcBtn.AnimateColor("bg", sBg, buttonColorAnim(srcBtn)))
						srcBtn.Children(func() {
							t := ui.Text(c, mount.Source).Font(monoFont).FontSize(12).TextColor(colText).SingleLine()
							if srcBtn.Hovered() {
								t.Underline()
							}
						})
						if srcBtn.Clicked() {
							a.revealInFinder(mount.Source)
						}

						ui.Text(c, mount.Destination).Grow(4).Shrink(1).MinWidth(0).Font(monoFont).FontSize(12).TextColor(colSecondary).SingleLine().Selectable()
						ui.Text(c, mode).Width(92).Shrink(0).FontSize(13).TextColor(colMuted).SingleLine()
					})
			}
		})

		// 4. Command & Log File Section
		groupSection(c, "Command", func() {
			rowIdx := 0
			if rec.Command != "" {
				groupKVRow(c, "Command", rec.Command, true, false)
				rowIdx++
			}
			if rec.LogPath != "" {
				groupCustomRow(c, "Log file", rowIdx > 0, func() {
					btn := ui.ButtonBase(c).
						Padding(3, 6).
						Radius(5).
						Cursor(ui.CursorPointer).
						Label("Reveal log file in Finder").
						Tooltip("Reveal in Finder")
					bBg := ui.Transparent
					bFg := colSecondary
					if btn.Pressed() {
						bBg = colRowActive
						bFg = colText
					} else if btn.Hovered() {
						bBg = colRowHover
						bFg = colText
					}
					btn.Background(btn.AnimateColor("bg", bBg, buttonColorAnim(btn)))
					fgCol := btn.AnimateColor("fg", bFg, hoverColorAnim)
					btn.Children(func() {
						t := ui.Text(c, rec.LogPath).Font(monoFont).FontSize(12).TextColor(fgCol).SingleLine()
						if btn.Hovered() {
							t.Underline()
						}
					})
					if btn.Clicked() {
						a.revealInFinder(rec.LogPath)
					}
				})
				rowIdx++
			}

			// Reconstructed copyable `dokar run …` CLI preview
			cmdRow := ui.Row(c).
				FillWidth().
				Padding(12, 16).
				Gap(12).
				AlignItems(ui.Center).
				Background(colTerminal)
			if rowIdx > 0 {
				cmdRow.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
			}
			cmdRow.Children(func() {
				ui.Text(c, runCmd).Grow(1).Font(monoFont).FontSize(11.5).LineHeight(1.45).TextColor(colMuted).Selectable()
				ic := iconCopy
				icCol := colMuted
				tip := "Copy command"
				if a.isCopied("run-cmd") {
					ic = iconCheck
					icCol = colText
					tip = "Copied"
				}
				if iconButton(c.Key("copy-run-cmd"), ic, 14, icCol, tip).Clicked() {
					a.copyWithFeedback("run-cmd", runCmd)
				}
			})
		})
	})
}

func (a *App) viewContainerLogs(c *ui.Context, rec dokar.ContainerRecord) {
	// Fallback for legacy container records created without a recorded log file.
	if rec.LogPath == "" {
		ui.Column(c).Grow(1).Center().Background(colTerminal).Padding(32).Gap(6).Children(func() {
			ui.Text(c, "No log file recorded for this container").FontSize(13.5).FontWeight(500).TextColor(colSecondary)
			ui.Text(c, "Start or recreate this container to record logs to disk.").FontSize(12).TextColor(colMuted)
		})
		return
	}

	var lines []string
	if a.tailer != nil {
		lines = a.tailer.VisibleLines(a.logFilter)
	}

	// Quiet log utility bar
	ui.Row(c).
		FillWidth().
		Height(44).
		Padding(0, 16).
		Gap(8).
		AlignItems(ui.Center).
		Background(colTerminal).
		BorderWidth(0, 0, 1, 0).
		BorderColor(colHairline).
		Children(func() {
			ui.TextInput(c.Key("log-filter"), &a.logFilter).
				Width(220).
				Height(30).
				FontSize(12).
				Placeholder("Filter logs…").
				Label("Filter logs")
			ui.Spacer(c)
			if a.logFilter != "" {
				ui.Textf(c, "%d lines", len(lines)).FontSize(11.5).TextColor(colDim).FontFeatures("tnum")
			}
			if ghostButton(c, "Clear", colMuted).Disabled(len(lines) == 0).Clicked() {
				if a.tailer != nil {
					a.tailer.Clear()
				}
				a.logFollow = true
			}
			copyLbl := "Copy"
			if a.isCopied("logs") {
				copyLbl = "Copied"
			}
			if ghostButton(c, copyLbl, colSecondary).Disabled(len(lines) == 0).Clicked() {
				if a.tailer != nil {
					a.copyWithFeedback("logs", a.tailer.CopyText(a.logFilter))
				}
			}
		})

	// Detect whether the user scrolled up away from bottom.
	if a.logScroll.MaxY > 4 {
		atBottom := a.logScroll.Y >= a.logScroll.MaxY-16
		a.logFollow = atBottom
	}
	if a.logFollow && (len(lines) != a.lastLogCount || a.logScroll.MaxY > 0) {
		a.logScroll.Y = math.MaxFloat32
	}
	a.lastLogCount = len(lines)

	ui.Box(c).Grow(1).FillWidth().Background(colTerminal).Children(func() {
		if len(lines) == 0 {
			ui.Column(c).Fill().Center().Padding(24).Children(func() {
				if a.logFilter != "" {
					ui.Text(c, "No matching log lines").FontSize(12.5).TextColor(colDim)
				} else if rec.IsRunning() {
					ui.Text(c, "Waiting for output…").FontSize(12.5).TextColor(colDim)
				} else {
					ui.Text(c, "No log output recorded").FontSize(12.5).TextColor(colDim)
				}
			})
		} else {
			ui.Scroll(c.Key("log-scroll-"+rec.ID)).
				TrackScroll(&a.logScroll).
				Fill().
				Padding(14, 18, 22, 18).
				Gap(2).
				Selectable().
				Children(func() {
					for i, line := range lines {
						txt := line
						if txt == "" {
							txt = " "
						}
						ui.Text(c.Key(i), txt).
							Font(monoFont).
							FontSize(12).
							LineHeight(1.48).
							TextColor(colSecondary)
					}
				})
		}

		// Quiet Jump to bottom chip ONLY when scrolled up
		scrolledUp := a.logScroll.MaxY > 24 && a.logScroll.Y < a.logScroll.MaxY-24
		if scrolledUp {
			jump := ui.ButtonBase(c.Key("jump-bottom")).
				Absolute().
				Right(18).
				Bottom(14).
				Height(28).
				Padding(0, 12).
				Radius(14).
				AlignItems(ui.Center).
				Cursor(ui.CursorPointer).
				Label("Jump to bottom").
				Transition(selectionFooterTransition(c))
			jBg := colChip
			jBorder := colChipLine
			if jump.Pressed() {
				jBg = colPaneLine
				jBorder = colFocusRing
			} else if jump.Hovered() {
				jBg = colChipHover
				jBorder = colFocusRing
			}
			jump.Background(jump.AnimateColor("bg", jBg, buttonColorAnim(jump))).
				Border(1, jump.AnimateColor("border", jBorder, hoverColorAnim))
			applyButtonPress(c, jump, pressChip, false)
			jump.Children(func() {
				ui.Text(c, "Jump to bottom ↓").FontSize(11.5).FontWeight(500).TextColor(colText).SingleLine()
			})
			if jump.Clicked() {
				a.logFollow = true
				a.logScroll.Y = math.MaxFloat32
			}
		}
	})
}

func (a *App) viewContainerTerminal(c *ui.Context, rec dokar.ContainerRecord) {
	if !rec.IsRunning() {
		ui.Column(c).Grow(1).Center().Background(colTerminal).Padding(32).Gap(10).Children(func() {
			ui.Text(c, "Container is not running").FontSize(13.5).FontWeight(500).TextColor(colSecondary)
			ui.Text(c, "Start the container to attach an interactive shell.").FontSize(12).TextColor(colMuted)
			if iconChipButton(c, iconPlay, "Start").Tooltip("Start container in place").Disabled(a.busyAction != "").Clicked() {
				a.startContainer(rec)
			}
		})
		return
	}

	a.ensureEmbeddedTerminal(rec)
	execCmd := dokar.ExecShellCommand(rec.Name)

	// Calm shell utility strip with rock-solid 1-click External Terminal launch
	ui.Row(c).
		FillWidth().
		Height(44).
		Padding(0, 16).
		Gap(8).
		AlignItems(ui.Center).
		Background(colTerminal).
		BorderWidth(0, 0, 1, 0).
		BorderColor(colHairline).
		Children(func() {
			ui.Text(c, execCmd).
				Grow(1).
				Font(monoFont).
				FontSize(11.5).
				TextColor(colMuted).
				SingleLine().
				Selectable()

			copyLbl := "Copy"
			if a.isCopied("exec") {
				copyLbl = "Copied"
			}
			if ghostButton(c, copyLbl, colMuted).Clicked() {
				a.copyWithFeedback("exec", execCmd)
			}
			if quietButton(c, "Reconnect").Clicked() {
				a.closeTerminal()
				a.ensureEmbeddedTerminal(rec)
			}
			if iconChipButton(c, iconTerminal, "Open in "+a.prefs.PreferredTerminal).Clicked() {
				a.openExternalTerminal(rec.Name)
			}
		})

	ui.Box(c).Grow(1).FillWidth().Background(colTerminal).Children(func() {
		switch {
		case a.term != nil && a.termContainerID == rec.ID:
			terminal.View(c.Key("term-"+rec.ID), a.term).Fill().AutoFocus()
		case a.termStarting:
			ui.Column(c).Fill().Center().Gap(8).Children(func() {
				liveSpinner(c.Key("term-spin"), 16, 1.5, colMuted)
				ui.Text(c, "Attaching shell…").FontSize(12.5).TextColor(colMuted)
			})
		default:
			ui.Column(c).Fill().Center().Padding(28).Gap(10).Children(func() {
				ui.Text(c, "Embedded terminal unavailable").FontSize(13.5).FontWeight(500).TextColor(colSecondary)
				if a.termErr != "" {
					ui.Text(c, a.termErr).Font(monoFont).FontSize(11.5).TextColor(colMuted).MaxWidth(460)
				}
				if iconChipButton(c, iconTerminal, "Open in "+a.prefs.PreferredTerminal).Clicked() {
					a.openExternalTerminal(rec.Name)
				}
			})
		}
	})
}