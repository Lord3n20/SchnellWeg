package karte

import (
	"image"
	"image/color"
	"image/draw"
	"math"
	"sort"

	"golang.org/x/image/vector"
)

// Heller Stil nach dem Protomaps-Thema „light“ (wie bisher in App und Web-Panel), bewusst schlicht:
// Flächen, Wasser, Gebäude, Straßen mit Rand, Bahn, Grenzen, Namen. Die App invertiert im Dunkelmodus selbst.

func rgb(h uint32) color.RGBA { return color.RGBA{uint8(h >> 16), uint8(h >> 8), uint8(h), 255} }

var (
	farbeLand      = rgb(0xe2dfda)
	farbeWasser    = rgb(0x80deea)
	farbeGebaeude  = rgb(0xd3cfc9)
	farbeStrasse   = rgb(0xffffff)
	farbeRand      = rgb(0xc3bdb5)
	farbeRandGross = rgb(0xb3aca3)
	farbeTunnel    = rgb(0xf0eeea)
	farbeWeg       = rgb(0xbdb5ab)
	farbeBahn      = rgb(0x9aa5a8)
	farbeGrenze    = rgb(0xa9a4b8)
	farbeText      = rgb(0x5c5c5c)
	farbeTextKlein = rgb(0x7a7275)
	farbeRoute     = rgb(0x1a73e8)
)

var flaechenFarbe = map[string]color.RGBA{
	// landcover (niedrige Zoomstufen)
	"grassland": rgb(0xd2efcf), "barren": rgb(0xfff3d7), "urban_area": rgb(0xe6e6e6), "farmland": rgb(0xd8efd2),
	"glacier": rgb(0xffffff), "scrub": rgb(0xeaefd2), "forest": rgb(0xc4e7d2),
	// landuse
	"park": rgb(0xbfe2c9), "garden": rgb(0xbfe2c9), "golf_course": rgb(0xbfe2c9), "playground": rgb(0xbfe2c9),
	"recreation_ground": rgb(0xbfe2c9), "national_park": rgb(0xcfe5d6), "nature_reserve": rgb(0xcfe5d6),
	"protected_area": rgb(0xcfe5d6), "grass": rgb(0xcbe6c4), "meadow": rgb(0xcbe6c4), "village_green": rgb(0xcbe6c4),
	"allotments": rgb(0xcbe6c4), "cemetery": rgb(0xcfddd5), "wood": rgb(0xb5dcb0), "nature_wood": rgb(0xb5dcb0),
	"hospital": rgb(0xe4dad9), "industrial": rgb(0xd8dde1), "school": rgb(0xe4ded7), "university": rgb(0xe4ded7),
	"college": rgb(0xe4ded7), "kindergarten": rgb(0xe4ded7), "pedestrian": rgb(0xe9e6dc), "platform": rgb(0xe9e6dc),
	"aerodrome": rgb(0xdadbdf), "runway": rgb(0xe9e9ed), "taxiway": rgb(0xe9e9ed), "beach": rgb(0xe8e4d0),
	"sand": rgb(0xe8e4d0), "military": rgb(0xdcdcdc), "zoo": rgb(0xc6dcdc), "pier": rgb(0xe0e0e0),
	"railway": rgb(0xdcd8d2), "parking": rgb(0xe6e3de),
}

// stufe: Breite (CSS-Pixel) über dem Zoom, exponentiell interpoliert wie in MapLibre (Basis 1,6).
type stufe [][2]float64

func (s stufe) bei(z float64) float64 {
	if z <= s[0][0] {
		return s[0][1]
	}
	for i := 1; i < len(s); i++ {
		if z <= s[i][0] {
			a, b := s[i-1], s[i]
			const basis = 1.6
			t := (math.Pow(basis, z-a[0]) - 1) / (math.Pow(basis, b[0]-a[0]) - 1)
			return a[1] + t*(b[1]-a[1])
		}
	}
	return s[len(s)-1][1]
}

var (
	breiteAutobahn = stufe{{3, 0}, {6, 1.1}, {12, 1.6}, {15, 5}, {18, 15}}
	breiteHaupt    = stufe{{6, 0}, {12, 1.6}, {15, 3}, {18, 13}}
	breiteNeben    = stufe{{11, 0}, {12.5, 0.5}, {15, 2}, {18, 11}}
	breiteSonst    = stufe{{13, 0}, {14, 0.5}, {15, 1}, {18, 8}}
	breiteWeg      = stufe{{12, 0}, {15, 0.7}, {18, 3}}
	breiteBahn     = stufe{{3, 0}, {6, 0.15}, {12, 0.6}, {18, 2.5}}
	breiteFluss    = stufe{{9, 0}, {12, 1}, {18, 10}}
	breiteBach     = stufe{{13, 0}, {14, 0.5}, {18, 3}}
)

// rang ordnet Straßen; 0 = nicht zeichnen.
func strassenRang(kind string) int {
	switch kind {
	case "highway":
		return 5
	case "major_road":
		return 4
	case "medium_road", "minor_road":
		return 3
	case "other":
		return 2
	case "path":
		return 1
	}
	return 0
}

func strassenBreite(rang int, z float64) float64 {
	switch rang {
	case 5:
		return breiteAutobahn.bei(z)
	case 4:
		return breiteHaupt.bei(z)
	case 3:
		return breiteNeben.bei(z)
	case 2:
		return breiteSonst.bei(z)
	}
	return breiteWeg.bei(z)
}

// Ansicht: Anzeigezoom z, linke obere Ecke (x0,y0) in Weltpixeln (256er-Kacheln bei Zoom z), Bildgröße
// w×h und Pixelfaktor s (Bildpixel = (Weltpixel − Ecke)·s; Linien und Schrift wachsen mit s).
type Ansicht struct {
	Z      float64
	X0, Y0 float64
	W, H   int
	S      float64
}

// datenKachel ist eine geladene Kachel mit ihrer tatsächlichen Lage (bei Überzoom ein Vorfahre).
type datenKachel struct {
	z, x, y int
	k       kachel
}

// leinwand bündelt Bild, Rasterizer und die Umrechnung einer Kachel in Bildpixel.
type leinwand struct {
	img  *image.RGBA
	r    *vector.Rasterizer
	a    Ansicht
	leer bool // Rasterizer seit Reset ohne Pfad
	// Umrechnung der aktuellen Kachel
	fak, ox, oy float64
}

func neueLeinwand(a Ansicht) *leinwand {
	img := image.NewRGBA(image.Rect(0, 0, a.W, a.H))
	draw.Draw(img, img.Bounds(), image.NewUniform(farbeLand), image.Point{}, draw.Src)
	return &leinwand{img: img, r: vector.NewRasterizer(a.W, a.H), a: a, leer: true}
}

func (l *leinwand) kachel(d *datenKachel, extent float64) {
	// Weltpixel bei Zoom a.Z: (tx + g/extent)·256·2^(Z−dz)
	m := 256 * math.Pow(2, l.a.Z-float64(d.z))
	l.fak = m / extent * l.a.S
	l.ox = (float64(d.x)*m - l.a.X0) * l.a.S
	l.oy = (float64(d.y)*m - l.a.Y0) * l.a.S
}

func (l *leinwand) punkte(t []int32) []float32 {
	p := make([]float32, len(t))
	for i := 0; i+1 < len(t); i += 2 {
		p[i] = float32(float64(t[i])*l.fak + l.ox)
		p[i+1] = float32(float64(t[i+1])*l.fak + l.oy)
	}
	return p
}

// fuelle zeichnet die gesammelten Pfade in einer Farbe und setzt den Rasterizer zurück.
func (l *leinwand) fuelle(c color.Color) {
	if !l.leer {
		l.r.Draw(l.img, l.img.Bounds(), image.NewUniform(c), image.Point{})
	}
	l.r.Reset(l.a.W, l.a.H)
	l.leer = true
}

// ring fügt eine Fläche hinzu (auf den Bildrand + Puffer zugeschnitten).
func (l *leinwand) ring(p []float32) {
	p = schneideFlaeche(p, -4, -4, float32(l.a.W)+4, float32(l.a.H)+4)
	if len(p) < 6 {
		return
	}
	l.r.MoveTo(p[0], p[1])
	for i := 2; i+1 < len(p); i += 2 {
		l.r.LineTo(p[i], p[i+1])
	}
	l.r.ClosePath()
	l.leer = false
}

// linie fügt einen Strich der Breite b (Bildpixel) mit runden Enden hinzu; strich>0 = gestrichelt.
func (l *leinwand) linie(p []float32, b float64, strich float64) {
	if b < 0.25 || len(p) < 4 {
		return
	}
	if b < 0.6 { // Haarlinie: schmaler, aber nicht unsichtbar
		b = 0.6
	}
	rand := float32(b + 2)
	for _, t := range schneideLinie(p, -rand, -rand, float32(l.a.W)+rand, float32(l.a.H)+rand) {
		if strich > 0 {
			for _, s := range striche(t, strich, strich*0.8) {
				l.strich(s, float32(b/2), false)
			}
			continue
		}
		l.strich(t, float32(b/2), b >= 1.5)
	}
}

func (l *leinwand) strich(p []float32, hw float32, rund bool) {
	for i := 0; i+3 < len(p); i += 2 {
		x0, y0, x1, y1 := p[i], p[i+1], p[i+2], p[i+3]
		dx, dy := x1-x0, y1-y0
		d := float32(math.Hypot(float64(dx), float64(dy)))
		if d < 1e-3 {
			continue
		}
		nx, ny := -dy/d*hw, dx/d*hw
		if !rund { // ohne Rundung die Enden etwas verlängern, damit Knicke geschlossen bleiben
			ex, ey := dx/d*hw*0.5, dy/d*hw*0.5
			x0, y0, x1, y1 = x0-ex, y0-ey, x1+ex, y1+ey
		}
		l.r.MoveTo(x0+nx, y0+ny)
		l.r.LineTo(x1+nx, y1+ny)
		l.r.LineTo(x1-nx, y1-ny)
		l.r.LineTo(x0-nx, y0-ny)
		l.r.ClosePath()
		l.leer = false
	}
	if rund {
		for i := 0; i+1 < len(p); i += 2 {
			l.kreis(p[i], p[i+1], hw)
		}
	}
}

// kreis: gleiche Umlaufrichtung wie die Strichvierecke, damit sich Überlappungen nicht aufheben.
func (l *leinwand) kreis(x, y, r float32) {
	n := 8
	if r > 4 {
		n = 16
	}
	l.r.MoveTo(x+r, y)
	for i := 1; i < n; i++ {
		w := -2 * math.Pi * float64(i) / float64(n)
		l.r.LineTo(x+r*float32(math.Cos(w)), y+r*float32(math.Sin(w)))
	}
	l.r.ClosePath()
	l.leer = false
}

// striche zerlegt eine Linie in Stücke der Länge an mit Lücken aus.
func striche(p []float32, an, aus float64) [][]float32 {
	var out [][]float32
	var cur []float32
	zeichnen, rest := true, an
	for i := 0; i+3 < len(p); i += 2 {
		x0, y0, x1, y1 := float64(p[i]), float64(p[i+1]), float64(p[i+2]), float64(p[i+3])
		seg := math.Hypot(x1-x0, y1-y0)
		pos := 0.0
		for seg-pos > 1e-6 {
			schritt := math.Min(rest, seg-pos)
			t0, t1 := pos/seg, (pos+schritt)/seg
			if zeichnen {
				if len(cur) == 0 {
					cur = append(cur, float32(x0+(x1-x0)*t0), float32(y0+(y1-y0)*t0))
				}
				cur = append(cur, float32(x0+(x1-x0)*t1), float32(y0+(y1-y0)*t1))
			}
			pos += schritt
			rest -= schritt
			if rest <= 1e-6 {
				if zeichnen && len(cur) >= 4 {
					out = append(out, cur)
				}
				cur, zeichnen = nil, !zeichnen
				rest = an
				if !zeichnen {
					rest = aus
				}
			}
		}
	}
	if zeichnen && len(cur) >= 4 {
		out = append(out, cur)
	}
	return out
}

// schneideFlaeche: Sutherland-Hodgman gegen ein Rechteck.
func schneideFlaeche(p []float32, x0, y0, x1, y1 float32) []float32 {
	innen := func(x, y float32, k int) bool {
		switch k {
		case 0:
			return x >= x0
		case 1:
			return x <= x1
		case 2:
			return y >= y0
		}
		return y <= y1
	}
	schnitt := func(ax, ay, bx, by float32, k int) (float32, float32) {
		var t float32
		switch k {
		case 0:
			t = (x0 - ax) / (bx - ax)
		case 1:
			t = (x1 - ax) / (bx - ax)
		case 2:
			t = (y0 - ay) / (by - ay)
		default:
			t = (y1 - ay) / (by - ay)
		}
		return ax + t*(bx-ax), ay + t*(by-ay)
	}
	// schneller Weg: ganz drin
	alle := true
	for i := 0; i+1 < len(p); i += 2 {
		if p[i] < x0 || p[i] > x1 || p[i+1] < y0 || p[i+1] > y1 {
			alle = false
			break
		}
	}
	if alle {
		return p
	}
	for k := 0; k < 4 && len(p) >= 6; k++ {
		var out []float32
		n := len(p) / 2
		for i := 0; i < n; i++ {
			ax, ay := p[2*((i+n-1)%n)], p[2*((i+n-1)%n)+1]
			bx, by := p[2*i], p[2*i+1]
			ai, bi := innen(ax, ay, k), innen(bx, by, k)
			if bi {
				if !ai {
					x, y := schnitt(ax, ay, bx, by, k)
					out = append(out, x, y)
				}
				out = append(out, bx, by)
			} else if ai {
				x, y := schnitt(ax, ay, bx, by, k)
				out = append(out, x, y)
			}
		}
		p = out
	}
	return p
}

// schneideLinie: Liang-Barsky je Segment; liefert die sichtbaren Teilstücke.
func schneideLinie(p []float32, x0, y0, x1, y1 float32) [][]float32 {
	var out [][]float32
	var cur []float32
	for i := 0; i+3 < len(p); i += 2 {
		ax, ay, bx, by := p[i], p[i+1], p[i+2], p[i+3]
		t0, t1 := float32(0), float32(1)
		dx, dy := bx-ax, by-ay
		ok := true
		for _, q := range [4][2]float32{{-dx, ax - x0}, {dx, x1 - ax}, {-dy, ay - y0}, {dy, y1 - ay}} {
			if q[0] == 0 {
				if q[1] < 0 {
					ok = false
					break
				}
				continue
			}
			r := q[1] / q[0]
			if q[0] < 0 {
				if r > t1 {
					ok = false
					break
				}
				if r > t0 {
					t0 = r
				}
			} else {
				if r < t0 {
					ok = false
					break
				}
				if r < t1 {
					t1 = r
				}
			}
		}
		if !ok {
			if len(cur) >= 4 {
				out = append(out, cur)
			}
			cur = nil
			continue
		}
		sx, sy, ex, ey := ax+t0*dx, ay+t0*dy, ax+t1*dx, ay+t1*dy
		if len(cur) == 0 || t0 > 0 {
			if len(cur) >= 4 {
				out = append(out, cur)
			}
			cur = []float32{sx, sy}
		}
		cur = append(cur, ex, ey)
		if t1 < 1 {
			out = append(out, cur)
			cur = nil
		}
	}
	if len(cur) >= 4 {
		out = append(out, cur)
	}
	return out
}

// strassenStueck: eine Straße zum Zeichnen, schon in Bildpixeln.
type strassenStueck struct {
	rang  int
	ebene int // −1 Tunnel, 0 normal, 1 Brücke
	teile [][]float32
	name  string
}

// zeichneKarte malt die Grundkarte aus den Kacheln; liefert die Straßen (für Namen) und Orte zurück.
func zeichneKarte(l *leinwand, kacheln []*datenKachel) (strassen []strassenStueck, orte []ort) {
	z := l.a.Z
	// Flächen: landcover, landuse nach Farbe gesammelt, damit je Farbe nur ein Füllvorgang nötig ist
	for _, schicht := range []string{"landcover", "landuse"} {
		nachFarbe := map[color.RGBA][][]float32{}
		for _, d := range kacheln {
			e := d.k[schicht]
			if e == nil {
				continue
			}
			l.kachel(d, e.extent)
			for i := range e.merk {
				m := &e.merk[i]
				if m.typ != geoFlaeche {
					continue
				}
				f, ok := flaechenFarbe[e.wert(m, "kind")]
				if !ok {
					continue
				}
				for _, t := range m.teile {
					nachFarbe[f] = append(nachFarbe[f], l.punkte(t))
				}
			}
		}
		farben := make([]color.RGBA, 0, len(nachFarbe))
		for f := range nachFarbe {
			farben = append(farben, f)
		}
		sort.Slice(farben, func(i, j int) bool { // feste Reihenfolge, hellere Flächen zuerst
			a, b := farben[i], farben[j]
			return int(a.R)+int(a.G)+int(a.B) > int(b.R)+int(b.G)+int(b.B)
		})
		for _, f := range farben {
			for _, p := range nachFarbe[f] {
				l.ring(p)
			}
			l.fuelle(f)
		}
	}
	// Wasser
	var fluesse, baeche [][]float32
	for _, d := range kacheln {
		e := d.k["water"]
		if e == nil {
			continue
		}
		l.kachel(d, e.extent)
		for i := range e.merk {
			m := &e.merk[i]
			switch m.typ {
			case geoFlaeche:
				for _, t := range m.teile {
					l.ring(l.punkte(t))
				}
			case geoLinie:
				for _, t := range m.teile {
					if k := e.wert(m, "kind"); k == "river" || k == "canal" {
						fluesse = append(fluesse, l.punkte(t))
					} else {
						baeche = append(baeche, l.punkte(t))
					}
				}
			}
		}
	}
	l.fuelle(farbeWasser)
	for _, p := range fluesse {
		l.linie(p, breiteFluss.bei(z)*l.a.S, 0)
	}
	for _, p := range baeche {
		l.linie(p, breiteBach.bei(z)*l.a.S, 0)
	}
	l.fuelle(farbeWasser)
	// Gebäude
	if z >= 14 {
		for _, d := range kacheln {
			e := d.k["buildings"]
			if e == nil {
				continue
			}
			l.kachel(d, e.extent)
			for i := range e.merk {
				if e.merk[i].typ == geoFlaeche {
					for _, t := range e.merk[i].teile {
						l.ring(l.punkte(t))
					}
				}
			}
		}
		l.fuelle(farbeGebaeude)
	}
	// Straßen und Bahn
	var bahn [][]float32
	for _, d := range kacheln {
		for _, schicht := range []string{"roads", "transit"} {
			e := d.k[schicht]
			if e == nil {
				continue
			}
			l.kachel(d, e.extent)
			for i := range e.merk {
				m := &e.merk[i]
				if m.typ != geoLinie {
					continue
				}
				kind := e.wert(m, "kind")
				if kind == "rail" {
					if d := e.wert(m, "kind_detail"); d == "" || d == "rail" || d == "light_rail" || d == "subway" || d == "tram" || d == "narrow_gauge" {
						for _, t := range m.teile {
							bahn = append(bahn, l.punkte(t))
						}
					}
					continue
				}
				rang := strassenRang(kind)
				if rang == 0 || schicht != "roads" {
					continue
				}
				s := strassenStueck{rang: rang}
				if e.wert(m, "is_tunnel") == "true" {
					s.ebene = -1
				} else if e.wert(m, "is_bridge") == "true" {
					s.ebene = 1
				}
				if n := e.wert(m, "name:de"); n != "" {
					s.name = n
				} else {
					s.name = e.wert(m, "name")
				}
				for _, t := range m.teile {
					s.teile = append(s.teile, l.punkte(t))
				}
				strassen = append(strassen, s)
			}
		}
	}
	sort.SliceStable(strassen, func(i, j int) bool {
		if strassen[i].ebene != strassen[j].ebene {
			return strassen[i].ebene < strassen[j].ebene
		}
		return strassen[i].rang < strassen[j].rang
	})
	randB := func(rang int) float64 {
		if z < 12 && rang < 5 {
			return 0
		}
		if z >= 15 {
			return 1
		}
		return 0.6
	}
	for ebene := -1; ebene <= 1; ebene++ {
		// Ränder aller Klassen, dann Füllungen von klein nach groß
		for rang := 2; rang <= 5; rang++ {
			c := farbeRand
			if rang >= 4 {
				c = farbeRandGross
			}
			if ebene == -1 {
				c = farbeTunnel
			}
			for _, s := range strassen {
				if s.ebene == ebene && s.rang == rang {
					if rb := randB(rang); rb > 0 {
						for _, t := range s.teile {
							l.linie(t, (strassenBreite(rang, z)+2*rb)*l.a.S, 0)
						}
					}
				}
			}
			l.fuelle(c)
		}
		for rang := 1; rang <= 5; rang++ {
			for _, s := range strassen {
				if s.ebene != ebene || s.rang != rang {
					continue
				}
				for _, t := range s.teile {
					if rang == 1 {
						l.linie(t, strassenBreite(rang, z)*l.a.S, 3*l.a.S)
					} else {
						l.linie(t, strassenBreite(rang, z)*l.a.S, 0)
					}
				}
			}
			switch {
			case rang == 1:
				l.fuelle(farbeWeg)
			case ebene == -1:
				l.fuelle(farbeTunnel)
			default:
				l.fuelle(farbeStrasse)
			}
		}
		if ebene == 0 {
			for _, p := range bahn {
				l.linie(p, breiteBahn.bei(z)*l.a.S, 0)
			}
			l.fuelle(farbeBahn)
		}
	}
	// Grenzen (Staaten, Länder)
	for _, d := range kacheln {
		e := d.k["boundaries"]
		if e == nil {
			continue
		}
		l.kachel(d, e.extent)
		for i := range e.merk {
			m := &e.merk[i]
			if m.typ != geoLinie {
				continue
			}
			stufe := e.zahl(m, "kind_detail", 4)
			if stufe > 4 {
				continue // nur Staaten und Länder
			}
			b := 0.8
			if stufe <= 2 || e.wert(m, "kind") == "country" {
				b = 1.6
			}
			for _, t := range m.teile {
				l.linie(l.punkte(t), b*l.a.S, 4*l.a.S)
			}
		}
	}
	l.fuelle(farbeGrenze)
	// Orte
	for _, d := range kacheln {
		_, o := zeichneOrte(l, d, z)
		orte = append(orte, o...)
	}
	return strassen, orte
}

// zeichneOrte sammelt die Ortsnamen einer Kachel in Bildpixeln (gezeichnet wird später beim Beschriften).
func zeichneOrte(l *leinwand, d *datenKachel, z float64) (int, []ort) {
	e := d.k["places"]
	if e == nil {
		return 0, nil
	}
	l.kachel(d, e.extent)
	var orte []ort
	for i := range e.merk {
		m := &e.merk[i]
		if m.typ != geoPunkt {
			continue
		}
		name := e.wert(m, "name:de")
		if name == "" {
			name = e.wert(m, "name")
		}
		kind := e.wert(m, "kind")
		if name == "" || (kind != "locality" && kind != "neighbourhood" && kind != "macrohood") {
			continue
		}
		if e.zahl(m, "min_zoom", 0) > z+0.5 {
			continue
		}
		p := l.punkte(m.teile[0][:2])
		orte = append(orte, ort{name: name, x: p[0], y: p[1], rang: e.zahl(m, "population_rank", 0),
			klein: kind != "locality", minZoom: e.zahl(m, "min_zoom", 0)})
	}
	return len(orte), orte
}
