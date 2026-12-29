package app

import (
	"log"
	"runtime"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"

	"github.com/dokar/desktop/internal/dokar"
)

// Run starts the native macOS Dokar desktop application, menu bar companion,
// and live $DOKAR_HOME observer.
func (a *App) Run() error {
	mygo.App.SetName("Dokar")
	mygo.App.OnBeforeQuit(func(*mygo.QuitEvent) {
		a.quitting = true
		a.Stop()
	})
	mygo.App.OnWillQuit(func(*mygo.QuitEvent) {
		if a.tray != nil {
			a.tray.Destroy()
		}
	})
	mygo.App.OnActivate(func(hasVisible bool) {
		if !hasVisible && a.mainWin != nil {
			a.showMainWindow()
		}
	})

	mygo.App.WhenReady(func() {
		mygo.App.SetMenu(a.buildAppMenu())

		a.mainWin = mygo.NewWindow(mygo.WindowOptions{
			Title:                "Dokar",
			Width:                1280,
			Height:               800,
			MinWidth:             960,
			MinHeight:            580,
			StateKey:             "dokar-main",
			TitleBarStyle:        mygo.TitleBarHiddenInset,
			TrafficLightPosition: &mygo.Point{X: 24, Y: 26},
			BackgroundColor:      "#121215",
			Content:              ui.View(a.ViewMain),
		})
		a.mainWin.OnShow(func() {
			a.setMainVisible(true)
			a.TriggerRefresh()
		})
		a.mainWin.OnHide(func() {
			a.setMainVisible(false)
		})
		a.mainWin.OnMinimize(func() {
			a.setMainVisible(false)
		})
		a.mainWin.OnRestore(func() {
			a.setMainVisible(true)
			a.TriggerRefresh()
		})
		a.mainWin.OnClose(func(e *mygo.CloseEvent) {
			if !a.quitting && runtime.GOOS == "darwin" {
				e.PreventDefault()
				a.mainWin.Hide()
				a.setMainVisible(false)
			}
		})

		a.setupTray()
		a.StartPoller()
	})

	return mygo.App.Run()
}

func (a *App) setupTray() {
	var err error
	a.tray, err = mygo.NewTray(mygo.TrayOptions{
		Icon:           trayIconPNG(),
		IconIsTemplate: true,
		ToolTip:        "Dokar",
	})
	if err != nil {
		log.Printf("dokar: tray unavailable: %v", err)
		return
	}

	a.popoverWin = mygo.NewWindow(mygo.WindowOptions{
		Title:             "Dokar Menu",
		Width:             344,
		Height:            260,
		Hidden:            true,
		Frameless:         true,
		DisableResize:     true,
		DisableMinimize:   true,
		DisableMaximize:   true,
		DisableFullScreen: true,
		AlwaysOnTop:       true,
		SkipTaskbar:       true,
		BackgroundColor:   "#1D1D21",
		Content:           ui.View(a.ViewPopover),
	})
	a.popoverWin.OnShow(func() {
		a.setPopoverVisible(true)
	})
	a.popoverWin.OnHide(func() {
		a.setPopoverVisible(false)
	})
	a.popoverWin.OnBlur(func() {
		a.popoverWin.Hide()
		a.setPopoverVisible(false)
	})
	a.popoverWin.OnClose(func(e *mygo.CloseEvent) {
		if !a.quitting {
			e.PreventDefault()
			a.popoverWin.Hide()
			a.setPopoverVisible(false)
		}
	})

	a.tray.OnClick(a.togglePopover)
}

func (a *App) togglePopover() {
	if a.popoverWin == nil {
		return
	}
	if a.popoverWin.IsVisible() {
		a.popoverWin.Hide()
		a.setPopoverVisible(false)
		return
	}
	// Fast-refresh container list (~50us) so popover height is exact immediately
	// even after sitting completely idle/paused in the menu bar.
	if containers, err := dokar.ListContainers(a.dataDir); err == nil {
		a.containers = containers
	}
	// Size height neatly to running containers count.
	n := len(a.runningContainers())
	listH := 44
	if n > 0 {
		listH = min(n*48-4, 240)
	}
	popH := listH + 168
	a.popoverWin.SetSize(344, popH)

	anchor := a.tray.Bounds()
	if anchor.Width == 0 || anchor.Height == 0 {
		a.popoverWin.Center()
	} else {
		area := mygo.Screen.DisplayNearestPoint(mygo.Point{
			X: anchor.X + anchor.Width/2,
			Y: anchor.Y + anchor.Height/2,
		}).WorkArea
		b := a.popoverWin.Bounds()
		x := anchor.X + (anchor.Width-b.Width)/2
		y := anchor.Y + anchor.Height + 6
		x = max(area.X, min(x, area.X+max(0, area.Width-b.Width)))
		y = max(area.Y, min(y, area.Y+max(0, area.Height-b.Height)))
		a.popoverWin.SetPosition(x, y)
	}
	a.setPopoverVisible(true)
	a.TriggerRefresh()
	a.popoverWin.Show()
}
