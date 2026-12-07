package main

import (
	"fmt"
	"os"
	imagegenerator "topBarExtention/imageGenerator"

	"github.com/gogpu/systray"
)

func test() {
	tray := systray.New()
	i := 1
	updateIcon := func() { i++; tray.SetIcon(imagegenerator.TextToPNGBytes(fmt.Sprint(i, "W"))) }

	// Build context menu
	menu := systray.NewMenu()
	menu.Add("Show Notification", func() {
		tray.ShowNotification("My App", "Hello from systray!")
	})
	menu.AddSeparator()
	menu.Add("Quit", func() {
		tray.Remove()
		os.Exit(0)
	})

	// Configure and show
	tray.SetIcon(imagegenerator.TextToPNGBytes(fmt.Sprint(i, "W"))).SetTooltip("My Application").
		SetMenu(menu)
	tray.OnClick(updateIcon)
	tray.Show()

	// Run the platform message loop (blocks until Quit)
	if err := tray.Run(); err != nil {
		fmt.Println("error:", err)
	}
}
