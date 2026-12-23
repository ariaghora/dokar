package app

import "github.com/egoist/mygo/ui"

func lucideIcon(strokeWidth, pathD string) *ui.SVG {
	return ui.MustParseSVG([]byte(
		`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="` +
			strokeWidth +
			`" stroke-linecap="round" stroke-linejoin="round"><path d="` +
			pathD +
			`"/></svg>`,
	))
}

// Normalized icon stroke weights: cohesive 1.65 regular weight for all standard
// toolbar/status/stepper icons and 1.85 active weight for selected-nav/bold variants.
const (
	iconStrokeRegular = "1.65"
	iconStrokeActive  = "1.85"
)

// Monochrome Lucide vector icons matching design/dokar-desktop.design.json verbatim.
var (
	iconPanelLeft = lucideIcon(iconStrokeRegular, "M5 3L19 3C20.105 3 21 3.895 21 5L21 19C21 20.105 20.105 21 19 21L5 21C3.895 21 3 20.105 3 19L3 5C3 3.895 3.895 3 5 3ZM9 3L9 21")
	iconBox       = lucideIcon(iconStrokeRegular, "M21 8C20.999 7.286 20.618 6.627 20 6.27L13 2.27C12.381 1.913 11.619 1.913 11 2.27L4 6.27C3.382 6.627 3.001 7.286 3 8L3 16C3.001 16.714 3.382 17.373 4 17.73L11 21.73C11.619 22.087 12.381 22.087 13 21.73L20 17.73C20.618 17.373 20.999 16.714 21 16ZM3.3 7L12 12L20.7 7M12 22L12 12")
	iconBoxBold   = lucideIcon(iconStrokeActive, "M21 8C20.999 7.286 20.618 6.627 20 6.27L13 2.27C12.381 1.913 11.619 1.913 11 2.27L4 6.27C3.382 6.627 3.001 7.286 3 8L3 16C3.001 16.714 3.382 17.373 4 17.73L11 21.73C11.619 22.087 12.381 22.087 13 21.73L20 17.73C20.618 17.373 20.999 16.714 21 16ZM3.3 7L12 12L20.7 7M12 22L12 12")
	iconLayers    = lucideIcon(iconStrokeRegular, "M12.83 2.18C12.303 1.94 11.697 1.94 11.17 2.18L2.6 6.08C2.237 6.24 2.003 6.599 2.003 6.995C2.003 7.391 2.237 7.75 2.6 7.91L11.18 11.82C11.707 12.06 12.313 12.06 12.84 11.82L21.42 7.92C21.783 7.76 22.017 7.401 22.017 7.005C22.017 6.609 21.783 6.25 21.42 6.09ZM2 12C1.999 12.391 2.226 12.746 2.58 12.91L11.18 16.82C11.704 17.057 12.306 17.057 12.83 16.82L21.41 12.92C21.772 12.757 22.003 12.397 22 12M2 17C1.999 17.391 2.226 17.746 2.58 17.91L11.18 21.82C11.704 22.057 12.306 22.057 12.83 21.82L21.41 17.92C21.772 17.757 22.003 17.397 22 17")
	iconLayersB   = lucideIcon(iconStrokeActive, "M12.83 2.18C12.303 1.94 11.697 1.94 11.17 2.18L2.6 6.08C2.237 6.24 2.003 6.599 2.003 6.995C2.003 7.391 2.237 7.75 2.6 7.91L11.18 11.82C11.707 12.06 12.313 12.06 12.84 11.82L21.42 7.92C21.783 7.76 22.017 7.401 22.017 7.005C22.017 6.609 21.783 6.25 21.42 6.09ZM2 12C1.999 12.391 2.226 12.746 2.58 12.91L11.18 16.82C11.704 17.057 12.306 17.057 12.83 16.82L21.41 12.92C21.772 12.757 22.003 12.397 22 12M2 17C1.999 17.391 2.226 17.746 2.58 17.91L11.18 21.82C11.704 22.057 12.306 22.057 12.83 21.82L21.41 17.92C21.772 17.757 22.003 17.397 22 17")
	iconDatabase  = lucideIcon(iconStrokeRegular, "M3 5C3 6.657 7.029 8 12 8C16.971 8 21 6.657 21 5C21 3.343 16.971 2 12 2C7.029 2 3 3.343 3 5ZM3 5L3 19C3 20.657 7.029 22 12 22C16.971 22 21 20.657 21 19L21 5M3 12C3 13.657 7.029 15 12 15C16.971 15 21 13.657 21 12")
	iconDatabaseB = lucideIcon(iconStrokeActive, "M3 5C3 6.657 7.029 8 12 8C16.971 8 21 6.657 21 5C21 3.343 16.971 2 12 2C7.029 2 3 3.343 3 5ZM3 5L3 19C3 20.657 7.029 22 12 22C16.971 22 21 20.657 21 19L21 5M3 12C3 13.657 7.029 15 12 15C16.971 15 21 13.657 21 12")
	iconNetwork   = lucideIcon(iconStrokeRegular, "M10 2L14 2C14.552 2 15 2.448 15 3L15 7C15 7.552 14.552 8 14 8L10 8C9.448 8 9 7.552 9 7L9 3C9 2.448 9.448 2 10 2ZM17 16L21 16C21.552 16 22 16.448 22 17L22 21C22 21.552 21.552 22 21 22L17 22C16.448 22 16 21.552 16 21L16 17C16 16.448 16.448 16 17 16ZM3 16L7 16C7.552 16 8 16.448 8 17L8 21C8 21.552 7.552 22 7 22L3 22C2.448 22 2 21.552 2 21L2 17C2 16.448 2.448 16 3 16ZM5 16L5 13C5 12.448 5.448 12 6 12L18 12C18.552 12 19 12.448 19 13L19 16M12 12L12 8")
	iconNetworkB  = lucideIcon(iconStrokeActive, "M10 2L14 2C14.552 2 15 2.448 15 3L15 7C15 7.552 14.552 8 14 8L10 8C9.448 8 9 7.552 9 7L9 3C9 2.448 9.448 2 10 2ZM17 16L21 16C21.552 16 22 16.448 22 17L22 21C22 21.552 21.552 22 21 22L17 22C16.448 22 16 21.552 16 21L16 17C16 16.448 16.448 16 17 16ZM3 16L7 16C7.552 16 8 16.448 8 17L8 21C8 21.552 7.552 22 7 22L3 22C2.448 22 2 21.552 2 21L2 17C2 16.448 2.448 16 3 16ZM5 16L5 13C5 12.448 5.448 12 6 12L18 12C18.552 12 19 12.448 19 13L19 16M12 12L12 8")
	iconCamera    = lucideIcon(iconStrokeRegular, "M14.5 4L16 6L19 6C20.105 6 21 6.895 21 8L21 18C21 19.105 20.105 20 19 20L5 20C3.895 20 3 19.105 3 18L3 8C3 6.895 3.895 6 5 6L8 6L9.5 4ZM9 13C9 14.657 10.343 16 12 16C13.657 16 15 14.657 15 13C15 11.343 13.657 10 12 10C10.343 10 9 11.343 9 13Z")
	iconCameraB   = lucideIcon(iconStrokeActive, "M14.5 4L16 6L19 6C20.105 6 21 6.895 21 8L21 18C21 19.105 20.105 20 19 20L5 20C3.895 20 3 19.105 3 18L3 8C3 6.895 3.895 6 5 6L8 6L9.5 4ZM9 13C9 14.657 10.343 16 12 16C13.657 16 15 14.657 15 13C15 11.343 13.657 10 12 10C10.343 10 9 11.343 9 13Z")
	iconSettings  = lucideIcon(iconStrokeRegular, "M9.671 4.136C9.785 2.935 10.794 2.017 12 2.017C13.207 2.017 14.216 2.935 14.33 4.136C14.397 4.896 14.831 5.575 15.491 5.957C16.152 6.338 16.957 6.373 17.649 6.051C18.745 5.553 20.04 5.969 20.643 7.011C21.245 8.054 20.958 9.383 19.979 10.084C19.355 10.522 18.983 11.237 18.983 12C18.983 12.762 19.355 13.477 19.979 13.915C20.958 14.616 21.245 15.945 20.643 16.988C20.04 18.03 18.745 18.446 17.649 17.948C16.957 17.626 16.152 17.661 15.491 18.042C14.831 18.424 14.397 19.103 14.33 19.863C14.216 21.064 13.207 21.982 12.001 21.982C10.794 21.982 9.785 21.064 9.671 19.863C9.604 19.103 9.17 18.423 8.509 18.042C7.848 17.66 7.043 17.625 6.351 17.948C5.255 18.446 3.96 18.03 3.357 16.988C2.755 15.945 3.042 14.616 4.021 13.915C4.645 13.477 5.017 12.762 5.017 12C5.017 11.237 4.645 10.522 4.021 10.084C3.044 9.383 2.757 8.054 3.359 7.013C3.961 5.971 5.254 5.555 6.35 6.051C7.042 6.373 7.847 6.338 8.508 5.957C9.168 5.575 9.602 4.896 9.669 4.136M9 12C9 13.657 10.343 15 12 15C13.657 15 15 13.657 15 12C15 10.343 13.657 9 12 9C10.343 9 9 10.343 9 12Z")
	iconSettingsB = lucideIcon(iconStrokeActive, "M9.671 4.136C9.785 2.935 10.794 2.017 12 2.017C13.207 2.017 14.216 2.935 14.33 4.136C14.397 4.896 14.831 5.575 15.491 5.957C16.152 6.338 16.957 6.373 17.649 6.051C18.745 5.553 20.04 5.969 20.643 7.011C21.245 8.054 20.958 9.383 19.979 10.084C19.355 10.522 18.983 11.237 18.983 12C18.983 12.762 19.355 13.477 19.979 13.915C20.958 14.616 21.245 15.945 20.643 16.988C20.04 18.03 18.745 18.446 17.649 17.948C16.957 17.626 16.152 17.661 15.491 18.042C14.831 18.424 14.397 19.103 14.33 19.863C14.216 21.064 13.207 21.982 12.001 21.982C10.794 21.982 9.785 21.064 9.671 19.863C9.604 19.103 9.17 18.423 8.509 18.042C7.848 17.66 7.043 17.625 6.351 17.948C5.255 18.446 3.96 18.03 3.357 16.988C2.755 15.945 3.042 14.616 4.021 13.915C4.645 13.477 5.017 12.762 5.017 12C5.017 11.237 4.645 10.522 4.021 10.084C3.044 9.383 2.757 8.054 3.359 7.013C3.961 5.971 5.254 5.555 6.35 6.051C7.042 6.373 7.847 6.338 8.508 5.957C9.168 5.575 9.602 4.896 9.669 4.136M9 12C9 13.657 10.343 15 12 15C13.657 15 15 13.657 15 12C15 10.343 13.657 9 12 9C10.343 9 9 10.343 9 12Z")
	iconSearch    = lucideIcon(iconStrokeRegular, "M21 21L16.66 16.66M3 11C3 15.418 6.582 19 11 19C15.418 19 19 15.418 19 11C19 6.582 15.418 3 11 3C6.582 3 3 6.582 3 11Z")
	iconPlus      = lucideIcon(iconStrokeRegular, "M5 12L19 12M12 5L12 19")
	iconRotateCW  = lucideIcon(iconStrokeRegular, "M21 12C21 16.971 16.971 21 12 21C7.029 21 3 16.971 3 12C3 7.029 7.029 3 12 3C14.52 3 16.93 4 18.74 5.74L21 8M21 3L21 8L16 8")
	iconSquare    = lucideIcon(iconStrokeRegular, "M5 3L19 3C20.105 3 21 3.895 21 5L21 19C21 20.105 20.105 21 19 21L5 21C3.895 21 3 20.105 3 19L3 5C3 3.895 3.895 3 5 3Z")
	iconTrash     = lucideIcon(iconStrokeRegular, "M10 11L10 17M14 11L14 17M19 6L19 20C19 21.105 18.105 22 17 22L7 22C5.895 22 5 21.105 5 20L5 6M3 6L21 6M8 6L8 4C8 2.895 8.895 2 10 2L14 2C15.105 2 16 2.895 16 4L16 6")
	iconArrowUR   = lucideIcon(iconStrokeRegular, "M7 7L17 7L17 17M7 17L17 7")
	iconPlay      = lucideIcon(iconStrokeRegular, "M5 5C5 4.284 5.383 3.622 6.004 3.265C6.625 2.908 7.389 2.911 8.008 3.272L20.005 10.27C20.621 10.628 21.001 11.286 21.001 11.998C21.002 12.71 20.624 13.369 20.008 13.728L8.008 20.728C7.389 21.089 6.625 21.092 6.004 20.735C5.383 20.378 5 19.716 5 19Z")
	iconTerminal  = lucideIcon(iconStrokeRegular, "M12 19L20 19M4 17L10 11L4 5")
	iconClose     = lucideIcon(iconStrokeRegular, "M18 6L6 18M6 6L18 18")
	iconCloseBold = lucideIcon(iconStrokeActive, "M18 6L6 18M6 6L18 18")
	iconCopy      = lucideIcon(iconStrokeRegular, "M10 8L20 8C21.105 8 22 8.895 22 10L22 20C22 21.105 21.105 22 20 22L10 22C8.895 22 8 21.105 8 20L8 10C8 8.895 8.895 8 10 8ZM4 16C2.9 16 2 15.1 2 14L2 4C2 2.9 2.9 2 4 2L14 2C15.1 2 16 2.9 16 4")
	iconCheck     = lucideIcon(iconStrokeRegular, "M5 12L10 17L20 7")
	iconCheckBold = lucideIcon(iconStrokeActive, "M20 6L9 17L4 12")
	iconChevronR  = lucideIcon(iconStrokeRegular, "M9 18L15 12L9 6")
	iconArrowDown = lucideIcon(iconStrokeRegular, "M12 5L12 19M19 12L12 19L5 12")
	iconHardDrive = lucideIcon(iconStrokeRegular, "M10 16L10.01 16M2.212 11.577C2.073 11.855 2 12.162 2 12.473L2 18C2 19.105 2.895 20 4 20L20 20C21.105 20 22 19.105 22 18L22 12.473C22 12.162 21.927 11.855 21.788 11.577L18.55 5.11C18.212 4.43 17.519 4 16.76 4L7.24 4C6.481 4 5.788 4.43 5.45 5.11ZM21.946 12.013L2.054 12.013M6 16L6.01 16")
)

// iconButton delegates to renderIconButton (28x28, radiusSm; compatibility wrapper until Wave 3).
func iconButton(c *ui.Context, svg *ui.SVG, iconSize float32, iconColor ui.Color, label string) ui.Element {
	return renderIconButton(c, svg, 28, iconSize, radiusSm, iconColor, label, false, 0)
}

// iconButtonSpin delegates to renderIconButton (28x28, radiusSm) with spin target (compatibility wrapper until Wave 3).
func iconButtonSpin(c *ui.Context, svg *ui.SVG, iconSize float32, iconColor ui.Color, label string, spinDeg float32) ui.Element {
	return renderIconButton(c, svg, 28, iconSize, radiusSm, iconColor, label, false, spinDeg)
}

// iconButtonSize standardizes icon-only action button dimensions, glyph sizes, and corner radii.
type iconButtonSize int

const (
	iconBtnMd iconButtonSize = iota // 28x28, 16px glyph, radiusSm (8)
	iconBtnSm                       // 24x24, 12px glyph, radiusCompact (6)
)

// iconButtonSized renders the unified icon-only action button supporting iconBtnMd (28px/r8/16px glyph)
// and iconBtnSm (24px/r6/12px glyph), optional spinning state, tooltip, and disabled dimming.
func iconButtonSized(c *ui.Context, svg *ui.SVG, size iconButtonSize, iconColor ui.Color, label string, disabled bool, spinDeg float32) ui.Element {
	boxSize, glyphSize, rad := float32(28), float32(16), radiusSm
	if size == iconBtnSm {
		boxSize, glyphSize, rad = 24, 12, radiusCompact
	}
	return renderIconButton(c, svg, boxSize, glyphSize, rad, iconColor, label, disabled, spinDeg)
}

func renderIconButton(c *ui.Context, svg *ui.SVG, boxSize, glyphSize, rad float32, iconColor ui.Color, label string, disabled bool, spinDeg float32) ui.Element {
	b := ui.ButtonBase(c).
		Size(boxSize, boxSize).
		Radius(rad).
		AlignItems(ui.Center).
		Justify(ui.Center).
		Disabled(disabled).
		Label(label).
		Tooltip(label)
	bg := ui.Transparent
	ic := iconColor
	if ic == (ui.Color{}) {
		ic = colMuted
	}
	if disabled {
		ic = colDim
	} else {
		b.Cursor(ui.CursorPointer)
		if b.Pressed() {
			bg = colRowActive
			ic = colText
		} else if b.Hovered() {
			bg = colRowHover
			ic = colText
		}
	}
	b.Background(b.AnimateColor("bg", bg, buttonColorAnim(b)))
	icCol := b.AnimateColor("ic", ic, hoverColorAnim)
	applyButtonPress(c, b, pressSmall, disabled)
	b.Children(func() {
		el := ui.Icon(c, svg).Size(glyphSize, glyphSize).TextColor(icCol)
		if !disabled && !c.Preferences().ReduceMotion && spinDeg != 0 {
			deg := el.AnimateTo("spin", spinDeg, refreshSpinAnim)
			if deg != 0 {
				el.Rotate(deg)
			}
		}
	})
	return b
}
