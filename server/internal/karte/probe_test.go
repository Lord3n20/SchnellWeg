package karte

import (
	"bytes"
	"context"
	"image/png"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// Sichtprobe mit echten Karten: KARTE_PROBE=<Ordner mit *.pmtiles> go test -run Probe ./internal/karte
func TestProbe(t *testing.T) {
	dir := os.Getenv("KARTE_PROBE")
	if dir == "" {
		t.Skip("KARTE_PROBE nicht gesetzt")
	}
	b := &Bestand{Ordner: dir}
	d := &Dienst{Bestand: b}
	out := filepath.Join(dir, "aus")
	os.MkdirAll(out, 0o755)
	for _, k := range []struct {
		z, s     int
		lat, lon float64
	}{{14, 1, 49.234, 6.996}, {16, 2, 49.2335, 6.9945}, {11, 1, 49.3, 6.9}, {7, 1, 50.5, 8}, {15, 1, 50.775, 6.083}} {
		x, y := lonX(k.lon, k.z), latY(k.lat, k.z)
		t0 := time.Now()
		img, err := b.Zeichne(Ansicht{Z: float64(k.z), X0: float64(x) * 256, Y0: float64(y) * 256, W: 256 * k.s, H: 256 * k.s, S: float64(k.s)}, true, nil, false)
		if err != nil {
			t.Fatal(err)
		}
		f, _ := os.Create(filepath.Join(out, "k"+itoa(k.z)+".png"))
		png.Encode(f, palettiert(img))
		f.Close()
		t.Logf("z%d %v", k.z, time.Since(t0))
	}
	w := httptest.NewRecorder()
	r := httptest.NewRequest("GET", "/v1/karte/bild?w=240&h=320&bbox=49.22,6.97,49.25,7.02&punkte=49.225,6.98;49.245,7.01&linie="+url.QueryEscape(kodierePolyline6([][2]float64{{49.225, 6.98}, {49.235, 6.99}, {49.24, 7.0}, {49.245, 7.01}})), nil)
	d.Bild(w, r)
	os.WriteFile(filepath.Join(out, "bild.png"), w.Body.Bytes(), 0o644)
	t.Logf("bild %d %d B", w.Code, w.Body.Len())
}

func itoa(i int) string { return string(rune('0'+i/10)) + string(rune('0'+i%10)) }

// Probe: Saarland aus sl.pmtiles neu schneiden (mit Blattverzeichnissen) und Kacheln vergleichen.
func TestProbeSchneiden(t *testing.T) {
	dir := os.Getenv("KARTE_PROBE")
	if dir == "" {
		t.Skip("KARTE_PROBE nicht gesetzt")
	}
	f, _ := os.Open(filepath.Join(dir, "sl.pmtiles"))
	defer f.Close()
	a, err := NeuesArchiv(f, 24)
	if err != nil {
		t.Fatal(err)
	}
	r := Region{"sl", "Saarland", [4]float64{6.4, 49.12, 7.38, 49.62}, 15, true}
	ziel := filepath.Join(t.TempDir(), "sl.pmtiles")
	t0 := time.Now()
	n, err := Schneide(context.Background(), a, r, ziel, func(float64) {})
	if err != nil {
		t.Fatal(err)
	}
	g, _ := os.Open(ziel)
	defer g.Close()
	b, err := NeuesArchiv(g, 24)
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("%d MB in %v, Blätter %d B", n>>20, time.Since(t0), b.k.blattLen)
	gleich := 0
	for z := 10; z <= 15; z++ {
		for x := lonX(6.8, z); x <= lonX(7.1, z); x += 3 {
			for y := latY(49.3, z); y <= latY(49.15, z); y += 3 {
				k1, _ := a.Kachel(z, x, y)
				k2, err := b.Kachel(z, x, y)
				if err != nil || !bytes.Equal(k1, k2) {
					t.Fatalf("Kachel %d/%d/%d verschieden: %v", z, x, y, err)
				}
				gleich++
			}
		}
	}
	t.Logf("%d Kacheln gleich", gleich)
}

// Probe gegen den echten Protomaps-Build: KARTE_REMOTE=1
func TestProbeRemote(t *testing.T) {
	if os.Getenv("KARTE_REMOTE") == "" {
		t.Skip("KARTE_REMOTE nicht gesetzt")
	}
	b := &Bestand{Ordner: t.TempDir(), Quelle: "https://build.protomaps.com/"}
	t0 := time.Now()
	n, err := b.schneide(context.Background(), Region{"test", "Test", [4]float64{6.07, 50.77, 6.10, 50.78}, 15, false}, func(float64) {})
	t.Logf("%d B in %v, %v", n, time.Since(t0), err)
	if err != nil {
		t.Fatal(err)
	}
}
