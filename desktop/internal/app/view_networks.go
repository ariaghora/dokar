package app

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// viewNetworksListIsland renders Island 2 (296px Networks List) matching the 3-island design system.
func (a *App) viewNetworksListIsland(c *ui.Context) {
	q := strings.TrimSpace(strings.ToLower(a.filterQuery))
	visible := a.visibleNetworks()

	customCount, unusedCustomCount := 0, 0
	for _, n := range a.networks {
		if !n.Builtin {
			customCount++
			if n.RunningCount == 0 {
				unusedCustomCount++
			}
		}
	}

	ui.Column(c).
		Width(296).
		Shrink(0).
		FillHeight().
		Background(colPaneAlt).
		Border(1, colPaneLine).
		Radius(radiusPane).
		Clip().
		Children(func() {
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
							if iconButton(c.Key("expand-sidebar-net"), iconPanelLeft, 16, colIconMuted, "Show Sidebar").Clicked() {
								a.sidebarCollapsed = false
							}
						}
						ui.Column(c).Gap(0).Children(func() {
							ui.Text(c, "Networks").FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
							inlineTokenRow(c, 11, colMuted,
								fmt.Sprintf("%d total", len(a.networks)),
								fmt.Sprintf("%d custom", customCount))
						})
					})

					ui.Row(c).Gap(4).AlignItems(ui.Center).Children(func() {
						searchCol := colMuted
						if a.filterOpen {
							searchCol = colText
						}
						if iconButton(c.Key("networks-search"), iconSearch, 16, searchCol, "Filter Networks (⌘F)").Clicked() {
							a.filterOpen = !a.filterOpen
							if a.filterOpen {
								a.filterHandle.Focus()
							} else {
								a.filterQuery = ""
							}
						}
						if iconButton(c.Key("networks-new"), iconPlus, 16, colSecondary, "Create Network (⌘N)").Clicked() {
							a.openNetworkSheet()
						}
					})
				})

			if a.filterOpen {
				a.viewListFilterBar(c, "Filter networks…")
			}

			if len(visible) == 0 {
				ui.Column(c).Grow(1).Center().Padding(24).Gap(6).Children(func() {
					if q != "" {
						ui.Text(c, "No matching networks").FontSize(13).TextColor(colMuted)
					} else {
						ui.Text(c, "No networks found").FontSize(13).FontWeight(500).TextColor(colMuted)
					}
				})
			} else {
				ui.Scroll(c.Key("networks-list")).Grow(1).Padding(8, 8, 12, 8).Children(func() {
					listCol := ui.Column(c.Key("networks-rows")).FillWidth().Gap(4)
					a.networksGlide.column(c, listCol, listRowGlideLook(), func(r *rowGlideSet) {
						for _, n := range visible {
							a.viewNetworkRow(c, r, n)
						}
					})
				})
			}

			if a.isNetworkMultiSelect() {
				viewSelectionFooter(
					c,
					"networks",
					a.selectedNetworkCount(),
					len(visible),
					a.allVisibleNetworksSelected(),
					a.isBusy(),
					a.selectAllVisibleNetworks,
					a.exitNetworkMultiSelect,
				)
			}

			// 40px Footer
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
					ui.Textf(c, "%d unused custom", unusedCustomCount).
						FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					pruneDisabled := unusedCustomCount == 0 || a.isBusy()
					pruneBtn := ui.ButtonBase(c.Key("networks-footer-prune")).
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
						a.networkPruneConfirm = true
					}
				})
		})
}

func (a *App) viewNetworkRow(c *ui.Context, r *rowGlideSet, netRec dokar.NetworkRecord) {
	selected := a.isNetworkSelected(netRec.Name)

	row := ui.Row(c.Key("net-" + netRec.Name)).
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
		r.mark(netRec.Name, row)
	}

	row.Children(func() {
		ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
			fw := 500
			if selected {
				fw = 600
			}
			nameEl := ui.Text(c, netRec.Name).FontSize(13).FontWeight(fw).TextColor(colText).SingleLine()
			if nameEl.Truncated() {
				nameEl.Tooltip(netRec.Name)
			}
			if netRec.Subnet != "" {
				ui.Text(c, netRec.Subnet).FontSize(11).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
			}
		})

		ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
			if len(netRec.Containers) > 0 {
				ui.Textf(c, "%d", len(netRec.Containers)).
					Font(monoFont).FontSize(11).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
			}
			if netRec.Driver != "" {
				ui.Text(c, netRec.Driver).FontSize(11).FontWeight(400).TextColor(colMuted).SingleLine()
			}
			if netRec.Builtin {
				ui.Row(c).Padding(2, 6).Radius(5).Background(colChip).Border(1, colChipLine).Children(func() {
					ui.Text(c, "Built-in").FontSize(10.5).FontWeight(500).TextColor(colMuted).SingleLine()
				})
			}
		})
	})

	if r.clicked(row) {
		a.handleNetworkRowClick(netRec.Name, row.ClickModifiers())
	}
}

// viewNetworkInspectorIsland renders Island 3 (Network Detail Inspector).
func (a *App) viewNetworkInspectorIsland(c *ui.Context) {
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
			if a.isNetworkMultiSelect() {
				a.viewNetworksBulkInspector(c)
				return
			}

			netRec := a.selectedNetwork()
			if netRec == nil {
				ui.Column(c).Grow(1).Center().Gap(8).Padding(32).Children(func() {
					ui.Text(c, "No network selected").FontSize(14).FontWeight(500).TextColor(colMuted)
					ui.Text(c, "Create a user-defined bridge network with ⌘N.").FontSize(12.5).TextColor(colDim)
					ui.Box(c).Height(6)
					if primaryCTA(c, "Create Network").Clicked() {
						a.openNetworkSheet()
					}
				})
				return
			}

			unusedCustomCount := 0
			for _, n := range a.networks {
				if !n.Builtin && n.RunningCount == 0 {
					unusedCustomCount++
				}
			}
			busy := a.isBusy()

			// 48px Toolbar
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
						ui.Text(c, netRec.Name).FontSize(13).FontWeight(600).TextColor(colText).SingleLine()
						inlineTokenRow(c, 11, colMuted, netRec.Driver, netRec.Subnet)
					})
					if a.busyAction != "" {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
							liveSpinner(c.Key("net-busy-spin"), 12, 1.4, colMuted)
							ui.Text(c, a.busyAction).FontSize(11.5).TextColor(colMuted).SingleLine()
						})
					}
				})

			if a.errorBanner != "" {
				a.viewErrorBanner(c)
			}

			ui.Scroll(c.Key("net-detail-"+netRec.Name)).Grow(1).Padding(20, 24, 24, 24).Gap(16).Transition(inspectorEnterTransition(c)).Children(func() {
				// 1. Overview Card
				groupSection(c, "Overview", func() {
					groupKVRow(c, "Name", netRec.Name, true, false)
					groupCustomRow(c, "ID", true, func() {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Children(func() {
							ui.Text(c, netRec.ID).Font(monoFont).FontSize(12).TextColor(colText).Selectable()
							ic := iconCopy
							icCol := colMuted
							tip := "Copy ID"
							if a.isCopied("net-id-"+netRec.ID) {
								ic = iconCheck
								icCol = colText
								tip = "Copied"
							}
							if iconButton(c.Key("net-copy-id-"+netRec.ID), ic, 14, icCol, tip).Clicked() {
								a.copyWithFeedback("net-id-"+netRec.ID, netRec.ID)
							}
						})
					})
					groupKVRow(c, "Driver", netRec.Driver, false, true)
					subnet := netRec.Subnet
					if subnet == "" {
						subnet = "—"
					}
					gateway := netRec.Gateway
					if gateway == "" {
						gateway = "—"
					}
					groupKVRow(c, "Subnet", subnet, true, true)
					groupKVRow(c, "Gateway", gateway, true, true)
					if netRec.DNSIP != "" {
						groupKVRow(c, "DNS", netRec.DNSIP, true, true)
					}
					scopeKind := "User-defined"
					if netRec.Builtin {
						scopeKind = "Built-in"
					}
					groupCustomRow(c, "Scope", true, func() {
						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							ui.Text(c, "local").FontSize(13).FontWeight(400).TextColor(colText).SingleLine()
							inlineDivider(c)
							ui.Text(c, scopeKind).FontSize(13).FontWeight(400).TextColor(colMuted).SingleLine()
						})
					})
				})

				// 2. Connected Containers Card
				groupSection(c, "Connected Containers", func() {
					if len(netRec.Containers) == 0 {
						ui.Row(c).FillWidth().MinHeight(44).Padding(8, 16).AlignItems(ui.Center).Children(func() {
							ui.Text(c, "No containers attached to this network.").FontSize(12.5).TextColor(colDim)
						})
					} else {
						for i, ep := range netRec.Containers {
							e := ep
							row := ui.ButtonBase(c.Key("net-cont-" + e.Container.ID)).
								FillWidth().
								MinHeight(48).
								Padding(8, 16).
								Gap(12).
								Justify(ui.SpaceBetween).
								AlignItems(ui.Center).
								Cursor(ui.CursorPointer).
								Label("Open container " + e.Container.Name).
								Tooltip("Jump to " + e.Container.Name + " in Containers")
							if i > 0 {
								row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
							}
							rBg := ui.Transparent
							icTarget := colMuted
							if row.Pressed() {
								rBg = colRowActive
								icTarget = colText
							} else if row.Hovered() {
								rBg = colRowHover
								icTarget = colText
							}
							row.Background(row.AnimateColor("bg", rBg, buttonColorAnim(row)))
							icCol := row.AnimateColor("ic", icTarget, hoverColorAnim)
							row.Children(func() {
								ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(2).Children(func() {
									ui.Text(c, e.Container.Name).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
									if e.IPv4Address != "" && len(e.Aliases) > 0 {
										ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
											ui.Text(c, e.IPv4Address).Font(monoFont).FontSize(11).TextColor(colMuted).SingleLine().Shrink(0)
											inlineDivider(c)
											ui.Text(c, "aliases: "+strings.Join(e.Aliases, ", ")).Shrink(1).MinWidth(0).Font(monoFont).FontSize(11).TextColor(colDim).SingleLine()
										})
									} else if e.IPv4Address != "" {
										ui.Text(c, e.IPv4Address).Font(monoFont).FontSize(11).TextColor(colMuted).SingleLine()
									} else if len(e.Aliases) > 0 {
										ui.Text(c, "aliases: "+strings.Join(e.Aliases, ", ")).Font(monoFont).FontSize(11).TextColor(colMuted).SingleLine()
									} else {
										ui.Text(c, e.Container.Status).Font(monoFont).FontSize(11).TextColor(colMuted).SingleLine()
									}
								})
								ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
									stateLbl := "Stopped"
									stateCol := colDim
									if e.Container.IsRunning() {
										stateLbl = "Running"
										stateCol = colSecondary
									}
									ui.Text(c, stateLbl).FontSize(11).TextColor(stateCol).SingleLine()
									ui.Icon(c, iconArrowUR).Size(12, 12).TextColor(icCol)
								})
							})
							if row.Clicked() {
								a.jumpToContainer(e.Container.ID)
							}
						}
					}
				})

				// 3. Actions Card
				groupSection(c, "Actions", func() {
					canDelete := !netRec.Builtin && netRec.RunningCount == 0
					ui.Column(c).FillWidth().Padding(14, 16).Gap(8).Children(func() {
						ui.Row(c).FillWidth().Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
							if dangerChipButton(c.Key("net-delete-btn"), iconTrash, "Delete Network").
								Disabled(!canDelete || busy).
								Clicked() {
								a.networkDeleteConfirm = true
								a.networkPruneConfirm = false
							}
							if unusedCustomCount > 0 {
								if quietButton(c.Key("net-prune-btn"), fmt.Sprintf("Prune Unused (%d)", unusedCustomCount)).
									Disabled(busy).
									Clicked() {
									a.networkPruneConfirm = true
									a.networkDeleteConfirm = false
								}
							}
						})
						if netRec.Builtin {
							ui.Text(c, "Built-in networks cannot be deleted.").FontSize(12).TextColor(colDim)
						} else if netRec.RunningCount > 0 {
							ui.Textf(c, "Stop %d running container(s) on this network before deleting.", netRec.RunningCount).
								FontSize(12).TextColor(colDim)
						}
					})

					if a.networkDeleteConfirm && canDelete {
						ui.Column(c.Key("net-del-confirm-strip")).
							FillWidth().
							Padding(12, 16).
							Gap(10).
							Background(ui.Hex("#20181A")).
							BorderWidth(1, 0, 0, 0).
							BorderColor(ui.Hex("#3F282E")).
							Transition(confirmStripTransition(c)).
							Children(func() {
								ui.Textf(c, "Permanently delete network '%s' (%s)?", netRec.Name, netRec.Subnet).
									FontSize(12).TextColor(colSecondary)
								ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
									if quietButton(c.Key("net-del-cancel"), "Cancel").Disabled(busy).Clicked() {
										a.networkDeleteConfirm = false
									}
									if primaryCTA(c.Key("net-del-confirm"), "Delete Network").Height(28).Disabled(busy).Clicked() {
										a.removeNetwork(netRec.Name)
									}
								})
							})
					}

					if a.networkPruneConfirm && unusedCustomCount > 0 {
						ui.Column(c.Key("net-prune-confirm-strip")).
							FillWidth().
							Padding(12, 16).
							Gap(10).
							Background(ui.Hex("#20181A")).
							BorderWidth(1, 0, 0, 0).
							BorderColor(ui.Hex("#3F282E")).
							Transition(confirmStripTransition(c)).
							Children(func() {
								ui.Textf(c, "Remove all %d unused user-defined networks? Built-in networks are preserved.", unusedCustomCount).
									FontSize(12).TextColor(colSecondary)
								ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
									if quietButton(c.Key("net-prune-cancel"), "Cancel").Disabled(busy).Clicked() {
										a.networkPruneConfirm = false
									}
									if primaryCTA(c.Key("net-prune-confirm"), fmt.Sprintf("Prune %d Unused", unusedCustomCount)).
										Height(28).Disabled(busy).Clicked() {
										a.pruneUnusedNetworks()
									}
								})
							})
					}
				})
			})
		})
}

// viewNetworkSheet renders the Create Network modal sheet.
func (a *App) viewNetworkSheet(c *ui.Context) {
	ui.DialogBase(c, &a.networkSheetOpen, func(backdrop, panel ui.Element) {
		applyModalSheetMotion(c, backdrop, panel)
		panel.
			Width(480).
			Padding(0).
			Gap(0).
			Radius(radiusPane).
			Background(colPane).
			Border(1, colPaneLine).
			Clip().
			Shadow(0, 20, 56, 0, ui.RGBA(0, 0, 0, 0.58))

		ui.Row(c).
			FillWidth().
			Height(48).
			Padding(0, 12, 0, 20).
			Justify(ui.SpaceBetween).
			AlignItems(ui.Center).
			BorderWidth(0, 0, 1, 0).
			BorderColor(colHairline).
			Children(func() {
				ui.Text(c, "Create Network").FontSize(15).FontWeight(600).TextColor(colText)
				if iconButton(c.Key("net-sheet-close"), iconClose, 16, colMuted, "Close").Clicked() {
					a.networkSheetOpen = false
				}
			})

		trimmedName := strings.TrimSpace(a.networkSheetName)
		ui.Column(c).FillWidth().Padding(16, 20, 16, 20).Gap(12).Children(func() {
			groupCard(c, func() {
				sheetFieldRow(c, "Name", false, func() {
					in := sheetTextInput(c, "net-sheet-name", &a.networkSheetName, "appnet, backend…", true, true).
						Disabled(a.networkSheetSubmitting)
					if in.Submitted() && !a.networkSheetSubmitting {
						a.submitNetworkSheet()
					}
				})
				sheetFieldRow(c, "Subnet", true, func() {
					in := sheetTextInput(c, "net-sheet-subnet", &a.networkSheetSubnet, "Optional CIDR (e.g. 172.20.0.0/24)", true, false).
						Disabled(a.networkSheetSubmitting)
					if in.Submitted() && !a.networkSheetSubmitting {
						a.submitNetworkSheet()
					}
				})
				sheetFieldRow(c, "Gateway", true, func() {
					in := sheetTextInput(c, "net-sheet-gateway", &a.networkSheetGateway, "Optional IPv4 (requires subnet)", true, false).
						Disabled(a.networkSheetSubmitting)
					if in.Submitted() && !a.networkSheetSubmitting {
						a.submitNetworkSheet()
					}
				})
				groupKVRow(c, "Driver", "bridge", true, true)
			})

			opts := dokar.NetworkCreateOptions{
				Name:    trimmedName,
				Subnet:  strings.TrimSpace(a.networkSheetSubnet),
				Gateway: strings.TrimSpace(a.networkSheetGateway),
			}
			if opts.Name == "" {
				opts.Name = "<name>"
			}
			args := dokar.BuildNetworkCreateArgs(opts)
			quoted := make([]string, 0, len(args)+1)
			quoted = append(quoted, "dokar")
			for _, arg := range args {
				quoted = append(quoted, dokar.ShellQuote(arg))
			}
			ui.Row(c).
				FillWidth().
				Padding(10, 14).
				Radius(radiusMd).
				Background(colTerminal).
				Border(1, colGroupLine).
				Children(func() {
					ui.Text(c, strings.Join(quoted, " ")).Grow(1).Font(monoFont).FontSize(11).TextColor(colMuted).SingleLine()
				})

			if a.networkSheetError != "" {
				ui.Text(c, a.networkSheetError).FontSize(12).TextColor(colDanger)
			}
		})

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
				if quietButton(c.Key("net-sheet-cancel"), "Cancel").Height(32).Padding(0, 16).Clicked() {
					a.networkSheetOpen = false
				}
				lbl := "Create"
				if a.networkSheetSubmitting {
					lbl = "Creating…"
				}
				if primaryCTA(c.Key("net-sheet-submit"), lbl).Disabled(a.networkSheetSubmitting || trimmedName == "").Clicked() {
					a.submitNetworkSheet()
				}
			})
	})
}
