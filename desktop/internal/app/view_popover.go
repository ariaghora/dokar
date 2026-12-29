package app

import (
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// ViewPopover builds the compact menu bar companion popover matching 03 Menu Bar in design/dokar-desktop.design.json.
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
						ui.Text(c, "Dokar").FontSize(textBody).FontWeight(600).TextColor(colText).SingleLine()
						ui.Textf(c, "%d running", len(running)).FontSize(textCaption).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					})
					if len(running) > 0 {
						if a.metrics.Aggregate.SampledCount > 0 {
							ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
								ui.Text(c, dokar.FormatMemBytes(a.metrics.Aggregate.TotalMemBytes)).
									FontSize(textCaption).FontWeight(500).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
								inlineDivider(c)
								ui.Text(c, dokar.FormatCPUPercent(a.metrics.Aggregate.TotalCPUPct)+" CPU").
									FontSize(textCaption).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
							})
						} else {
							ui.Text(c, dokar.FormatMemLimitMiB(totalMemMiB)).
								FontSize(textCaption).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine().Shrink(0)
						}
					}
				})

			if len(running) == 0 {
				ui.Row(c).FillWidth().Height(44).Padding(0, 8).AlignItems(ui.Center).Justify(ui.Center).Children(func() {
					ui.Text(c, "No running containers").FontSize(textSmall).TextColor(colMuted)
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
										ui.Text(c, r.Name).Grow(1).Shrink(1).MinWidth(0).FontSize(textBody).FontWeight(500).TextColor(colText).SingleLine()
									})
									img := r.Image
									if img == "" {
										img = "alpine"
									}
									if hasSample && len(ports) > 0 && ports[0].HostPort > 0 {
										ui.Row(c).FillWidth().Gap(6).AlignItems(ui.Center).Children(func() {
											ui.Text(c, img).Shrink(1).MinWidth(0).FontSize(textCaption).FontWeight(400).TextColor(colMuted).SingleLine()
											inlineDivider(c)
											ui.Text(c, ports[0].ShortLabel()).FontSize(textCaption).FontWeight(400).TextColor(colDim).FontFeatures("tnum").SingleLine().Shrink(0)
										})
									} else {
										ui.Text(c, img).FontSize(textCaption).FontWeight(400).TextColor(colMuted).SingleLine()
									}
								})

								// Right-side slot stays in flow so container names and subtitles never shift on hover.
								if hasSample {
									mCol := ui.Column(c.Key("pop-metrics-" + r.ID)).Shrink(0).AlignItems(ui.End).Gap(1)
									if hovered {
										mCol.Opacity(0).IgnoreInput(true)
									}
									mCol.Children(func() {
										ui.Text(c, dokar.FormatCPUPercent(m.CPUPercent)).
											FontSize(textCaption).FontWeight(500).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
										ui.Text(c, dokar.FormatMemBytes(m.MemBytes)).
											FontSize(textCaption).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
									})
								} else if len(ports) > 0 && ports[0].HostPort > 0 {
									pm := ports[0]
									pBtn := ui.ButtonBase(c.Key("pop-port-" + r.ID)).
										Padding(2, 6).
										Radius(radiusCompact).
										Cursor(ui.CursorPointer).
										Label("Open " + pm.URL()).
										Tooltip("Open " + pm.URL())
									pBg := ui.Transparent
									pcTarget := colMuted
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
									if hovered {
										pBtn.Opacity(0).IgnoreInput(true)
									}
									pBtn.Children(func() {
										t := ui.Text(c, pm.ShortLabel()).FontSize(textCaption).FontWeight(400).TextColor(pc).FontFeatures("tnum").SingleLine()
										if pBtn.Hovered() {
											t.Underline()
										}
									})
									if pBtn.Clicked() {
										subAction = true
										a.openExternalURL(pm.URL())
									}
								}

								if hovered {
									actBg := colRowHover
									if row.Pressed() {
										actBg = colRowActive
									}
									ui.Row(c.Key("pop-actions-"+r.ID)).
										Absolute().
										Right(6).
										Top(10).
										Height(24).
										Padding(0, 2, 0, 6).
										Gap(4).
										Radius(radiusCompact).
										Background(actBg).
										AlignItems(ui.Center).
										Transition(inspectorEnterTransition(c)).
										Children(func() {
											if len(ports) > 0 && ports[0].HostPort > 0 {
												pm := ports[0]
												if iconButtonSized(c.Key("pop-open-"+r.ID), iconArrowUR, iconBtnSm, colSecondary, "Open "+pm.URL(), false, 0).Clicked() {
													subAction = true
													a.openExternalURL(pm.URL())
												}
											}
											if iconButtonSized(c.Key("pop-term-"+r.ID), iconTerminal, iconBtnSm, colSecondary, "Open shell in "+a.prefs.PreferredTerminal, false, 0).Clicked() {
												subAction = true
												if a.popoverWin != nil {
													a.popoverWin.Hide()
												}
												a.openExternalTerminal(r.Name)
											}
											if iconButtonSized(c.Key("pop-stop-"+r.ID), iconSquare, iconBtnSm, colMuted, "Stop "+r.Name, a.isBusy(), 0).Clicked() {
												subAction = true
												a.stopContainer(r.ID)
											}
										})
								}
							})

							if !subAction && gl.clicked(row) {
								if a.popoverWin != nil {
									a.popoverWin.Hide()
									a.setPopoverVisible(false)
								}
								a.page = PageContainers
								a.selectContainer(r.ID)
								a.setContainerTab(TabLogs)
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
						popoverMenuRow(c.Key("pop-menu-run"), gl, "Run Container…", "⌘N", true, colText, func() {
							if a.popoverWin != nil {
								a.popoverWin.Hide()
							}
							a.showMainWindow()
							a.openRunSheet("")
							a.invalidateMain()
						})
						popoverMenuRow(c.Key("pop-menu-open"), gl, "Open Dokar", "⌘O", true, colText, func() {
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
						popoverMenuRow(c.Key("pop-menu-quit"), gl, "Quit Dokar", "CLI stays active", false, colSecondary, func() {
							mygo.App.Quit()
						})
					})
			})
		})
}

func popoverMenuRow(c *ui.Context, gl *rowGlideSet, label, trailing string, shortcut bool, labelColor ui.Color, onClick func()) {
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
		ui.Text(c, label).FontSize(textBody).FontWeight(400).TextColor(tc).SingleLine()
		if trailing != "" {
			if shortcut {
				uiKeycap(c, trailing)
			} else {
				ui.Text(c, trailing).FontSize(textCaption).FontWeight(400).TextColor(colMuted).SingleLine()
			}
		}
	})
	if gl.clicked(b) && onClick != nil {
		onClick()
	}
}