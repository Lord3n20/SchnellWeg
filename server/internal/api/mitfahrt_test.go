package api

import (
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/Lord3n20/SchnellWeg/server/internal/raptor"
)

// Zug „RE“ nach Norden (3 Halte, je ~5,5 km in 5 min), Bus „33“ nach Osten (Halte ~700 m, je 2 min, alle 10 min).
func mitServer() (*Server, time.Time) {
	day := time.Date(2026, 10, 28, 0, 0, 0, 0, Berlin)
	tt := &raptor.Timetable{Stops: []raptor.Stop{
		{ID: "R0", Name: "Süd", Lat: 50.70, Lon: 6.00}, {ID: "R1", Name: "Mitte", Lat: 50.75, Lon: 6.00}, {ID: "R2", Name: "Nord", Lat: 50.80, Lon: 6.00},
		{ID: "B0", Name: "West", Lat: 50.90, Lon: 6.10}, {ID: "B1", Name: "Markt", Lat: 50.90, Lon: 6.11}, {ID: "B2", Name: "Ost", Lat: 50.90, Lon: 6.12},
	}}
	const acht = 8 * 3600
	tt.Routes = []raptor.Route{
		{Stops: []int32{0, 1, 2}, NTrips: 1, Trips: []raptor.TripInfo{{ID: "re", Line: "RE4", Headsign: "Nord"}},
			Arr: []int32{acht, acht + 300, acht + 600}, Dep: []int32{acht, acht + 300, acht + 600}},
		{Stops: []int32{3, 4, 5}, NTrips: 2, Trips: []raptor.TripInfo{{ID: "b1", Line: "33"}, {ID: "b2", Line: "33"}},
			Arr: []int32{acht, acht + 120, acht + 240, acht + 600, acht + 720, acht + 840},
			Dep: []int32{acht, acht + 120, acht + 240, acht + 600, acht + 720, acht + 840}},
	}
	s := &Server{WaitLimit: time.Second}
	s.Swap(NewPlan(tt, day, 1))
	return s, DayBase(day).Add(8 * time.Hour)
}

// fahrt erzeugt eine Spur: ab (lat, lon) zum Zeitpunkt t0 alle 5 s um (dLat, dLon) je Sekunde weiter, 45 s lang.
func mitSpur(lat, lon, dLat, dLon float64, t0 time.Time) string {
	var p []string
	for s := 0; s <= 45; s += 5 {
		p = append(p, fmt.Sprintf(`{"lat":%f,"lon":%f,"t":%d,"genau":10}`, lat+dLat*float64(s), lon+dLon*float64(s), t0.Unix()+int64(s)))
	}
	return "[" + strings.Join(p, ",") + "]"
}

func mit(t *testing.T, s *Server, body string) []mitFahrt {
	t.Helper()
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, httptest.NewRequest(http.MethodPost, "/v1/mitfahrt", strings.NewReader(body)))
	var r struct{ Fahrten []mitFahrt }
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &r) != nil {
		t.Fatalf("Code %d, %s", w.Code, w.Body)
	}
	return r.Fahrten
}

func TestMitfahrt(t *testing.T) {
	s, acht := mitServer()
	const zug = 0.05 / 300 // Grad Breite je Sekunde im Fahrplantempo
	const bus = 0.01 / 120 // Grad Länge je Sekunde
	min := func(m float64) time.Time { return acht.Add(time.Duration(m * float64(time.Minute))) }
	for name, c := range map[string]struct {
		spur  string
		trip  string // "" = nichts
		halt  int
		spaet int
	}{
		"Zug pünktlich":   {mitSpur(50.72, 6.00, zug, 0, min(2)), "re", 1, 0},
		"Zug 20 min spät": {mitSpur(50.72, 6.00, zug, 0, min(22)), "re", 1, 20},
		"Bus pünktlich":   {mitSpur(50.90, 6.105, 0, bus, min(1)), "b1", 1, 0},
		"Bus 2. Fahrt":    {mitSpur(50.90, 6.115, 0, bus, min(13)), "b2", 2, 0},
		"Gegenrichtung":   {mitSpur(50.78, 6.00, -zug, 0, min(2)), "", 0, 0},
		"Fußgänger":       {mitSpur(50.90, 6.105, 0, 1.3/70000, min(1)), "", 0, 0},
		"Stehen":          {mitSpur(50.90, 6.105, 0, 0, min(1)), "", 0, 0},
		"Auto abseits":    {mitSpur(50.85, 6.05, zug, 0, min(2)), "", 0, 0},
		"Auto auf Linie":  {mitSpur(50.90, 6.102, 0, 3*bus, min(1)), "", 0, 0},
		"zu früh":         {mitSpur(50.72, 6.00, zug, 0, min(-20)), "", 0, 0},
	} {
		got := mit(t, s, `{"spur":`+c.spur+`}`)
		if c.trip == "" {
			if len(got) != 0 {
				t.Errorf("%s: erwartet nichts, %d × %s", name, len(got), got[0].TripID)
			}
			continue
		}
		if len(got) == 0 || got[0].TripID != c.trip || got[0].Naechster != c.halt || got[0].Versp < c.spaet-1 || got[0].Versp > c.spaet+1 {
			t.Errorf("%s: %+v", name, got)
		}
	}
}

func TestMitfahrtManuellUndAuswahl(t *testing.T) {
	s, acht := mitServer()
	steht := fmt.Sprintf(`[{"lat":50.90,"lon":6.11,"t":%d,"genau":15}]`, acht.Unix()+750)
	got := mit(t, s, `{"manuell":true,"spur":`+steht+`}`)
	if len(got) != 2 || got[0].TripID != "b2" || got[1].TripID != "b1" { // beide möglich: b2 pünktlich, b1 10 min spät
		t.Fatalf("%+v", got)
	}
	if got = mit(t, s, `{"manuell":true,"trips":["b1"],"spur":`+steht+`}`); len(got) != 1 || got[0].TripID != "b1" {
		t.Fatalf("Auswahl: %+v", got)
	}
	if got = mit(t, s, `{"trip_id":"re"}`); len(got) != 1 || len(got[0].Halte) != 3 || got[0].Linie != "RE4" {
		t.Fatalf("Auffrischen: %+v", got)
	}
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, httptest.NewRequest(http.MethodPost, "/v1/mitfahrt", strings.NewReader(`{}`)))
	if w.Code != 400 {
		t.Fatalf("leer: %d", w.Code)
	}
}
