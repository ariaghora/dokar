package app

import (
	"bytes"
	_ "embed"
	"image"
	"image/color"
	"image/png"
	"math"
	"sync"
)

//go:embed dokar_silhouette_mask.png
var dokarSilhouetteMaskPNG []byte

var (
	dokarMaskOnce sync.Once
	dokarMaskImg  *image.Gray
)

func loadDokarSilhouetteMask() *image.Gray {
	dokarMaskOnce.Do(func() {
		decoded, err := png.Decode(bytes.NewReader(dokarSilhouetteMaskPNG))
		if err != nil {
			panic("app: corrupt embedded dokar_silhouette_mask.png: " + err.Error())
		}
		if g, ok := decoded.(*image.Gray); ok {
			dokarMaskImg = g
			return
		}
		b := decoded.Bounds()
		g := image.NewGray(image.Rect(0, 0, b.Dx(), b.Dy()))
		for y := 0; y < b.Dy(); y++ {
			for x := 0; x < b.Dx(); x++ {
				r, _, _, _ := decoded.At(b.Min.X+x, b.Min.Y+y).RGBA()
				g.SetGray(x, y, color.Gray{Y: uint8(r >> 8)})
			}
		}
		dokarMaskImg = g
	})
	return dokarMaskImg
}

// RenderAppIconPNG draws Dokar.app's native macOS application icon:
// a continuous-curvature dark-neutral warm-obsidian squircle (Apple HIG 824/1024 grid)
// with the carved (debossed/engraved) traditional dokar carriage silhouette and a
// restrained atmospheric raspberry-pink color bleed.
func RenderAppIconPNG(size int) []byte {
	if size < 16 {
		size = 16
	}
	img := renderAppIconImage(loadDokarSilhouetteMask(), size)
	var buf bytes.Buffer
	_ = png.Encode(&buf, img)
	return buf.Bytes()
}

func renderAppIconImage(srcMask *image.Gray, size int) *image.NRGBA {
	s := float64(size)
	img := image.NewNRGBA(image.Rect(0, 0, size, size))

	// Standard macOS Big Sur / Sequoia HIG icon grid: 824x824 squircle on 1024x1024 canvas.
	cx := s * 0.5
	cy := s * 0.5
	half := s * (824.0 / 1024.0) * 0.5

	// Place dokar silhouette at ~77% of squircle width with balanced optical vertical centering.
	mb := srcMask.Bounds()
	aspect := float64(mb.Dx()) / float64(mb.Dy())
	silW := (half * 2.0) * 0.77
	silH := silW / aspect
	silX0 := cx - silW*0.5
	silY0 := cy - silH*0.5 + s*0.008

	mask := rasterizeSilhouetteMask(srcMask, size, silX0, silY0, silW, silH)

	// Multi-scale blur fields:
	// 1. Tight full-resolution blurs for crisp engraved inner shadow and metallic catch-light bevel.
	innerBlur := separableGaussianBlur(mask, size, size, math.Max(0.75, s*0.0048))
	bevelBlur := separableGaussianBlur(mask, size, size, math.Max(0.50, s*0.0020))

	// 2. Wider pink color-bleed halos evaluated at quarter resolution on large icons for smooth falloff & speed.
	bleedScale := 1
	if size >= 256 {
		bleedScale = 4
	}
	lowMask, lw, lh := downsampleFloatBuf(mask, size, size, bleedScale)
	bleedNearLow := separableGaussianBlur(lowMask, lw, lh, math.Max(1.0, (s*0.020)/float64(bleedScale)))
	bleedWideLow := separableGaussianBlur(lowMask, lw, lh, math.Max(2.0, (s*0.072)/float64(bleedScale)))

	// Overhead light direction for subtle debossed/engraved depth.
	innerShiftY := math.Max(0.9, s*0.0048)
	innerShiftX := math.Max(0.3, s*0.0011)
	bevelShiftY := math.Max(0.8, s*0.0034)
	bevelShiftX := math.Max(0.3, s*0.0009)

	// Hanging carriage lantern focal point in silhouette coordinates.
	lanternX := silX0 + silW*0.536
	lanternY := silY0 + silH*0.302

	// Subtle macOS drop shadow below squircle.
	shadowOffY := s * 0.014
	shadowSpread := s * 0.032
	invBleedScale := 1.0 / float64(bleedScale)

	for y := 0; y < size; y++ {
		fy := float64(y) + 0.5
		ny := iconClamp01((fy - (cy - half)) / (2.0 * half))
		lyCoord := (fy * invBleedScale) - 0.5
		for x := 0; x < size; x++ {
			fx := float64(x) + 0.5
			nx := (fx - cx) / half
			lxCoord := (fx * invBleedScale) - 0.5

			d := macOSSquircleSDF(fx, fy, cx, cy, half)

			var shAlpha float64
			if d > -1.0 {
				dSh := macOSSquircleSDF(fx, fy-shadowOffY, cx, cy, half*0.992)
				if dSh > -2.0 && dSh < shadowSpread*2.6 {
					t := iconClamp01(dSh / (shadowSpread * 2.4))
					edgeFade := iconSmoothstep(0.0, s*0.04, math.Min(math.Min(fx, s-fx), math.Min(fy, s-fy)))
					shAlpha = 0.42 * math.Exp(-3.4*t*t) * edgeFade
				}
			}

			cov := iconClamp01(0.5 - d)
			if cov <= 0.0 && shAlpha <= 0.001 {
				continue
			}

			var outR, outG, outB, outA float64
			if cov > 0.0 {
				// 1. Sleek dark-neutral anodized obsidian gradient (#35353D -> #26262E -> #16161C).
				topSheen := math.Exp(-((nx*nx)*0.75 + (ny*ny)*2.2))
				centerLift := math.Exp(-((nx*nx)*1.2 + math.Pow(ny-0.52, 2)*3.0))
				vignette := iconClamp01(math.Hypot(nx*0.95, (ny-0.46)*1.05))
				baseV := iconLerp(44.0, 21.0, math.Pow(ny, 1.15)) + 9.0*topSheen + 5.5*centerLift - 5.5*vignette*vignette
				r := baseV
				g := baseV
				b := baseV + iconLerp(6.0, 4.5, ny)

				// 2. Subtle atmospheric raspberry-pink color bleed (#CE1B50 -> soft rose)
				// localized around the engraved silhouette contour and hanging lantern.
				bn := sampleFloatBuf(bleedNearLow, lw, lh, lxCoord, lyCoord)
				bw := sampleFloatBuf(bleedWideLow, lw, lh, lxCoord, lyCoord)

				ldx := (fx - lanternX) / (s * 0.16)
				ldy := (fy - lanternY) / (s * 0.16)
				lanternGlow := math.Exp(-(ldx*ldx + ldy*ldy))

				cdx := (fx - cx) / (s * 0.36)
				cdy := (fy - (cy + s*0.06)) / (s * 0.25)
				underBleed := math.Exp(-(cdx*cdx + cdy*cdy))

				vertGate := iconLerp(0.42, 1.0, iconSmoothstep(0.14, 0.56, ny))
				pinkBleed := (0.18*bn+0.10*bw+0.06*underBleed)*vertGate + 0.14*lanternGlow

				r += pinkBleed * 196.0
				g += pinkBleed * 24.0
				b += pinkBleed * 78.0

				// 3. Slight engraved (debossed) dokar silhouette.
				m := float64(mask[y*size+x])

				// Lower-edge specular catch-light along the bottom lip of every carved edge.
				mUp := sampleFloatBuf(bevelBlur, size, size, float64(x)-bevelShiftX, float64(y)-bevelShiftY)
				catchLight := iconClamp01(mUp-m) * (1.0 - m*0.88)

				// Soft ambient bounce immediately beneath lower carved lips.
				mUpWide := sampleFloatBuf(innerBlur, size, size, float64(x)-innerShiftX, float64(y)-innerShiftY*1.2)
				lowerBounce := iconClamp01(mUpWide-m) * (1.0 - m)

				// Subtle upper-lip micro-shadow right above carved contours.
				mDown := sampleFloatBuf(bevelBlur, size, size, float64(x)+bevelShiftX, float64(y)+bevelShiftY)
				upperLipShade := iconClamp01(mDown-m) * (1.0 - m)

				r -= upperLipShade * 16.0
				g -= upperLipShade * 16.0
				b -= upperLipShade * 18.0

				pinkMix := iconClamp01(pinkBleed * 2.5)
				catchR := iconLerp(226.0, 252.0, pinkMix)
				catchG := iconLerp(226.0, 152.0, pinkMix)
				catchB := iconLerp(236.0, 190.0, pinkMix)
				r = iconLerp(r, catchR, catchLight*0.68)
				g = iconLerp(g, catchG, catchLight*0.68)
				b = iconLerp(b, catchB, catchLight*0.68)

				r += lowerBounce * 30.0
				g += lowerBounce * 7.0
				b += lowerBounce * 16.0

				// Recessed carved interior with overhead inner lip shadow.
				if m > 0.001 {
					inTopEdge := iconClamp01(m - sampleFloatBuf(innerBlur, size, size, float64(x)-innerShiftX, float64(y)-innerShiftY))
					inBotEdge := iconClamp01(m - sampleFloatBuf(innerBlur, size, size, float64(x)+innerShiftX, float64(y)+innerShiftY))

					recR := 8.5 + 12.0*pinkBleed + 10.0*lanternGlow
					recG := 8.5 + 2.0*pinkBleed + 2.0*lanternGlow
					recB := 11.5 + 6.0*pinkBleed + 5.0*lanternGlow

					shadowDepth := iconClamp01(inTopEdge * 1.65)
					recR *= 1.0 - 0.70*shadowDepth
					recG *= 1.0 - 0.70*shadowDepth
					recB *= 1.0 - 0.70*shadowDepth

					recR += inBotEdge * 15.0
					recG += inBotEdge * 6.0
					recB += inBotEdge * 10.0

					r = iconLerp(r, recR, m)
					g = iconLerp(g, recG, m)
					b = iconLerp(b, recB, m)
				}

				// 4. Squircle specular top bezel, delicate bottom pink rim bounce, and crisp outer edge.
				rimWidth := math.Max(1.5, s*0.0038)
				if d > -rimWidth*3.2 && d <= 0.5 {
					rimBand := math.Exp(-math.Pow((d+rimWidth*0.85)/(rimWidth*0.75), 2))
					topSpec := iconSmoothstep(0.50, 0.0, ny)
					sideSpec := 0.13 * math.Max(0, 1.0-math.Abs(ny-0.5)*1.6)
					specAmt := rimBand * (0.24*topSpec + sideSpec)
					r = iconLerp(r, 248.0, specAmt)
					g = iconLerp(g, 248.0, specAmt)
					b = iconLerp(b, 254.0, specAmt)

					botPink := rimBand * iconSmoothstep(0.56, 0.98, ny) * math.Exp(-nx*nx*1.8) * 0.28
					r = iconLerp(r, 226.0, botPink)
					g = iconLerp(g, 50.0, botPink)
					b = iconLerp(b, 108.0, botPink)

					outerEdge := iconSmoothstep(-rimWidth*0.55, 0.0, d)
					r *= 1.0 - 0.36*outerEdge
					g *= 1.0 - 0.36*outerEdge
					b *= 1.0 - 0.36*outerEdge
				}

				outR, outG, outB, outA = r, g, b, cov
			}

			if shAlpha > 0.001 && outA < 1.0 {
				invA := 1.0 - outA
				combA := outA + shAlpha*invA
				if combA > 0.0001 {
					outR = (outR*outA + 8.0*shAlpha*invA) / combA
					outG = (outG*outA + 6.0*shAlpha*invA) / combA
					outB = (outB*outA + 10.0*shAlpha*invA) / combA
					outA = combA
				}
			}

			img.SetNRGBA(x, y, color.NRGBA{
				R: iconClamp255(outR),
				G: iconClamp255(outG),
				B: iconClamp255(outB),
				A: iconClamp255(outA * 255.0),
			})
		}
	}
	return img
}

// Menu bar template icon canvas. MyGo's darwin tray (internal/darwin/menu.go,
// tray.SetImage) sizes the NSImage to 18pt tall and keeps the PNG's aspect
// ratio (width*18/height), so a 36px-tall PNG maps 1:1 onto Retina pixels and
// exactly 2:1 onto a 1x display. 46x36px is a 23x18pt status item image.
const (
	trayIconWidthPx  = 46
	trayIconHeightPx = 36
)

// trayIconPNG draws the macOS menu bar template icon: the dokar carriage on
// its own, reduced to the four masses that survive at 18pt — the domed canopy
// with upturned eave finials, two canopy posts, the tub body arched over the
// wheel, and one large six-spoke wheel — plus the shaft pointing forward to
// where the horse would be. Ink is pure black with coverage in alpha only, so
// AppKit can tint it for light, dark and dimmed menu bars.
func trayIconPNG() []byte {
	var buf bytes.Buffer
	_ = png.Encode(&buf, renderTrayIconImage())
	return buf.Bytes()
}

func renderTrayIconImage() *image.NRGBA {
	const ss = 8 // 8x8 box supersampling per pixel
	img := image.NewNRGBA(image.Rect(0, 0, trayIconWidthPx, trayIconHeightPx))
	for y := 0; y < trayIconHeightPx; y++ {
		for x := 0; x < trayIconWidthPx; x++ {
			hits := 0
			for sy := 0; sy < ss; sy++ {
				py := float64(y) + (float64(sy)+0.5)/ss
				for sx := 0; sx < ss; sx++ {
					px := float64(x) + (float64(sx)+0.5)/ss
					if trayGlyphInk(px, py) {
						hits++
					}
				}
			}
			if hits > 0 {
				img.SetNRGBA(x, y, color.NRGBA{A: uint8((hits*255 + ss*ss/2) / (ss * ss))})
			}
		}
	}
	return img
}

// trayGlyphInk reports whether the point (x, y), in pixels of the 46x36
// canvas, is inside the carriage glyph. Edges that run along an axis sit on
// whole pixels, so they stay sharp at 2x.
func trayGlyphInk(x, y float64) bool {
	const (
		cx = 27.0 // vertical axis of canopy, body and wheel

		wheelY     = 25.0
		wheelR     = 8.5
		wheelRim   = 2.0
		wheelHub   = 2.0
		spokeHalf  = 1.0
		wheelClear = 10.0 // radius kept free of body ink around the wheel

		roofPeakY = 2.0
		roofBaseY = 7.0
		roofHalfW = 14.0
	)

	// Wheel, with a clear ring that separates it from the body.
	dx, dy := x-cx, y-wheelY
	if d := math.Hypot(dx, dy); d <= wheelClear {
		if d > wheelR {
			return false
		}
		if d >= wheelR-wheelRim || d <= wheelHub {
			return true
		}
		for k := 0; k < 3; k++ {
			a := math.Pi/2 + float64(k)*math.Pi/3
			if math.Abs(dy*math.Cos(a)-dx*math.Sin(a)) <= spokeHalf {
				return true
			}
		}
		return false
	}

	// Canopy: a shallow dome on an eave band, with a finial at each end.
	roofR := (roofHalfW*roofHalfW + (roofBaseY-roofPeakY)*(roofBaseY-roofPeakY)) / (2 * (roofBaseY - roofPeakY))
	if y <= roofBaseY && math.Hypot(x-cx, y-(roofPeakY+roofR)) <= roofR {
		return true
	}
	if trayInRoundRect(x, y, cx-14.5, 6, cx+14.5, 8, 1) {
		return true
	}
	ax := math.Abs(x - cx)
	if trayInCapsule(ax, y, 14, 6.8, 16, 4.4, 0.9) {
		return true
	}

	// Canopy posts.
	if ax >= 11 && ax <= 13 && y >= 8 && y <= 13 {
		return true
	}

	// Tub body; the wheel's clear ring has already carved its arch.
	if trayInRoundRect(x, y, cx-14, 13, cx+14, 23, 2.5) {
		return true
	}

	// Shaft, rising forward from the body.
	return trayInCapsule(x, y, cx-13, 19, 3.8, 16.5, 1.0)
}

func trayInRoundRect(x, y, x0, y0, x1, y1, r float64) bool {
	if x < x0 || x > x1 || y < y0 || y > y1 {
		return false
	}
	qx := math.Max(math.Max(x0+r-x, x-(x1-r)), 0)
	qy := math.Max(math.Max(y0+r-y, y-(y1-r)), 0)
	return qx*qx+qy*qy <= r*r
}

func trayInCapsule(x, y, ax, ay, bx, by, r float64) bool {
	vx, vy := bx-ax, by-ay
	t := iconClamp01(((x-ax)*vx + (y-ay)*vy) / (vx*vx + vy*vy))
	return math.Hypot(x-(ax+t*vx), y-(ay+t*vy)) <= r
}

// macOSSquircleSDF returns an approximate Euclidean signed distance (negative inside)
// to a continuous-curvature Apple-style squircle (superellipse exponent n=5.0).
func macOSSquircleSDF(px, py, cx, cy, half float64) float64 {
	const n = 5.0
	ax := math.Abs(px-cx) / half
	ay := math.Abs(py-cy) / half
	if ax == 0 && ay == 0 {
		return -half
	}
	xn := math.Pow(ax, n)
	yn := math.Pow(ay, n)
	s := xn + yn
	r := math.Pow(s, 1.0/n)
	f := r - 1.0
	gx := math.Pow(ax, n-1)
	gy := math.Pow(ay, n-1)
	grad := math.Hypot(gx, gy) * math.Pow(s, 1.0/n-1.0)
	if grad < 1e-6 {
		grad = 1.0
	}
	return (f / grad) * half
}

func rasterizeSilhouetteMask(src *image.Gray, size int, dstX0, dstY0, dstW, dstH float64) []float32 {
	out := make([]float32, size*size)
	sb := src.Bounds()
	sw := float64(sb.Dx())
	sh := float64(sb.Dy())
	scaleX := sw / dstW
	scaleY := sh / dstH

	samples := 2
	if scaleX > 2.0 {
		samples = int(math.Ceil(scaleX))
		if samples > 6 {
			samples = 6
		}
	}
	invN := float32(1.0 / float64(samples*samples))

	yStart := max(0, int(math.Floor(dstY0))-2)
	yEnd := min(size, int(math.Ceil(dstY0+dstH))+2)
	xStart := max(0, int(math.Floor(dstX0))-2)
	xEnd := min(size, int(math.Ceil(dstX0+dstW))+2)

	sampleBilinear := func(fx, fy float64) float32 {
		if fx < 0 || fy < 0 || fx >= sw-1 || fy >= sh-1 {
			return 0
		}
		x0 := int(fx)
		y0 := int(fy)
		tx := float32(fx - float64(x0))
		ty := float32(fy - float64(y0))
		v00 := float32(src.GrayAt(sb.Min.X+x0, sb.Min.Y+y0).Y) / 255.0
		v10 := float32(src.GrayAt(sb.Min.X+x0+1, sb.Min.Y+y0).Y) / 255.0
		v01 := float32(src.GrayAt(sb.Min.X+x0, sb.Min.Y+y0+1).Y) / 255.0
		v11 := float32(src.GrayAt(sb.Min.X+x0+1, sb.Min.Y+y0+1).Y) / 255.0
		return (v00*(1-tx)+v10*tx)*(1-ty) + (v01*(1-tx)+v11*tx)*ty
	}

	for y := yStart; y < yEnd; y++ {
		for x := xStart; x < xEnd; x++ {
			var acc float32
			for sy := 0; sy < samples; sy++ {
				py := float64(y) + (float64(sy)+0.5)/float64(samples)
				my := (py - dstY0) * scaleY
				for sx := 0; sx < samples; sx++ {
					px := float64(x) + (float64(sx)+0.5)/float64(samples)
					mx := (px - dstX0) * scaleX
					acc += sampleBilinear(mx, my)
				}
			}
			out[y*size+x] = acc * invN
		}
	}
	return out
}

func separableGaussianBlur(src []float32, w, h int, sigma float64) []float32 {
	if sigma <= 0.25 {
		out := make([]float32, len(src))
		copy(out, src)
		return out
	}
	radius := max(1, int(math.Ceil(sigma*2.6)))
	kernel := make([]float32, 2*radius+1)
	var sum float64
	inv2s2 := 1.0 / (2.0 * sigma * sigma)
	for i := -radius; i <= radius; i++ {
		v := math.Exp(-float64(i*i) * inv2s2)
		kernel[i+radius] = float32(v)
		sum += v
	}
	invSum := float32(1.0 / sum)
	for i := range kernel {
		kernel[i] *= invSum
	}

	tmp := make([]float32, w*h)
	for y := 0; y < h; y++ {
		row := y * w
		for x := 0; x < w; x++ {
			var acc float32
			for k := -radius; k <= radius; k++ {
				sx := min(w-1, max(0, x+k))
				acc += src[row+sx] * kernel[k+radius]
			}
			tmp[row+x] = acc
		}
	}

	out := make([]float32, w*h)
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			var acc float32
			for k := -radius; k <= radius; k++ {
				sy := min(h-1, max(0, y+k))
				acc += tmp[sy*w+x] * kernel[k+radius]
			}
			out[y*w+x] = acc
		}
	}
	return out
}

func downsampleFloatBuf(src []float32, w, h, factor int) ([]float32, int, int) {
	if factor <= 1 {
		return src, w, h
	}
	dw := (w + factor - 1) / factor
	dh := (h + factor - 1) / factor
	dst := make([]float32, dw*dh)
	for y := 0; y < dh; y++ {
		y0 := y * factor
		y1 := min(h, y0+factor)
		for x := 0; x < dw; x++ {
			x0 := x * factor
			x1 := min(w, x0+factor)
			var acc float32
			cnt := 0
			for sy := y0; sy < y1; sy++ {
				row := sy * w
				for sx := x0; sx < x1; sx++ {
					acc += src[row+sx]
					cnt++
				}
			}
			dst[y*dw+x] = acc / float32(cnt)
		}
	}
	return dst, dw, dh
}

func sampleFloatBuf(buf []float32, w, h int, fx, fy float64) float64 {
	if fx < 0 {
		fx = 0
	} else if fx > float64(w-1) {
		fx = float64(w - 1)
	}
	if fy < 0 {
		fy = 0
	} else if fy > float64(h-1) {
		fy = float64(h - 1)
	}
	x0 := int(fx)
	y0 := int(fy)
	x1 := min(w-1, x0+1)
	y1 := min(h-1, y0+1)
	tx := fx - float64(x0)
	ty := fy - float64(y0)
	v00 := float64(buf[y0*w+x0])
	v10 := float64(buf[y0*w+x1])
	v01 := float64(buf[y1*w+x0])
	v11 := float64(buf[y1*w+x1])
	return (v00*(1-tx)+v10*tx)*(1-ty) + (v01*(1-tx)+v11*tx)*ty
}

func iconClamp01(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

func iconClamp255(v float64) uint8 {
	if v <= 0 {
		return 0
	}
	if v >= 255 {
		return 255
	}
	return uint8(math.Round(v))
}

func iconSmoothstep(e0, e1, x float64) float64 {
	if e1 == e0 {
		if x < e0 {
			return 0
		}
		return 1
	}
	t := iconClamp01((x - e0) / (e1 - e0))
	return t * t * (3 - 2*t)
}

func iconLerp(a, b, t float64) float64 {
	return a + (b-a)*t
}
