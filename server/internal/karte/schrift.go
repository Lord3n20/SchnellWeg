package karte

import (
	"image"
	"image/color"
	"math"
	"sort"
	"sync"

	"golang.org/x/image/font"
	"golang.org/x/image/font/gofont/gobold"
	"golang.org/x/image/font/gofont/goregular"
	"golang.org/x/image/font/opentype"
	"golang.org/x/image/math/fixed"
)

// Beschriftung: Orte und Straßennamen waagerecht mit weißem Rand, ohne Überlappung. Straßennamen nur,
// wo die Straße im Bild lang genug ist; nichts, was über den Bildrand ragen würde (Kacheln passen sonst
// nicht aneinander).

var (
	schriftOnce         sync.Once
	schriftNormal, fett *opentype.Font
)

func schriften() (*opentype.Font, *opentype.Font) {
	schriftOnce.Do(func() {
		schriftNormal, _ = opentype.Parse(goregular.TTF)
		fett, _ = opentype.Parse(gobold.TTF)
	})
	return schriftNormal, fett
}

type ort struct {
	name    string
	x, y    float32
	rang    float64
	klein   bool
	minZoom float64
}

type beschrifter struct {
	img     *image.RGBA
	bereich image.Rectangle // Schrift darf bis hierhin reichen (Kacheln: über den Rand), leer = Bild
	belegt  []image.Rectangle
	faces   map[[2]int]font.Face
}

func neuerBeschrifter(img *image.RGBA) *beschrifter {
	return &beschrifter{img: img, faces: map[[2]int]font.Face{}}
}

func (b *beschrifter) face(groesse float64, istFett bool) font.Face {
	k := [2]int{int(groesse * 4), 0}
	if istFett {
		k[1] = 1
	}
	if f, ok := b.faces[k]; ok {
		return f
	}
	n, f := schriften()
	if istFett {
		n = f
	}
	face, err := opentype.NewFace(n, &opentype.FaceOptions{Size: groesse, DPI: 72, Hinting: font.HintingFull})
	if err != nil {
		return nil
	}
	b.faces[k] = face
	return face
}

func (b *beschrifter) schliessen() {
	for _, f := range b.faces {
		f.Close()
	}
}

// text setzt name mittig auf (x,y); false, wenn kein Platz.
func (b *beschrifter) text(name string, x, y float64, groesse float64, istFett bool, farbe color.Color, abstand int) bool {
	f := b.face(groesse, istFett)
	if f == nil {
		return false
	}
	breite := font.MeasureString(f, name).Ceil()
	m := f.Metrics()
	hoehe := (m.Ascent + m.Descent).Ceil()
	links, oben := int(math.Round(x))-breite/2, int(math.Round(y))-hoehe/2
	r := image.Rect(links, oben, links+breite, oben+hoehe)
	rand := int(math.Max(1, groesse/7))
	grenze := b.bereich
	if grenze.Empty() {
		grenze = b.img.Bounds()
	}
	if !r.Inset(-rand).In(grenze) {
		return false
	}
	frei := r.Inset(-abstand)
	for _, o := range b.belegt {
		if o.Overlaps(frei) {
			return false
		}
	}
	b.belegt = append(b.belegt, r)
	grund := fixed.P(links, oben+m.Ascent.Ceil())
	d := &font.Drawer{Dst: b.img, Face: f, Src: image.NewUniform(color.White)}
	for dx := -rand; dx <= rand; dx++ {
		for dy := -rand; dy <= rand; dy++ {
			if dx*dx+dy*dy > rand*rand+1 || (dx == 0 && dy == 0) {
				continue
			}
			d.Dot = grund.Add(fixed.P(dx, dy))
			d.DrawString(name)
		}
	}
	d.Src, d.Dot = image.NewUniform(farbe), grund
	d.DrawString(name)
	return true
}

// belege reserviert eine Fläche (z. B. Marker), damit keine Schrift darüber liegt.
func (b *beschrifter) belege(r image.Rectangle) { b.belegt = append(b.belegt, r) }

func beschrifteOrte(b *beschrifter, orte []ort, z, s float64) {
	sort.SliceStable(orte, func(i, j int) bool {
		if orte[i].klein != orte[j].klein {
			return !orte[i].klein
		}
		if orte[i].rang != orte[j].rang {
			return orte[i].rang > orte[j].rang
		}
		return orte[i].name < orte[j].name
	})
	for _, o := range orte {
		g, istFett, farbe := 12.0, false, farbeText
		switch {
		case o.klein:
			g, farbe = 11, farbeTextKlein
		case o.rang >= 11:
			g, istFett = 15, true
		case o.rang >= 9:
			g, istFett = 13.5, true
		}
		if z >= 15 && !o.klein && o.rang < 9 {
			g = 13
		}
		b.text(o.name, float64(o.x), float64(o.y), g*s, istFett, farbe, int(6*s))
	}
}

func beschrifteStrassen(b *beschrifter, strassen []strassenStueck, z, s float64) {
	if z < 13 {
		return
	}
	type kandidat struct {
		name       string
		rang       int
		x, y, lang float64
	}
	// je Name nur die längste Stelle im Bild
	beste := map[string]kandidat{}
	for _, st := range strassen {
		if st.name == "" || st.ebene < 0 || st.rang < 2 || (z < 14 && st.rang < 4) || (z < 15 && st.rang < 3) {
			continue
		}
		for _, t := range st.teile {
			// ganze Länge des Stücks, Name auf die Mitte
			var l float64
			for i := 0; i+3 < len(t); i += 2 {
				l += math.Hypot(float64(t[i+2]-t[i]), float64(t[i+3]-t[i+1]))
			}
			if k, ok := beste[st.name]; ok && l <= k.lang {
				continue
			}
			rest := l / 2
			for i := 0; i+3 < len(t); i += 2 {
				dx, dy := float64(t[i+2]-t[i]), float64(t[i+3]-t[i+1])
				seg := math.Hypot(dx, dy)
				if seg >= rest && seg > 0 {
					beste[st.name] = kandidat{st.name, st.rang, float64(t[i]) + dx*rest/seg, float64(t[i+1]) + dy*rest/seg, l}
					break
				}
				rest -= seg
			}
		}
	}
	liste := make([]kandidat, 0, len(beste))
	for _, k := range beste {
		liste = append(liste, k)
	}
	sort.Slice(liste, func(i, j int) bool {
		if liste[i].rang != liste[j].rang {
			return liste[i].rang > liste[j].rang
		}
		if liste[i].lang != liste[j].lang {
			return liste[i].lang > liste[j].lang
		}
		return liste[i].name < liste[j].name
	})
	g := 10.5 * s
	if z >= 16 {
		g = 11.5 * s
	}
	f := b.face(g, false)
	if f == nil {
		return
	}
	for _, k := range liste {
		if float64(font.MeasureString(f, k.name).Ceil()) > k.lang {
			continue
		}
		b.text(k.name, k.x, k.y, g, false, farbeTextKlein, int(3*s))
	}
}

func measure(f font.Face, s string) int { return font.MeasureString(f, s).Ceil() }
