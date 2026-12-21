package api

import (
	"bytes"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	_ "image/gif" // decoders a vendor may answer in
	"image/jpeg"
	_ "image/png"
	"math"
)

// Every driver's image is re-encoded before it is kept: decoded, scaled down
// to what the scene pack's canvas can use, and written as one JPEG. A vendor's
// 2048² PNG is ~6 MB — over the database's limit on a hub with no bucket, so
// the same driver once kept a piece and once refused it. The bucket
// (fleet.task_runner.bucket) is the task runner's and stays its own; the
// image is made to fit instead.
//
// The long edge is at most min(2048, 2 × the canvas's long edge): the page
// draws it onto the canvas, so more pixels than twice the canvas buy nothing.
// Nothing is ever scaled up. Transparency is laid on white (JPEG has none).
// The original download is this JPEG.
const (
	materialImageLongMax    = 2048
	materialImageQuality    = 88
	materialImageQualityMin = 60
	// materialImageKeepMax is what an encode must stay under — well inside
	// the database's materialsPGBytesMax; a noisy image steps the quality down.
	materialImageKeepMax = 3 << 20
)

// materialImageBounds is the largest w×h an image of iw×ih may keep for a
// cw×ch canvas: the same shape, long edge within the cap.
func materialImageBounds(iw, ih, cw, ch int) (int, int) {
	limit := materialImageLongMax
	if c := 2 * max(cw, ch); c > 0 && c < limit {
		limit = c
	}
	long := max(iw, ih)
	if long <= limit {
		return iw, ih
	}
	k := float64(limit) / float64(long)
	return max(1, int(math.Round(float64(iw)*k))), max(1, int(math.Round(float64(ih)*k)))
}

// materialNormalize turns a driver's answer into the JPEG the hub keeps.
func materialNormalize(img materialImage, cw, ch int) (materialImage, error) {
	src, format, err := image.Decode(bytes.NewReader(img.Data))
	if err != nil {
		return materialImage{}, fmt.Errorf("upstream image (%s) could not be decoded", img.Mime)
	}
	b := src.Bounds()
	flat := image.NewRGBA(image.Rect(0, 0, b.Dx(), b.Dy()))
	draw.Draw(flat, flat.Bounds(), image.NewUniform(color.White), image.Point{}, draw.Src)
	draw.Draw(flat, flat.Bounds(), src, b.Min, draw.Over)
	w, h := materialImageBounds(b.Dx(), b.Dy(), cw, ch)
	out := flat
	if w != b.Dx() || h != b.Dy() {
		out = boxScale(flat, w, h)
	}
	var buf bytes.Buffer
	for q := materialImageQuality; ; q -= 8 {
		buf.Reset()
		if err := jpeg.Encode(&buf, out, &jpeg.Options{Quality: q}); err != nil {
			return materialImage{}, fmt.Errorf("image re-encode (%s): %v", format, err)
		}
		if buf.Len() <= materialImageKeepMax || q-8 < materialImageQualityMin {
			break
		}
	}
	img.Data, img.Mime = append([]byte(nil), buf.Bytes()...), "image/jpeg"
	return img, nil
}

// boxScale shrinks src to w×h by area averaging (each output pixel the
// coverage-weighted mean of the source pixels under it), one axis at a time.
// Only ever called to shrink.
func boxScale(src *image.RGBA, w, h int) *image.RGBA {
	sw, sh := src.Bounds().Dx(), src.Bounds().Dy()
	// horizontal: sw×sh → w×sh, as float channels
	mid := make([]float64, w*sh*3)
	kx := float64(sw) / float64(w)
	for x := 0; x < w; x++ {
		x0, x1 := float64(x)*kx, float64(x+1)*kx
		for sx := int(x0); sx < sw && float64(sx) < x1; sx++ {
			cov := math.Min(x1, float64(sx+1)) - math.Max(x0, float64(sx))
			if cov <= 0 {
				continue
			}
			for y := 0; y < sh; y++ {
				p := src.Pix[y*src.Stride+sx*4:]
				m := mid[(y*w+x)*3:]
				m[0] += float64(p[0]) * cov
				m[1] += float64(p[1]) * cov
				m[2] += float64(p[2]) * cov
			}
		}
	}
	// vertical: w×sh → w×h
	dst := image.NewRGBA(image.Rect(0, 0, w, h))
	ky := float64(sh) / float64(h)
	norm := kx * ky
	acc := make([]float64, w*3)
	for y := 0; y < h; y++ {
		for i := range acc {
			acc[i] = 0
		}
		y0, y1 := float64(y)*ky, float64(y+1)*ky
		for sy := int(y0); sy < sh && float64(sy) < y1; sy++ {
			cov := math.Min(y1, float64(sy+1)) - math.Max(y0, float64(sy))
			if cov <= 0 {
				continue
			}
			row := mid[sy*w*3 : (sy+1)*w*3]
			for i, v := range row {
				acc[i] += v * cov
			}
		}
		for x := 0; x < w; x++ {
			d := dst.Pix[y*dst.Stride+x*4:]
			for c := 0; c < 3; c++ {
				d[c] = uint8(math.Min(255, math.Round(acc[x*3+c]/norm)))
			}
			d[3] = 255
		}
	}
	return dst
}
