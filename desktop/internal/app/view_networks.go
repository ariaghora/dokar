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
							if iconButtonSized(c.Key("expand-sidebar-net"), iconPanelLeft, iconBtnMd, colMuted, "Show Sidebar", false, 0).Clicked() {
								a.sidebarCollapsed = false
							}
						}
						ui.Column(c).Gap(0).Children(func() {
							ui.Text(c, "Networks").FontSize(textBody).FontWeight(600).TextColor(colText).SingleLine()
							inlineTokenRow(c, textCaption, colMuted,
								fmt.Sprintf("%d total", len(a.networks)),
								fmt.Sprintf("%d custom", customCount))
						})
					})

					ui.Row(c).Gap(4).AlignItems(ui.Center).Children(func() {
						searchCol := colMuted
						if a.filterOpen {
							searchCol = colText
						}
						if iconButtonSized(c.Key("networks-search"), iconSearch, iconBtnMd, searchCol, "Filter Networks (⌘F)", false, 0).Clicked() {
							a.filterOpen = !a.filterOpen
							if a.filterOpen {
								a.filterHandle.Focus()
							} else {
								a.filterQuery = ""
							}
						}
						if iconButtonSized(c.Key("networks-new"), iconPlus, iconBtnMd, colSecondary, "Create Network (⌘N)", false, 0).Clicked() {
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
						ui.Text(c, "No matching networks").FontSize(textBody).TextColor(colMuted)
					} else {
						ui.Text(c, "No networks found").FontSize(textBody).FontWeight(500).TextColor(colMuted)
						if ghostButtonSized(c.Key("empty-network-hint"), "+ Create network…", colDim, controlSm, false).
							Label("Create network").Clicked() {
							a.openNetworkSheet()
						}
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
						FontSize(textCaption).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
					pruneDisabled := unusedCustomCount == 0 || a.isBusy()
					if ghostButtonSized(c.Key("networks-footer-prune"), "Prune", colSecondary, controlSm, pruneDisabled).Clicked() {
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
			nameEl := ui.Text(c, netRec.Name).FontSize(textBody).FontWeight(fw).TextColor(colText).SingleLine()
			if nameEl.Truncated() {
				nameEl.Tooltip(netRec.Name)
			}
			if netRec.Subnet != "" {
				ui.Text(c, netRec.Subnet).Font(monoFont).FontSize(textCaption).FontWeight(400).TextColor(colMuted).SingleLine()
			}
		})

		ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
			if len(netRec.Containers) > 0 {
				ui.Textf(c, "%d", len(netRec.Containers)).
					FontSize(textCaption).FontWeight(400).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
			}
			if netRec.Driver != "" {
				ui.Text(c, netRec.Driver).FontSize(textCaption).FontWeight(400).TextColor(colMuted).SingleLine()
			}
			if netRec.Builtin {
				uiBadge(c, "Built-in", badgeNeutral)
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
				if a.errorBanner != "" {
					a.viewErrorBanner(c)
				}
				ui.Column(c).Grow(1).Center().Gap(8).Padding(32).Children(func() {
					ui.Text(c, "No network selected").FontSize(textBody).FontWeight(500).TextColor(colMuted)
					ui.Text(c, "Create a user-defined bridge network with ⌘N.").FontSize(textSmall).TextColor(colDim)
					ui.Box(c).Height(6)
					if primaryButton(c, "Create Network", controlLg, false).Clicked() {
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
				Padding(0, inspectorToolbarPadX).
				Gap(12).
				Justify(ui.SpaceBetween).
				AlignItems(ui.Center).
				BorderWidth(0, 0, 1, 0).
				BorderColor(colHairline).
				DragWindow().
				Children(func() {
					ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(0).Children(func() {
						nameEl := ui.Text(c, netRec.Name).FontSize(textBody).FontWeight(600).TextColor(colText).SingleLine()
						if nameEl.Truncated() {
							nameEl.Tooltip(netRec.Name)
						}
						inlineTokenRow(c, textCaption, colMuted, netRec.Driver, netRec.Subnet)
					})
					if a.busyAction != "" {
						ui.Row(c).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
							liveSpinner(c.Key("net-busy-spin"), 12, 1.4, colProgress)
							ui.Text(c, a.busyAction).FontSize(textCaption).TextColor(colMuted).SingleLine()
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
							ui.Text(c, netRec.ID).Font(monoFont).FontSize(textSmall).TextColor(colText).Selectable()
							ic := iconCopy
							icCol := colMuted
							tip := "Copy ID"
							if a.isCopied("net-id-"+netRec.ID) {
								ic = iconCheck
								icCol = colText
								tip = "Copied"
							}
							if iconButtonSized(c.Key("net-copy-id-"+netRec.ID), ic, iconBtnSm, icCol, tip, false, 0).Clicked() {
								a.copyWithFeedback("net-id-"+netRec.ID, netRec.ID)
							}
						})
					})
					groupKVRow(c, "Driver", netRec.Driver, false, true)
					subnet := netRec.Subnet
					if subnet == "" {
						subnet = "None"
					}
					gateway := netRec.Gateway
					if gateway == "" {
						gateway = "None"
					}
					groupKVRow(c, "Subnet", subnet, netRec.Subnet != "", true)
					groupKVRow(c, "Gateway", gateway, netRec.Gateway != "", true)
					if netRec.DNSIP != "" {
						groupKVRow(c, "DNS", netRec.DNSIP, true, true)
					}
					scopeKind := "User-defined"
					if netRec.Builtin {
						scopeKind = "Built-in"
					}
					groupCustomRow(c, "Scope", true, func() {
						ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
							ui.Text(c, "local").FontSize(textBody).FontWeight(400).TextColor(colText).SingleLine()
							inlineDivider(c)
							ui.Text(c, scopeKind).FontSize(textBody).FontWeight(400).TextColor(colMuted).SingleLine()
						})
					})
				})

				// 2. Connected Containers Card
				groupSection(c, "Connected Containers", func() {
					if len(netRec.Containers) == 0 {
						ui.Row(c).FillWidth().MinHeight(44).Padding(8, 16).AlignItems(ui.Center).Children(func() {
							ui.Text(c, "No containers attached to this network.").FontSize(textSmall).TextColor(colDim)
						})
					} else {
						ui.Column(c).FillWidth().Padding(4).Gap(2).Children(func() {
							for _, ep := range netRec.Containers {
								e := ep
								row := ui.ButtonBase(c.Key("net-cont-" + e.Container.ID)).
									FillWidth().
									Height(48).
									Padding(0, 12).
									Gap(12).
									Radius(radiusSm).
									Justify(ui.SpaceBetween).
									AlignItems(ui.Center).
									Cursor(ui.CursorPointer).
									Label("Open container " + e.Container.Name).
									Tooltip("Jump to " + e.Container.Name + " in Containers")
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
								applyButtonPress(c, row, pressChip, false)
								row.Children(func() {
									ui.Column(c).Grow(1).Shrink(1).MinWidth(0).Gap(1).Children(func() {
										cNameEl := ui.Text(c, e.Container.Name).FontSize(textBody).FontWeight(500).TextColor(colText).SingleLine()
										if cNameEl.Truncated() {
											cNameEl.Tooltip(e.Container.Name)
										}
										if e.IPv4Address != "" && len(e.Aliases) > 0 {
											ui.Row(c).FillWidth().Gap(8).AlignItems(ui.Center).Children(func() {
												ui.Text(c, e.IPv4Address).Font(monoFont).FontSize(textCaption).TextColor(colMuted).SingleLine().Shrink(0)
												inlineDivider(c)
												ui.Text(c, "aliases: "+strings.Join(e.Aliases, ", ")).Shrink(1).MinWidth(0).Font(monoFont).FontSize(textCaption).TextColor(colDim).SingleLine()
											})
										} else if e.IPv4Address != "" {
											ui.Text(c, e.IPv4Address).Font(monoFont).FontSize(textCaption).TextColor(colMuted).SingleLine()
										} else if len(e.Aliases) > 0 {
											ui.Text(c, "aliases: "+strings.Join(e.Aliases, ", ")).Font(monoFont).FontSize(textCaption).TextColor(colMuted).SingleLine()
										} else {
											ui.Text(c, e.Container.Status).FontSize(textCaption).TextColor(colMuted).SingleLine()
										}
									})
									ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
										stateLbl := "Stopped"
										stateCol := colDim
										if e.Container.IsRunning() {
											stateLbl = "Running"
											stateCol = colSecondary
										}
										ui.Text(c, stateLbl).FontSize(textCaption).TextColor(stateCol).SingleLine()
										ui.Icon(c, iconArrowUR).Size(12, 12).TextColor(icCol)
									})
								})
								if row.Clicked() {
									a.jumpToContainer(e.Container.ID)
								}
							}
						})
					}
				})

				// 3. Actions Card
				groupSection(c, "Actions", func() {
					canDelete := !netRec.Builtin && netRec.RunningCount == 0
					ui.Column(c).FillWidth().Padding(14, 16).Gap(8).Children(func() {
						ui.Row(c).FillWidth().Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
							if dangerChipButtonSized(c.Key("net-delete-btn"), iconTrash, "Delete Network", controlMd, !canDelete || busy).Clicked() {
								a.networkDeleteConfirm = true
								a.networkPruneConfirm = false
							}
							if unusedCustomCount > 0 {
								if neutralButton(c.Key("net-prune-btn"), nil, fmt.Sprintf("Prune Unused (%d)", unusedCustomCount), controlMd, busy).Clicked() {
									a.networkPruneConfirm = true
									a.networkDeleteConfirm = false
								}
							}
						})
						if netRec.Builtin {
							ui.Text(c, "Built-in networks cannot be deleted.").FontSize(textSmall).TextColor(colDim)
						} else if netRec.RunningCount > 0 {
							ui.Textf(c, "Stop %d running container(s) on this network before deleting.", netRec.RunningCount).
								FontSize(textSmall).TextColor(colDim)
						}
					})

					if a.networkDeleteConfirm && canDelete {
						msg := fmt.Sprintf("Permanently delete network '%s'?", netRec.Name)
						if netRec.Subnet != "" {
							msg = fmt.Sprintf("Permanently delete network '%s' (%s)?", netRec.Name, netRec.Subnet)
						}
						confirmStrip(
							c.Key("net-del-confirm-strip"),
							msg,
							"Cancel",
							"Delete Network",
							busy,
							func() { a.networkDeleteConfirm = false },
							func() { a.removeNetwork(netRec.Name) },
						)
					}

					if a.networkPruneConfirm && unusedCustomCount > 0 {
						confirmStrip(
							c.Key("net-prune-confirm-strip"),
							fmt.Sprintf("Remove all %d unused user-defined networks? Built-in networks are preserved.", unusedCustomCount),
							"Cancel",
							fmt.Sprintf("Prune %d Unused", unusedCustomCount),
							busy,
							func() { a.networkPruneConfirm = false },
							func() { a.pruneUnusedNetworks() },
						)
					}
				})
			})
		})
}

// viewNetworkSheet renders the Create Network modal sheet.
func (a *App) viewNetworkSheet(c *ui.Context) {
	ui.DialogBase(c, &a.networkSheetOpen, func(backdrop, panel ui.Element) {
		applyModalSheetMotion(c, backdrop, panel)
		shadowSheet.apply(panel.
			Width(sheetSmallWidth).
			Padding(0).
			Gap(0).
			Radius(radiusPane).
			Background(colPane).
			Border(1, colPaneLine).
			Clip())

		ui.Row(c).
			FillWidth().
			Height(48).
			Padding(0, 12, 0, 20).
			Justify(ui.SpaceBetween).
			AlignItems(ui.Center).
			BorderWidth(0, 0, 1, 0).
			BorderColor(colHairline).
			Children(func() {
				ui.Text(c, "Create Network").FontSize(textSheetTitle).FontWeight(600).TextColor(colText)
				if iconButtonSized(c.Key("net-sheet-close"), iconClose, iconBtnMd, colMuted, "Close", false, 0).Clicked() {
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
					ui.Text(c, strings.Join(quoted, " ")).Grow(1).Font(monoFont).FontSize(textCaption).TextColor(colMuted).SingleLine()
				})

			sheetErrorBanner(c, a.networkSheetError)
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
				if neutralButton(c.Key("net-sheet-cancel"), nil, "Cancel", controlLg, false).Clicked() {
					a.networkSheetOpen = false
				}
				lbl := "Create"
				if a.networkSheetSubmitting {
					lbl = "Creating…"
				}
				if primaryButton(c.Key("net-sheet-submit"), lbl, controlLg, a.networkSheetSubmitting || trimmedName == "").Clicked() {
					a.submitNetworkSheet()
				}
			})
	})
}
