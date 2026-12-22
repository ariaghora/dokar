package app

import (
	"fmt"
	"math"
	"slices"
	"time"

	"github.com/egoist/mygo/ui"
)

// Motion tokens tuned for a slightly serious macOS developer tool:
// near-critically damped, disciplined, and smooth — never stiff/instant,
// never bouncy/rubbery.
const (
	motionFrameRate   float32       = 30
	glideMoveEpsilon  float32       = 0.5 // sub-0.5 DIP moves ignored to prevent micro-jitter
	pressHoldDuration time.Duration = 55 * time.Millisecond
	pressScaleSmall   float32       = 0.985 // subtle dip on small icon/compact buttons
	pressScaleChip    float32       = 0.99  // gentler dip on standard chip & CTA buttons
	refreshSpinDur    time.Duration = 420 * time.Millisecond
)

var (
	// glideSpring drives row hover glide and sidebar rail hover glide (~190 ms, very low bounce).
	glideSpring = ui.Animation{Spring: ui.SpringOptions{Duration: 190 * time.Millisecond, Bounce: 0.05}}
	// pillSpring drives segmented tab pills and active sidebar indicator (~210 ms, restrained bounce).
	pillSpring = ui.Animation{Spring: ui.SpringOptions{Duration: 210 * time.Millisecond, Bounce: 0.07}}
	// pressInAnim / pressOutAnim drive crisp tactile button press response without bouncy overshoot.
	pressInAnim  = ui.Animation{Spring: ui.SpringOptions{Duration: 55 * time.Millisecond, Bounce: 0}}
	pressOutAnim = ui.Animation{Spring: ui.SpringOptions{Duration: 170 * time.Millisecond, Bounce: 0.07}}
	// sheetSpring drives modal sheet entrance (~230 ms, near-critically damped).
	sheetSpring = ui.Animation{Spring: ui.SpringOptions{Duration: 230 * time.Millisecond, Bounce: 0.06}}
	// sheetDimAnim drives modal backdrop fade (non-spatial so it remains smooth under ReduceMotion).
	sheetDimAnim = ui.Animation{Duration: 170 * time.Millisecond, Ease: ui.EaseOut, NonMotion: true}
	// hoverColorAnim drives smooth background, border, and foreground/icon color transitions.
	hoverColorAnim = ui.Animation{Duration: 130 * time.Millisecond, Ease: ui.EaseOut}
	// hoverFadeAnim fades gliding hover/selection backdrops cleanly on container enter/leave.
	hoverFadeAnim = ui.Animation{Duration: 115 * time.Millisecond, Ease: ui.EaseOut, NonMotion: true}
	// pressFillAnim deepens pressed fills in 1 frame so clicks read sharper than pointer passes.
	pressFillAnim = ui.Animation{Duration: time.Millisecond}
	// progressBarAnim smoothly interpolates determinate progress and storage bar widths.
	progressBarAnim = ui.Animation{Duration: 200 * time.Millisecond, Ease: ui.EaseOut}
	// refreshSpinAnim drives a calm single-turn rotation on Refresh/Restart clicks.
	refreshSpinAnim = ui.Animation{Duration: refreshSpinDur, Ease: ui.EaseOut}
)

type pressStyle int

const (
	pressTintOnly pressStyle = iota
	pressChip
	pressSmall
)

// applyButtonPress adds a subtle, restrained tactile press response to interactive buttons.
// Small icon/compact controls dip to 0.985; medium chips/CTAs dip to 0.99; wide buttons use tint only.
// Honors Preferences.ReduceMotion by skipping spatial scale motion completely.
func applyButtonPress(c *ui.Context, e ui.Element, style pressStyle, disabled bool) {
	if disabled || style == pressTintOnly || c.Preferences().ReduceMotion {
		return
	}
	dip := pressScaleChip
	if style == pressSmall {
		dip = pressScaleSmall
	}
	var scale float32
	switch {
	case e.Pressed():
		scale = e.AnimateTo("btn-press", dip, pressInAnim)
	case e.Clicked():
		e.Jump("btn-press", dip)
		scale = e.AnimateTo("btn-press", 1, pressOutAnim)
	default:
		scale = e.AnimateTo("btn-press", 1, pressOutAnim)
	}
	if math.Abs(float64(scale-1)) > 0.0005 {
		e.Scale(scale, scale)
	}
}

// buttonColorAnim returns pressFillAnim (1-frame deepen) when pressed, or hoverColorAnim otherwise.
func buttonColorAnim(e ui.Element) ui.Animation {
	if e.Pressed() {
		return pressFillAnim
	}
	return hoverColorAnim
}

// --- Restrained ElementTransition helpers (ReduceMotion-aware) ---

func sheetBackdropTransition(c *ui.Context) ui.ElementTransition {
	return ui.ElementTransition{
		Duration:     170 * time.Millisecond,
		ExitDuration: 130 * time.Millisecond,
		Ease:         ui.EaseOut,
		Enter:        &ui.Motion{Opacity: 0},
		Exit:         &ui.Motion{Opacity: 0},
	}
}

func sheetPanelTransition(c *ui.Context) ui.ElementTransition {
	if c.Preferences().ReduceMotion {
		return ui.ElementTransition{
			Duration:     140 * time.Millisecond,
			ExitDuration: 110 * time.Millisecond,
			Ease:         ui.EaseOut,
			Enter:        &ui.Motion{Opacity: 0},
			Exit:         &ui.Motion{Opacity: 0},
		}
	}
	sp := sheetSpring
	return ui.ElementTransition{
		Animation:    &sp,
		ExitDuration: 130 * time.Millisecond,
		ExitEase:     ui.EaseOut,
		Enter:        &ui.Motion{Scale: 0.98, Y: 4, Opacity: 0},
		Exit:         &ui.Motion{Scale: 0.985, Y: 3, Opacity: 0},
	}
}

func selectionFooterTransition(c *ui.Context) ui.ElementTransition {
	if c.Preferences().ReduceMotion {
		return ui.ElementTransition{
			Duration:     120 * time.Millisecond,
			ExitDuration: 100 * time.Millisecond,
			Ease:         ui.EaseOut,
			Enter:        &ui.Motion{Opacity: 0},
			Exit:         &ui.Motion{Opacity: 0},
		}
	}
	return ui.ElementTransition{
		Duration:     160 * time.Millisecond,
		ExitDuration: 120 * time.Millisecond,
		Ease:         ui.EaseOut,
		Enter:        &ui.Motion{Y: 6, Opacity: 0},
		Exit:         &ui.Motion{Y: 6, Opacity: 0},
	}
}

func filterBarTransition(c *ui.Context) ui.ElementTransition {
	if c.Preferences().ReduceMotion {
		return ui.ElementTransition{
			Duration:     120 * time.Millisecond,
			ExitDuration: 100 * time.Millisecond,
			Ease:         ui.EaseOut,
			Enter:        &ui.Motion{Opacity: 0},
			Exit:         &ui.Motion{Opacity: 0},
		}
	}
	return ui.ElementTransition{
		Duration:     150 * time.Millisecond,
		ExitDuration: 110 * time.Millisecond,
		Ease:         ui.EaseOut,
		Enter:        &ui.Motion{Y: -4, Opacity: 0},
		Exit:         &ui.Motion{Y: -4, Opacity: 0},
	}
}

func inspectorEnterTransition(c *ui.Context) ui.ElementTransition {
	if c.Preferences().ReduceMotion {
		return ui.ElementTransition{
			Duration: 120 * time.Millisecond,
			Ease:     ui.EaseOut,
			Enter:    &ui.Motion{Opacity: 0},
		}
	}
	return ui.ElementTransition{
		Duration: 150 * time.Millisecond,
		Ease:     ui.EaseOut,
		Enter:    &ui.Motion{Y: 3, Opacity: 0},
	}
}

func confirmStripTransition(c *ui.Context) ui.ElementTransition {
	if c.Preferences().ReduceMotion {
		return ui.ElementTransition{
			Duration: 120 * time.Millisecond,
			Ease:     ui.EaseOut,
			Enter:    &ui.Motion{Opacity: 0},
		}
	}
	return ui.ElementTransition{
		Duration: 150 * time.Millisecond,
		Ease:     ui.EaseOut,
		Enter:    &ui.Motion{Y: -3, Opacity: 0},
	}
}

func attachedPopoverTransition(c *ui.Context) ui.ElementTransition {
	if c.Preferences().ReduceMotion {
		return ui.ElementTransition{
			Duration:     120 * time.Millisecond,
			ExitDuration: 90 * time.Millisecond,
			Ease:         ui.EaseOut,
			Enter:        &ui.Motion{Opacity: 0},
			Exit:         &ui.Motion{Opacity: 0},
		}
	}
	return ui.ElementTransition{
		Duration:     140 * time.Millisecond,
		ExitDuration: 100 * time.Millisecond,
		Ease:         ui.EaseOut,
		Enter:        &ui.Motion{Scale: 0.98, Y: -3, Opacity: 0, Flip: true},
		Exit:         &ui.Motion{Scale: 0.985, Y: -2, Opacity: 0, Flip: true},
	}
}

// applyModalSheetMotion applies calm backdrop dim and restrained sheet entrance/exit
// transitions to any DialogBase modal sheet.
func applyModalSheetMotion(c *ui.Context, backdrop, panel ui.Element) {
	backdrop.
		Background(ui.RGBA(0, 0, 0, 0.58)).
		Transition(sheetBackdropTransition(c))
	panel.Transition(sheetPanelTransition(c))
}

// --- Dowel-style Gliding Backdrop Tracker ---

type rowGlideLook struct {
	hover      ui.Color
	press      ui.Color
	active     ui.Color
	hasActive  bool
	radius     float32
	hoverAnim  ui.Animation
	activeAnim ui.Animation
}

func sidebarRowGlideLook() rowGlideLook {
	return rowGlideLook{
		hover:      colRowHover,
		press:      colRowActive,
		active:     colRowActive,
		hasActive:  true,
		radius:     radiusSm,
		hoverAnim:  glideSpring,
		activeAnim: pillSpring,
	}
}

func listRowGlideLook() rowGlideLook {
	return rowGlideLook{
		hover:      colRowHover,
		press:      colRowActive,
		active:     colRowActive,
		hasActive:  true,
		radius:     radiusSm,
		hoverAnim:  glideSpring,
		activeAnim: glideSpring,
	}
}

func popoverRowGlideLook() rowGlideLook {
	return rowGlideLook{
		hover:      colRowHover,
		press:      colRowActive,
		hasActive:  false,
		radius:     radiusSm,
		hoverAnim:  glideSpring,
		activeAnim: glideSpring,
	}
}

func paletteRowGlideLook() rowGlideLook {
	return rowGlideLook{
		hover:      colRowHover,
		press:      colRowActive,
		active:     colRowActive,
		hasActive:  true,
		radius:     radiusSm,
		hoverAnim:  glideSpring,
		activeAnim: glideSpring,
	}
}

type rowGlideList struct {
	hover      glideRect
	marks      map[any]*glideMark
	nextBox    int
	pressedAt  time.Time
	pressedRow uint64
}

type glideMark struct {
	glideRect
	box     string
	leaving bool
}

type markedRowEntry struct {
	key any
	el  ui.Element
}

type rowGlideSet struct {
	look       rowGlideLook
	placed     bool
	hovered    bool
	pressed    bool
	clickedRow uint64
	hot        ui.Element
	markedIDs  map[uint64]bool
	chosen     []markedRowEntry
}

// track registers an interactive row with the shared gliding hover/press backdrop.
func (r *rowGlideSet) track(e ui.Element) {
	if e.Hovered() {
		r.hovered = true
		r.hot = e
		r.pressed = e.Pressed()
	}
}

// mark registers a selected/active row with the shared gliding active backdrop.
// On frame 0 before the container has layout bounds, it applies a fallback solid
// background so single-frame renders (e.g. still screenshots) stay crisp.
func (r *rowGlideSet) mark(key any, e ui.Element) {
	if !r.look.hasActive {
		return
	}
	if r.markedIDs == nil {
		r.markedIDs = map[uint64]bool{}
	}
	r.markedIDs[e.ID()] = true
	r.chosen = append(r.chosen, markedRowEntry{key: key, el: e})
	if !r.placed {
		e.Background(r.look.active)
	}
}

// clicked reports e.Clicked() while recording a brief 1-frame press feedback target.
func (r *rowGlideSet) clicked(e ui.Element) bool {
	if !e.Clicked() {
		return false
	}
	r.clickedRow = e.ID()
	return true
}

// column builds rows inside col and renders shared gliding active & hover backdrops
// behind them at ZIndex(-1).
func (s *rowGlideList) column(c *ui.Context, col ui.Element, look rowGlideLook, build func(r *rowGlideSet)) {
	place := newGlidePlacer(c, col)
	r := &rowGlideSet{
		look:   look,
		placed: place.box.W > 0 || place.box.H > 0,
	}
	col.Children(func() {
		build(r)
		s.renderFills(c, r, place)
	})
}

func (s *rowGlideList) renderFills(c *ui.Context, r *rowGlideSet, place glidePlacer) {
	look := r.look
	s.renderMarkers(c, r.chosen, place, look)

	fill := look.hover
	colorAnim := hoverColorAnim
	now := c.Now()
	switch {
	case r.pressed:
		s.pressedAt, s.pressedRow = now, r.hot.ID()
	case r.clickedRow != 0:
		s.pressedAt, s.pressedRow = now, r.clickedRow
	}
	pressedActive := false
	if since := now.Sub(s.pressedAt); !s.pressedAt.IsZero() && since >= 0 && since < pressHoldDuration && r.hovered && r.hot.ID() == s.pressedRow {
		fill = look.press
		colorAnim = pressFillAnim
		pressedActive = true
		c.After(pressHoldDuration - since)
	}

	// Avoid double-painting hover over an already-active row unless actively pressed.
	showHover := r.hovered && (!r.markedIDs[r.hot.ID()] || pressedActive)
	if showHover {
		s.hover.fill(c, "row-hover", place.toward(true, r.hot), look.radius, fill, colorAnim, look.hoverAnim)
	} else {
		s.hover.fill(c, "row-hover", place.toward(false, ui.Element{}), look.radius, fill, hoverColorAnim, look.hoverAnim)
	}
}

func (s *rowGlideList) renderMarkers(c *ui.Context, chosen []markedRowEntry, place glidePlacer, look rowGlideLook) {
	if !look.hasActive {
		return
	}
	if s.marks == nil {
		s.marks = map[any]*glideMark{}
	}
	// Single-selection handoff: when switching from 1 selected item to another 1 selected item,
	// reuse the existing marker so the active backdrop glides smoothly to the newly selected row.
	if len(chosen) == 1 {
		if _, stays := s.marks[chosen[0].key]; !stays {
			var lone any
			standing := 0
			for k, m := range s.marks {
				if !m.leaving {
					lone, standing = k, standing+1
				}
			}
			if standing == 1 {
				s.marks[chosen[0].key] = s.marks[lone]
				delete(s.marks, lone)
			}
		}
	}

	kept := make(map[any]bool, len(chosen))
	for _, entry := range chosen {
		m, ok := s.marks[entry.key]
		if !ok {
			m = &glideMark{box: fmt.Sprintf("row-mark-%d", s.nextBox)}
			s.nextBox++
			s.marks[entry.key] = m
		}
		m.leaving = false
		kept[entry.key] = true
		m.fill(c, m.box, place.toward(true, entry.el), look.radius, look.active, hoverColorAnim, look.activeAnim)
	}

	type leavingMark struct {
		key any
		m   *glideMark
	}
	var leaving []leavingMark
	for k, m := range s.marks {
		if !kept[k] {
			leaving = append(leaving, leavingMark{k, m})
		}
	}
	slices.SortFunc(leaving, func(a, b leavingMark) int {
		if len(a.m.box) != len(b.m.box) {
			return len(a.m.box) - len(b.m.box)
		}
		switch {
		case a.m.box < b.m.box:
			return -1
		case a.m.box > b.m.box:
			return 1
		default:
			return 0
		}
	})
	for _, g := range leaving {
		g.m.leaving = true
		if shown, built := g.m.fill(c, g.m.box, place.toward(false, ui.Element{}), look.radius, look.active, hoverColorAnim, look.activeAnim); !built || shown < 0.01 {
			delete(s.marks, g.key)
		}
	}
}

type glidePlacer struct {
	c       *ui.Context
	box     ui.Rect
	painted *ui.Rect
}

func newGlidePlacer(c *ui.Context, container ui.Element) glidePlacer {
	p := glidePlacer{
		c:       c,
		box:     container.Bounds(),
		painted: &ui.Rect{},
	}
	container.Draw(func(_ *ui.Painter, box ui.Rect) {
		*p.painted = box
	})
	return p
}

type glideAimKind int

const (
	glideAimNone glideAimKind = iota
	glideAimRow
	glideAimUnplaced
	glideAimFresh
)

type glideAim struct {
	kind  glideAimKind
	at    ui.Rect
	rowID uint64
}

func (p glidePlacer) toward(on bool, e ui.Element) glideAim {
	if p.box.W == 0 && p.box.H == 0 {
		p.c.AnimationFrame()
		return glideAim{kind: glideAimFresh}
	}
	if !on {
		return glideAim{kind: glideAimNone}
	}
	b := e.Bounds()
	if b.W == 0 && b.H == 0 {
		p.c.AnimationFrame()
		return glideAim{kind: glideAimUnplaced}
	}
	at := ui.Rect{
		X: b.X - p.box.X,
		Y: b.Y - p.box.Y,
		W: b.W,
		H: b.H,
	}
	c, painted := p.c, p.painted
	e.Draw(func(_ *ui.Painter, now ui.Rect) {
		moved := ui.Rect{
			X: now.X - painted.X,
			Y: now.Y - painted.Y,
			W: now.W,
			H: now.H,
		}
		if rectApart(moved, at) {
			c.Invalidate()
		}
	})
	return glideAim{kind: glideAimRow, at: at, rowID: e.ID()}
}

// rectApart reports whether two rects differ by more than glideMoveEpsilon (0.5 DIP)
// on any edge, suppressing sub-pixel micro-jitter.
func rectApart(a, b ui.Rect) bool {
	far := func(x, y float32) bool {
		return x-y > glideMoveEpsilon || y-x > glideMoveEpsilon
	}
	return far(a.X, b.X) || far(a.Y, b.Y) || far(a.W, b.W) || far(a.H, b.H)
}

type glideRect struct {
	at    ui.Rect
	shown bool
	rowID uint64
}

var glideEdges = [4]string{"x", "y", "w", "h"}

func (s *glideRect) fill(c *ui.Context, key string, to glideAim, radius float32, color ui.Color, colorAnim, moveAnim ui.Animation) (float32, bool) {
	shownTarget := float32(1)
	switch to.kind {
	case glideAimFresh:
		s.shown = false
		return 0, false
	case glideAimUnplaced:
		if !s.shown {
			return 0, false
		}
	case glideAimNone:
		shownTarget = 0
	case glideAimRow:
	}

	f := ui.Box(c).Key(key).Absolute().IgnoreInput(true).AccessHidden(true)
	opacity := f.AnimateTo("shown", shownTarget, hoverFadeAnim)
	if to.kind == glideAimRow {
		firstAppear := opacity < 0.01 || !s.shown
		sameRowShifted := s.rowID != 0 && s.rowID == to.rowID && rectApart(to.at, s.at)
		if firstAppear || sameRowShifted || c.Preferences().ReduceMotion {
			for i, v := range [4]float32{to.at.X, to.at.Y, to.at.W, to.at.H} {
				f.Jump(glideEdges[i], v)
			}
			s.at = to.at
		} else if rectApart(to.at, s.at) {
			s.at = to.at
		}
		s.shown = true
		s.rowID = to.rowID
	}

	at := ui.Rect{
		X: f.AnimateTo("x", s.at.X, moveAnim),
		Y: f.AnimateTo("y", s.at.Y, moveAnim),
		W: f.AnimateTo("w", s.at.W, moveAnim),
		H: f.AnimateTo("h", s.at.H, moveAnim),
	}
	animatedColor := f.AnimateColor("color", color, colorAnim)
	f.Left(at.X).Top(at.Y).Width(at.W).Height(at.H).
		Radius(radius).
		ZIndex(-1).
		Opacity(opacity).
		Background(animatedColor)
	return opacity, true
}

// --- Calm Live Status Painters (p.Now() + p.AnimationFrameRate(30), ReduceMotion-gated) ---

// livePulseDot draws a quiet status dot with a calm breathing outer ring when active.
// Under ReduceMotion or when inactive, renders a crisp static dot with zero redraws.
func livePulseDot(c *ui.Context, color ui.Color, dotSize, boxSize float32, active bool) ui.Element {
	box := ui.Box(c).Size(boxSize, boxSize).Shrink(0).IgnoreInput(true).AccessHidden(true)
	box.Draw(func(p *ui.Painter, r ui.Rect) {
		cx := r.X + r.W/2
		cy := r.Y + r.H/2
		if active && !p.Preferences().ReduceMotion {
			const periodMs = 2400.0
			phase := float64(p.Now().UnixMilli()%int64(periodMs)) / periodMs
			wave := float32(0.5 - 0.5*math.Cos(phase*2*math.Pi))
			ringRadius := dotSize/2 + 1.0 + 1.4*wave
			ringAlpha := float32(0.24 * (1 - 0.72*wave))
			p.StrokePath((&ui.Path{}).Circle(cx, cy, ringRadius), 1.0, color.Alpha(ringAlpha))
			p.AnimationFrameRate(motionFrameRate)
		} else if active {
			p.StrokePath((&ui.Path{}).Circle(cx, cy, dotSize/2+1.4), 1.0, color.Alpha(0.18))
		}
		p.FillPath((&ui.Path{}).Circle(cx, cy, dotSize/2), color)
	})
	return box
}

// liveSpinner draws a minimal, calm monochrome open arc spinner driven by p.Now()
// at 30 fps. Renders a quiet static arc when Preferences.ReduceMotion is enabled.
func liveSpinner(c *ui.Context, size, strokeWidth float32, color ui.Color) ui.Element {
	box := ui.Box(c).Size(size, size).Shrink(0).IgnoreInput(true).AccessHidden(true)
	box.Draw(func(p *ui.Painter, r ui.Rect) {
		cx := r.X + r.W/2
		cy := r.Y + r.H/2
		rad := (size - strokeWidth) / 2
		if rad <= 0 {
			return
		}
		p.StrokePath((&ui.Path{}).Circle(cx, cy, rad), strokeWidth, color.Alpha(0.18))

		angle := float32(0)
		if !p.Preferences().ReduceMotion {
			const periodMs = 960
			angle = float32(p.Now().UnixMilli()%periodMs) * 360 / float32(periodMs)
			p.AnimationFrameRate(motionFrameRate)
		}
		arc := (&ui.Path{}).Circle(cx, cy, rad).Trim(0, 0.64).Cap(ui.RoundCap)
		p.Transform(ui.Rotation(angle), cx, cy, func() {
			p.StrokePath(arc, strokeWidth, color.Alpha(0.88))
		})
	})
	return box
}

// indeterminateGlideBar paints a smooth, continuous indeterminate progress segment
// inside a rounded track using p.Now() + p.AnimationFrameRate(30), replacing discrete
// animTick stepping. Under ReduceMotion, renders a calm static bar at the leading edge.
func indeterminateGlideBar(c *ui.Context, height float32, fillColor ui.Color) {
	track := ui.Box(c).
		FillWidth().
		Height(height).
		Radius(4).
		Clip().
		Background(colGroupLine)
	track.Draw(func(p *ui.Painter, r ui.Rect) {
		if r.W <= 0 || r.H <= 0 {
			return
		}
		segW := r.W * 0.26
		if segW < height*2 {
			segW = min(r.W, height*2)
		}
		lead := float32(0)
		if !p.Preferences().ReduceMotion {
			const periodMs = 1500.0
			phase := float64(p.Now().UnixMilli()%int64(periodMs)) / periodMs
			// Smooth cosine ping-pong 0 -> 1 -> 0
			t := float32(0.5 - 0.5*math.Cos(phase*2*math.Pi))
			lead = t * (r.W - segW)
			p.AnimationFrameRate(motionFrameRate)
		}
		segRect := ui.Rect{X: r.X + lead, Y: r.Y, W: segW, H: r.H}
		rad := min(float32(4), r.H/2)
		p.Fill(segRect, fillColor, rad)
	})
}

// triggerSpin bumps a keyed counter used by spin-on-click icons (e.g. Restart / Re-check).
func (a *App) triggerSpin(key string) {
	if a.spinRevisions == nil {
		a.spinRevisions = map[string]int{}
	}
	a.spinRevisions[key]++
}

func (a *App) spinDegrees(key string) float32 {
	return float32(a.spinRevisions[key]) * 360
}
