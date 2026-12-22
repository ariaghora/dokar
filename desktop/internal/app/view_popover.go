package app

import (
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// ViewPopover builds the compact menu bar companion popover matching 03 — Menu Bar in design/dokar-desktop.design.json.
func (a *App) ViewPopover(c *ui.Context) {
	c.SetTheme(dokarTheme())

	if c.Shortcut(0, ui.KeyEscape) {
		if a.popoverWin != nil {
			a.popoverWin.Hide()
		}
	}

	running := a.runningContainers()
	var totalMemMiB uint64
	for _, rec := range running {
		totalMemMiB += rec.EffectiveMemMiB()
	}

	ui.Column(c).
		Fill().
		Background(colPane).
		Border(1, colPaneLine).
		Radius(radiusPane).
		Clip().
		Padding(8).
		Gap(4).
		Children(func() {
			// Popover Header: "Dokar" + running count on left, quiet tabular telemetry pair on right.
			ui.Row(c).
				FillWidth().
				MinHeight(36).
				Padding(2, 8, 4, 8).
				Gap(8).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				Children(func() {
					ui.Column(c).Gap(0).Shrink(0).Children(func() {
						ui.Text(c, "Dokar").FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
						ui.Textf(c, "%d running", len(running)).FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					})
					if len(running) > 0 {
						if a.metrics.Aggregate.SampledCount > 0 {
							ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
								ui.Text(c, dokar.FormatMemBytes(a.metrics.Aggregate.TotalMemBytes)).
									FontSize(11.5).FontWeight(500).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
								inlineDivider(c)
								ui.Text(c, dokar.FormatCPUPercent(a.metrics.Aggregate.TotalCPUPct)+" CPU").
									FontSize(11.5).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
							})
						} else {
							ui.Text(c, dokar.FormatMemLimitMiB(totalMemMiB)).
								FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine().Shrink(0)
						}
					}
				})

			if len(running) == 0 {
				ui.Row(c).FillWidth().Height(44).Padding(0, 8).AlignItems(ui.Center).Justify(ui.Center).Children(func() {
					ui.Text(c, "No running containers").FontSize(12.5).TextColor(colMuted)
				})
			} else {
				ui.Scroll(c.Key("popover-list")).Shrink(1).MaxHeight(240).Children(func() {
					listCol := ui.Column(c.Key("popover-rows")).FillWidth().Gap(4)
					a.popoverListGlide.column(c, listCol, popoverRowGlideLook(), func(gl *rowGlideSet) {
						for _, rec := range running {
							r := rec
							ports := r.ParsedPorts()
							row := ui.Row(c.Key("pop-" + r.ID)).
								FillWidth().
								Height(44).
								Padding(0, 8).
								Gap(8).
								Radius(radiusSm).
								Justify(ui.SpaceBetween).
								AlignItems(ui.Center).
								Cursor(ui.CursorPointer)
							gl.track(row)
							hovered := row.Hovered()

							var subAction bool
							m, hasMetrics := a.metrics.ForContainer(r.ID)
							hasSample := hasMetrics && m.HasSample
							row.Children(func() {
								ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(0).Children(func() {
									ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
										dotCol := colSecondary
										pulse := false
										switch r.HealthStatus() {
										case "unhealthy":
											dotCol = colDanger
										case "starting":
											dotCol = colHealthStarting
											pulse = true
										}
										livePulseDot(c.Key("pop-dot-"+r.ID), dotCol, 4.5, 9, pulse)
										ui.Text(c, r.Name).Grow(1).Shrink(1).MinWidth(0).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
									})
									img := r.Image
									if img == "" {
										img = "alpine"
									}
									if (hovered || hasSample) && len(ports) > 0 && ports[0].HostPort > 0 {
										ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
											ui.Text(c, img).Shrink(1).MinWidth(0).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
											inlineDivider(c)
											ui.Text(c, ports[0].ShortLabel()).FontSize(11).FontWeight(400).TextColor(colDim).FontFeatures("tnum").SingleLine().Shrink(0)
										})
									} else {
										ui.Text(c, img).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
									}
								})

								if hovered {
									ui.Row(c.Key("pop-actions-"+r.ID)).Gap(4).AlignItems(ui.Center).Shrink(0).Transition(inspectorEnterTransition(c)).Children(func() {
										if len(ports) > 0 && ports[0].HostPort > 0 {
											pm := ports[0]
											if popoverRowIcon(c.Key("pop-open-"+r.ID), iconArrowUR, colSecondary, "Open "+pm.URL()).Clicked() {
												subAction = true
												a.openExternalURL(pm.URL())
											}
										}
										if popoverRowIcon(c.Key("pop-term-"+r.ID), iconTerminal, colSecondary, "Open shell in "+a.prefs.PreferredTerminal).Clicked() {
											subAction = true
											if a.popoverWin != nil {
												a.popoverWin.Hide()
											}
											a.openExternalTerminal(r.Name)
										}
										if popoverRowIcon(c.Key("pop-stop-"+r.ID), iconSquare, colMuted, "Stop "+r.Name).Clicked() {
											subAction = true
											a.stopContainer(r.ID)
										}
									})
								} else if hasSample {
									ui.Column(c.Key("pop-metrics-"+r.ID)).Shrink(0).AlignItems(ui.End).Gap(1).Children(func() {
										ui.Text(c, dokar.FormatCPUPercent(m.CPUPercent)).
											FontSize(11.5).FontWeight(500).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
										ui.Text(c, dokar.FormatMemBytes(m.MemBytes)).
											FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
									})
								} else if len(ports) > 0 && ports[0].HostPort > 0 {
									pm := ports[0]
									pBtn := ui.ButtonBase(c.Key("pop-port-" + r.ID)).
										Padding(2, 5).
										Radius(4).
										Cursor(ui.CursorPointer).
										Label("Open " + pm.URL())
									pBtn.Children(func() {
										ui.Text(c, pm.ShortLabel()).FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
									})
									if pBtn.Clicked() {
										subAction = true
										a.openExternalURL(pm.URL())
									}
								}
							})

							if !subAction && gl.clicked(row) {
								if a.popoverWin != nil {
									a.popoverWin.Hide()
								}
								a.page = PageContainers
								a.selectContainer(r.ID)
								a.containerTab = TabLogs
								a.showMainWindow()
								a.invalidateMain()
							}
						}
					})
				})
			}

			// Menu Actions & Footer share one gliding hover backdrop across both sections.
			menuCol := ui.Column(c.Key("popover-menu-rows")).FillWidth()
			a.popoverMenuGlide.column(c, menuCol, popoverRowGlideLook(), func(gl *rowGlideSet) {
				ui.Column(c).
					FillWidth().
					Padding(4, 0).
					BorderWidth(1, 0, 0, 0).
					BorderColor(colHairline).
					Children(func() {
						popoverMenuRow(c.Key("pop-menu-run"), gl, "Run Container…", "⌘N", colText, func() {
							if a.popoverWin != nil {
								a.popoverWin.Hide()
							}
							a.showMainWindow()
							a.openRunSheet("")
							a.invalidateMain()
						})
						popoverMenuRow(c.Key("pop-menu-open"), gl, "Open Dokar", "⌘O", colText, func() {
							if a.popoverWin != nil {
								a.popoverWin.Hide()
							}
							a.showMainWindow()
						})
					})

				// Menu Footer (top hairline, Quit Dokar + "CLI stays active")
				ui.Column(c).
					FillWidth().
					Padding(4, 0, 0, 0).
					BorderWidth(1, 0, 0, 0).
					BorderColor(colHairline).
					Children(func() {
						popoverMenuRow(c.Key("pop-menu-quit"), gl, "Quit Dokar", "CLI stays active", colSecondary, func() {
							mygo.App.Quit()
						})
					})
			})
		})
}

func popoverRowIcon(c *ui.Context, svg *ui.SVG, color ui.Color, label string) ui.Element {
	b := ui.ButtonBase(c).
		Size(24, 24).
		Radius(6).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Cursor(ui.CursorPointer).
		Label(label).
		Tooltip(label)
	bg := ui.Transparent
	ic := color
	if b.Pressed() {
		bg = colPaneLine
		ic = colText
	} else if b.Hovered() {
		bg = colChip
		ic = colText
	}
	b.Background(b.AnimateColor("bg", bg, buttonColorAnim(b)))
	icCol := b.AnimateColor("ic", ic, hoverColorAnim)
	applyButtonPress(c, b, pressSmall, false)
	b.Children(func() {
		ui.Icon(c, svg).Size(12, 12).TextColor(icCol)
	})
	return b
}

func popoverMenuRow(c *ui.Context, gl *rowGlideSet, label, trailing string, labelColor ui.Color, onClick func()) {
	b := ui.ButtonBase(c).
		FillWidth().
		Height(32).
		Padding(0, 8).
		Radius(radiusSm).
		Justify(ui.SpaceBetween).
		AlignItems(ui.Center).
		Cursor(ui.CursorPointer).
		Label(label)
	gl.track(b)
	tcTarget := labelColor
	if b.Hovered() {
		tcTarget = colText
	}
	tc := b.AnimateColor("fg", tcTarget, hoverColorAnim)
	b.Children(func() {
		ui.Text(c, label).FontSize(13).FontWeight(400).TextColor(tc).SingleLine()
		if trailing != "" {
			ui.Text(c, trailing).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
		}
	})
	if gl.clicked(b) && onClick != nil {
		onClick()
	}
}