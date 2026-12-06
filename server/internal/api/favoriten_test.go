package api

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func favAnfrage(s *Server, methode, von, cn, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(methode, "/v1/favoriten", strings.NewReader(body))
	r.RemoteAddr = von + ":40000"
	if cn != "" {
		r.Header.Set(NutzerKopf, cn)
	}
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, r)
	return w
}

func favServer(t *testing.T) *Server {
	s := testServer(time.Now())
	s.Favoriten = &Favoriten{Ordner: t.TempDir()}
	s.NutzerVon = ParseNetze("172.30.33.0/24")
	s.WebVon = []string{"172.30.32.2"}
	s.WebNutzer = "pixel8"
	return s
}

const npm = "172.30.33.2"

func TestFavoritenAbgleich(t *testing.T) {
	s := favServer(t)
	w := favAnfrage(s, "GET", npm, "CN=pixel8", "")
	if w.Code != 200 || strings.TrimSpace(w.Body.String()) != `{"version":0,"eintraege":[]}` {
		t.Fatalf("leer: %d %s", w.Code, w.Body)
	}
	liste := `[{"art":"adresse","name":"Uni","detail":"Templergraben","lat":50.777,"lon":6.078},{"ordner":"Sport"},{"art":"poi","name":"Halle","lat":50.78,"lon":6.06}]`
	w = favAnfrage(s, "PUT", npm, "CN=pixel8", `{"basis":0,"eintraege":`+liste+`}`)
	if w.Code != 200 || !strings.Contains(w.Body.String(), `"version":1`) {
		t.Fatalf("schreiben: %d %s", w.Code, w.Body)
	}
	// Web-Oberfläche (Ingress) sieht dieselben Favoriten
	w = favAnfrage(s, "GET", "172.30.32.2", "", "")
	var st struct {
		Version   int
		Eintraege []map[string]any
	}
	json.Unmarshal(w.Body.Bytes(), &st)
	if st.Version != 1 || len(st.Eintraege) != 3 || st.Eintraege[1]["ordner"] != "Sport" {
		t.Fatalf("web: %+v", st)
	}
	// veraltete Basis → 409 mit aktuellem Stand
	w = favAnfrage(s, "PUT", "172.30.32.2", "", `{"basis":0,"eintraege":[]}`)
	if w.Code != http.StatusConflict || !strings.Contains(w.Body.String(), `"version":1`) || !strings.Contains(w.Body.String(), "Halle") {
		t.Fatalf("konflikt: %d %s", w.Code, w.Body)
	}
	// andere Geräte haben eigene Favoriten
	w = favAnfrage(s, "GET", npm, "CN=natalia,O=x", "")
	if !strings.Contains(w.Body.String(), `"version":0`) {
		t.Fatalf("natalia: %s", w.Body)
	}
}

func TestFavoritenNutzer(t *testing.T) {
	s := favServer(t)
	for _, f := range []struct{ von, cn string }{
		{"192.168.178.50", "CN=pixel8"}, // Kopf nur von NPM
		{npm, ""},                       // ohne Zertifikatsname
		{npm, "CN=../etc"},              // ungültiger Name
		{"172.30.32.1", ""},             // Host ohne WebVon
	} {
		if w := favAnfrage(s, "GET", f.von, f.cn, ""); w.Code != http.StatusForbidden {
			t.Errorf("%v: %d, erwartet 403", f, w.Code)
		}
	}
	s.Favoriten = nil
	if w := favAnfrage(s, "GET", npm, "CN=pixel8", ""); w.Code != http.StatusForbidden {
		t.Errorf("aus: %d", w.Code)
	}
}

func TestFavoritenUngueltig(t *testing.T) {
	s := favServer(t)
	for _, b := range []string{
		`{"basis":0}`,
		`{"basis":0,"eintraege":[{"name":"x"}]}`,
		`{"basis":0,"eintraege":[{"ordner":" "}]}`,
		`{"basis":0,"eintraege":[{"name":"x","lat":95,"lon":6}]}`,
		`{"basis":0,"eintraege":[{"name":"x","lat":50,"lon":6,"geheim":1}]}`,
		`{"basis":-1,"eintraege":[]}`,
	} {
		if w := favAnfrage(s, "PUT", npm, "CN=pixel8", b); w.Code != http.StatusBadRequest {
			t.Errorf("%s: %d", b, w.Code)
		}
	}
}
