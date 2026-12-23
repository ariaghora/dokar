package app

import (
	"strings"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// viewPullSheet renders the 06 - Pull Image modal sheet (480x256 proportion)
// matching design/dokar-desktop.design.json verbatim.
func (a *App) viewPullSheet(c *ui.Context) {
	ui.DialogBase(c, &a.pullSheetOpen, func(backdrop, panel ui.Element) {
		applyModalSheetMotion(c, backdrop, panel)
		panel.
			Width(sheetSmallWidth).
			Padding(0).
			Gap(0).
			Radius(radiusPane).
			Background(colPane).
			Border(1, colPaneLine).
			Clip()
		shadowSheet.apply(panel)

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
				ui.Text(c, "Pull Image").FontSize(textSheetTitle).FontWeight(600).TextColor(colText)
				if iconButtonSized(c.Key("pull-sheet-close"), iconClose, iconBtnMd, colMuted, "Close", false, 0).Clicked() {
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
				sheetFieldRow(c, "Image", false, func() {
					ui.Row(c).Grow(1).Gap(8).AlignItems(ui.Center).Children(func() {
						in := sheetTextInput(c, "pull-sheet-image", &a.pullSheetRef, "python, alpine:3.21, ghcr.io/org/app…", false, true).
							Label("Image reference")
						if in.Submitted() {
							a.submitPullSheet()
						}
						if hasInput && !norm.HasExplicitTag {
							ui.Text(c, ":latest").FontSize(textCaption).FontWeight(400).TextColor(colDim).SingleLine().Shrink(0)
						}
					})
				})

				sheetFieldRow(c, "Registry", true, func() {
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
							el := ui.Text(c, resolvedText).Grow(1).Shrink(1).MinWidth(0).FontSize(textBody).FontWeight(400).TextColor(resolvedCol).SingleLine()
							if el.Truncated() {
								el.Tooltip(resolvedText)
							}
							ui.Text(c, "arm64").FontSize(textCaption).FontWeight(400).TextColor(colDim).SingleLine().Shrink(0)
						})
				})
			})

			// Quick Tags Row (aligned to sheetLabelWidth grid)
			ui.Row(c).
				FillWidth().
				Padding(0, 16).
				Gap(12).
				AlignItems(ui.Center).
				Children(func() {
					ui.Text(c, "Tags").Width(sheetLabelWidth).Shrink(0).FontSize(textCaption).FontWeight(400).TextColor(colDim).SingleLine()
					ui.Row(c).Grow(1).Gap(8).Wrap().AlignItems(ui.Center).Children(func() {
						for _, tg := range tags {
							tag := tg
							active := hasInput && norm.Digest == "" && norm.Tag == tag
							pickChip(c.Key("pull-tag-"+tag), tag, false, active, func() {
								if !hasInput {
									a.pullSheetRef = "alpine:" + tag
								} else {
									a.pullSheetRef = dokar.ApplyTag(a.pullSheetRef, tag)
								}
								a.pullSheetError = ""
							}).Label("Tag " + tag)
						}
					})
				})

			sheetErrorBanner(c, a.pullSheetError)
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
				ui.Text(c, "Closes and streams progress in Images").FontSize(textCaption).FontWeight(400).TextColor(colDim).SingleLine()
				ui.Row(c).Gap(8).AlignItems(ui.Center).Shrink(0).Children(func() {
					if neutralButton(c.Key("pull-sheet-cancel"), nil, "Cancel", controlLg, false).Clicked() {
						a.pullSheetOpen = false
					}

					if primaryButton(c.Key("pull-sheet-submit"), "Pull", controlLg, !hasInput).Clicked() {
						a.submitPullSheet()
					}
				})
			})
	})
}
