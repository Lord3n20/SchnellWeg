package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func webAnfrage(s *Server, von, pfad string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(http.MethodGet, pfad, nil)
	r.RemoteAddr = von + ":40000"
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, r)
	return w
}

func TestWebNurFuerIngress(t *testing.T) {
	s := testServer(time.Now())
	s.WebVon = []string{"172.30.32.2"}
	for _, pfad := range []string{"/", "/web/app.js", "/web/haeufig.js", "/web/einstellungen.json", "/web/vor-der-tuer.json"} {
		if w := webAnfrage(s, "172.30.33.9", pfad); w.Code != http.StatusNotFound {
			t.Errorf("%s von fremder Adresse: %d, erwartet 404", pfad, w.Code)
		}
	}
	w := webAnfrage(s, "172.30.32.2", "/")
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "web/app.js") {
		t.Fatalf("Startseite über Ingress: %d", w.Code)
	}
	if w := webAnfrage(s, "172.30.32.2", "/web/app.js"); w.Code != http.StatusOK {
		t.Fatalf("app.js über Ingress: %d", w.Code)
	}
	s.WebVon = nil
	if w := webAnfrage(s, "172.30.32.2", "/"); w.Code != http.StatusNotFound {
		t.Fatalf("Web aus, trotzdem %d", w.Code)
	}
}

func TestWebEinstellungen(t *testing.T) {
	s := testServer(time.Now())
	s.WebVon = []string{"172.30.32.2"}
	s.WebZuhause = ParseZuhause(" 50.775, 6.08 ")
	var e struct{ Zuhause []float64 }
	json.Unmarshal(webAnfrage(s, "172.30.32.2", "/web/einstellungen.json").Body.Bytes(), &e)
	if len(e.Zuhause) != 2 || e.Zuhause[0] != 50.775 {
		t.Fatalf("zuhause = %v", e.Zuhause)
	}
	for _, x := range []string{"", "50.7", "abc,6", "91,6", "50,181"} {
		if ParseZuhause(x) != nil {
			t.Errorf("ParseZuhause(%q) sollte nil sein", x)
		}
	}
}

func TestVorDerTuer(t *testing.T) {
	day := time.Now()
	s := testServer(day)
	s.WebVon = []string{"172.30.32.1"}
	s.WebZuhause = []float64{50.7705, 6.08} // ~55 m von A, B 1 km weg
	w := webAnfrage(s, "172.30.32.1", "/web/vor-der-tuer.json")
	if w.Code != http.StatusOK {
		t.Fatalf("Code %d: %s", w.Code, w.Body)
	}
	var out struct {
		Halte []struct {
			Name      string
			M         int
			Abfahrten []json.RawMessage
		}
	}
	json.Unmarshal(w.Body.Bytes(), &out)
	if len(out.Halte) != 1 || out.Halte[0].Name != "A" || out.Halte[0].M > 80 || out.Halte[0].Abfahrten == nil {
		t.Fatalf("halte = %+v", out.Halte)
	}
	s.WebZuhause = nil
	if w := webAnfrage(s, "172.30.32.1", "/web/vor-der-tuer.json"); w.Code != http.StatusNotFound {
		t.Fatalf("ohne Zuhause: %d", w.Code)
	}
}

func TestAnzeigeName(t *testing.T) {
	for in, want := range map[string]string{"Aachen Elsa-Brändström-Straße lw": "Elsa-Brändström-Straße", "Rolandstraße sw": "Rolandstraße", "Bushof": "Bushof"} {
		if got := anzeigeName(in); got != want {
			t.Errorf("anzeigeName(%q) = %q", in, got)
		}
	}
}

// Jedes Skript der Startseite muss eingebettet sein und über Ingress kommen.
func TestWebSkripte(t *testing.T) {
	s := testServer(time.Now())
	s.WebVon = []string{"172.30.32.2"}
	seite := webAnfrage(s, "172.30.32.2", "/").Body.String()
	for _, name := range []string{"web/haeufig.js", "web/app.js"} {
		if !strings.Contains(seite, name) {
			t.Errorf("%s fehlt in der Startseite", name)
		}
		if w := webAnfrage(s, "172.30.32.2", "/"+name); w.Code != http.StatusOK {
			t.Errorf("%s: %d", name, w.Code)
		}
	}
}
