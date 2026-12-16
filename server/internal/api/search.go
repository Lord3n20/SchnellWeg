package api

import (
	"encoding/json"
	"math"
	"net/http"
	"time"
	"unicode/utf8"
)

type searchReq struct {
	Q string `json:"q"`
	N int    `json:"n"` // höchstens 20, Standard 10
	// Near: ungefährer Standort [Breite, Länge] (App rundet auf 0,05°), nahe Treffer zuerst; fehlt bei alten Apps.
	// Wird nur für die Wertung genutzt, nie protokolliert.
	Near []float64 `json:"near,omitempty"`
}

type searchHit struct {
	Kind   string  `json:"kind"` // adresse | strasse | ort | poi
	Name   string  `json:"name"`
	Detail string  `json:"detail,omitempty"`
	Lat    float64 `json:"lat"`
	Lon    float64 `json:"lon"`
}

// search sucht Adressen und Orte. Der Suchtext kommt im Body (nie in der URL) und wird nicht protokolliert;
// sortiert wird ohne Standort, die App ordnet bei Bedarf nach Entfernung.
func (s *Server) search(w http.ResponseWriter, r *http.Request) {
	ix := s.Geocode
	if ix == nil {
		fail(w, http.StatusServiceUnavailable, "suche_aus")
		return
	}
	var req searchReq
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil || utf8.RuneCountInString(req.Q) > 100 || req.N < 0 || req.N > 20 ||
		len(req.Near) != 0 && (len(req.Near) != 2 || math.Abs(req.Near[0]) > 90 || math.Abs(req.Near[1]) > 180) {
		fail(w, http.StatusBadRequest, "anfrage_ungueltig")
		return
	}
	if req.N == 0 {
		req.N = 10
	}
	t0 := time.Now()
	lat, lon := math.NaN(), math.NaN()
	if len(req.Near) == 2 {
		lat, lon = req.Near[0], req.Near[1]
	}
	hs := ix.SearchNear(req.Q, req.N, lat, lon)
	out := make([]searchHit, len(hs))
	for i, h := range hs {
		out[i] = searchHit{h.Kind, h.Name, h.Detail, h.Lat, h.Lon}
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	json.NewEncoder(w).Encode(map[string]any{"hits": out, "ms": float64(time.Since(t0).Microseconds()) / 1000})
}
