package karte

import (
	"bytes"
	"context"
	"crypto/sha1"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"io/fs"
	"math"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// Dienst: HTTP-Endpunkte für Kartenbilder mit Plattencache (D-59).
//
//	GET  /v1/karte/{z}/{x}/{y}.png?s=1|2   Rasterkachel 256·s px
//	GET  /v1/karte/bild?w=&h=&bbox=lat1,lon1,lat2,lon2[&linie=polyline6][&punkte=lat,lon;…][&f=jpg]
//	GET  /v1/karte/regionen                 Regionen mit Status
//	POST /v1/karte/regionen/{id}            Region laden (202)
type Dienst struct {
	Bestand    *Bestand
	Cache      string // Ordner für fertige Bilder, "" = ohne
	CacheBytes int64  // Größengrenze des Caches
	Parallel   int    // gleichzeitige Zeichnungen (RAM), Standard 2

	start  sync.Once
	sem    chan struct{}
	belegt atomic.Int64
	putzt  atomic.Bool
}

func (d *Dienst) init() {
	d.start.Do(func() {
		p := d.Parallel
		if p <= 0 {
			p = 2
		}
		d.sem = make(chan struct{}, p)
		if d.Cache != "" {
			os.MkdirAll(d.Cache, 0o755)
			go d.putzen() // Größe bestimmen, ggf. kürzen
		}
	})
}

// Starte: Bestand im Hintergrund pflegen.
func (d *Dienst) Starte(ctx context.Context) {
	d.init()
	d.Bestand.Starte(ctx)
}

func fehler(w http.ResponseWriter, code int, text string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	json.NewEncoder(w).Encode(map[string]string{"error": text})
}

func (d *Dienst) Regionen(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-cache")
	json.NewEncoder(w).Encode(map[string]any{"regionen": d.Bestand.Status()})
}

func (d *Dienst) RegionLaden(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if !d.Bestand.Anfordern(id) {
		fehler(w, http.StatusNotFound, "region_unbekannt")
		return
	}
	for _, s := range d.Bestand.Status() {
		if s.ID == id {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusAccepted)
			json.NewEncoder(w).Encode(s)
			return
		}
	}
}

func (d *Dienst) Kachel(w http.ResponseWriter, r *http.Request) {
	z, e1 := strconv.Atoi(r.PathValue("z"))
	x, e2 := strconv.Atoi(r.PathValue("x"))
	yS, ok := strings.CutSuffix(r.PathValue("y"), ".png")
	y, e3 := strconv.Atoi(yS)
	if e1 != nil || e2 != nil || e3 != nil || !ok || z < 0 || z > 20 || x < 0 || y < 0 || x >= 1<<z || y >= 1<<z {
		fehler(w, http.StatusBadRequest, "kachel_ungueltig")
		return
	}
	s := 1
	if v := r.URL.Query().Get("s"); v != "" {
		if s, _ = strconv.Atoi(v); s < 1 || s > 2 {
			fehler(w, http.StatusBadRequest, "s_ungueltig")
			return
		}
	}
	a := Ansicht{Z: float64(z), X0: float64(x) * 256, Y0: float64(y) * 256, W: 256 * s, H: 256 * s, S: float64(s)}
	schluessel := fmt.Sprintf("k|%d|%d|%d|%d|%s", z, x, y, s, d.Bestand.Stand(kachelBox(z, x, y)))
	d.liefere(w, r, schluessel, "png", 7*24*time.Hour, func() (image.Image, error) {
		return d.Bestand.Zeichne(a, true, nil, false)
	})
}

// Bild: Ausschnitt mit optionaler Route und Markern (Nokia, Vorschauen).
func (d *Dienst) Bild(w http.ResponseWriter, r *http.Request) {
	q := abfrage(r.URL.RawQuery)
	bw, e1 := strconv.Atoi(q.Get("w"))
	bh, e2 := strconv.Atoi(q.Get("h"))
	if e1 != nil || e2 != nil || bw < 16 || bh < 16 || bw > 1024 || bh > 1024 {
		fehler(w, http.StatusBadRequest, "groesse_ungueltig") // w, h: 16…1024
		return
	}
	format := "png"
	if f := q.Get("f"); f == "jpg" || f == "jpeg" {
		format = "jpg"
	} else if f != "" && f != "png" {
		fehler(w, http.StatusBadRequest, "format_ungueltig")
		return
	}
	var linie, punkte [][2]float64
	if v := q.Get("linie"); v != "" {
		var err error
		if linie, err = Polyline6(v); err != nil || len(linie) > 20000 {
			fehler(w, http.StatusBadRequest, "linie_ungueltig")
			return
		}
	}
	if v := q.Get("punkte"); v != "" {
		for _, p := range strings.Split(v, ";") {
			ll, err := zahlen(p, 2)
			if err != nil || len(punkte) >= 50 {
				fehler(w, http.StatusBadRequest, "punkte_ungueltig")
				return
			}
			punkte = append(punkte, [2]float64{ll[0], ll[1]})
		}
	}
	var box [4]float64 // lat1, lon1, lat2, lon2
	if v := q.Get("bbox"); v != "" {
		b, err := zahlen(v, 4)
		if err != nil {
			fehler(w, http.StatusBadRequest, "bbox_ungueltig")
			return
		}
		box = [4]float64{b[0], b[1], b[2], b[3]}
	} else if len(linie)+len(punkte) > 0 { // ohne bbox: Route und Punkte umschließen
		box = [4]float64{90, 180, -90, -180}
		for _, p := range append(append([][2]float64{}, linie...), punkte...) {
			box[0], box[1] = math.Min(box[0], p[0]), math.Min(box[1], p[1])
			box[2], box[3] = math.Max(box[2], p[0]), math.Max(box[3], p[1])
		}
	} else {
		fehler(w, http.StatusBadRequest, "bbox_fehlt")
		return
	}
	a, ok := ansichtFuer(box, bw, bh, len(linie)+len(punkte) > 0)
	if !ok {
		fehler(w, http.StatusBadRequest, "bbox_ungueltig")
		return
	}
	geo := [4]float64{math.Min(box[1], box[3]), math.Min(box[0], box[2]), math.Max(box[1], box[3]), math.Max(box[0], box[2])}
	schluessel := fmt.Sprintf("b|%d|%d|%s|%s|%s|%s|%s", bw, bh, format, q.Get("bbox"), q.Get("linie"), q.Get("punkte"), d.Bestand.Stand(geo))
	d.liefere(w, r, schluessel, format, 24*time.Hour, func() (image.Image, error) {
		return d.Bestand.Zeichne(a, false, func(l *leinwand) { zeichneRoute(l, linie, punkte) }, true)
	})
}

// abfrage zerlegt die Query nur an „&“: „;“ in punkte= ist erlaubt (url.ParseQuery verwirft solche Paare).
func abfrage(roh string) url.Values {
	v := url.Values{}
	for _, t := range strings.Split(roh, "&") {
		k, w, _ := strings.Cut(t, "=")
		k, e1 := url.QueryUnescape(k)
		w, e2 := url.QueryUnescape(w)
		if e1 == nil && e2 == nil && k != "" {
			v.Add(k, w)
		}
	}
	return v
}

func zahlen(s string, n int) ([]float64, error) {
	t := strings.Split(s, ",")
	if len(t) != n {
		return nil, errors.New("Anzahl")
	}
	out := make([]float64, n)
	for i, v := range t {
		f, err := strconv.ParseFloat(strings.TrimSpace(v), 64)
		if err != nil || math.IsNaN(f) || math.IsInf(f, 0) {
			return nil, errors.New("Zahl")
		}
		out[i] = f
	}
	for i := 0; i < n; i += 2 {
		if math.Abs(out[i]) > 85 || math.Abs(out[i+1]) > 180 {
			return nil, errors.New("Bereich")
		}
	}
	return out, nil
}

// weltPixel bei Zoom 0 (256er-Kachel).
func weltPixel(lat, lon float64) (float64, float64) {
	s := math.Log(math.Tan(math.Pi/4 + lat*math.Pi/360))
	return (lon + 180) / 360 * 256, (1 - s/math.Pi) / 2 * 256
}

// ansichtFuer: größter Zoom, bei dem box (lat1,lon1,lat2,lon2) ganz ins Bild passt (mit Rand bei Routen).
func ansichtFuer(box [4]float64, w, h int, rand bool) (Ansicht, bool) {
	x1, y1 := weltPixel(box[0], box[1])
	x2, y2 := weltPixel(box[2], box[3])
	dx, dy := math.Abs(x2-x1), math.Abs(y2-y1)
	fuell := 1.0
	if rand {
		fuell = 0.85
	}
	z := 18.0
	if dx > 0 || dy > 0 {
		z = math.Min(math.Log2(float64(w)*fuell/math.Max(dx, 1e-9)), math.Log2(float64(h)*fuell/math.Max(dy, 1e-9)))
	}
	z = math.Max(1, math.Min(18, z))
	m := math.Exp2(z)
	cx, cy := (x1+x2)/2*m, (y1+y2)/2*m
	return Ansicht{Z: z, X0: cx - float64(w)/2, Y0: cy - float64(h)/2, W: w, H: h, S: 1}, true
}

// Polyline6 dekodiert eine Google-Polyline mit 6 Nachkommastellen (wie Valhalla) zu [Breite, Länge].
func Polyline6(s string) ([][2]float64, error) {
	var out [][2]float64
	var lat, lon int64
	i := 0
	next := func() (int64, error) {
		var res int64
		var shift uint
		for {
			if i >= len(s) {
				return 0, errors.New("Polyline zu kurz")
			}
			c := int64(s[i]) - 63
			i++
			if c < 0 || c > 63 || shift > 60 {
				return 0, errors.New("Polyline ungültig")
			}
			res |= (c & 0x1f) << shift
			shift += 5
			if c < 0x20 {
				break
			}
		}
		if res&1 != 0 {
			return ^(res >> 1), nil
		}
		return res >> 1, nil
	}
	for i < len(s) {
		a, err := next()
		if err != nil {
			return nil, err
		}
		b, err := next()
		if err != nil {
			return nil, err
		}
		lat, lon = lat+a, lon+b
		p := [2]float64{float64(lat) / 1e6, float64(lon) / 1e6}
		if math.Abs(p[0]) > 90 || math.Abs(p[1]) > 180 {
			return nil, errors.New("Polyline außerhalb")
		}
		out = append(out, p)
	}
	return out, nil
}

func zeichneRoute(l *leinwand, linie, punkte [][2]float64) {
	bild := func(p [2]float64) (float32, float32) {
		x, y := weltPixel(p[0], p[1])
		m := math.Exp2(l.a.Z)
		return float32((x*m - l.a.X0) * l.a.S), float32((y*m - l.a.Y0) * l.a.S)
	}
	if len(linie) >= 2 {
		p := make([]float32, 0, 2*len(linie))
		for _, q := range linie {
			x, y := bild(q)
			p = append(p, x, y)
		}
		b := math.Max(3, math.Min(6, float64(l.a.W)/60)) * l.a.S
		l.linie(p, b+3*l.a.S, 0)
		l.fuelle(color.White)
		l.linie(p, b, 0)
		l.fuelle(farbeRoute)
	}
	r := float32(math.Max(4, math.Min(7, float64(l.a.W)/40)) * l.a.S)
	for i, q := range punkte {
		x, y := bild(q)
		c := farbeRoute
		switch {
		case len(punkte) > 1 && i == 0:
			c = rgb(0x188038) // Start
		case i == len(punkte)-1:
			c = rgb(0xd93025) // Ziel
		}
		l.kreis(x, y, r+2*float32(l.a.S))
		l.fuelle(color.White)
		l.kreis(x, y, r)
		l.fuelle(c)
	}
}

// liefere: aus dem Cache oder neu zeichnen (begrenzt parallel), kodieren, ablegen.
func (d *Dienst) liefere(w http.ResponseWriter, r *http.Request, schluessel, format string, alter time.Duration,
	zeichne func() (image.Image, error)) {
	d.init()
	h := sha1.Sum([]byte(schluessel))
	etag := `"` + hex.EncodeToString(h[:12]) + `"`
	typ := "image/png"
	if format == "jpg" {
		typ = "image/jpeg"
	}
	w.Header().Set("Cache-Control", fmt.Sprintf("max-age=%d", int(alter.Seconds())))
	w.Header().Set("ETag", etag)
	if r.Header.Get("If-None-Match") == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	pfad := ""
	if d.Cache != "" {
		n := hex.EncodeToString(h[:])
		pfad = filepath.Join(d.Cache, n[:2], n+"."+format)
		if b, err := os.ReadFile(pfad); err == nil {
			jetzt := time.Now()
			os.Chtimes(pfad, jetzt, jetzt) // zuletzt genutzt
			w.Header().Set("Content-Type", typ)
			w.Write(b)
			return
		}
	}
	select {
	case d.sem <- struct{}{}:
	case <-time.After(20 * time.Second):
		fehler(w, http.StatusServiceUnavailable, "ausgelastet")
		return
	case <-r.Context().Done():
		return
	}
	img, err := zeichne()
	var buf bytes.Buffer
	if err == nil {
		if format == "jpg" {
			err = jpeg.Encode(&buf, img, &jpeg.Options{Quality: 82})
		} else {
			err = (&png.Encoder{CompressionLevel: png.DefaultCompression}).Encode(&buf, palettiert(img))
		}
	}
	<-d.sem
	if err != nil {
		fehler(w, http.StatusInternalServerError, "karte_fehler")
		return
	}
	if pfad != "" {
		if os.MkdirAll(filepath.Dir(pfad), 0o755) == nil && os.WriteFile(pfad+".tmp", buf.Bytes(), 0o644) == nil &&
			os.Rename(pfad+".tmp", pfad) == nil {
			if d.belegt.Add(int64(buf.Len())) > d.CacheBytes && d.CacheBytes > 0 {
				go d.putzen()
			}
		}
	}
	w.Header().Set("Content-Type", typ)
	w.Write(buf.Bytes())
}

// putzen zählt den Cache und löscht die am längsten ungenutzten Bilder bis auf 80 % der Grenze.
func (d *Dienst) putzen() {
	if !d.putzt.CompareAndSwap(false, true) {
		return
	}
	defer d.putzt.Store(false)
	type datei struct {
		pfad string
		zeit time.Time
		n    int64
	}
	var alle []datei
	var summe int64
	filepath.WalkDir(d.Cache, func(p string, e fs.DirEntry, err error) error {
		if err != nil || e.IsDir() {
			return nil
		}
		if info, err := e.Info(); err == nil {
			alle = append(alle, datei{p, info.ModTime(), info.Size()})
			summe += info.Size()
		}
		return nil
	})
	if d.CacheBytes > 0 && summe > d.CacheBytes {
		sort.Slice(alle, func(i, j int) bool { return alle[i].zeit.Before(alle[j].zeit) })
		for _, f := range alle {
			if summe <= d.CacheBytes*8/10 {
				break
			}
			if os.Remove(f.pfad) == nil {
				summe -= f.n
			}
		}
	}
	d.belegt.Store(summe)
}

// palettiert: Karten haben wenige Hauptfarben; mit den 256 häufigsten als Palette (seltene Mischtöne der
// Kantenglättung auf den nächsten Ton) wird das PNG etwa dreimal kleiner.
func palettiert(img image.Image) image.Image {
	rgba, ok := img.(*image.RGBA)
	if !ok {
		return img
	}
	b := rgba.Bounds()
	zahl := map[uint32]int{}
	for y := 0; y < b.Dy(); y++ {
		z := rgba.Pix[y*rgba.Stride:]
		for x := 0; x < b.Dx(); x++ {
			zahl[uint32(z[4*x])<<16|uint32(z[4*x+1])<<8|uint32(z[4*x+2])]++
		}
	}
	farben := make([]uint32, 0, len(zahl))
	for k := range zahl {
		farben = append(farben, k)
	}
	sort.Slice(farben, func(i, j int) bool {
		if zahl[farben[i]] != zahl[farben[j]] {
			return zahl[farben[i]] > zahl[farben[j]]
		}
		return farben[i] < farben[j]
	})
	if len(farben) > 256 {
		farben = farben[:256]
	}
	idx := make(map[uint32]uint8, len(zahl))
	pal := make(color.Palette, len(farben))
	for i, k := range farben {
		idx[k] = uint8(i)
		pal[i] = color.RGBA{uint8(k >> 16), uint8(k >> 8), uint8(k), 255}
	}
	naechste := func(k uint32) uint8 {
		r, g, bl := int(k>>16), int(k>>8&255), int(k&255)
		best, bd := 0, 1<<30
		for i, f := range farben {
			dr, dg, db := r-int(f>>16), g-int(f>>8&255), bl-int(f&255)
			if d := 3*dr*dr + 4*dg*dg + 2*db*db; d < bd {
				best, bd = i, d
			}
		}
		return uint8(best)
	}
	out := image.NewPaletted(b, pal)
	for y := 0; y < b.Dy(); y++ {
		z := rgba.Pix[y*rgba.Stride:]
		for x := 0; x < b.Dx(); x++ {
			k := uint32(z[4*x])<<16 | uint32(z[4*x+1])<<8 | uint32(z[4*x+2])
			i, ok := idx[k]
			if !ok {
				i = naechste(k)
				idx[k] = i
			}
			out.Pix[y*out.Stride+x] = i
		}
	}
	return out
}
