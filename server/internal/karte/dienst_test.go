package karte

import (
	"bytes"
	"context"
	"encoding/json"
	"image"
	"image/png"
	"math/rand/v2"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestKachelID(t *testing.T) {
	for _, c := range []struct {
		z    int
		x, y uint32
		id   uint64
	}{{0, 0, 0, 0}, {1, 0, 0, 1}, {1, 0, 1, 2}, {1, 1, 1, 3}, {1, 1, 0, 4}, {2, 0, 0, 5}, {3, 7, 0, 84}} {
		if got := KachelID(c.z, c.x, c.y); got != c.id {
			t.Errorf("KachelID(%d,%d,%d) = %d, erwartet %d", c.z, c.x, c.y, got, c.id)
		}
	}
}

func TestPolyline6(t *testing.T) {
	p := [][2]float64{{50.775, 6.083}, {50.7761, 6.0912}, {50.70001, 5.99}}
	got, err := Polyline6(kodierePolyline6(p))
	if err != nil || len(got) != 3 || got[2] != p[2] || got[1] != p[1] {
		t.Fatalf("Rundweg: %v %v", got, err)
	}
	if _, err := Polyline6("~~~"); err == nil {
		t.Error("kaputte Polyline angenommen")
	}
}

func TestVerzeichnisse(t *testing.T) {
	var e []eintrag
	zufall := rand.New(rand.NewPCG(1, 2))
	var id, off uint64
	for i := 0; i < 30000; i++ {
		id += 1 + zufall.Uint64N(50)
		n := uint32(100 + zufall.IntN(90000))
		e = append(e, eintrag{id, off, n, 1})
		off += uint64(n) + zufall.Uint64N(3)*1000
	}
	w, bl, err := verzeichnisse(e)
	if err != nil || len(w) > 16384-kopfLaenge || len(bl) == 0 {
		t.Fatalf("Wurzel %d B, Blätter %d B, %v", len(w), len(bl), err)
	}
	d, err := dekodiereVerzeichnis(mustEntpacken(t, w))
	if err != nil || len(d) == 0 || d[0].lauf != 0 {
		t.Fatalf("Wurzel: %v %v", d, err)
	}
}

func mustEntpacken(t *testing.T, b []byte) []byte {
	t.Helper()
	r, err := entpacke(b, komprGzip)
	if err != nil {
		t.Fatal(err)
	}
	return r
}

const aachenLat, aachenLon = 50.7753, 6.0839

// testDienst: Quelle unter dir/quelle.pmtiles, per Schneide als Region nw in dir/karten.
func testDienst(t *testing.T) (*Dienst, http.Handler, string) {
	t.Helper()
	dir := t.TempDir()
	quelle := filepath.Join(dir, "quelle.pmtiles")
	if err := schreibeTestArchiv(quelle, aachenLat, aachenLon, 15, [4]float64{5, 50, 7, 51}); err != nil {
		t.Fatal(err)
	}
	f, _ := os.Open(quelle)
	t.Cleanup(func() { f.Close() })
	a, err := NeuesArchiv(f, 4)
	if err != nil {
		t.Fatal(err)
	}
	karten := filepath.Join(dir, "karten")
	os.MkdirAll(karten, 0o755)
	r, _ := regionNach("nw")
	n, err := Schneide(context.Background(), a, r, filepath.Join(karten, "nw.pmtiles"), func(float64) {})
	if err != nil || n == 0 {
		t.Fatalf("Schneide: %d %v", n, err)
	}
	d := &Dienst{Bestand: &Bestand{Ordner: karten}, Cache: filepath.Join(dir, "cache"), CacheBytes: 1 << 20}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/karte/{z}/{x}/{y}", d.Kachel)
	mux.HandleFunc("GET /v1/karte/bild", d.Bild)
	mux.HandleFunc("GET /v1/karte/regionen", d.Regionen)
	mux.HandleFunc("POST /v1/karte/regionen/{id}", d.RegionLaden)
	return d, mux, dir
}

func hole(t *testing.T, h http.Handler, methode, pfad string, kopf ...string) *httptest.ResponseRecorder {
	t.Helper()
	r := httptest.NewRequest(methode, pfad, nil)
	for i := 0; i+1 < len(kopf); i += 2 {
		r.Header.Set(kopf[i], kopf[i+1])
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func pngLesen(t *testing.T, b []byte) image.Image {
	t.Helper()
	img, err := png.Decode(bytes.NewReader(b))
	if err != nil {
		t.Fatal(err)
	}
	return img
}

func nahe(c, soll [3]uint8) bool {
	for i := range c {
		if d := int(c[i]) - int(soll[i]); d < -12 || d > 12 {
			return false
		}
	}
	return true
}

func farbe(img image.Image, x, y int) [3]uint8 {
	r, g, b, _ := img.At(x, y).RGBA()
	return [3]uint8{uint8(r >> 8), uint8(g >> 8), uint8(b >> 8)}
}

func TestKachelEndpunkt(t *testing.T) {
	d, h, dir := testDienst(t)
	z := 14
	pfad := "/v1/karte/14/" + itoa5(lonX(aachenLon, z)) + "/" + itoa5(latY(aachenLat, z)) + ".png"
	w := hole(t, h, "GET", pfad+"?s=2")
	if w.Code != 200 || w.Header().Get("Content-Type") != "image/png" {
		t.Fatalf("Kachel: %d %s", w.Code, w.Body.String())
	}
	img := pngLesen(t, w.Body.Bytes())
	if img.Bounds().Dx() != 512 || img.Bounds().Dy() != 512 {
		t.Fatalf("Größe %v", img.Bounds())
	}
	wasser, land := [3]uint8{0x80, 0xde, 0xea}, [3]uint8{0xe2, 0xdf, 0xda}
	if c := farbe(img, 40, 400); !nahe(c, wasser) {
		t.Errorf("links unten kein Wasser: %v", c)
	}
	if c := farbe(img, 480, 100); !nahe(c, land) {
		t.Errorf("rechts oben kein Land: %v", c)
	}
	// Straße (weiß) bei y≈3000/4096·512 im rechten Teil, Rand darum
	weiss := false
	for y := 300; y < 440; y++ {
		if farbe(img, 450, y) == [3]uint8{255, 255, 255} {
			weiss = true
		}
	}
	if !weiss {
		t.Error("Straße fehlt")
	}
	// Cache: Datei liegt ab, ETag liefert 304
	if m, _ := filepath.Glob(filepath.Join(dir, "cache", "*", "*.png")); len(m) != 1 {
		t.Errorf("Cache: %v", m)
	}
	if w2 := hole(t, h, "GET", pfad+"?s=2", "If-None-Match", w.Header().Get("ETag")); w2.Code != 304 {
		t.Errorf("ETag: %d", w2.Code)
	}
	if w3 := hole(t, h, "GET", pfad+"?s=2"); !bytes.Equal(w3.Body.Bytes(), w.Body.Bytes()) {
		t.Error("Cache liefert anderes Bild")
	}
	// Kachel ohne Daten: nur Land, kein Fehler; Überzoom bis 18
	if w := hole(t, h, "GET", "/v1/karte/10/0/0.png"); w.Code != 200 {
		t.Errorf("leere Kachel: %d", w.Code)
	}
	if w := hole(t, h, "GET", "/v1/karte/18/"+itoa5(lonX(aachenLon, 18))+"/"+itoa5(latY(aachenLat, 18))+".png"); w.Code != 200 {
		t.Errorf("Überzoom: %d", w.Code)
	}
	for _, p := range []string{"/v1/karte/3/8/0.png", "/v1/karte/a/0/0.png", "/v1/karte/1/0/0.jpg", "/v1/karte/1/0/0.png?s=3"} {
		if w := hole(t, h, "GET", p); w.Code != 400 {
			t.Errorf("%s: %d", p, w.Code)
		}
	}
	// Cachegrenze: putzen kürzt auf 80 %
	d.CacheBytes = 1
	d.putzen()
	if m, _ := filepath.Glob(filepath.Join(dir, "cache", "*", "*.png")); len(m) != 0 {
		t.Errorf("Cache nicht gekürzt: %v", m)
	}
}

func itoa5(i int) string { return strings.TrimSpace(strings.Repeat(" ", 0) + itoaN(i)) }

func itoaN(i int) string {
	if i == 0 {
		return "0"
	}
	var b []byte
	for ; i > 0; i /= 10 {
		b = append([]byte{byte('0' + i%10)}, b...)
	}
	return string(b)
}

func TestBildEndpunkt(t *testing.T) {
	_, h, _ := testDienst(t)
	linie := url.QueryEscape(kodierePolyline6([][2]float64{{50.770, 6.075}, {50.778, 6.09}}))
	w := hole(t, h, "GET", "/v1/karte/bild?w=240&h=320&bbox=50.765,6.07,50.785,6.10&linie="+linie+"&punkte=50.770,6.075;50.778,6.09")
	if w.Code != 200 {
		t.Fatalf("Bild: %d %s", w.Code, w.Body.String())
	}
	img := pngLesen(t, w.Body.Bytes())
	if img.Bounds().Dx() != 240 || img.Bounds().Dy() != 320 {
		t.Fatalf("Größe %v", img.Bounds())
	}
	rot, blau := 0, 0
	for y := 0; y < 320; y++ {
		for x := 0; x < 240; x++ {
			c := farbe(img, x, y)
			if nahe(c, [3]uint8{0xd9, 0x30, 0x25}) {
				rot++
			}
			if nahe(c, [3]uint8{0x1a, 0x73, 0xe8}) {
				blau++
			}
		}
	}
	if rot < 20 || blau < 100 {
		t.Errorf("Route/Ziel fehlen: rot %d, blau %d", rot, blau)
	}
	// ohne bbox aus der Route, als JPEG
	w = hole(t, h, "GET", "/v1/karte/bild?w=128&h=160&f=jpg&linie="+linie)
	if w.Code != 200 || w.Header().Get("Content-Type") != "image/jpeg" {
		t.Fatalf("JPEG: %d %s", w.Code, w.Header().Get("Content-Type"))
	}
	for _, p := range []string{"w=2000&h=10&bbox=1,1,2,2", "w=100&h=100", "w=100&h=100&bbox=1,2,3", "w=100&h=100&bbox=1,1,2,2&f=gif",
		"w=100&h=100&linie=~~~", "w=100&h=100&punkte=91,0"} {
		if w := hole(t, h, "GET", "/v1/karte/bild?"+p); w.Code != 400 {
			t.Errorf("%s: %d", p, w.Code)
		}
	}
}

func TestRegionen(t *testing.T) {
	_, h, _ := testDienst(t)
	w := hole(t, h, "GET", "/v1/karte/regionen")
	var antw struct{ Regionen []RegionStatus }
	if err := json.Unmarshal(w.Body.Bytes(), &antw); err != nil || len(antw.Regionen) != len(Regionen) {
		t.Fatalf("Liste: %v %s", err, w.Body.String())
	}
	st := map[string]RegionStatus{}
	for _, r := range antw.Regionen {
		st[r.ID] = r
	}
	if st["nw"].Status != "da" || st["nw"].Bytes == 0 || st["nw"].Stand == nil || st["grenzraum"].Status != "fehlt" || !st["grenzraum"].Vorab || st["mv"].Vorab {
		t.Errorf("Status: %+v / %+v", st["nw"], st["grenzraum"])
	}
	if w := hole(t, h, "POST", "/v1/karte/regionen/xx"); w.Code != 404 {
		t.Errorf("unbekannt: %d", w.Code)
	}
	w = hole(t, h, "POST", "/v1/karte/regionen/mv")
	var s RegionStatus
	json.Unmarshal(w.Body.Bytes(), &s)
	if w.Code != 202 || s.Status != "wartet" {
		t.Errorf("anfordern: %d %+v", w.Code, s)
	}
}

// TestLadenPerHTTP: Region aus einem „Build“ per HTTP-Range schneiden, wie bei Protomaps.
func TestLadenPerHTTP(t *testing.T) {
	dir := t.TempDir()
	heute := time.Now().UTC().Format("20060102")
	if err := schreibeTestArchiv(filepath.Join(dir, heute+".pmtiles"), 50.75, 6.0, 15, [4]float64{-180, -85, 180, 85}); err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(http.FileServer(http.Dir(dir)))
	defer srv.Close()
	b := &Bestand{Ordner: filepath.Join(dir, "karten"), Quelle: srv.URL + "/"}
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	b.Starte(ctx) // Vorab-Regionen werden eingestellt und nacheinander geladen
	frist := time.Now().Add(20 * time.Second)
	for time.Now().Before(frist) {
		fertig := true
		for _, s := range b.Status() {
			if s.ID == "grenzraum" && s.Status != "da" {
				fertig = false
			}
			if s.Status == "fehler" && s.ID == "grenzraum" {
				t.Fatalf("Fehler: %s", s.Fehler)
			}
		}
		if fertig {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	d := b.datei("grenzraum")
	if d == nil {
		t.Fatal("grenzraum nicht geladen")
	}
	if k, err := d.a.Kachel(15, lonX(6.0, 15), latY(50.75, 15)); err != nil || k == nil {
		t.Fatalf("Kachel aus geladener Region: %v", err)
	}
	if k, _ := d.a.Kachel(15, lonX(9.0, 15), latY(50.75, 15)); k != nil {
		t.Error("Kachel außerhalb der Region mitgeladen")
	}
}

func TestPalettiert(t *testing.T) {
	img := image.NewRGBA(image.Rect(0, 0, 40, 40))
	for i := range img.Pix {
		img.Pix[i] = uint8(i * 7)
	}
	p, ok := palettiert(img).(*image.Paletted)
	if !ok || len(p.Palette) > 256 {
		t.Fatal("keine Palette")
	}
}
