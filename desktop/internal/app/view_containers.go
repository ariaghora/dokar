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
	sections := a.groupFilteredContainers(a.filterQuery)
	visibleCount := len(a.visibleContainers())
	hasAny := len(sections.Stacks) > 0 || len(sections.StandaloneRunning) > 0 || len(sections.StandaloneExited) > 0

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

			if !hasAny {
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
						for si, stack := range sections.Stacks {
							stackWrap := ui.Column(c.Key("stack-wrap-" + stack.Project)).FillWidth().Gap(2)
							if si > 0 {
								stackWrap.Padding(6, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
							}
							stackWrap.Children(func() {
								a.viewComposeStackHeader(c, stack)
								if !stack.Collapsed {
									for _, rec := range stack.Containers {
										a.viewContainerRow(c, r, rec, true)
									}
								}
							})
						}

						if len(sections.StandaloneRunning) > 0 {
							runWrap := ui.Column(c.Key("standalone-running")).FillWidth().Gap(4)
							if len(sections.Stacks) > 0 {
								runWrap.Padding(8, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
							}
							runWrap.Children(func() {
								if len(sections.Stacks) > 0 || len(sections.StandaloneExited) > 0 {
									viewContainerSectionHeader(c, "Running")
								}
								for _, rec := range sections.StandaloneRunning {
									a.viewContainerRow(c, r, rec, false)
								}
							})
						}

						if len(sections.StandaloneExited) > 0 {
							exitedWrap := ui.Column(c.Key("standalone-exited")).FillWidth().Gap(4)
							if len(sections.Stacks) > 0 || len(sections.StandaloneRunning) > 0 {
								exitedWrap.Padding(8, 0, 0, 0).BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
							}
							exitedWrap.Children(func() {
								viewContainerSectionHeader(c, "Stopped")
								for _, rec := range sections.StandaloneExited {
									a.viewContainerRow(c, r, rec, false)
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

func viewContainerSectionHeader(c *ui.Context, title string) {
	ui.Row(c).FillWidth().Padding(2, 12, 2, 12).AlignItems(ui.Center).Children(func() {
		ui.Text(c, title).FontSize(11).FontWeight(500).TextColor(colMuted).SingleLine()
	})
}

func compactStackIconButton(c *ui.Context, svg *ui.SVG, iconSize float32, iconColor ui.Color, label, tooltip string, disabled bool, spinDeg float32) ui.Element {
	b := ui.ButtonBase(c).
		Size(24, 24).
		Radius(6).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Cursor(ui.CursorPointer).
		Disabled(disabled).
		Label(label).
		Tooltip(tooltip)
	bg := ui.Transparent
	ic := iconColor
	if disabled {
		ic = colDim
	} else if b.Pressed() {
		bg = colRowActive
		ic = colText
	} else if b.Hovered() {
		bg = colRowHover
		ic = colText
	}
	b.Background(b.AnimateColor("bg", bg, buttonColorAnim(b)))
	icCol := b.AnimateColor("ic", ic, hoverColorAnim)
	applyButtonPress(c, b, pressSmall, disabled)
	b.Children(func() {
		el := ui.Icon(c, svg).Size(iconSize, iconSize).TextColor(icCol)
		if !c.Preferences().ReduceMotion && spinDeg != 0 {
			deg := el.AnimateTo("spin", spinDeg, refreshSpinAnim)
			if deg != 0 {
				el.Rotate(deg)
			}
		}
	})
	return b
}

func (a *App) viewComposeStackHeader(c *ui.Context, stack composeStackGroup) {
	busy := a.isBusy()
	ui.Row(c.Key("stack-hdr-"+stack.Project)).
		FillWidth().
		Height(34).
		Padding(0, 4, 0, 4).
		Gap(4).
		AlignItems(ui.Center).
		Children(func() {
			toggle := ui.ButtonBase(c.Key("stack-toggle-" + stack.Project)).
				Grow(1).
				Shrink(1).
				MinWidth(0).
				Height(30).
				Padding(0, 6).
				Gap(6).
				Radius(6).
				AlignItems(ui.Center).
				Cursor(ui.CursorPointer).
				Label("Toggle stack " + stack.Project)
			tBg := ui.Transparent
			tFg := colSecondary
			if toggle.Pressed() {
				tBg = colRowActive
				tFg = colText
			} else if toggle.Hovered() {
				tBg = colRowHover
				tFg = colText
			}
			toggle.Background(toggle.AnimateColor("bg", tBg, buttonColorAnim(toggle)))
			fgCol := toggle.AnimateColor("fg", tFg, hoverColorAnim)
			toggle.Children(func() {
				chevTarget := float32(90)
				if stack.Collapsed {
					chevTarget = 0
				}
				chev := ui.Icon(c.Key("chev-"+stack.Project), iconChevronR).Size(12, 12).TextColor(fgCol).Shrink(0)
				if c.Preferences().ReduceMotion {
					chev.Jump("rot", chevTarget)
				}
				if deg := chev.AnimateTo("rot", chevTarget, glideSpring); deg != 0 {
					chev.Rotate(deg)
				}
				nameEl := ui.Text(c, stack.Project).Grow(1).Shrink(1).MinWidth(0).FontSize(12).FontWeight(600).TextColor(fgCol).SingleLine()
				if nameEl.Truncated() {
					nameEl.Tooltip(stack.Project)
				}
				badgeFg := colMuted
				if stack.RunningCount > 0 && stack.RunningCount == stack.TotalCount {
					badgeFg = colSecondary
				}
				ui.Row(c).
					Height(18).
					Padding(0, 6).
					Radius(radiusPill).
					Shrink(0).
					AlignItems(ui.Center).
					Background(colChip).
					Children(func() {
						ui.Textf(c, "%d/%d", stack.RunningCount, stack.TotalCount).
							FontSize(10.5).FontWeight(500).TextColor(badgeFg).FontFeatures("tnum").SingleLine()
					})
			})
			if toggle.Clicked() {
				a.toggleStackCollapsed(stack.Project)
			}

			// Quick stack-level lifecycle controls
			ui.Row(c).Gap(2).AlignItems(ui.Center).Shrink(0).Children(func() {
				if stack.RunningCount < stack.TotalCount {
					if compactStackIconButton(c.Key("stack-start-"+stack.Project), iconPlay, 11, colMuted, "Start stack "+stack.Project, "Start stack", busy, 0).Clicked() {
						a.startComposeStack(stack.Project)
					}
				}
				if stack.RunningCount > 0 {
					if compactStackIconButton(c.Key("stack-restart-"+stack.Project), iconRotateCW, 11, colMuted, "Restart stack "+stack.Project, "Restart stack", busy, a.spinDegrees("stack-restart-"+stack.Project)).Clicked() {
						a.triggerSpin("stack-restart-" + stack.Project)
						a.restartComposeStack(stack.Project)
					}
					if compactStackIconButton(c.Key("stack-stop-"+stack.Project), iconSquare, 10, colMuted, "Stop stack "+stack.Project, "Stop stack", busy, 0).Clicked() {
						a.stopComposeStack(stack.Project)
					}
				}
			})
		})
}

func (a *App) viewContainerRow(c *ui.Context, r *rowGlideSet, rec dokar.ContainerRecord, inStack bool) {
	selected := a.isContainerSelected(rec.ID)
	running := rec.IsRunning()
	ports := rec.ParsedPorts()
	healthStatus := rec.HealthStatus()
	leftPad := float32(12)
	if inStack {
		leftPad = 20
	}

	row := ui.Row(c.Key(rec.ID)).
		FillWidth().
		Height(48).
		Padding(0, 12, 0, leftPad).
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
					dotCol := colSecondary
					pulse := false
					switch healthStatus {
					case "unhealthy":
						dotCol = colDanger
					case "starting":
						dotCol = colHealthStarting
						pulse = true
					}
					livePulseDot(c.Key("dot-"+rec.ID), dotCol, 4.5, 9, pulse)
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
			if svc := rec.ComposeService(); inStack && svc != "" && svc != rec.Name {
				svcCol := colSecondary
				if !running && !selected {
					svcCol = colMuted
				}
				ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
					ui.Text(c, svc).FontSize(11).FontWeight(500).TextColor(svcCol).SingleLine().Shrink(0)
					ui.Text(c, imgLabel).Grow(1).Shrink(1).MinWidth(0).FontSize(11).FontWeight(400).TextColor(subCol).SingleLine()
				})
			} else {
				ui.Text(c, imgLabel).FontSize(11).FontWeight(400).TextColor(subCol).SingleLine()
			}
		})

		// Right trailing indicators: exception/transition health state only (never "healthy") plus :port or `exit N`.
		ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
			switch healthStatus {
			case "unhealthy":
				healthStatusPill(c.Key("row-health-"+rec.ID), "unhealthy", true)
			case "starting":
				if running {
					ui.Text(c, "starting").FontSize(10.5).FontWeight(500).TextColor(colHealthStarting).SingleLine()
				}
			}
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
						ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
							nameEl := ui.Text(c, rec.Name).Shrink(1).MinWidth(0).FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
							if nameEl.Truncated() {
								nameEl.Tooltip(rec.Name)
							}
							switch rec.HealthStatus() {
							case "unhealthy":
								ui.Row(c.Key("hdr-health-"+rec.ID)).
									Height(19).
									Padding(0, 6).
									Radius(5).
									Shrink(0).
									AlignItems(ui.Center).
									Background(colHealthUnhealthyBg).
									Border(1, colHealthUnhealthyLine).
									Children(func() {
										ui.Text(c, "Unhealthy").FontSize(11).FontWeight(500).TextColor(colDanger).SingleLine()
									})
							case "starting":
								if running {
									ui.Text(c, "Starting").FontSize(11).FontWeight(500).TextColor(colHealthStarting).SingleLine().Shrink(0)
								}
							default:
								if !running && rec.ExitCode != 0 {
									ui.Text(c, "Exited").FontSize(11).FontWeight(500).TextColor(colDanger).SingleLine().Shrink(0)
								}
							}
						})
						img := rec.Image
						if img == "" {
							img = "alpine"
						}
						if running {
							ui.Text(c, img).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
						} else {
							ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
								ui.Text(c, img).Shrink(1).MinWidth(0).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
								inlineDivider(c)
								if rec.ExitCode != 0 {
									ui.Textf(c, "exit %d", rec.ExitCode).FontSize(11).FontWeight(400).TextColor(colDanger).FontFeatures("tnum").SingleLine().Shrink(0)
								} else {
									ui.Text(c, "exited").FontSize(11).FontWeight(400).TextColor(colDim).SingleLine().Shrink(0)
								}
							})
						}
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
	healthStatus := rec.HealthStatus()

	ui.Scroll(c.Key("info-"+rec.ID)).Grow(1).Padding(20, 24, 24, 24).Gap(16).Children(func() {
		// 0. Live Resources Card (running containers only)
		if rec.IsRunning() {
			a.viewContainerLiveResources(c, rec)
		}

		// 1. Runtime Info Group
		groupCard(c, func() {
			groupKVRow(c, "Image", img, false, false)
			groupCustomRow(c, "Status", true, func() {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
					if rec.IsRunning() {
						dotCol := colSecondary
						pulse := false
						switch healthStatus {
						case "unhealthy":
							dotCol = colDanger
						case "starting":
							dotCol = colHealthStarting
							pulse = true
						}
						livePulseDot(c.Key("info-dot-"+rec.ID), dotCol, 5, 10, pulse)
						switch healthStatus {
						case "healthy":
							ui.Text(c, "Running (healthy)").FontSize(13).FontWeight(400).TextColor(colText).SingleLine().Selectable()
						case "unhealthy":
							ui.Text(c, "Running").FontSize(13).FontWeight(400).TextColor(colText).SingleLine().Selectable()
							inlineDivider(c)
							ui.Text(c, "Unhealthy").FontSize(13).FontWeight(500).TextColor(colDanger).SingleLine()
						case "starting":
							ui.Text(c, "Running").FontSize(13).FontWeight(400).TextColor(colText).SingleLine().Selectable()
							inlineDivider(c)
							ui.Text(c, "Starting").FontSize(13).FontWeight(500).TextColor(colHealthStarting).SingleLine()
						default:
							ui.Text(c, "Running").FontSize(13).FontWeight(400).TextColor(colText).SingleLine().Selectable()
						}
					} else {
						exitCol := colText
						if rec.ExitCode != 0 {
							exitCol = colDanger
						}
						ui.Textf(c, "Exited (%d)", rec.ExitCode).FontSize(13).FontWeight(400).TextColor(exitCol).FontFeatures("tnum").SingleLine().Selectable()
					}
					if dur := rec.StatusDuration(now); dur != "" {
						inlineDivider(c)
						ui.Text(c, dur).FontSize(13).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					}
				})
			})
			if proj := rec.ComposeProject(); proj != "" {
				composeVal := proj
				if svc := rec.ComposeService(); svc != "" {
					composeVal = proj + " / " + svc
				}
				groupKVRow(c, "Compose", composeVal, false, true)
			}
			groupCustomRow(c, "Restart Policy", true, func() {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
					ui.Text(c, rec.RestartPolicyLabel()).Font(monoFont).FontSize(12).TextColor(colText).SingleLine().Selectable()
					if rec.RestartCount > 0 {
						unit := "restarts"
						if rec.RestartCount == 1 {
							unit = "restart"
						}
						inlineDivider(c)
						ui.Textf(c, "%d %s", rec.RestartCount, unit).
							FontSize(12).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					}
				})
			})
			groupKVRow(c, "Rootfs", rec.RootfsModeLabel(), false, true)
			groupCustomRow(c, "Resources", true, func() {
				ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
					ui.Textf(c, "%d vCPU", rec.EffectiveVCPUs()).FontSize(13).FontWeight(400).TextColor(colText).FontFeatures("tnum").SingleLine()
					inlineDivider(c)
					ui.Text(c, dokar.FormatMemLimitMiB(rec.EffectiveMemMiB())).FontSize(13).FontWeight(400).TextColor(colText).FontFeatures("tnum").SingleLine()
				})
			})
			pidVal := "—"
			if rec.IsRunning() && rec.PID > 0 {
				pidVal = fmt.Sprintf("%d", rec.PID)
			}
			groupKVRow(c, "Host PID", pidVal, true, true)
			groupKVRow(c, "Container ID", rec.ID, true, true)
		})

		// 1b. Healthcheck Section (shown whenever a healthcheck is configured or recorded)
		if rec.HasHealthcheck() {
			groupSection(c, "Healthcheck", func() {
				rowIdx := 0
				if healthStatus != "" {
					fg, _, _, title := healthStatusPalette(healthStatus)
					groupCustomRow(c, "State", false, func() {
						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							ui.Text(c, title).FontSize(13).FontWeight(500).TextColor(fg).SingleLine()
							if streak := rec.HealthFailingStreak(); streak > 0 {
								unit := "failures"
								if streak == 1 {
									unit = "failure"
								}
								inlineDivider(c)
								ui.Textf(c, "%d consecutive %s", streak, unit).
									FontSize(12).TextColor(colDanger).FontFeatures("tnum").SingleLine()
							}
						})
					})
					rowIdx++
				}
				if rec.Healthcheck != nil {
					if cmdSummary := rec.Healthcheck.CommandSummary(); cmdSummary != "" {
						groupKVRow(c, "Probe", cmdSummary, true, rowIdx > 0)
						rowIdx++
					}
					if rec.Healthcheck.IsConfigured() {
						interval, timeout, startPeriod, retries := rec.Healthcheck.ScheduleFields()
						strip := ui.Row(c.Key("hc-sched-" + rec.ID)).FillWidth()
						if rowIdx > 0 {
							strip.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
						}
						cols := []struct {
							label string
							val   string
						}{
							{"Interval", interval},
							{"Timeout", timeout},
							{"Start Period", startPeriod},
							{"Retries", retries},
						}
						strip.Children(func() {
							for i, col := range cols {
								cell := ui.Column(c.Key(fmt.Sprintf("hc-col-%d", i))).
									Grow(1).
									Shrink(1).
									MinWidth(0).
									Padding(10, 16).
									Gap(3)
								if i > 0 {
									cell.BorderWidth(0, 0, 0, 1).BorderColor(colHairline)
								}
								valCol := colText
								if col.val == "—" {
									valCol = colDim
								}
								cell.Children(func() {
									ui.Text(c, col.label).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
									ui.Text(c, col.val).FontSize(13).FontWeight(500).TextColor(valCol).FontFeatures("tnum").SingleLine()
								})
							}
						})
						rowIdx++
					}
				}
				if latest := rec.LatestHealthLog(); latest != nil {
					groupCustomRow(c, "Latest Probe", rowIdx > 0, func() {
						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							exitCol := colHealthHealthy
							if latest.ExitCode != 0 {
								exitCol = colDanger
							}
							ui.Textf(c, "exit %d", latest.ExitCode).
								Font(monoFont).FontSize(12).FontWeight(500).TextColor(exitCol).FontFeatures("tnum").SingleLine()
							if tsLabel, tsRaw := formatHealthProbeTime(*latest, now); tsLabel != "" {
								inlineDivider(c)
								tsEl := ui.Text(c, tsLabel).FontSize(12).TextColor(colMuted).FontFeatures("tnum").SingleLine()
								if tsRaw != "" && tsRaw != tsLabel {
									tsEl.Tooltip(tsRaw)
								}
							}
						})
					})
					rowIdx++
					if out := strings.TrimSpace(latest.Output); out != "" {
						displayOut := out
						if len(displayOut) > 600 {
							displayOut = displayOut[:600] + "…"
						}
						outRow := ui.Row(c).
							FillWidth().
							Padding(10, 16).
							Gap(12).
							AlignItems(ui.Center).
							Background(colTerminal).
							BorderWidth(1, 0, 0, 0).
							BorderColor(colHairline)
						outRow.Children(func() {
							ui.Text(c, displayOut).Grow(1).Font(monoFont).FontSize(11.5).LineHeight(1.45).TextColor(colSecondary).Selectable()
							ic := iconCopy
							icCol := colMuted
							tip := "Copy probe output"
							if a.isCopied("health-out-" + rec.ID) {
								ic = iconCheck
								icCol = colText
								tip = "Copied"
							}
							if iconButton(c.Key("copy-health-out-"+rec.ID), ic, 14, icCol, tip).Clicked() {
								a.copyWithFeedback("health-out-"+rec.ID, out)
							}
						})
					}
				} else {
					waitRow := ui.Row(c).FillWidth().Height(40).Padding(0, 16).AlignItems(ui.Center)
					if rowIdx > 0 {
						waitRow.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
					}
					waitRow.Children(func() {
						ui.Text(c, "Waiting for first probe…").FontSize(12.5).TextColor(colDim)
					})
				}
			})
		}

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

			ipVal := rec.NetworkIP
			if ipVal == "" {
				ipVal = "10.0.2.15"
			}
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

		// 3b. Labels Section (highlighting Compose project/service with click-to-copy values)
		if len(rec.Labels) > 0 {
			a.viewContainerLabelsSection(c, rec)
		}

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

func formatHealthProbeTime(entry dokar.HealthLogEntry, now time.Time) (label, raw string) {
	raw = strings.TrimSpace(entry.End)
	if raw == "" {
		raw = strings.TrimSpace(entry.Start)
	}
	if ts, ok := entry.Timestamp(); ok {
		if now.After(ts) {
			return dokar.FormatDurationShort(now.Sub(ts)) + " ago", raw
		}
		return ts.Local().Format("15:04:05"), raw
	}
	return raw, raw
}

func orderedLabelsForDisplay(rec dokar.ContainerRecord) []dokar.LabelEntry {
	sorted := rec.SortedLabels()
	if len(sorted) <= 1 {
		return sorted
	}
	priority := func(k string) int {
		switch k {
		case dokar.LabelComposeProject:
			return 0
		case dokar.LabelComposeService:
			return 1
		default:
			if strings.HasPrefix(k, "com.docker.compose.") {
				return 2
			}
			return 3
		}
	}
	out := make([]dokar.LabelEntry, 0, len(sorted))
	for tier := 0; tier <= 3; tier++ {
		for _, entry := range sorted {
			if priority(entry.Key) == tier {
				out = append(out, entry)
			}
		}
	}
	return out
}

func (a *App) viewContainerLabelsSection(c *ui.Context, rec dokar.ContainerRecord) {
	entries := orderedLabelsForDisplay(rec)
	groupSection(c, "Labels", func() {
		for i, entry := range entries {
			lbl := entry
			isPrimaryCompose := lbl.Key == dokar.LabelComposeProject || lbl.Key == dokar.LabelComposeService
			row := ui.Row(c.Key(fmt.Sprintf("label-row-%d", i))).
				FillWidth().
				MinHeight(40).
				Padding(6, 16).
				Gap(12).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center)
			if i > 0 {
				row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
			}
			row.Children(func() {
				ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
					keyCol := colMuted
					if isPrimaryCompose {
						keyCol = colSecondary
					}
					ui.Text(c, lbl.Key).Font(monoFont).FontSize(12).TextColor(keyCol).SingleLine()
					if isPrimaryCompose {
						ui.Row(c).Height(17).Padding(0, 5).Radius(4).Background(colChip).Border(1, colChipLine).AlignItems(ui.Center).Children(func() {
							ui.Text(c, "Compose").FontSize(10).FontWeight(500).TextColor(colSecondary).SingleLine()
						})
					}
				})

				copyKey := "label-" + rec.ID + "-" + lbl.Key
				copied := a.isCopied(copyKey)
				valDisplay := lbl.Value
				if valDisplay == "" {
					valDisplay = "—"
				}
				tip := "Copy " + lbl.Key
				if copied {
					tip = "Copied"
				}
				valBtn := ui.ButtonBase(c.Key("copy-lbl-" + lbl.Key)).
					Shrink(1).
					MinWidth(0).
					Padding(3, 6).
					Gap(6).
					Radius(6).
					AlignItems(ui.Center).
					Cursor(ui.CursorPointer).
					Label("Copy label " + lbl.Key).
					Tooltip(tip)
				vBg := ui.Transparent
				vFg := colText
				icColTarget := colDim
				if copied {
					icColTarget = colHealthHealthy
				} else if valBtn.Pressed() {
					vBg = colRowActive
					icColTarget = colText
				} else if valBtn.Hovered() {
					vBg = colRowHover
					icColTarget = colSecondary
				}
				valBtn.Background(valBtn.AnimateColor("bg", vBg, buttonColorAnim(valBtn)))
				icCol := valBtn.AnimateColor("ic", icColTarget, hoverColorAnim)
				applyButtonPress(c, valBtn, pressChip, false)
				valBtn.Children(func() {
					valEl := ui.Text(c, valDisplay).Shrink(1).MinWidth(0).Font(monoFont).FontSize(12).TextColor(vFg).SingleLine()
					if valEl.Truncated() {
						valEl.Tooltip(lbl.Value)
					}
					ic := iconCopy
					if copied {
						ic = iconCheck
					}
					ui.Icon(c, ic).Size(12, 12).TextColor(icCol).Shrink(0)
				})
				if valBtn.Clicked() && lbl.Value != "" {
					a.copyWithFeedback(copyKey, lbl.Value)
				}
			})
		}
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
			terminal.View(c.Key("term-"+rec.ID), a.term).Bind(&a.termHandle).Fill().AutoFocus()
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