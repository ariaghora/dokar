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
	// Surfaces & borders
	colWindow        = ui.Hex("#121215") // color.window
	colPane          = ui.Hex("#1D1D21") // color.pane (Sidebar, Inspector, Modals, Popover)
	colPaneAlt       = ui.Hex("#19191D") // color.paneAlt (Middle list island)
	colTerminal      = ui.Hex("#131317") // color.terminal (Logs, Terminal, CLI well)
	colTrack         = ui.Hex("#141417") // color.track (Pill tab track)
	colGroup         = ui.Hex("#16161A") // color.group (Grouped info cards)
	colGroupLine     = ui.Hex("#25252B") // color.groupLine
	colPaneLine      = ui.Hex("#2A2A30") // color.paneLine (Island outer border)
	colRowActive     = ui.Hex("#2A2A31") // color.rowActive (Monochrome active highlight)
	colRowHover      = ui.Hex("#26262C") // color.rowHover
	colHairline      = colRowHover       // Alias of #26262C (1px internal row/section hairline)
	colChip          = ui.Hex("#27272D") // color.chip
	colChipHover     = ui.Hex("#303038")
	colChipLine      = ui.Hex("#34343C") // color.chipLine
	colChipHoverLine = ui.Hex("#484854") // Neutral hover/press border on chips & inputs
	colInputHover    = ui.Hex("#1A1A1F") // Subtle sunken input hover fill
	colFocusRing     = ui.Hex("#7A7A8C") // Distinct keyboard focus ring (brighter than chip hover borders)
	colScrim         = ui.RGBA(0, 0, 0, 0.58)

	// Typography
	colText      = ui.Hex("#F2F2F5") // color.text (also active white pill bg)
	colOnWhite   = ui.Hex("#16161A") // color.onWhite (text on active white pill)
	colOnAccent  = ui.Hex("#FFFFFF") // Crisp white text on filled CTAs
	colSecondary = ui.Hex("#B4B4C0") // color.secondary
	colMuted     = ui.Hex("#9494A2") // color.muted (labels & inactive monochrome icons)
	colIconMuted = colMuted          // Deprecated alias folded into colMuted (removed in Wave 3)
	colDim       = ui.Hex("#7E7E8C") // color.dim (disabled & lowest-emphasis text)

	// Brand accent & active progress
	colAccent        = ui.Hex("#CE1B50") // color.accentBtn (primary Run/Pull CTA)
	colAccentHover   = ui.Hex("#DF2B60")
	colAccentPressed = ui.Hex("#B01543")
	colProgress      = colAccent // Progress bars & active spinners (frames 05/07)

	// Semantic danger (triggers, banners, unhealthy states, and filled confirm CTAs)
	colDanger            = ui.Hex("#D96B6B") // Quiet error / destructive label text
	colDangerSurface     = ui.Hex("#20181A") // Unified danger banner, confirm strip & unhealthy surface
	colDangerLine        = ui.Hex("#3F282E") // Unified danger banner, confirm strip & unhealthy border
	colDangerHoverBg     = ui.Hex("#2C1B20")
	colDangerHoverLine   = ui.Hex("#54313A")
	colDangerHoverFg     = ui.Hex("#E37A7A")
	colDangerPressedBg   = ui.Hex("#361E24")
	colDangerPressedLine = ui.Hex("#5A343E")
	colDangerPressedFg   = ui.Hex("#E68080")
	colDangerFill        = ui.Hex("#B33A46") // Muted-rose destructive confirm CTA (distinct from raspberry colAccent)
	colDangerFillHover   = ui.Hex("#C44552")
	colDangerFillPressed = ui.Hex("#992F3A")

	// Non-destructive notice surface (e.g. Settings shim/CLI conflict)
	colNoticeSurface = ui.Hex("#201D17")
	colNoticeLine    = ui.Hex("#3B3325")

	// Storage, layer & telemetry visualization
	colBarBlobs          = ui.Hex("#5B5B6B")
	colStorageImages     = ui.Hex("#8E8E9E") // Warm silver-slate (OCI images & rootfs)
	colBarRootfs         = colStorageImages  // Alias of colStorageImages (image rootfs segment)
	colStorageBuildCache = ui.Hex("#9A7D62") // Muted warm bronze (build cache)
	colStorageVolumes    = ui.Hex("#5F838A") // Muted slate-teal (named volumes)
	colStorageContainers = ui.Hex("#746B96") // Muted slate-indigo (container layers & state)
	colStorageSnapshots  = ui.Hex("#7B8A72") // Muted sage-stone (VM snapshots)
	colStorageOther      = ui.Hex("#525260") // Quiet charcoal-slate (other data)
	colLayerCached       = colChipHoverLine  // Alias of #484854 (cached layer bar & indeterminate pulse)
	colLayerDone         = ui.Hex("#6E6E7C") // Completed layer bar
	colLayerVerify       = colMuted          // Alias of colMuted (verifying layer bar)
	colMetricCPU         = ui.Hex("#9EA3B4") // Cool silver-slate (Live CPU % bar & sparkline)
	colMetricMem         = ui.Hex("#6B939B") // Muted slate-teal (Live Physical RAM bar & sparkline)

	// Health status (exception-only in lists; unhealthy unified on colDangerSurface/colDangerLine)
	colHealthHealthy        = ui.Hex("#6FBF8F") // Muted sage-emerald (healthy)
	colHealthHealthyBg      = ui.Hex("#18241E")
	colHealthHealthyBorder  = ui.Hex("#284033")
	colHealthStarting       = ui.Hex("#D4A857") // Muted warm amber (health starting)
	colHealthStartingBg     = ui.Hex("#241F16")
	colHealthStartingBorder = ui.Hex("#3E3422")
	colHealthUnhealthyBg    = colDangerSurface
	colHealthUnhealthyLine  = colDangerLine
)

// shadowSpec captures a reusable drop-shadow configuration for floating modal surfaces.
type shadowSpec struct {
	x, y, blur, spread float32
	color              ui.Color
}

var shadowSheet = shadowSpec{x: 0, y: 20, blur: 56, spread: 0, color: colScrim}

func (s shadowSpec) apply(e ui.Element) ui.Element {
	return e.Shadow(s.x, s.y, s.blur, s.spread, s.color)
}

// Six-step corner radius scale.
const (
	radiusBadge   float32 = 4  // badges, tags, keycaps, controls <= 20px
	radiusCompact float32 = 6  // controls 22-26px, mini icon buttons, chips, inline links, inner wells
	radiusSm      float32 = 8  // controls 28-32px, rows, inputs
	radiusMd      float32 = 12 // cards, preview wells
	radiusPane    float32 = 16 // islands, sheets, palette, popover
	radiusPill    float32 = 20 // Deprecated compatibility alias; prefer radiusFull(h)
)

// radiusFull returns an exact pill/capsule radius (h/2) for tracks, segments, count pills, bars, and dots.
func radiusFull(h float32) float32 {
	return h / 2
}

// Native macOS system sans (default) and system monospace font source of truth.
const monoFont = "monospace"

// Six-size type scale & monospace line height.
const (
	textMicro      float32 = 10.5 // badges, keycaps, micro indicators
	textCaption    float32 = 11   // secondary metadata, captions, section hints
	textSmall      float32 = 12   // compact controls, monospace values, inline notices
	textBody       float32 = 13   // default UI body, list labels, medium/large controls
	textSheetTitle float32 = 15   // modal sheet titles
	textMetric     float32 = 18   // hero telemetry / storage summary figures
	monoLineHeight float32 = 1.45 // log & code block line height
)

// Shared shell & sheet geometry constants.
const (
	inspectorToolbarPadX float32 = 24  // aligns inspector titles with 24px body cards
	sheetLabelWidth      float32 = 96  // standard left label column in modal sheet forms
	sheetSmallWidth      float32 = 480 // compact modal sheet width (Pull, Volume, Network, Snapshot)
)

// controlSize standardizes interactive button height, horizontal padding, corner radius, and type size.
type controlSize int

const (
	controlLg controlSize = iota // 32h, 16px pad, 13px/500 (600 on CTA), radiusSm
	controlMd                    // 28h, 12px pad, 13px/500, radiusSm
	controlSm                    // 24h, 8px pad, 12px/500, radiusCompact
)

type controlMetrics struct {
	height   float32
	padX     float32
	radius   float32
	fontSize float32
	iconSize float32
	press    pressStyle
}

func (s controlSize) metrics() controlMetrics {
	switch s {
	case controlLg:
		return controlMetrics{height: 32, padX: 16, radius: radiusSm, fontSize: textBody, iconSize: 13, press: pressChip}
	case controlSm:
		return controlMetrics{height: 24, padX: 8, radius: radiusCompact, fontSize: textSmall, iconSize: 12, press: pressSmall}
	default:
		return controlMetrics{height: 28, padX: 12, radius: radiusSm, fontSize: textBody, iconSize: 12, press: pressChip}
	}
}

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
	t.AccentText = colOnAccent
	t.InactiveAccent = colRowActive
	t.Danger = colDanger
	t.Selection = ui.RGBA(206, 27, 80, 0.35)
	t.Focus = colFocusRing
	t.FocusRingWidth = 2
	t.FocusRingOffset = 2
	t.Inverse = colChip
	t.InverseText = colText
	t.Scrollbar = ui.RGBA(242, 242, 245, 0.18)
	t.ScrollbarWidth = 6
	t.Radius = radiusSm
	t.Spacing = 4
	t.FontSize = textBody
	return t
}

// quietButton delegates to neutralButton(controlMd) (compatibility wrapper until Wave 3).
func quietButton(c *ui.Context, label string) ui.Element {
	return neutralButton(c, nil, label, controlMd, false)
}

// iconChipButton delegates to neutralButton(controlMd) with leading icon (compatibility wrapper until Wave 3).
func iconChipButton(c *ui.Context, svg *ui.SVG, label string) ui.Element {
	return neutralButton(c, svg, label, controlMd, false)
}

// dangerChipButton delegates to dangerChipButtonSized(controlMd) (compatibility wrapper until Wave 3).
func dangerChipButton(c *ui.Context, svg *ui.SVG, label string) ui.Element {
	return dangerChipButtonSized(c, svg, label, controlMd, false)
}

// ghostButton delegates to ghostButtonSized(controlMd) (compatibility wrapper until Wave 3).
func ghostButton(c *ui.Context, label string, textColor ui.Color) ui.Element {
	return ghostButtonSized(c, label, textColor, controlMd, false)
}

// primaryCTA delegates to primaryButton(controlLg) (compatibility wrapper until Wave 3).
func primaryCTA(c *ui.Context, label string) ui.Element {
	return primaryButton(c, label, controlLg, false)
}

// primaryButton renders the raspberry primary call-to-action button (Run, Pull, Create).
// Owns its disabled styling and suppresses hover/press scale when disabled.
func primaryButton(c *ui.Context, label string, size controlSize, disabled bool) ui.Element {
	m := size.metrics()
	b := ui.ButtonBase(c).
		Height(m.height).
		Padding(0, m.padX).
		Radius(m.radius).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Disabled(disabled).
		Label(label)
	bg := colAccent
	border := ui.Transparent
	fg := colOnAccent
	if disabled {
		bg = colGroup
		border = colGroupLine
		fg = colDim
	} else {
		b.Cursor(ui.CursorPointer)
		if b.Pressed() {
			bg = colAccentPressed
		} else if b.Hovered() {
			bg = colAccentHover
		}
	}
	anim := buttonColorAnim(b)
	b.Background(b.AnimateColor("bg", bg, anim)).
		Border(1, b.AnimateColor("border", border, anim))
	fgCol := b.AnimateColor("fg", fg, hoverColorAnim)
	applyButtonPress(c, b, m.press, disabled)
	b.Children(func() {
		ui.Text(c, label).FontSize(m.fontSize).FontWeight(600).TextColor(fgCol).SingleLine()
	})
	return b
}

// dangerButton renders a filled muted-rose destructive confirmation CTA, visually distinct
// from raspberry primaryButton Run/Pull CTAs.
func dangerButton(c *ui.Context, label string, size controlSize, disabled bool) ui.Element {
	m := size.metrics()
	b := ui.ButtonBase(c).
		Height(m.height).
		Padding(0, m.padX).
		Radius(m.radius).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Disabled(disabled).
		Label(label)
	bg := colDangerFill
	border := ui.Transparent
	fg := colOnAccent
	if disabled {
		bg = colGroup
		border = colGroupLine
		fg = colDim
	} else {
		b.Cursor(ui.CursorPointer)
		if b.Pressed() {
			bg = colDangerFillPressed
		} else if b.Hovered() {
			bg = colDangerFillHover
		}
	}
	anim := buttonColorAnim(b)
	b.Background(b.AnimateColor("bg", bg, anim)).
		Border(1, b.AnimateColor("border", border, anim))
	fgCol := b.AnimateColor("fg", fg, hoverColorAnim)
	applyButtonPress(c, b, m.press, disabled)
	b.Children(func() {
		ui.Text(c, label).FontSize(m.fontSize).FontWeight(600).TextColor(fgCol).SingleLine()
	})
	return b
}

// neutralButton renders a unified dark neutral chip button with an optional leading icon.
func neutralButton(c *ui.Context, svg *ui.SVG, label string, size controlSize, disabled bool) ui.Element {
	m := size.metrics()
	b := ui.ButtonBase(c).
		Height(m.height).
		Padding(0, m.padX).
		Radius(m.radius).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Disabled(disabled).
		Label(label)
	if svg != nil {
		b.Gap(6)
	}
	bg := colChip
	border := colChipLine
	fg := colText
	if disabled {
		bg = colGroup
		border = colGroupLine
		fg = colDim
	} else {
		b.Cursor(ui.CursorPointer)
		if b.Pressed() {
			bg = colPaneLine
			border = colChipHoverLine
		} else if b.Hovered() {
			bg = colChipHover
			border = colChipHoverLine
		}
	}
	anim := buttonColorAnim(b)
	b.Background(b.AnimateColor("bg", bg, anim)).
		Border(1, b.AnimateColor("border", border, anim))
	fgCol := b.AnimateColor("fg", fg, hoverColorAnim)
	applyButtonPress(c, b, m.press, disabled)
	b.Children(func() {
		if svg != nil {
			ui.Icon(c, svg).Size(m.iconSize, m.iconSize).TextColor(fgCol)
		}
		ui.Text(c, label).FontSize(m.fontSize).FontWeight(500).TextColor(fgCol).SingleLine()
	})
	return b
}

// dangerChipButtonSized renders a quiet dark destructive trigger button using colDanger* tokens.
func dangerChipButtonSized(c *ui.Context, svg *ui.SVG, label string, size controlSize, disabled bool) ui.Element {
	m := size.metrics()
	b := ui.ButtonBase(c).
		Height(m.height).
		Padding(0, m.padX).
		Radius(m.radius).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Disabled(disabled).
		Label(label)
	if svg != nil {
		b.Gap(6)
	}
	bg := colDangerSurface
	border := colDangerLine
	fg := colDanger
	if disabled {
		bg = colGroup
		border = colGroupLine
		fg = colDim
	} else {
		b.Cursor(ui.CursorPointer)
		if b.Pressed() {
			bg = colDangerPressedBg
			border = colDangerPressedLine
			fg = colDangerPressedFg
		} else if b.Hovered() {
			bg = colDangerHoverBg
			border = colDangerHoverLine
			fg = colDangerHoverFg
		}
	}
	anim := buttonColorAnim(b)
	b.Background(b.AnimateColor("bg", bg, anim)).
		Border(1, b.AnimateColor("border", border, anim))
	fgCol := b.AnimateColor("fg", fg, hoverColorAnim)
	applyButtonPress(c, b, m.press, disabled)
	b.Children(func() {
		if svg != nil {
			ui.Icon(c, svg).Size(m.iconSize, m.iconSize).TextColor(fgCol)
		}
		ui.Text(c, label).FontSize(m.fontSize).FontWeight(500).TextColor(fgCol).SingleLine()
	})
	return b
}

// ghostButtonSized renders a minimal frameless action button that reveals a subtle fill on hover.
func ghostButtonSized(c *ui.Context, label string, textColor ui.Color, size controlSize, disabled bool) ui.Element {
	m := size.metrics()
	b := ui.ButtonBase(c).
		Height(m.height).
		Padding(0, m.padX).
		Radius(m.radius).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Disabled(disabled).
		Label(label)
	bg := ui.Transparent
	tc := textColor
	if disabled {
		tc = colDim
	} else {
		b.Cursor(ui.CursorPointer)
		if b.Pressed() {
			bg = colRowActive
			tc = colText
		} else if b.Hovered() {
			bg = colRowHover
			tc = colText
		}
	}
	anim := buttonColorAnim(b)
	b.Background(b.AnimateColor("bg", bg, anim))
	fgCol := b.AnimateColor("fg", tc, hoverColorAnim)
	applyButtonPress(c, b, m.press, disabled)
	b.Children(func() {
		ui.Text(c, label).FontSize(m.fontSize).FontWeight(500).TextColor(fgCol).SingleLine()
	})
	return b
}

// pickChip renders a unified 24px/r6 quick-pick chip for Pull, Run, and Snapshot sheets.
func pickChip(c *ui.Context, label string, mono bool, active bool, onClick func()) ui.Element {
	chip := ui.ButtonBase(c).
		Height(24).
		Padding(0, 8).
		Radius(radiusCompact).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Cursor(ui.CursorPointer).
		Label(label)
	cBg := colChip
	cBorder := colChipLine
	cFg := colSecondary
	fw := 400
	if active {
		cBg = colRowActive
		cBorder = colChipHoverLine
		cFg = colText
		fw = 500
	} else if chip.Pressed() {
		cBg = colPaneLine
		cBorder = colChipHoverLine
		cFg = colText
	} else if chip.Hovered() {
		cBg = colChipHover
		cBorder = colChipHoverLine
		cFg = colText
	}
	chip.Background(chip.AnimateColor("bg", cBg, buttonColorAnim(chip))).
		Border(1, chip.AnimateColor("border", cBorder, hoverColorAnim))
	tc := chip.AnimateColor("fg", cFg, hoverColorAnim)
	applyButtonPress(c, chip, pressSmall, false)
	chip.Children(func() {
		t := ui.Text(c, label).FontSize(textCaption).FontWeight(fw).TextColor(tc).SingleLine()
		if mono {
			t.Font(monoFont)
		}
	})
	if chip.Clicked() && onClick != nil {
		onClick()
	}
	return chip
}

// badgeTone controls the semantic surface and foreground of uiBadge.
type badgeTone int

const (
	badgeNeutral badgeTone = iota
	badgeHealthy
	badgeWarning
	badgeDanger
)

// uiBadge renders a compact status/metadata badge (radiusBadge = 4, textMicro = 10.5/500).
func uiBadge(c *ui.Context, label string, tone badgeTone) {
	if label == "" {
		return
	}
	fg, bg, border := colSecondary, colChip, colChipLine
	switch tone {
	case badgeHealthy:
		fg, bg, border = colHealthHealthy, colHealthHealthyBg, colHealthHealthyBorder
	case badgeWarning:
		fg, bg, border = colHealthStarting, colHealthStartingBg, colHealthStartingBorder
	case badgeDanger:
		fg, bg, border = colDanger, colDangerSurface, colDangerLine
	}
	ui.Row(c).
		Height(18).
		Padding(0, 6).
		Radius(radiusBadge).
		Shrink(0).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Background(bg).
		Border(1, border).
		Children(func() {
			ui.Text(c, label).FontSize(textMicro).FontWeight(500).TextColor(fg).SingleLine()
		})
}

// uiKeycap renders a compact keyboard shortcut keycap (radiusBadge = 4, textMicro = 10.5/500).
func uiKeycap(c *ui.Context, label string) {
	ui.Row(c).
		Height(20).
		Padding(0, 6).
		Radius(radiusBadge).
		Shrink(0).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Background(colChip).
		Border(1, colChipLine).
		Children(func() {
			ui.Text(c, label).FontSize(textMicro).FontWeight(500).TextColor(colSecondary).SingleLine()
		})
}

// confirmStrip renders the standardized inline destructive confirmation strip:
// colDangerSurface/colDangerLine, confirmStripTransition, Cancel ALWAYS first on left
// (neutralButton), and Confirm second on right (filled muted-rose dangerButton).
func confirmStrip(c *ui.Context, msg, cancelLabel, confirmLabel string, busy bool, onCancel, onConfirm func()) {
	if cancelLabel == "" {
		cancelLabel = "Cancel"
	}
	ui.Column(c).
		FillWidth().
		Padding(12, 16).
		Gap(10).
		Background(colDangerSurface).
		BorderWidth(1, 0, 0, 0).
		BorderColor(colDangerLine).
		Transition(confirmStripTransition(c)).
		Children(func() {
			ui.Text(c, msg).FontSize(textSmall).TextColor(colSecondary)
			ui.Row(c).Gap(8).AlignItems(ui.Center).Children(func() {
				if neutralButton(c.Key("cancel"), nil, cancelLabel, controlMd, busy).Clicked() && onCancel != nil {
					onCancel()
				}
				if dangerButton(c.Key("confirm"), confirmLabel, controlMd, busy).Clicked() && onConfirm != nil {
					onConfirm()
				}
			})
		})
}

// sheetFieldRow renders a standard 40px modal sheet form row with sheetLabelWidth left label.
func sheetFieldRow(c *ui.Context, label string, topDivider bool, field func()) {
	row := ui.Row(c).
		FillWidth().
		MinHeight(40).
		Padding(6, 16).
		Gap(12).
		AlignItems(ui.Center)
	if topDivider {
		row.BorderWidth(1, 0, 0, 0).BorderColor(colHairline)
	}
	row.Children(func() {
		ui.Text(c, label).Width(sheetLabelWidth).Shrink(0).FontSize(textBody).FontWeight(400).TextColor(colMuted).SingleLine()
		field()
	})
}

// sheetTextInput renders a standardized 28px modal sheet text input with colInputHover,
// radiusSm, textBody, and consistent border/focus styling.
func sheetTextInput(c *ui.Context, key string, val *string, placeholder string, mono, autoFocus bool) ui.Element {
	in := ui.TextInputBase(c.Key(key), val).
		Grow(1).
		Height(28).
		Padding(4, 8).
		Radius(radiusSm).
		FontSize(textBody).
		TextColor(colText).
		Placeholder(placeholder).
		Label(key)
	if mono {
		in.Font(monoFont).FontSize(textSmall)
	}
	if autoFocus {
		in.AutoFocus()
	}
	inBg := ui.Transparent
	inBorder := ui.Transparent
	if in.Focused() {
		inBg = colWindow
		inBorder = colFocusRing
	} else if in.Hovered() {
		inBg = colInputHover
		inBorder = colGroupLine
	}
	in.Background(in.AnimateColor("bg", inBg, hoverColorAnim)).
		Border(1, in.AnimateColor("border", inBorder, hoverColorAnim))
	return in
}

// sheetErrorBanner renders a rounded inline error notice inside modal sheets,
// replacing bare red text with unified colDangerSurface/colDangerLine chrome.
func sheetErrorBanner(c *ui.Context, msg string) {
	if msg == "" {
		return
	}
	ui.Row(c.Key("sheet-error")).
		FillWidth().
		Padding(8, 12).
		Radius(radiusSm).
		Background(colDangerSurface).
		Border(1, colDangerLine).
		Transition(confirmStripTransition(c)).
		Children(func() {
			ui.Text(c, msg).Grow(1).FontSize(textSmall).TextColor(colDanger).Selectable()
		})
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
		Radius(radiusFull(32)).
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
					Radius(radiusFull(24)).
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
					ui.Text(c, lbl).FontSize(textBody).FontWeight(fw).TextColor(tc).SingleLine()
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
						Radius(radiusFull(24)).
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
			ui.Text(c, title).FontSize(textBody).FontWeight(500).TextColor(colSecondary)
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
		ui.Text(c, label).FontSize(textBody).FontWeight(400).TextColor(colMuted).SingleLine().Shrink(0)
		t := ui.Text(c, value).FontSize(textBody).FontWeight(400).TextColor(colText).SingleLine().Selectable()
		if mono {
			t.Font(monoFont).FontSize(textSmall)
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
		ui.Text(c, label).FontSize(textBody).FontWeight(400).TextColor(colMuted).SingleLine().Shrink(0)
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
// Delegates to uiBadge; kept as a compatibility wrapper for row exception badges.
func healthStatusPill(c *ui.Context, status string, _ bool) {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "healthy":
		uiBadge(c, "healthy", badgeHealthy)
	case "starting":
		uiBadge(c, "starting", badgeWarning)
	case "unhealthy":
		uiBadge(c, "unhealthy", badgeDanger)
	}
}

// progressBar renders a pill-rounded graphical progress bar (#25252B track)
// matching frames 05 and 07 in design/dokar-desktop.design.json.
// When indeterminate is true, renders a continuous smooth 30fps gliding segment
// (gated on ReduceMotion). Determinate widths interpolate smoothly via progressBarAnim
// and jump immediately with zero pending frames when ReduceMotion is enabled.
func progressBar(c *ui.Context, height float32, pct float64, indeterminate bool, fillColor ui.Color) {
	if indeterminate {
		cFill := fillColor
		if cFill == (ui.Color{}) {
			cFill = colLayerCached
		}
		indeterminateGlideBar(c, height, cFill)
		return
	}

	rad := radiusFull(height)
	track := ui.Row(c).
		FillWidth().
		Height(height).
		Radius(rad).
		Clip().
		Background(colGroupLine)

	if pct < 0 {
		pct = 0
	}
	if pct > 100 {
		pct = 100
	}
	track.Children(func() {
		fill := ui.Box(c.Key("bar-fill")).FillHeight().Radius(rad)
		target := float32(pct)
		if c.Preferences().ReduceMotion {
			fill.Jump("pct", target)
		}
		w := fill.AnimateTo("pct", target, progressBarAnim)
		col := fill.AnimateColor("col", fillColor, hoverColorAnim)
		if w > 0.01 {
			fill.WidthPercent(w).Background(col)
		} else {
			fill.Width(0)
		}
	})
}

// utilizationBar renders a quiet determinate utilization bar (e.g. Live CPU/RAM)
// honoring ReduceMotion with instant jumps.
func utilizationBar(c *ui.Context, height float32, pct float64, fillColor ui.Color) {
	progressBar(c, height, pct, false, fillColor)
}

// barSegment describes one proportional slice in segmentedBar.
type barSegment struct {
	Key   string
	Value int64
	Color ui.Color
}

// segmentedBar renders a pill-rounded multi-segment proportional bar (storage/disk breakdowns),
// enforcing a minimum visible slice for non-zero values and honoring ReduceMotion with instant jumps.
func segmentedBar(c *ui.Context, height float32, segments []barSegment) {
	var total int64
	for _, seg := range segments {
		if seg.Value > 0 {
			total += seg.Value
		}
	}

	targets := make([]float32, len(segments))
	if total > 0 {
		const minPct = 1.5
		var sum float64
		pcts := make([]float64, len(segments))
		for i, seg := range segments {
			if seg.Value <= 0 {
				continue
			}
			p := float64(seg.Value) * 100.0 / float64(total)
			if p < minPct {
				p = minPct
			}
			pcts[i] = p
			sum += p
		}
		scale := 100.0 / sum
		for i, p := range pcts {
			targets[i] = float32(p * scale)
		}
	}

	rad := radiusFull(height)
	ui.Row(c).FillWidth().Height(height).Radius(rad).Clip().Background(colHairline).Gap(1).Children(func() {
		reduce := c.Preferences().ReduceMotion
		for i, seg := range segments {
			box := ui.Box(c.Key("seg-"+seg.Key)).FillHeight().Background(seg.Color)
			if reduce {
				box.Jump("pct", targets[i])
			}
			w := box.AnimateTo("pct", targets[i], progressBarAnim)
			if w > 0.01 {
				box.WidthPercent(w)
			} else {
				box.Width(0)
			}
		}
	})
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


