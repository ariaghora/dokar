package app

import (
	"fmt"
	"math"

	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

const sparklineHeight float32 = 44

// viewContainerLiveResources renders the calm Live Resources card inside the
// Container Info tab for running containers, showing tabular-numeral CPU % and
// real physical memory footprint alongside smooth AnimateTo utilization bars
// and vector sparklines.
func (a *App) viewContainerLiveResources(c *ui.Context, rec dokar.ContainerRecord) {
	m, hasMetrics := a.metrics.ForContainer(rec.ID)
	hasSample := hasMetrics && m.HasSample

	vcpus := rec.EffectiveVCPUs()
	if vcpus == 0 {
		vcpus = 1
	}
	memLimitBytes := rec.EffectiveMemMiB() * 1024 * 1024
	if hasSample && m.MemLimit > 0 {
		memLimitBytes = m.MemLimit
	}

	// Build sparkline series & adaptive calm Y ceilings.
	var cpuSeries []float64
	var memSeries []float64
	if hasSample && len(m.History) > 0 {
		cpuSeries = make([]float64, len(m.History))
		memSeries = make([]float64, len(m.History))
		for i, pt := range m.History {
			cpuSeries[i] = pt.CPUPercent
			memSeries[i] = float64(pt.MemBytes) / (1024.0 * 1024.0)
		}
	}

	maxCPUPct := float64(vcpus) * 100.0
	cpuBarPct := 0.0
	if hasSample && maxCPUPct > 0 {
		cpuBarPct = clampFloat64((m.CPUPercent/maxCPUPct)*100.0, 0, 100)
	}
	cpuScaleMax := computeCPUSparklineCeiling(m.PeakCPUPct, maxCPUPct)

	memBarPct := 0.0
	if hasSample {
		memBarPct = clampFloat64(m.MemPercent, 0, 100)
	}
	memLimitMiB := float64(memLimitBytes) / (1024.0 * 1024.0)
	peakMemMiB := float64(m.PeakMemBytes) / (1024.0 * 1024.0)
	memScaleMax := computeMemSparklineCeiling(peakMemMiB, memLimitMiB)

	groupSection(c, "Live Resources", func() {
		ui.Row(c.Key("live-res-" + rec.ID)).FillWidth().Children(func() {
			// Left tile: CPU %
			ui.Column(c.Key("live-cpu-" + rec.ID)).
				Grow(1).
				Shrink(1).
				MinWidth(0).
				Padding(14, 16).
				Gap(8).
				Children(func() {
					ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Center).Gap(8).Children(func() {
						ui.Text(c, "CPU").FontSize(11.5).FontWeight(500).TextColor(colMuted).SingleLine()
						ui.Textf(c, "%d vCPU", vcpus).FontSize(11).FontWeight(400).TextColor(colDim).FontFeatures("tnum").SingleLine()
					})

					ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Baseline).Gap(8).Children(func() {
						if hasSample {
							ui.Text(c, dokar.FormatCPUPercent(m.CPUPercent)).
								FontSize(18).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine().Selectable()
						} else {
							ui.Text(c, "—").
								FontSize(18).FontWeight(600).TextColor(colDim).FontFeatures("tnum").SingleLine()
						}

						cpuMeta := "Sampling…"
						if hasSample {
							switch {
							case !m.HasCPUDelta:
								cpuMeta = "Baseline"
							case m.PeakCPUPct >= 0.1:
								cpuMeta = fmt.Sprintf("Peak %s", dokar.FormatCPUPercent(m.PeakCPUPct))
							default:
								cpuMeta = "Idle"
							}
						}
						ui.Text(c, cpuMeta).FontSize(11).FontWeight(400).TextColor(colDim).FontFeatures("tnum").SingleLine()
					})

					metricsUtilBar(c.Key("cpu-bar-"+rec.ID), cpuBarPct, colMetricCPU)
					sparklineChart(c.Key("spark-cpu-"+rec.ID), cpuSeries, cpuScaleMax, colMetricCPU)
				})

			// Right tile: Physical RAM (real ri_phys_footprint, reflects virtio-balloon reclamation)
			ui.Column(c.Key("live-mem-" + rec.ID)).
				Grow(1).
				Shrink(1).
				MinWidth(0).
				Padding(14, 16).
				Gap(8).
				BorderWidth(0, 0, 0, 1).
				BorderColor(colHairline).
				Children(func() {
					ui.Row(c).FillWidth().Justify(ui.SpaceBetween).AlignItems(ui.Center).Gap(8).Children(func() {
						ui.Text(c, "Physical RAM").FontSize(11.5).FontWeight(500).TextColor(colMuted).SingleLine()
						if hasSample && m.PeakMemBytes > m.MemBytes+2*1024*1024 {
							ui.Textf(c, "Peak %s", dokar.FormatMemBytes(m.PeakMemBytes)).
								FontSize(11).FontWeight(400).TextColor(colDim).FontFeatures("tnum").SingleLine()
						} else if hasSample {
							ui.Text(c, dokar.FormatPercent(m.MemPercent)).
								FontSize(11).FontWeight(500).TextColor(colSecondary).FontFeatures("tnum").SingleLine()
						}
					})

					ui.Row(c).FillWidth().AlignItems(ui.Baseline).Gap(6).Children(func() {
						if hasSample {
							ui.Text(c, dokar.FormatMemBytes(m.MemBytes)).
								FontSize(18).FontWeight(600).TextColor(colText).FontFeatures("tnum").SingleLine().Selectable()
							ui.Textf(c, "/ %s · %s", dokar.FormatMemBytes(memLimitBytes), dokar.FormatPercent(m.MemPercent)).
								Shrink(1).MinWidth(0).FontSize(11.5).FontWeight(400).TextColor(colMuted).FontFeatures("tnum").SingleLine()
						} else {
							ui.Text(c, "—").
								FontSize(18).FontWeight(600).TextColor(colDim).FontFeatures("tnum").SingleLine()
							ui.Textf(c, "/ %s", dokar.FormatMemBytes(memLimitBytes)).
								FontSize(11.5).FontWeight(400).TextColor(colDim).FontFeatures("tnum").SingleLine()
						}
					})

					metricsUtilBar(c.Key("mem-bar-"+rec.ID), memBarPct, colMetricMem)
					sparklineChart(c.Key("spark-mem-"+rec.ID), memSeries, memScaleMax, colMetricMem)
				})
		})
	})
}

// metricsUtilBar renders a quiet 4px utilization bar with smooth AnimateTo interpolation
// (jumping immediately with zero pending animation frames under ReduceMotion).
func metricsUtilBar(c *ui.Context, pct float64, fillColor ui.Color) {
	pct = clampFloat64(pct, 0, 100)
	track := ui.Row(c).
		FillWidth().
		Height(4).
		Radius(2).
		Clip().
		Background(colGroupLine)

	track.Children(func() {
		fill := ui.Box(c.Key("fill")).FillHeight().Radius(2)
		target := float32(pct)
		if c.Preferences().ReduceMotion {
			fill.Jump("pct", target)
		}
		w := fill.AnimateTo("pct", target, progressBarAnim)
		if w > 0.01 {
			fill.WidthPercent(w).Background(fillColor)
		} else {
			fill.Width(0)
		}
	})
}

// sparklineChart paints a calm, high-craft vector sparkline inside a sunken dark well
// with a subtle top-to-bottom area tint and a crisp 1.5px stroke. Never schedules
// continuous animation frames (honors ReduceMotion with zero idle redraws).
func sparklineChart(c *ui.Context, values []float64, scaleMax float64, strokeColor ui.Color) ui.Element {
	box := ui.Box(c).
		FillWidth().
		Height(sparklineHeight).
		Radius(6).
		Clip().
		Background(colTerminal).
		IgnoreInput(true).
		AccessHidden(true)

	pts := append([]float64(nil), values...)
	box.Draw(func(p *ui.Painter, r ui.Rect) {
		if r.W <= 4 || r.H <= 4 {
			return
		}
		const (
			padX       float32 = 4
			padTop     float32 = 6
			padBottom  float32 = 5
			strokeW    float32 = 1.5
			dotRadius  float32 = 2.0
			haloRadius float32 = 4.2
		)
		innerL := r.X + padX
		innerR := r.X + r.W - padX
		innerT := r.Y + padTop
		innerB := r.Y + r.H - padBottom
		innerW := innerR - innerL
		innerH := innerB - innerT
		if innerW <= 1 || innerH <= 1 {
			return
		}

		// Quiet baseline hairline (no noisy chart gridlines).
		p.Line(innerL, innerB, innerR, innerB, 1.0, colHairline.Alpha(0.55))

		if len(pts) == 0 {
			return
		}

		ceiling := scaleMax
		if ceiling <= 0 || math.IsNaN(ceiling) || math.IsInf(ceiling, 0) {
			ceiling = 1
		}

		yFor := func(v float64) float32 {
			if math.IsNaN(v) || math.IsInf(v, 0) || v < 0 {
				v = 0
			}
			norm := v / ceiling
			if norm > 1 {
				norm = 1
			}
			return innerB - float32(norm)*innerH
		}

		coords := make([][2]float32, len(pts))
		if len(pts) == 1 {
			y := yFor(pts[0])
			linePath := (&ui.Path{}).Cap(ui.RoundCap).Join(ui.RoundJoin)
			linePath.MoveTo(innerL, y)
			linePath.LineTo(innerR, y)

			areaPath := &ui.Path{}
			areaPath.MoveTo(innerL, y)
			areaPath.LineTo(innerR, y)
			areaPath.LineTo(innerR, innerB)
			areaPath.LineTo(innerL, innerB)
			areaPath.Close()

			p.FillPathGradient(areaPath, ui.LinearGradient{
				From:  strokeColor.Alpha(0.18),
				To:    strokeColor.Alpha(0.0),
				Angle: 180,
			})
			p.StrokePath(linePath, strokeW, strokeColor)
			p.FillPath((&ui.Path{}).Circle(innerR, y, haloRadius), strokeColor.Alpha(0.18))
			p.FillPath((&ui.Path{}).Circle(innerR, y, dotRadius), strokeColor)
			return
		}

		denom := float32(len(pts) - 1)
		for i, v := range pts {
			x := innerL + innerW*(float32(i)/denom)
			coords[i] = [2]float32{x, yFor(v)}
		}

		// Build smooth midpoint-quadratic path (convex-hull bounded: zero overshoot).
		linePath := (&ui.Path{}).Cap(ui.RoundCap).Join(ui.RoundJoin)
		areaPath := &ui.Path{}
		buildSparklinePaths(coords, innerB, linePath, areaPath)

		p.FillPathGradient(areaPath, ui.LinearGradient{
			From:  strokeColor.Alpha(0.22),
			To:    strokeColor.Alpha(0.0),
			Angle: 180,
		})
		p.StrokePath(linePath, strokeW, strokeColor)

		last := coords[len(coords)-1]
		p.FillPath((&ui.Path{}).Circle(last[0], last[1], haloRadius), strokeColor.Alpha(0.18))
		p.FillPath((&ui.Path{}).Circle(last[0], last[1], dotRadius), strokeColor)
	})
	return box
}

func buildSparklinePaths(coords [][2]float32, baselineY float32, linePath, areaPath *ui.Path) {
	n := len(coords)
	if n < 2 {
		return
	}
	first := coords[0]
	last := coords[n-1]

	linePath.MoveTo(first[0], first[1])
	areaPath.MoveTo(first[0], first[1])

	if n == 2 {
		linePath.LineTo(last[0], last[1])
		areaPath.LineTo(last[0], last[1])
	} else {
		for i := 1; i < n-1; i++ {
			cur := coords[i]
			next := coords[i+1]
			midX := (cur[0] + next[0]) * 0.5
			midY := (cur[1] + next[1]) * 0.5
			linePath.QuadTo(cur[0], cur[1], midX, midY)
			areaPath.QuadTo(cur[0], cur[1], midX, midY)
		}
		linePath.LineTo(last[0], last[1])
		areaPath.LineTo(last[0], last[1])
	}

	areaPath.LineTo(last[0], baselineY)
	areaPath.LineTo(first[0], baselineY)
	areaPath.Close()
}

func computeCPUSparklineCeiling(peakCPU, maxCPU float64) float64 {
	if maxCPU < 100.0 {
		maxCPU = 100.0
	}
	ceiling := math.Max(10.0, peakCPU*1.25)
	if ceiling > maxCPU {
		ceiling = maxCPU
	}
	return ceiling
}

func computeMemSparklineCeiling(peakMemMiB, limitMiB float64) float64 {
	floor := 32.0
	if limitMiB > 0 {
		floor = math.Max(floor, limitMiB*0.10)
	}
	ceiling := math.Max(floor, peakMemMiB*1.25)
	if limitMiB > 0 && peakMemMiB <= limitMiB && ceiling > limitMiB {
		ceiling = limitMiB
	}
	return ceiling
}

func clampFloat64(v, lo, hi float64) float64 {
	if math.IsNaN(v) || v < lo {
		return lo
	}
	if math.IsInf(v, 1) || v > hi {
		return hi
	}
	return v
}
