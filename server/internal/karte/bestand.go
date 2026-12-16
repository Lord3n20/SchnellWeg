package karte

import (
	"fmt"
	"image"
	"log"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
)

// Region: ein Kartenausschnitt (Rechteck) bis zu einer Zoomstufe. Überlappungen sind gewollt; zum Zeichnen
// gilt die erste vorhandene Region, die die Kachel enthält.
type Region struct {
	ID    string     `json:"id"`
	Name  string     `json:"name"`
	Box   [4]float64 `json:"box"` // minLon, minLat, maxLon, maxLat
	Zoom  int        `json:"zoom"`
	Vorab bool       `json:"vorab"` // lädt der Server von sich aus und hält sie aktuell
}

// Regionen (D-59): Übersicht bis Zoom 9 für alles, Detail bis 15 je Bundesland. Vorab: was Enzo
// regelmäßig braucht (Westen/Süden, Berlin, Grenzraum mit Semesterticket); der Rest auf Anfrage.
var Regionen = []Region{
	{"uebersicht", "Übersicht", [4]float64{5.5, 47.2, 15.1, 55.1}, 9, true},
	{"nw", "Nordrhein-Westfalen", [4]float64{5.86, 50.32, 9.47, 52.53}, 15, true},
	{"grenzraum", "Zuid-Limburg und Ostbelgien", [4]float64{5.55, 50.24, 6.42, 51.10}, 15, true},
	{"rp", "Rheinland-Pfalz", [4]float64{6.11, 48.97, 8.51, 50.94}, 15, true},
	{"sl", "Saarland", [4]float64{6.36, 49.11, 7.40, 49.64}, 15, true},
	{"he", "Hessen", [4]float64{7.77, 49.39, 10.24, 51.66}, 15, true},
	{"bw", "Baden-Württemberg", [4]float64{7.50, 47.53, 10.50, 49.80}, 15, true},
	{"by", "Bayern", [4]float64{8.97, 47.27, 13.84, 50.57}, 15, true},
	{"ni", "Niedersachsen/Bremen", [4]float64{6.65, 51.29, 11.60, 53.89}, 15, true},
	{"be", "Berlin", [4]float64{13.08, 52.33, 13.77, 52.68}, 15, true},
	{"bb", "Brandenburg", [4]float64{11.26, 51.36, 14.77, 53.56}, 15, false},
	{"sh", "Schleswig-Holstein/Hamburg", [4]float64{7.86, 53.36, 11.32, 55.06}, 15, false},
	{"mv", "Mecklenburg-Vorpommern", [4]float64{10.59, 53.11, 14.42, 54.69}, 15, false},
	{"st", "Sachsen-Anhalt", [4]float64{10.56, 50.94, 13.19, 53.04}, 15, false},
	{"sn", "Sachsen", [4]float64{11.87, 50.17, 15.04, 51.69}, 15, false},
	{"th", "Thüringen", [4]float64{9.88, 50.20, 12.65, 51.65}, 15, false},
}

func regionNach(id string) (Region, bool) {
	for _, r := range Regionen {
		if r.ID == id {
			return r, true
		}
	}
	return Region{}, false
}

type offeneDatei struct {
	pfad  string
	stand time.Time
	a     *Archiv
	f     *os.File
}

// Bestand verwaltet die Kartendateien: eigene in Ordner (Downloads des Servers), übergangsweise auch
// die des alten Kartenjobs (Alt, Glob, nur lesen), bis eine eigene Fassung da ist.
type Bestand struct {
	Ordner string
	Alt    string
	Quelle string // Protomaps-Builds, z. B. https://build.protomaps.com/
	Tage   int    // Vorab-Regionen erneuern, wenn älter (0 = nie)

	mu       sync.Mutex
	offen    map[string]*offeneDatei
	laden    map[string]*ladeStand
	schlange chan string
	start    sync.Once
}

func (b *Bestand) init() {
	b.start.Do(func() {
		b.offen = map[string]*offeneDatei{}
		b.laden = map[string]*ladeStand{}
		b.schlange = make(chan string, len(Regionen))
		for _, r := range Regionen {
			b.oeffne(r.ID)
		}
	})
}

// oeffne nimmt die neueste vorhandene Datei einer Region (eigene vor alter).
func (b *Bestand) oeffne(id string) {
	kand := []string{filepath.Join(b.Ordner, id+".pmtiles")}
	if b.Alt != "" {
		if m, _ := filepath.Glob(b.Alt); len(m) > 0 {
			kand = append(kand, filepath.Join(m[0], id+".pmtiles"))
		}
	}
	for _, p := range kand {
		st, err := os.Stat(p)
		if err != nil {
			continue
		}
		f, err := os.Open(p)
		if err != nil {
			continue
		}
		a, err := NeuesArchiv(f, 24)
		if err != nil {
			log.Printf("karte: %s: %v", p, err)
			f.Close()
			continue
		}
		b.mu.Lock()
		alt := b.offen[id]
		b.offen[id] = &offeneDatei{p, st.ModTime(), a, f}
		b.mu.Unlock()
		if alt != nil { // laufende Bilder dürfen noch zu Ende lesen
			time.AfterFunc(2*time.Minute, func() { alt.f.Close() })
		}
		return
	}
}

func (b *Bestand) datei(id string) *offeneDatei {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.offen[id]
}

// Stand beschreibt die Dateien, die eine Ansicht nutzen kann (für den Bildcache).
func (b *Bestand) Stand(box [4]float64) string {
	b.init()
	var s []string
	for _, r := range Regionen {
		if d := b.datei(r.ID); d != nil && schneidet(r.Box, box) {
			s = append(s, fmt.Sprintf("%s@%d", r.ID, d.stand.Unix()))
		}
	}
	return strings.Join(s, ",")
}

func schneidet(a, b [4]float64) bool {
	return a[0] <= b[2] && b[0] <= a[2] && a[1] <= b[3] && b[1] <= a[3]
}

// Kachelgrenzen in Grad.
func kachelBox(z, x, y int) [4]float64 {
	n := math.Exp2(float64(z))
	lon := func(x float64) float64 { return x/n*360 - 180 }
	lat := func(y float64) float64 { return math.Atan(math.Sinh(math.Pi*(1-2*y/n))) * 180 / math.Pi }
	return [4]float64{lon(float64(x)), lat(float64(y + 1)), lon(float64(x + 1)), lat(float64(y))}
}

var benoetigt = map[string]bool{"water": true, "landcover": true, "landuse": true, "buildings": true,
	"roads": true, "transit": true, "boundaries": true, "places": true}

// hole liefert die Kachel z/x/y aus der passenden Region; fehlt sie, den Vorfahren aus der Übersicht.
func (b *Bestand) hole(z, x, y int, ebenen map[string]bool) (*datenKachel, error) {
	box := kachelBox(z, x, y)
	mitte := [2]float64{(box[0] + box[2]) / 2, (box[1] + box[3]) / 2}
	var kand []*offeneDatei
	var uebersicht *offeneDatei
	for _, r := range Regionen {
		d := b.datei(r.ID)
		if d == nil {
			continue
		}
		if r.ID == "uebersicht" {
			uebersicht = d
			if z <= d.a.MaxZoom() {
				kand = append([]*offeneDatei{d}, kand...)
			}
			continue
		}
		if z > d.a.MaxZoom() || !schneidet(r.Box, box) {
			continue
		}
		if mitte[0] >= r.Box[0] && mitte[0] <= r.Box[2] && mitte[1] >= r.Box[1] && mitte[1] <= r.Box[3] {
			kand = append([]*offeneDatei{d}, kand...)
		} else {
			kand = append(kand, d)
		}
	}
	for _, d := range kand {
		raw, err := d.a.Kachel(z, x, y)
		if err != nil {
			return nil, err
		}
		if raw != nil {
			k, err := dekodiere(raw, ebenen)
			if err != nil {
				return nil, err
			}
			return &datenKachel{z, x, y, k}, nil
		}
	}
	if uebersicht != nil && z > uebersicht.a.MaxZoom() {
		d := z - uebersicht.a.MaxZoom()
		return b.hole(z-d, x>>d, y>>d, ebenen)
	}
	return nil, nil
}

// Datenzoom: höchstens 15 (mehr haben die Regionen nicht), darüber wird vergrößert.
const maxDatenZoom = 15

func (b *Bestand) kachelnFuer(a Ansicht, dz int, ebenen map[string]bool) ([]*datenKachel, error) {
	m := 256 * math.Exp2(a.Z-float64(dz))
	x0, y0 := int(math.Floor(a.X0/m)), int(math.Floor(a.Y0/m))
	x1, y1 := int(math.Floor((a.X0+float64(a.W)/a.S-1e-6)/m)), int(math.Floor((a.Y0+float64(a.H)/a.S-1e-6)/m))
	n := 1 << dz
	x0, y0, x1, y1 = max(x0, 0), max(y0, 0), min(x1, n-1), min(y1, n-1)
	if (x1-x0+1)*(y1-y0+1) > 64 {
		return nil, fmt.Errorf("Ausschnitt zu groß")
	}
	var out []*datenKachel
	gesehen := map[[3]int]bool{}
	for x := x0; x <= x1; x++ {
		for y := y0; y <= y1; y++ {
			d, err := b.hole(dz, x, y, ebenen)
			if err != nil {
				return nil, err
			}
			if d == nil || gesehen[[3]int{d.z, d.x, d.y}] {
				continue
			}
			gesehen[[3]int{d.z, d.x, d.y}] = true
			out = append(out, d)
		}
	}
	// gröbere (Überzoom-)Kacheln zuerst, feinere darüber
	sort.SliceStable(out, func(i, j int) bool { return out[i].z < out[j].z })
	return out, nil
}

func datenZoom(z float64) int {
	return min(max(int(math.Floor(z+1e-9)), 0), maxDatenZoom)
}

// Zeichne malt eine Ansicht: Grundkarte, Ortsnamen (auch aus Nachbarkacheln, damit Namen an
// Kachelgrenzen nicht fehlen), Straßennamen, danach overlay (Route, Marker) und optional © OSM.
func (b *Bestand) Zeichne(a Ansicht, randOrte bool, overlay func(*leinwand), osm bool) (*image.RGBA, error) {
	b.init()
	dz := datenZoom(a.Z)
	kacheln, err := b.kachelnFuer(a, dz, benoetigt)
	if err != nil {
		return nil, err
	}
	l := neueLeinwand(a)
	strassen, orte := zeichneKarte(l, kacheln)
	be := neuerBeschrifter(l.img)
	defer be.schliessen()
	if randOrte {
		// Orte der Nachbarschaft (halbe Bildbreite rundum) dazunehmen
		g := a
		g.X0, g.Y0 = a.X0-float64(a.W)/a.S/2, a.Y0-float64(a.H)/a.S/2
		g.W, g.H = a.W*2, a.H*2
		nb, err := b.kachelnFuer(g, dz, map[string]bool{"places": true})
		if err == nil {
			orte = orte[:0]
			tmp := &leinwand{a: a}
			for _, d := range nb {
				_, o := zeichneOrte(tmp, d, a.Z)
				orte = append(orte, o...)
			}
		}
		be.bereich = l.img.Bounds().Inset(-a.W / 2)
	}
	beschrifteOrte(be, orte, a.Z, a.S)
	be.bereich = image.Rectangle{}
	beschrifteStrassen(be, strassen, a.Z, a.S)
	if overlay != nil {
		overlay(l)
	}
	if osm {
		be.belegt = nil
		f := be.face(9*a.S, false)
		if f != nil {
			t := "© OpenStreetMap"
			w := measure(f, t)
			be.text(t, float64(a.W)-float64(w)/2-3*a.S, float64(a.H)-7*a.S, 9*a.S, false, farbeText, 0)
		}
	}
	return l.img, nil
}
