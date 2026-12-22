package app

import (
	"strings"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// viewPullSheet renders the 06 — Pull Image modal sheet (480x256 proportion)
// matching design/dokar-desktop.design.json verbatim.
func (a *App) viewPullSheet(c *ui.Context) {
	ui.DialogBase(c, &a.pullSheetOpen, func(backdrop, panel ui.Element) {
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
				ui.Text(c, "Pull Image").FontSize(15).FontWeight(600).TextColor(colText)
				if iconButton(c.Key("pull-sheet-close"), iconClose, 16, colMuted, "Close").Clicked() {
					a.pullSheetOpen = false
				}
			})

		norm := dokar.NormalizeImageRef(a.pullSheetRef)
		tags := dokar.SuggestedTags(a.pullSheetRef)
		hasInput := strings.TrimSpace(a.pullSheetRef) != ""

		// Sheet Body
		ui.Column(c).FillWidth().Padding(16, 20, 16, 20).Gap(12).Children(func() {
			// Grouped Image & Registry Card (#16161A, radius 12, 1px #25252B)
			groupCard(c, func() {
				// Field Image (44px)
				ui.Row(c).
					FillWidth().
					Height(44).
					Padding(0, 16).
					Gap(12).
					AlignItems(ui.Center).
					Children(func() {
						ui.Text(c, "Image").Width(72).Shrink(0).FontSize(13).FontWeight(400).TextColor(colMuted).SingleLine()

						// Input shell with subtle right-aligned :latest ghost hint when untagged
						inRow := ui.Row(c).
							Grow(1).
							Height(28).
							Padding(0, 8).
							Gap(6).
							Radius(radiusSm).
							AlignItems(ui.Center).
							Background(colWindow).
							Border(1, colFocusRing)
						inRow.Children(func() {
							in := ui.TextInputBase(c.Key("pull-sheet-image"), &a.pullSheetRef).
								Grow(1).
								Height(24).
								Padding(2, 0).
								FontSize(13).
								TextColor(colText).
								Placeholder("python, alpine:3.21, ghcr.io/org/app…").
								AutoFocus().
								Label("Image reference")
							if in.Submitted() {
								a.submitPullSheet()
							}
							if hasInput && !norm.HasExplicitTag {
								ui.Text(c, ":latest").FontSize(11).FontWeight(400).TextColor(colDim).SingleLine().Shrink(0)
							}
						})
					})

				// Field Registry (40px, top hairline)
				ui.Row(c).
					FillWidth().
					Height(40).
					Padding(0, 16).
					Gap(12).
					AlignItems(ui.Center).
					BorderWidth(1, 0, 0, 0).
					BorderColor(colHairline).
					Children(func() {
						ui.Text(c, "Registry").Width(72).Shrink(0).FontSize(13).FontWeight(400).TextColor(colMuted).SingleLine()
						ui.Row(c).
							Grow(1).
							Height(28).
							Padding(0, 8).
							Gap(8).
							Justify(ui.SpaceBetween).
							AlignItems(ui.Center).
							Children(func() {
								resolvedText := "docker.io/library/<image>:latest"
								resolvedCol := colDim
								if hasInput && norm.DisplayResolvedRef != "" {
									resolvedText = norm.DisplayResolvedRef
									resolvedCol = colSecondary
								}
								el := ui.Text(c, resolvedText).Grow(1).Shrink(1).MinWidth(0).FontSize(13).FontWeight(400).TextColor(resolvedCol).SingleLine()
								if el.Truncated() {
									el.Tooltip(resolvedText)
								}
								ui.Text(c, "arm64").FontSize(11).FontWeight(400).TextColor(colDim).SingleLine().Shrink(0)
							})
					})
			})

			// Quick Tags Row (aligned to same 72px label grid)
			ui.Row(c).
				FillWidth().
				Padding(0, 16).
				Gap(12).
				AlignItems(ui.Center).
				Children(func() {
					ui.Text(c, "Tags").Width(72).Shrink(0).FontSize(11).FontWeight(400).TextColor(colDim).SingleLine()
					ui.Row(c).Grow(1).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
						for _, tg := range tags {
							tag := tg
							active := hasInput && norm.Digest == "" && norm.Tag == tag
							chip := ui.ButtonBase(c.Key("pull-tag-" + tag)).
								Height(24).
								Padding(0, 8).
								Radius(radiusSm).
								AlignItems(ui.Center).
								Justify(ui.Center).
								Cursor(ui.CursorPointer).
								Label("Tag " + tag)
							cBg := colChip
							cBorder := colChipLine
							cFg := colSecondary
							fw := 400
							if active {
								cBg = colRowActive
								cBorder = colFocusRing
								cFg = colText
								fw = 500
							} else if chip.Pressed() {
								cBg = colPaneLine
								cBorder = colFocusRing
								cFg = colText
							} else if chip.Hovered() {
								cBg = colChipHover
								cBorder = colFocusRing
								cFg = colText
							}
							chip.Background(chip.AnimateColor("bg", cBg, buttonColorAnim(chip))).
								Border(1, chip.AnimateColor("border", cBorder, hoverColorAnim))
							tc := chip.AnimateColor("fg", cFg, hoverColorAnim)
							applyButtonPress(c, chip, pressSmall, false)
							chip.Children(func() {
								ui.Text(c, tag).FontSize(11).FontWeight(fw).TextColor(tc).SingleLine()
							})
							if chip.Clicked() {
								if !hasInput {
									a.pullSheetRef = "alpine:" + tag
								} else {
									a.pullSheetRef = dokar.ApplyTag(a.pullSheetRef, tag)
								}
								a.pullSheetError = ""
							}
						}
					})
				})

			if a.pullSheetError != "" {
				ui.Text(c, a.pullSheetError).Padding(0, 4).FontSize(12).TextColor(colDanger)
			}
		})

		// 56px Sheet Footer
		ui.Row(c).
			FillWidth().
			Height(56).
			Padding(0, 20).
			Gap(12).
			Justify(ui.SpaceBetween).
			AlignItems(ui.Center).
			BorderWidth(1, 0, 0, 0).
			BorderColor(colHairline).
			Children(func() {
				ui.Text(c, "Closes and streams progress in Images").FontSize(11).FontWeight(400).TextColor(colDim).SingleLine()
				ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
					cancelBtn := ui.ButtonBase(c.Key("pull-sheet-cancel")).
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
						a.pullSheetOpen = false
					}

					if primaryCTA(c.Key("pull-sheet-submit"), "Pull").Disabled(!hasInput).Clicked() {
						a.submitPullSheet()
					}
				})
			})
	})
}
