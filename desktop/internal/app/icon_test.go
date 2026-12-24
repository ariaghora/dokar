package app

import (
	"bytes"
	"image"
	"image/color"
	"image/png"
	"math"
	"testing"
)

func TestTrayIconPNGIsRetinaTemplateCarriage(t *testing.T) {
	raw := trayIconPNG()
	decoded, err := png.Decode(bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("png.Decode: %v", err)
	}
	im, ok := decoded.(*image.NRGBA)
	if !ok {
		t.Fatalf("expected *image.NRGBA, got %T", decoded)
	}

	// MyGo scales the status item image to 18pt tall and keeps its aspect
	// ratio, so 46x36px is 23x18pt at exactly 2 pixels per point.
	if im.Bounds() != image.Rect(0, 0, 46, 36) {
		t.Fatalf("expected 46x36 canvas, got %v", im.Bounds())
	}
	if !bytes.Equal(raw, trayIconPNG()) {
		t.Fatalf("trayIconPNG is not deterministic")
	}

	// Template invariant: black ink only, shape carried by alpha, with solid
	// cores and anti-aliased edges.
	var inked, solid, soft int
	for y := 0; y < 36; y++ {
		for x := 0; x < 46; x++ {
			c := im.NRGBAAt(x, y)
			if c.R != 0 || c.G != 0 || c.B != 0 {
				t.Fatalf("pixel (%d,%d) is not pure black ink: %v", x, y, c)
			}
			switch {
			case c.A == 255:
				solid++
				inked++
			case c.A > 0:
				soft++
				inked++
			}
			if c.A != 0 && (x < 2 || x >= 44 || y < 2 || y >= 34) {
				t.Fatalf("ink at (%d,%d) reaches the 1pt outer margin", x, y)
			}
		}
	}
	if solid < 300 || soft < 80 {
		t.Fatalf("expected solid masses with anti-aliased edges, got solid=%d soft=%d", solid, soft)
	}
	if ratio := float64(inked) / (46 * 36); ratio < 0.22 || ratio > 0.45 {
		t.Fatalf("expected a glyph with open negative space, ink covers %.0f%%", ratio*100)
	}

	// The glyph fills the 18pt height like a system status icon: 1pt of air
	// above the canopy and about 1pt below the wheel.
	minY, maxY := 36, -1
	for y := 0; y < 36; y++ {
		for x := 0; x < 46; x++ {
			if im.NRGBAAt(x, y).A >= 128 {
				minY = min(minY, y)
				maxY = max(maxY, y)
			}
		}
	}
	if minY != 2 || maxY < 32 {
		t.Fatalf("expected ink from row 2 to row 32 or 33, got %d..%d", minY, maxY)
	}

	// Carriage structure.
	for _, p := range []struct {
		name string
		x, y int
	}{
		{"canopy dome", 27, 4},
		{"front canopy post", 14, 10},
		{"rear canopy post", 39, 10},
		{"body rail over the wheel", 27, 14},
		{"front body panel", 15, 20},
		{"wheel rim", 27, 17},
		{"wheel hub", 27, 24},
		{"shaft", 5, 16},
	} {
		if a := im.NRGBAAt(p.x, p.y).A; a != 255 {
			t.Errorf("%s at (%d,%d): expected solid ink, alpha=%d", p.name, p.x, p.y, a)
		}
	}
	for _, p := range []struct {
		name string
		x, y int
	}{
		{"open cabin under the canopy", 27, 10},
		{"clear ring between body and wheel", 27, 15},
		{"gap between spokes", 31, 24},
		{"space behind the carriage", 43, 20},
	} {
		if a := im.NRGBAAt(p.x, p.y).A; a != 0 {
			t.Errorf("%s at (%d,%d): expected no ink, alpha=%d", p.name, p.x, p.y, a)
		}
	}

	// Canopy and posts are mirror-symmetric about the wheel axis (x = 27).
	for y := 0; y < 13; y++ {
		for x := 8; x < 27; x++ {
			if l, r := im.NRGBAAt(x, y).A, im.NRGBAAt(53-x, y).A; l != r {
				t.Fatalf("canopy asymmetric at row %d: alpha %d at x=%d, %d at x=%d", y, l, x, r, 53-x)
			}
		}
	}

	// Six separate spokes between hub and rim.
	spokes := 0
	prev := trayGlyphInk(27+4.5*math.Cos(-0.01), 25+4.5*math.Sin(-0.01))
	for i := 0; i < 720; i++ {
		a := float64(i) * math.Pi / 360
		cur := trayGlyphInk(27+4.5*math.Cos(a), 25+4.5*math.Sin(a))
		if cur && !prev {
			spokes++
		}
		prev = cur
	}
	if spokes != 6 {
		t.Fatalf("expected 6 separate wheel spokes, counted %d", spokes)
	}
}

func TestRenderAppIconPNGGeometryAndCraft(t *testing.T) {
	// Verify deterministic rendering across macOS iconset sizes.
	for _, size := range []int{32, 64, 128, 256, 1024} {
		raw := RenderAppIconPNG(size)
		if len(raw) == 0 {
			t.Fatalf("RenderAppIconPNG(%d) returned empty bytes", size)
		}
		decoded, err := png.Decode(bytes.NewReader(raw))
		if err != nil {
			t.Fatalf("png.Decode(%d): %v", size, err)
		}
		if decoded.Bounds().Dx() != size || decoded.Bounds().Dy() != size {
			t.Fatalf("expected %dx%d, got %v", size, size, decoded.Bounds())
		}
	}

	// Detailed visual invariant checks on the 1024x1024 master icon.
	raw := RenderAppIconPNG(1024)
	decoded, err := png.Decode(bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("png.Decode(1024): %v", err)
	}
	im, ok := decoded.(*image.NRGBA)
	if !ok {
		t.Fatalf("expected *image.NRGBA, got %T", decoded)
	}

	// 1. Standard Apple macOS HIG squircle grid: ~824x824 body centered on 1024x1024 with transparent corners.
	if im.NRGBAAt(16, 16).A != 0 || im.NRGBAAt(1008, 16).A != 0 || im.NRGBAAt(16, 1008).A != 0 || im.NRGBAAt(1008, 1008).A != 0 {
		t.Fatalf("outer corners must be transparent")
	}
	minX, minY, maxX, maxY := 1024, 1024, 0, 0
	for y := 0; y < 1024; y++ {
		for x := 0; x < 1024; x++ {
			if im.NRGBAAt(x, y).A >= 128 {
				minX = min(minX, x)
				maxX = max(maxX, x)
				minY = min(minY, y)
				maxY = max(maxY, y)
			}
		}
	}
	sqW := maxX - minX + 1
	sqH := maxY - minY + 1
	if sqW < 820 || sqW > 828 || sqH < 820 || sqH > 828 {
		t.Fatalf("expected Apple HIG ~824x824 squircle body, got %dx%d", sqW, sqH)
	}

	// Zero shadow clipping at the outer canvas border.
	for i := 0; i < 1024; i++ {
		if im.NRGBAAt(i, 0).A != 0 || im.NRGBAAt(i, 1023).A != 0 || im.NRGBAAt(0, i).A != 0 || im.NRGBAAt(1023, i).A != 0 {
			t.Fatalf("outer canvas edge clipped non-transparent pixel at index %d", i)
		}
	}

	// 2. Dark-neutral gradient: upper surface lighter than lower surface, outer top corners neutral.
	lum := func(c color.NRGBA) float64 {
		return 0.2126*float64(c.R) + 0.7152*float64(c.G) + 0.0722*float64(c.B)
	}
	topSurf := im.NRGBAAt(512, 170)
	botSurf := im.NRGBAAt(512, 845)
	if lum(topSurf) <= lum(botSurf)+12 {
		t.Fatalf("expected smooth top-to-bottom dark gradient; top=%v bot=%v", topSurf, botSurf)
	}
	corner := im.NRGBAAt(200, 200)
	if int(corner.R)-int(corner.G) > 8 {
		t.Fatalf("expected neutral dark outer squircle corner, got %v", corner)
	}

	// 3. Engraved recess contrast: horse torso interior must be clearly darker than adjacent surface.
	horseInside := im.NRGBAAt(390, 540)
	if lum(horseInside) >= lum(topSurf)-20 {
		t.Fatalf("expected engraved silhouette interior to be recessed darker than surface; inside=%v top=%v", horseInside, topSurf)
	}

	// 4. Subtle pink color bleed: warm rose tint present around lantern/silhouette & bottom rim,
	// while keeping the overall squircle dark-neutral (mean R-G restrained).
	lanternGlow := im.NRGBAAt(525, 445)
	if int(lanternGlow.R)-int(lanternGlow.G) < 20 {
		t.Fatalf("expected subtle pink color bleed near lantern focal point, got %v", lanternGlow)
	}
	botRim := im.NRGBAAt(512, 920)
	if int(botRim.R)-int(botRim.G) < 15 {
		t.Fatalf("expected subtle pink reflection on bottom inner rim, got %v", botRim)
	}

	var sumRG float64
	var cnt int
	for y := 120; y < 904; y += 2 {
		for x := 120; x < 904; x += 2 {
			c := im.NRGBAAt(x, y)
			if c.A < 250 {
				continue
			}
			sumRG += float64(c.R) - float64(c.G)
			cnt++
		}
	}
	meanRG := sumRG / float64(cnt)
	if meanRG < 3.0 || meanRG > 20.0 {
		t.Fatalf("expected restrained atmospheric pink bleed (mean R-G 3..20), got %.1f", meanRG)
	}
}
