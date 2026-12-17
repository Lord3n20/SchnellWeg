package api

import (
	"embed"
	"encoding/json"
	"io/fs"
	"math"
	"net"
	"net/http"
	"regexp"
	"sort"
	"strings"
	"time"

	"github.com/Lord3n20/SchnellWeg/server/internal/rt"
)

// Web-Oberfläche (D-56): schlanke Fassung der App im Browser, nur als Home-Assistant-Panel (Ingress).
// Ausgeliefert wird sie nur an die Ingress-Adresse des Supervisors (WebVon), nicht über NPM; damit sieht sie
// nur, wer in HA angemeldet ist und das Panel öffnen darf, und der Wohnort (WebZuhause) bleibt intern.

//go:embed web
var webFiles embed.FS

// webErlaubt prüft, ob die Anfrage direkt vom Ingress-Proxy kommt.
func (s *Server) webErlaubt(r *http.Request) bool {
	if len(s.WebVon) == 0 {
		return false
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return false
	}
	for _, v := range s.WebVon {
		if host == v {
			return true
		}
	}
	return false
}

func (s *Server) webHandler() http.Handler {
	sub, _ := fs.Sub(webFiles, "web")
	files := http.FileServerFS(sub)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !s.webErlaubt(r) {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Cache-Control", "no-cache")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		if r.URL.Path == "/web/vor-der-tuer.json" {
			s.vorDerTuer(w, r)
			return
		}
		if r.URL.Path == "/web/einstellungen.json" {
			w.Header().Set("Content-Type", "application/json")
			out := map[string]any{}
			if s.WebZuhause != nil {
				out["zuhause"] = s.WebZuhause
			}
			json.NewEncoder(w).Encode(out)
			return
		}
		r2 := r.Clone(r.Context())
		r2.URL.Path = strings.TrimPrefix(r.URL.Path, "/web")
		if r2.URL.Path == "" || r.URL.Path == "/" {
			r2.URL.Path = "/"
		}
		files.ServeHTTP(w, r2)
	})
}

// ParseZuhause liest "Breite,Länge"; leer oder ungültig = nil.
func ParseZuhause(s string) []float64 {
	var p point
	a, b, ok := strings.Cut(strings.TrimSpace(s), ",")
	if !ok {
		return nil
	}
	var lat, lon float64
	if json.Unmarshal([]byte(strings.TrimSpace(a)), &lat) != nil || json.Unmarshal([]byte(strings.TrimSpace(b)), &lon) != nil {
		return nil
	}
	p.Lat, p.Lon = &lat, &lon
	if !p.ok() {
		return nil
	}
	return []float64{lat, lon}
}

// Halte „vor der Tür“ für Home Assistant (Kartenansicht): Halte bis vorDerTuerM um WebZuhause, nach Anzeigenamen
// gebündelt (beide Richtungen), je Halt die nächsten Abfahrten. Nur für WebVon, wie die übrige Web-Oberfläche.
// Löst nie selbst einen Echtzeit-Abruf aus.
const (
	vorDerTuerM = 320
	vorDerTuerN = 6
	// so alt darf der vorhandene Echtzeitstand für die HA-Sensoren sein
	vorDerTuerRT = 5 * time.Minute
)

var steigZusatz = regexp.MustCompile(`(?i)\s+(sw|lw)$`)

func anzeigeName(n string) string {
	return strings.TrimPrefix(steigZusatz.ReplaceAllString(n, ""), "Aachen ")
}

type halteGruppe struct {
	Name      string   `json:"name"`
	Lat       float64  `json:"latitude"` // Namen wie in HA, damit die Kartenansicht die Halte zeigt
	Lon       float64  `json:"longitude"`
	M         int      `json:"m"`
	Abfahrten []depOut `json:"abfahrten"`
	idx       []int32
}

func luftlinie(lat1, lon1, lat2, lon2 float64) float64 {
	k := math.Pi / 180
	x := (lon2 - lon1) * k * math.Cos((lat1+lat2)/2*k)
	y := (lat2 - lat1) * k
	return math.Hypot(x, y) * 6371000
}

func (s *Server) vorDerTuer(w http.ResponseWriter, r *http.Request) {
	p := s.Current()
	if p == nil {
		fail(w, http.StatusServiceUnavailable, "fahrplan_laedt")
		return
	}
	if s.WebZuhause == nil {
		fail(w, http.StatusNotFound, "zuhause_fehlt")
		return
	}
	z := s.WebZuhause
	tt := p.TT
	gruppen := map[string]*halteGruppe{}
	for i, st := range tt.Stops {
		if len(tt.StopRoutes[i]) == 0 {
			continue
		}
		m := luftlinie(z[0], z[1], st.Lat, st.Lon)
		if m > vorDerTuerM {
			continue
		}
		name := anzeigeName(st.Name)
		g := gruppen[name]
		if g == nil {
			g = &halteGruppe{Name: name, M: math.MaxInt}
			gruppen[name] = g
		}
		if int(m) < g.M {
			g.M, g.Lat, g.Lon = int(m), round6(st.Lat), round6(st.Lon)
		}
		g.idx = append(g.idx, int32(i))
	}
	now := time.Now()
	base := DayBase(p.Day)
	t0 := int32(now.Sub(base) / time.Second)
	// Echtzeit nur, wenn gerade ohnehin ein frischer Stand da ist (App oder Web offen): HA fragt rund um die Uhr,
	// ein eigener Abruf wären ~9 MB je Minute (D-05). Sonst Fahrplan.
	var snap *rt.Snapshot
	if s.Live != nil {
		if sn := s.Live.Peek(); sn != nil && time.Since(sn.Fetched) <= vorDerTuerRT {
			snap = sn
		}
	}
	out := make([]*halteGruppe, 0, len(gruppen))
	for _, g := range gruppen {
		seen := map[string]bool{}
		g.Abfahrten = []depOut{}
		for _, si := range g.idx {
			for _, d := range p.stopDeps(snap, si, base, t0, false) {
				if !seen[d.TripID] {
					seen[d.TripID] = true
					g.Abfahrten = append(g.Abfahrten, d)
				}
			}
		}
		sort.SliceStable(g.Abfahrten, func(a, b int) bool {
			ea := g.Abfahrten[a].Dep.Add(time.Duration(g.Abfahrten[a].delay) * time.Second)
			eb := g.Abfahrten[b].Dep.Add(time.Duration(g.Abfahrten[b].delay) * time.Second)
			return ea.Before(eb)
		})
		if len(g.Abfahrten) > vorDerTuerN {
			g.Abfahrten = g.Abfahrten[:vorDerTuerN]
		}
		out = append(out, g)
	}
	sort.Slice(out, func(a, b int) bool { return out[a].M < out[b].M })
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	json.NewEncoder(w).Encode(map[string]any{"halte": out, "rt": snap != nil})
}
