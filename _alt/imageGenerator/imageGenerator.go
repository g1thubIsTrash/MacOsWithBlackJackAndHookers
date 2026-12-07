package imagegenerator

import (
	"bytes"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	"image/png"

	"golang.org/x/image/font"
	"golang.org/x/image/font/basicfont"
	"golang.org/x/image/math/fixed"
)

func TextToPNGBytes(text string) []byte {
	const width = 22
	const height = 22

	img := image.NewRGBA(image.Rect(0, 0, width, height))

	// transparent background
	draw.Draw(img, img.Bounds(), image.Transparent, image.Point{}, draw.Src)

	d := &font.Drawer{
		Dst:  img,
		Src:  image.NewUniform(color.White),
		Face: basicfont.Face7x13,
	}

	// roughly center text
	textWidth := d.MeasureString(text).Round()
	x := (width - textWidth) / 2
	y := (height / 2) + 6

	d.Dot = fixed.P(x, y)
	d.DrawString(text)

	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		fmt.Println("error", err)
		return nil
	}
	return buf.Bytes()
}
