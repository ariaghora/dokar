package app

import (
	"bytes"
	"image"
	"image/color"
	"image/draw"
	"image/png"
	"strings"

	"github.com/egoist/mygo/ui"
)

// Exact monochrome warm-obsidian visual tokens from design/dokar-desktop.design.json.
var (
	colWindow        = ui.Hex("#121215") // color.window
	colPane          = ui.Hex("#1D1D21") // color.pane (Sidebar, Inspector, Modals, Popover)
	colPaneAlt       = ui.Hex("#19191D") // color.paneAlt (Middle list island)
	colTerminal      = ui.Hex("#131317") // color.terminal (Logs, Terminal, CLI well)
	colTrack         = ui.Hex("#141417") // color.track (Pill tab track)
	colGroup         = ui.Hex("#16161A") // color.group (Grouped info cards)
	colGroupLine     = ui.Hex("#25252B") // color.groupLine
	colHairline      = ui.Hex("#26262C") // color.hairline
	colPaneLine      = ui.Hex("#2A2A30") // color.paneLine (Island outer border)
	colRowActive     = ui.Hex("#2A2A31") // color.rowActive (Monochrome active highlight)
	colRowHover      = ui.Hex("#26262C") // color.rowHover
	colChip          = ui.Hex("#27272D") // color.chip
	colChipHover     = ui.Hex("#303038")
	colChipLine      = ui.Hex("#34343C") // color.chipLine
	colFocusRing     = ui.Hex("#484854") // color.focusRing
	colText          = ui.Hex("#F2F2F5") // color.text (also active white pill bg)
	colOnWhite       = ui.Hex("#16161A") // color.onWhite (text on active white pill)
	colSecondary     = ui.Hex("#B4B4C0") // color.secondary
	colMuted         = ui.Hex("#9494A2") // color.muted
	colIconMuted     = ui.Hex("#8A8A96") // inactive icon stroke in design
	colDim           = ui.Hex("#868694") // color.dim
	colAccent        = ui.Hex("#CE1B50") // color.accentBtn (strictly primary CTA buttons)
	colAccentHover   = ui.Hex("#DF2B60")
	colAccentPressed = ui.Hex("#B01543")
	colDanger        = ui.Hex("#D96B6B") // Quiet error / non-zero exit text
	colBarBlobs      = ui.Hex("#5B5B6B")
	colBarRootfs     = ui.Hex("#8E8E9E")
	colStorageImages     = ui.Hex("#8E8E9E") // Warm silver-slate (OCI images & rootfs)
	colStorageBuildCache = ui.Hex("#9A7D62") // Muted warm bronze (build cache)
	colStorageVolumes    = ui.Hex("#5F838A") // Muted slate-teal (named volumes)
	colStorageContainers = ui.Hex("#746B96") // Muted slate-indigo (container layers & state)
	colStorageSnapshots  = ui.Hex("#7B8A72") // Muted sage-stone (VM snapshots)
	colStorageOther      = ui.Hex("#525260") // Quiet charcoal-slate (other data)
	colLayerCached   = ui.Hex("#484854") // Cached layer bar & indeterminate pulse
	colLayerDone     = ui.Hex("#6E6E7C") // Completed layer bar
	colLayerVerify   = ui.Hex("#9494A2") // Verifying layer bar
	colMetricCPU     = ui.Hex("#9EA3B4") // Cool silver-slate (Live CPU % bar & sparkline)
	colMetricMem     = ui.Hex("#6B939B") // Muted slate-teal (Live Physical RAM bar & sparkline)
	colHealthHealthy        = ui.Hex("#6FBF8F") // Muted sage-emerald (healthy)
	colHealthHealthyBg      = ui.Hex("#18241E")
	colHealthHealthyBorder  = ui.Hex("#284033")
	colHealthStarting       = ui.Hex("#D4A857") // Muted warm amber (health starting)
	colHealthStartingBg     = ui.Hex("#241F16")
	colHealthStartingBorder = ui.Hex("#3E3422")
	colHealthUnhealthyBg    = ui.Hex("#24171A")
	colHealthUnhealthyLine  = ui.Hex("#42262C")
)

const (
	radiusPane float32 = 16 // radius.pane
	radiusMd   float32 = 12 // radius.md
	radiusSm   float32 = 8  // radius.sm
	radiusPill float32 = 20 // radius.pill
)

const monoFont = "monospace"

// dokarTheme returns the warm-obsidian dark theme for MyGo native UI widgets.
func dokarTheme() *ui.Theme {
	t := ui.DarkTheme()
	t.Dark = true
	t.Background = colWindow
	t.Surface = colChip
	t.SurfaceHover = colChipHover
	t.SurfacePressed = colPaneLine
	t.Border = colChipLine
	t.Text = colText
	t.TextMuted = colMuted
	t.Accent = colAccent
	t.AccentHover = colAccentHover
	t.AccentPressed = colAccentPressed
	t.AccentText = ui.Hex("#FFFFFF")
	t.InactiveAccent = colRowActive
	t.Danger = colDanger
	t.Selection = ui.RGBA(206, 27, 80, 0.35)
	t.Focus = colFocusRing
	t.FocusRingWidth = 1
	t.FocusRingOffset = 0
	t.Inverse = colChip
	t.InverseText = colText
	t.Scrollbar = ui.RGBA(242, 242, 245, 0.18)
	t.ScrollbarWidth = 6
	t.Radius = radiusSm
	t.Spacing = 4
	t.FontSize = 13
	return t
}

// quietButton renders a subtle dark neutral button without competing accent chrome.
func quietButton(c *ui.Context, label string) ui.Element {
	b := ui.ButtonBase(c).
		Height(28).
		Padding(0, 12).
		Radius(radiusSm).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Cursor(ui.CursorPointer).
		Label(label)
	bg := colChip
	border := colChipLine
	if b.Pressed() {
		bg = colPaneLine
		border = colFocusRing
	} else if b.Hovered() {
		bg = colChipHover
		border = colFocusRing
	}
	anim := buttonColorAnim(b)
	b.Background(b.AnimateColor("bg", bg, anim)).
		Border(1, b.AnimateColor("border", border, anim))
	applyButtonPress(c, b, pressChip, false)
	b.Children(func() {
		ui.Text(c, label).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
	})
	return b
}

// iconChipButton renders a neutral chip button with leading monochrome icon (e.g. Run, Start).
func iconChipButton(c *ui.Context, svg *ui.SVG, label string) ui.Element {
	b := ui.ButtonBase(c).
		Height(28).
		Padding(0, 12).
		Gap(6).
		Radius(radiusSm).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Cursor(ui.CursorPointer).
		Label(label)
	bg := colChip
	border := colChipLine
	if b.Pressed() {
		bg = colPaneLine
		border = colFocusRing
	} else if b.Hovered() {
		bg = colChipHover
		border = colFocusRing
	}
	anim := buttonColorAnim(b)
	b.Background(b.AnimateColor("bg", bg, anim)).
		Border(1, b.AnimateColor("border", border, anim))
	applyButtonPress(c, b, pressChip, false)
	b.Children(func() {
		ui.Icon(c, svg).Size(12, 12).TextColor(colText)
		ui.Text(c, label).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
	})
	return b
}

// dangerChipButton renders a quiet dark destructive chip button with subtle rose accent on hover.
func dangerChipButton(c *ui.Context, svg *ui.SVG, label string) ui.Element {
	b := ui.ButtonBase(c).
		Height(28).
		Padding(0, 12).
		Gap(6).
		Radius(radiusSm).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Cursor(ui.CursorPointer).
		Label(label)
	bg := ui.Hex("#20181A")
	border := ui.Hex("#3F282E")
	fg := colDanger
	if b.Pressed() {
		bg = ui.Hex("#361E24")
		border = ui.Hex("#5A343E")
		fg = ui.Hex("#E68080")
	} else if b.Hovered() {
		bg = ui.Hex("#2C1B20")
		border = ui.Hex("#54313A")
		fg = ui.Hex("#E37A7A")
	}
	anim := buttonColorAnim(b)
	b.Background(b.AnimateColor("bg", bg, anim)).
		Border(1, b.AnimateColor("border", border, anim))
	fgCol := b.AnimateColor("fg", fg, hoverColorAnim)
	applyButtonPress(c, b, pressChip, false)
	b.Children(func() {
		if svg != nil {
			ui.Icon(c, svg).Size(12, 12).TextColor(fgCol)
		}
		ui.Text(c, label).FontSize(13).FontWeight(500).TextColor(fgCol).SingleLine()
	})
	return b
}

// ghostButton renders a minimal frameless action button that reveals a subtle fill on hover.
func ghostButton(c *ui.Context, label string, textColor ui.Color) ui.Element {
	b := ui.ButtonBase(c).
		Height(28).
		Padding(0, 10).
		Radius(radiusSm).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Cursor(ui.CursorPointer).
		Label(label)
	bg := ui.Transparent
	tc := textColor
	if b.Pressed() {
		bg = colRowActive
		tc = colText
	} else if b.Hovered() {
		bg = colRowHover
		tc = colText
	}
	anim := buttonColorAnim(b)
	b.Background(b.AnimateColor("bg", bg, anim))
	fgCol := b.AnimateColor("fg", tc, hoverColorAnim)
	applyButtonPress(c, b, pressChip, false)
	b.Children(func() {
		ui.Text(c, label).FontSize(12.5).FontWeight(500).TextColor(fgCol).SingleLine()
	})
	return b
}

// primaryCTA renders the raspberry primary call-to-action button (Run, Pull, Confirm Replace).
func primaryCTA(c *ui.Context, label string) ui.Element {
	b := ui.ButtonBase(c).
		Height(32).
		Padding(0, 16).
		Radius(radiusSm).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Cursor(ui.CursorPointer).
		Label(label)
	bg := colAccent
	if b.Pressed() {
		bg = colAccentPressed
	} else if b.Hovered() {
		bg = colAccentHover
	}
	b.Background(b.AnimateColor("bg", bg, buttonColorAnim(b)))
	applyButtonPress(c, b, pressChip, false)
	b.Children(func() {
		ui.Text(c, label).FontSize(13).FontWeight(600).TextColor(ui.Hex("#FFFFFF")).SingleLine()
	})
	return b
}

// pillTabTrack renders the exact centered pill tab track from design/dokar-desktop.design.json:
// trackBg (#141417 in inspector toolbar, #1D1D21 inside #16161A Run Sheet group), radius 20, height 32,
// with a single gliding solid white active pill (#F2F2F5 bg, #16161A w600 text, radius 16)
// moving smoothly on pillSpring behind the labels.
func pillTabTrack(c *ui.Context, trackBg ui.Color, selected *int, labels ...string) bool {
	changed := false
	seg := ui.SegmentedBase(c, selected, len(labels))
	place := newGlidePlacer(c, seg.Track)
	placed := place.box.W > 0 || place.box.H > 0

	seg.Track.
		Height(32).
		Padding(4).
		Radius(radiusPill).
		Background(trackBg).
		Gap(4).
		AlignItems(ui.Center).
		Children(func() {
			var activeEl ui.Element
			for i, lbl := range labels {
				active := i == *selected
				item := seg.Segment(i).
					Height(24).
					Padding(0, 12).
					Radius(16).
					AlignItems(ui.Center).
					Justify(ui.Center).
					Cursor(ui.CursorPointer).
					Label(lbl)
				if active {
					activeEl = item
					if !placed {
						// Fallback on unplaced frame 0 so single-frame renders stay crisp.
						item.Background(colText)
					} else {
						item.Background(item.AnimateColor("hover", ui.Transparent, hoverColorAnim))
					}
				} else {
					hoverBg := ui.Transparent
					if item.Pressed() {
						hoverBg = colRowActive
					} else if item.Hovered() {
						hoverBg = colRowHover
					}
					item.Background(item.AnimateColor("hover", hoverBg, buttonColorAnim(item)))
					applyButtonPress(c, item, pressChip, false)
				}
				tcTarget := colSecondary
				fw := 400
				if active {
					tcTarget = colOnWhite
					fw = 600
				} else if item.Hovered() {
					tcTarget = colText
				}
				tc := item.AnimateColor("tc", tcTarget, hoverColorAnim)
				item.Children(func() {
					ui.Text(c, lbl).FontSize(13).FontWeight(fw).TextColor(tc).SingleLine()
				})
				if item.Clicked() && *selected != i {
					*selected = i
					changed = true
				}
			}

			// Single gliding white pill behind the active segment label.
			if activeEl.Valid() {
				aim := place.toward(true, activeEl)
				if aim.kind == glideAimRow {
					pill := ui.Box(c).Key("pill-active").Absolute().IgnoreInput(true).AccessHidden(true)
					if c.Preferences().ReduceMotion {
						pill.Jump("x", aim.at.X)
						pill.Jump("y", aim.at.Y)
						pill.Jump("w", aim.at.W)
						pill.Jump("h", aim.at.H)
					}
					x := pill.AnimateTo("x", aim.at.X, pillSpring)
					y := pill.AnimateTo("y", aim.at.Y, pillSpring)
					w := pill.AnimateTo("w", aim.at.W, pillSpring)
					h := pill.AnimateTo("h", aim.at.H, pillSpring)
					pill.Left(x).Top(y).Width(w).Height(h).
						Radius(16).
						ZIndex(-1).
						Background(colText)
				}
			}
		})
	return changed
}

// groupCard renders a rounded #16161A grouped card with 1px #25252B border and radius 12.
func groupCard(c *ui.Context, body func()) {
	ui.Column(c).
		FillWidth().
		Background(colGroup).
		Border(1, colGroupLine).
		Radius(radiusMd).
		Clip().
		Children(body)
}

// groupSection renders an optional 13px w500 #B4B4C0 title above a grouped card (gap 8).
func groupSection(c *ui.Context, title string, body func()) {
	ui.Column(c).FillWidth().Gap(8).Children(func() {
		if title != "" {
			ui.Text(c, title).FontSize(13).FontWeight(500).TextColor(colSecondary)
		}
		groupCard(c, body)
	})
}

// groupKVRow renders a 40px grouped card row matching design/dokar-desktop.design.json:
// left-aligned #9494A2 label, right-aligned #F2F2F5 value, optional 1px #26262C top hairline.
func groupKVRow(c *ui.Context, label, value string, mono, topDivider bool) {
	row := ui.Row(c).
		FillWidth().
		MinHeight(40).
		Padding(8, 16).
		Gap(16).
		Justify(ui.SpaceBetween).
		AlignItems(ui.Center)
	if topDivider {
		row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
	}
	row.Children(func() {
		ui.Text(c, label).FontSize(13).FontWeight(400).TextColor(colMuted).SingleLine().Shrink(0)
		t := ui.Text(c, value).FontSize(13).FontWeight(400).TextColor(colText).SingleLine().Selectable()
		if mono {
			t.Font(monoFont).FontSize(12)
		}
		if t.Truncated() {
			t.Tooltip(value)
		}
	})
}

// groupCustomRow renders a 40px grouped card row with a left-aligned label and custom right-side content.
func groupCustomRow(c *ui.Context, label string, topDivider bool, right func()) {
	row := ui.Row(c).
		FillWidth().
		MinHeight(40).
		Padding(8, 16).
		Gap(16).
		Justify(ui.SpaceBetween).
		AlignItems(ui.Center)
	if topDivider {
		row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
	}
	row.Children(func() {
		ui.Text(c, label).FontSize(13).FontWeight(400).TextColor(colMuted).SingleLine().Shrink(0)
		right()
	})
}

// healthStatusPalette maps normalized health status ("healthy", "starting", "unhealthy")
// to restrained warm-obsidian foreground, fill, border, and display title.
func healthStatusPalette(status string) (fg, bg, border ui.Color, title string) {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "healthy":
		return colHealthHealthy, colHealthHealthyBg, colHealthHealthyBorder, "Healthy"
	case "starting":
		return colHealthStarting, colHealthStartingBg, colHealthStartingBorder, "Starting"
	case "unhealthy":
		return colDanger, colHealthUnhealthyBg, colHealthUnhealthyLine, "Unhealthy"
	default:
		return colMuted, colChip, colChipLine, ""
	}
}

// healthStatusPill renders a quiet healthcheck status badge.
// compact=true renders a subtle row badge ("healthy"/"starting"/"unhealthy");
// compact=false renders an inspector pill with a leading status dot ("Healthy"/"Starting"/"Unhealthy").
func healthStatusPill(c *ui.Context, status string, compact bool) {
	fg, bg, border, title := healthStatusPalette(status)
	if title == "" {
		return
	}
	if compact {
		ui.Row(c).
			Height(17).
			Padding(0, 5).
			Radius(4).
			Shrink(0).
			AlignItems(ui.Center).
			Background(bg).
			Border(1, border).
			Children(func() {
				ui.Text(c, strings.ToLower(title)).FontSize(10).FontWeight(500).TextColor(fg).SingleLine()
			})
		return
	}
	ui.Row(c).
		Height(22).
		Padding(0, 8).
		Gap(5).
		Radius(radiusPill).
		Shrink(0).
		AlignItems(ui.Center).
		Background(bg).
		Border(1, border).
		Children(func() {
			ui.Box(c).Size(5, 5).Radius(3).Background(fg).Shrink(0)
			ui.Text(c, title).FontSize(11.5).FontWeight(500).TextColor(fg).SingleLine()
		})
}

// progressBar renders a rounded graphical progress bar (#25252B track, radius 4)
// matching frames 05 and 07 in design/dokar-desktop.design.json.
// When indeterminate is true, renders a continuous smooth 30fps gliding segment
// (gated on ReduceMotion). Determinate widths interpolate smoothly via progressBarAnim.
func progressBar(c *ui.Context, height float32, pct float64, indeterminate bool, fillColor ui.Color) {
	if indeterminate {
		indeterminateGlideBar(c, height, colLayerCached)
		return
	}

	track := ui.Row(c).
		FillWidth().
		Height(height).
		Radius(4).
		Clip().
		Background(colGroupLine)

	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	track.Children(func() {
		fill := ui.Box(c.Key("bar-fill")).FillHeight().Radius(4)
		w := fill.AnimateTo("pct", float32(pct), progressBarAnim)
		col := fill.AnimateColor("col", fillColor, hoverColorAnim)
		if w > 0.01 {
			fill.WidthPercent(w).Background(col)
		} else {
			fill.Width(0)
		}
	})
}
// hairline draws a crisp 1px horizontal divider.
func hairline(c *ui.Context) {
	ui.Box(c).FillWidth().Height(1).Background(colHairline).Shrink(0)
}

// inlineDivider draws a crisp 1px × 10px vertical hairline for separating sibling tokens
// that genuinely share an inline slot (zero text punctuation / middot spam).
func inlineDivider(c *ui.Context) {
	ui.Box(c).Width(1).Height(10).Background(colPaneLine).Shrink(0).IgnoreInput(true).AccessHidden(true)
}

// inlineTokenRow renders non-empty inline tokens separated by real 1px vertical hairlines.
func inlineTokenRow(c *ui.Context, fontSize float32, color ui.Color, tokens ...string) {
	ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
		emitted := 0
		for _, tok := range tokens {
			if tok == "" {
				continue
			}
			if emitted > 0 {
				inlineDivider(c)
			}
			ui.Text(c, tok).FontSize(fontSize).FontWeight(400).TextColor(color).FontFeatures("tnum").SingleLine()
			emitted++
		}
	})
}

// trayIconPNG generates a minimal 32x32 monochrome template PNG (a crisp container box glyph)
// for the macOS menu bar status item.
func trayIconPNG() []byte {
	const size = 32
	img := image.NewNRGBA(image.Rect(0, 0, size, size))
	ink := color.NRGBA{R: 0, G: 0, B: 0, A: 255}

	fillRect := func(x0, y0, x1, y1 int) {
		draw.Draw(img, image.Rect(x0, y0, x1, y1), image.NewUniform(ink), image.Point{}, draw.Src)
	}

	// Minimal geometric shipping-container / VM cube silhouette (clean template glyph).
	// Outer frame with rounded look (inset corners)
	fillRect(5, 6, 27, 9)   // top edge
	fillRect(5, 23, 27, 26) // bottom edge
	fillRect(4, 8, 7, 24)   // left edge
	fillRect(25, 8, 28, 24) // right edge
	// Three crisp vertical ribs inside
	fillRect(10, 11, 12, 21)
	fillRect(15, 11, 17, 21)
	fillRect(20, 11, 22, 21)

	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}


