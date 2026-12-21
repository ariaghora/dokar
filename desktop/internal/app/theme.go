package app

import (
	"bytes"
	"image"
	"image/color"
	"image/draw"
	"image/png"
	"math"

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
	colLayerCached   = ui.Hex("#484854") // Cached layer bar & indeterminate pulse
	colLayerDone     = ui.Hex("#6E6E7C") // Completed layer bar
	colLayerVerify   = ui.Hex("#9494A2") // Verifying layer bar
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
		Background(colChip).
		Border(1, colChipLine).
		Cursor(ui.CursorPointer).
		Label(label)
	if b.Hovered() {
		b.Background(colChipHover)
	}
	if b.Pressed() {
		b.Background(colPaneLine)
	}
	b.Children(func() {
		ui.Text(c, label).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
	})
	return b
}

// iconChipButton renders a neutral chip button with leading monochrome icon (e.g. Run, Re-run).
func iconChipButton(c *ui.Context, svg *ui.SVG, label string) ui.Element {
	b := ui.ButtonBase(c).
		Height(28).
		Padding(0, 12).
		Gap(6).
		Radius(radiusSm).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Background(colChip).
		Border(1, colChipLine).
		Cursor(ui.CursorPointer).
		Label(label)
	if b.Hovered() {
		b.Background(colChipHover)
	}
	if b.Pressed() {
		b.Background(colPaneLine)
	}
	b.Children(func() {
		ui.Icon(c, svg).Size(12, 12).TextColor(colText)
		ui.Text(c, label).FontSize(13).FontWeight(500).TextColor(colText).SingleLine()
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
	if b.Hovered() {
		b.Background(colRowHover)
	}
	if b.Pressed() {
		b.Background(colRowActive)
	}
	b.Children(func() {
		tc := textColor
		if b.Hovered() {
			tc = colText
		}
		ui.Text(c, label).FontSize(12.5).FontWeight(500).TextColor(tc).SingleLine()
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
		Background(colAccent).
		Cursor(ui.CursorPointer).
		Label(label)
	if b.Hovered() {
		b.Background(colAccentHover)
	}
	if b.Pressed() {
		b.Background(colAccentPressed)
	}
	b.Children(func() {
		ui.Text(c, label).FontSize(13).FontWeight(600).TextColor(ui.Hex("#FFFFFF")).SingleLine()
	})
	return b
}

// pillTabTrack renders the exact centered pill tab track from design/dokar-desktop.design.json:
// trackBg (#141417 in inspector toolbar, #1D1D21 inside #16161A Run Sheet group), radius 20, height 32,
// with solid white active pill (#F2F2F5 bg, #16161A w600 text, radius 16).
func pillTabTrack(c *ui.Context, trackBg ui.Color, selected *int, labels ...string) bool {
	changed := false
	seg := ui.SegmentedBase(c, selected, len(labels))
	seg.Track.
		Height(32).
		Padding(4).
		Radius(radiusPill).
		Background(trackBg).
		Gap(4).
		AlignItems(ui.Center).
		Children(func() {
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
					item.Background(colText)
				} else if item.Hovered() {
					item.Background(colRowHover)
				}
				item.Children(func() {
					tc := colSecondary
					fw := 400
					if active {
						tc = colOnWhite
						fw = 600
					}
					ui.Text(c, lbl).FontSize(13).FontWeight(fw).TextColor(tc).SingleLine()
				})
				if item.Clicked() && *selected != i {
					*selected = i
					changed = true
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

// progressBar renders a rounded graphical progress bar (#25252B track, radius 4)
// matching frames 05 and 07 in design/dokar-desktop.design.json.
// When indeterminate is true, renders a subtle pulsing/gliding #484854 segment.
func progressBar(c *ui.Context, height float32, pct float64, indeterminate bool, fillColor ui.Color, animTick int) {
	track := ui.Row(c).
		FillWidth().
		Height(height).
		Radius(4).
		Clip().
		Background(colGroupLine)

	if indeterminate {
		// Gentle horizontal glide across 0%..76% in 12 steps (starts at 0% on tick 0 to match frame 05).
		phase := animTick % 16
		if phase > 8 {
			phase = 16 - phase
		}
		leadPct := float32(phase) * 9.0
		track.Children(func() {
			if leadPct > 0 {
				ui.Box(c).WidthPercent(leadPct).FillHeight()
			}
			ui.Box(c).WidthPercent(24).FillHeight().Radius(4).Background(colLayerCached)
		})
		return
	}

	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	track.Children(func() {
		if pct > 0 {
			ui.Box(c).WidthPercent(float32(pct)).FillHeight().Radius(4).Background(fillColor)
		}
	})
}
// hairline draws a crisp 1px horizontal divider.
func hairline(c *ui.Context) {
	ui.Box(c).FillWidth().Height(1).Background(colHairline).Shrink(0)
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

// RenderAppIconPNG draws a clean high-resolution warm-obsidian macOS app icon
// with a geometric container mark and subtle raspberry accent line.
func RenderAppIconPNG(size int) []byte {
	img := image.NewNRGBA(image.Rect(0, 0, size, size))
	s := float64(size)
	pad := s * 0.08
	radius := s * 0.22

	bgTop := [3]float64{32, 32, 38}
	bgBot := [3]float64{16, 16, 20}
	borderCol := color.NRGBA{R: 54, G: 54, B: 64, A: 255}
	glyphCol := color.NRGBA{R: 242, G: 242, B: 245, A: 255}
	accentCol := color.NRGBA{R: 206, G: 27, B: 80, A: 255}

	// Rounded squircle-ish background
	minX, minY := pad, pad
	maxX, maxY := s-pad, s-pad
	for y := 0; y < size; y++ {
		fy := float64(y) + 0.5
		t := math.Max(0, math.Min(1, (fy-minY)/(maxY-minY)))
		r := uint8(bgTop[0]*(1-t) + bgBot[0]*t)
		g := uint8(bgTop[1]*(1-t) + bgBot[1]*t)
		b := uint8(bgTop[2]*(1-t) + bgBot[2]*t)
		for x := 0; x < size; x++ {
			fx := float64(x) + 0.5
			d := roundedRectSDF(fx, fy, minX, minY, maxX, maxY, radius)
			if d <= 0 {
				if d > -s*0.015 {
					img.SetNRGBA(x, y, borderCol)
				} else {
					img.SetNRGBA(x, y, color.NRGBA{R: r, G: g, B: b, A: 255})
				}
			}
		}
	}

	// Centered container box glyph
	boxX0, boxX1 := s*0.24, s*0.76
	boxY0, boxY1 := s*0.30, s*0.70
	stroke := math.Max(2, s*0.055)
	innerR := s * 0.06
	for y := int(boxY0 - 2); y <= int(boxY1+2); y++ {
		for x := int(boxX0 - 2); x <= int(boxX1+2); x++ {
			if x < 0 || y < 0 || x >= size || y >= size {
				continue
			}
			fx, fy := float64(x)+0.5, float64(y)+0.5
			dOut := roundedRectSDF(fx, fy, boxX0, boxY0, boxX1, boxY1, innerR)
			dIn := roundedRectSDF(fx, fy, boxX0+stroke, boxY0+stroke, boxX1-stroke, boxY1-stroke, math.Max(1, innerR-stroke*0.6))
			if dOut <= 0 && dIn >= 0 {
				img.SetNRGBA(x, y, glyphCol)
			}
		}
	}

	// Three interior container ribs (middle rib in raspberry accent)
	ribW := s * 0.048
	ribY0, ribY1 := boxY0+stroke*1.65, boxY1-stroke*1.65
	ribCenters := []float64{0.38, 0.50, 0.62}
	for idx, cx := range ribCenters {
		rx0 := s*cx - ribW/2
		rx1 := s*cx + ribW/2
		col := glyphCol
		if idx == 1 {
			col = accentCol
		}
		for y := int(ribY0); y <= int(ribY1); y++ {
			for x := int(rx0); x <= int(rx1); x++ {
				if x >= 0 && y >= 0 && x < size && y < size {
					d := roundedRectSDF(float64(x)+0.5, float64(y)+0.5, rx0, ribY0, rx1, ribY1, ribW*0.45)
					if d <= 0 {
						img.SetNRGBA(x, y, col)
					}
				}
			}
		}
	}

	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}

func roundedRectSDF(px, py, x0, y0, x1, y1, r float64) float64 {
	cx := (x0 + x1) * 0.5
	cy := (y0 + y1) * 0.5
	hx := (x1-x0)*0.5 - r
	hy := (y1-y0)*0.5 - r
	dx := math.Abs(px-cx) - hx
	dy := math.Abs(py-cy) - hy
	outside := math.Hypot(math.Max(dx, 0), math.Max(dy, 0))
	inside := math.Min(math.Max(dx, dy), 0)
	return outside + inside - r
}
