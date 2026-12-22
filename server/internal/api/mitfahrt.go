package api

// Mitfahren (D-64): Welche Fahrt passt zu einer kurzen GPS-Spur und dem Fahrplan? Die Spur steht nur im
// Request-Body und wird weder gespeichert noch protokolliert.

import (
	"cmp"
	"encoding/json"
	"math"
	"net/http"
	"slices"
	"time"

	"github.com/Lord3n20/SchnellWeg/server/internal/raptor"
	"github.com/Lord3n20/SchnellWeg/server/internal/rt"
)

const (
	mitFrueh   = -180.0  // s: so viel früher als der Fahrplan darf man an einer Stelle sein
	mitSpaet   = 3600.0  // s: größte erkannte Verspätung
	mitStreu   = 150.0   // s: so weit darf die Verspätung innerhalb der Spur schwanken
	mitTempo   = 3.0     // m/s: ohne „Ich sitze drin“ muss man sich mindestens so schnell bewegen …
	mitDauer   = 30.0    // s: … und zwar so lange
	mitMaxTol  = 2000.0  // m: Luftlinie zwischen zwei Halten, mehr Abstand gilt nie
	mitMax     = 5       // Kandidaten
	mitMeterGr = 111320. // m je Breitengrad
)

type spurPunkt struct {
	Lat   float64 `json:"lat"`
	Lon   float64 `json:"lon"`
	T     float64 `json:"t"` // Unix-Sekunden
	Genau float64 `json:"genau"`
}

type mitReq struct {
	Spur    []spurPunkt `json:"spur"`
	Manuell bool        `json:"manuell"` // Knopf „Ich sitze drin“: auch im Stand
	Trips   []string    `json:"trips"`   // nur diese Fahrten (gewählte Route)
	TripID  string      `json:"trip_id"` // nur auffrischen, ohne Spur
}

type mitHalt struct {
	ID        string     `json:"id"`
	Name      string     `json:"name"`
	An        time.Time  `json:"an"`
	Ab        time.Time  `json:"ab"`
	AnRT      *time.Time `json:"an_rt,omitempty"`
	AbRT      *time.Time `json:"ab_rt,omitempty"`
	Entfaellt bool       `json:"entfaellt,omitempty"`
}

type mitFahrt struct {
	TripID    string    `json:"trip_id"`
	Linie     string    `json:"linie"`
	Ziel      string    `json:"ziel"`
	Versp     int       `json:"versp"` // Minuten, laut Echtzeit, sonst aus der Spur
	RT        bool      `json:"rt"`
	Faellt    bool      `json:"faellt_aus,omitempty"`
	Halte     []mitHalt `json:"halte"`
	Naechster int       `json:"naechster"` // Index in halte
	score     float64
}

// lot: Abstand von p zur Strecke a–b in Metern, Anteil entlang der Strecke und deren Länge.
func lot(p spurPunkt, a, b raptor.Stop) (d, f, l float64) {
	mLon := mitMeterGr * math.Cos(p.Lat*math.Pi/180)
	ax, ay := (a.Lon-p.Lon)*mLon, (a.Lat-p.Lat)*mitMeterGr
	dx, dy := (b.Lon-a.Lon)*mLon, (b.Lat-a.Lat)*mitMeterGr
	l = math.Hypot(dx, dy)
	if l > 0 {
		f = max(0, min(1, -(ax*dx+ay*dy)/(l*l)))
	}
	return math.Hypot(ax+f*dx, ay+f*dy), f, l
}

type ort struct {
	seg        int
	f, d, lang float64
}

// mitAufRoute legt die Spur auf die Haltefolge: jüngster Punkt zuerst, ältere nie weiter vorn (Richtung). start ist
// der Abschnitt des jüngsten Punkts; false, wenn ein älterer Punkt nicht dazu passt.
func mitAufRoute(tt *raptor.Timetable, r *raptor.Route, spur []spurPunkt, start ort) ([]ort, bool) {
	out := make([]ort, len(spur))
	out[len(spur)-1] = start
	for k := len(spur) - 2; k >= 0; k-- {
		p, next := spur[k], out[k+1]
		best := ort{seg: -1, d: math.Inf(1)}
		for i := next.seg; i >= 0 && i >= next.seg-3; i-- {
			d, f, l := lot(p, tt.Stops[r.Stops[i]], tt.Stops[r.Stops[i+1]])
			if i == next.seg && f > next.f {
				if (f-next.f)*l > 50+p.Genau { // lief rückwärts: Gegenrichtung
					continue
				}
				f = next.f
			}
			if d <= toleranz(l, p.Genau) && d < best.d {
				best = ort{i, f, d, l}
			}
		}
		if best.seg < 0 {
			return nil, false
		}
		out[k] = best
	}
	return out, true
}

func toleranz(l, genau float64) float64 { return min(mitMaxTol, max(150, 0.15*l)) + min(genau, 100) }

// planZeit ist die Fahrplanzeit (Sekunden) der Fahrt ti an der Stelle o.
func planZeit(r *raptor.Route, ti int, o ort) float64 {
	row := ti * len(r.Stops)
	dep, arr := float64(r.Dep[row+o.seg]), float64(r.Arr[row+o.seg+1])
	return dep + o.f*(arr-dep)
}

// mitSuche sucht zu einer Spur (Zeiten in Sekunden ab DayBase) passende Fahrten, die beste zuerst.
func (p *Plan) mitSuche(snap *rt.Snapshot, spur []spurPunkt, manuell bool, nur []string) []mitFahrt {
	erst, jetzt := spur[0], spur[len(spur)-1]
	dt := jetzt.T - erst.T
	weg, _, _ := lot(jetzt, raptor.Stop{Lat: erst.Lat, Lon: erst.Lon}, raptor.Stop{Lat: erst.Lat, Lon: erst.Lon})
	if !manuell && (dt < mitDauer || weg/dt < mitTempo) {
		return nil
	}
	tt := p.TT
	var out []mitFahrt
	gesehen := map[string]int{} // Fahrt → Index in out
	for ri := range tt.Routes {
		r := &tt.Routes[ri]
		for i := 0; i+1 < len(r.Stops); i++ {
			a, b := tt.Stops[r.Stops[i]], tt.Stops[r.Stops[i+1]]
			// grobes Vorsieb (0,03° ≥ mitMaxTol), die meisten Abschnitte sind weit weg
			if jetzt.Lat < min(a.Lat, b.Lat)-0.03 || jetzt.Lat > max(a.Lat, b.Lat)+0.03 ||
				jetzt.Lon < min(a.Lon, b.Lon)-0.04 || jetzt.Lon > max(a.Lon, b.Lon)+0.04 {
				continue
			}
			d, f, l := lot(jetzt, a, b)
			if d > toleranz(l, jetzt.Genau) {
				continue
			}
			orte, ok := mitAufRoute(tt, r, spur, ort{i, f, d, l})
			if !ok {
				continue
			}
			for ti, info := range r.Trips {
				if nur != nil && !slices.ContainsFunc(nur, func(id string) bool { return rawID(id) == rawID(info.ID) }) {
					continue
				}
				// schneller Ausschluss über den jüngsten Punkt
				delay := jetzt.T - planZeit(r, ti, orte[len(orte)-1])
				if delay < mitFrueh || delay > mitSpaet {
					continue
				}
				lo, hi, abst := delay, delay, 0.0
				for k, o := range orte {
					v := spur[k].T - planZeit(r, ti, o)
					lo, hi = min(lo, v), max(hi, v)
					abst += o.d / float64(len(orte))
				}
				aelteste := erst.T - planZeit(r, ti, orte[0])
				// Deutlich schneller als der Fahrplan (Verspätung schrumpft rasant): eher ein Auto.
				if hi-lo > mitStreu || !manuell && delay-aelteste < -max(30, 0.4*dt) {
					continue
				}
				f := p.mitFahrtOut(snap, int32(ri), int32(ti))
				if f.Faellt {
					continue
				}
				f.Naechster = i + 1
				erwartet, strafe := 0.0, 30.0
				if rtAb := f.Halte[i].AbRT; rtAb != nil {
					erwartet, strafe = rtAb.Sub(f.Halte[i].Ab).Seconds(), 0
				} else {
					f.Versp = int(math.Round(delay / 60))
				}
				if rtAn := f.Halte[i+1].AnRT; rtAn != nil && strafe > 0 {
					erwartet, strafe = rtAn.Sub(f.Halte[i+1].An).Seconds(), 0
				}
				if f.RT {
					f.Versp = int(math.Round(erwartet / 60))
				}
				f.score = math.Abs(delay-erwartet) + strafe + abst/5
				if k, da := gesehen[f.TripID]; da {
					if f.score < out[k].score {
						out[k] = f
					}
					continue
				}
				gesehen[f.TripID] = len(out)
				out = append(out, f)
			}
		}
	}
	slices.SortStableFunc(out, func(a, b mitFahrt) int { return cmp.Compare(a.score, b.score) })
	return out[:min(len(out), mitMax)]
}

// mitFahrtOut ist die ganze Fahrt mit allen Halten, Plan- und Echtzeit.
func (p *Plan) mitFahrtOut(snap *rt.Snapshot, ri, ti int32) mitFahrt {
	r := &p.TT.Routes[ri]
	info := r.Trips[ti]
	base := DayBase(p.Day)
	at := func(sec int32) time.Time { return base.Add(time.Duration(sec) * time.Second) }
	tl := p.tripLive(snap, ri, ti)
	f := mitFahrt{TripID: info.ID, Linie: info.Line, Ziel: info.Headsign, RT: tl != nil, Faellt: tl != nil && tl.canceled}
	row := int(ti) * len(r.Stops)
	for i, s := range r.Stops {
		h := mitHalt{ID: p.TT.Stops[s].ID, Name: p.TT.Stops[s].Name, An: at(r.Arr[row+i]), Ab: at(r.Dep[row+i])}
		if tl != nil {
			h.Entfaellt = tl.skipped[i]
			if tl.known[i] {
				an, ab := at(r.Arr[row+i]+tl.arr[i]), at(r.Dep[row+i]+tl.dep[i])
				h.AnRT, h.AbRT = &an, &ab
			}
		}
		f.Halte = append(f.Halte, h)
	}
	return f
}

// mitEine frischt eine bekannte Fahrt auf (keine Spur, kein Standort).
func (p *Plan) mitEine(snap *rt.Snapshot, id string, now time.Time) []mitFahrt {
	for ri := range p.TT.Routes {
		for ti, info := range p.TT.Routes[ri].Trips {
			if rawID(info.ID) != rawID(id) {
				continue
			}
			f := p.mitFahrtOut(snap, int32(ri), int32(ti))
			f.Naechster = len(f.Halte) - 1
			for i, h := range f.Halte {
				an := h.An
				if h.AnRT != nil {
					an = *h.AnRT
					if f.Versp == 0 {
						f.Versp = int(math.Round(an.Sub(h.An).Minutes()))
					}
				}
				if !an.Before(now) {
					f.Naechster = i
					if h.AnRT != nil {
						f.Versp = int(math.Round(an.Sub(h.An).Minutes()))
					}
					break
				}
			}
			return []mitFahrt{f}
		}
	}
	return nil
}

func (s *Server) mitfahrt(w http.ResponseWriter, r *http.Request) {
	var req mitReq
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 16384))
	dec.DisallowUnknownFields()
	ok := dec.Decode(&req) == nil && len(req.Spur) <= 120 && len(req.Trips) <= 20 && (req.TripID != "") != (len(req.Spur) > 0)
	for _, q := range req.Spur {
		ok = ok && q.Lat >= -90 && q.Lat <= 90 && q.Lon >= -180 && q.Lon <= 180 && q.Genau >= 0
	}
	if !ok {
		fail(w, http.StatusBadRequest, "anfrage_ungueltig")
		return
	}
	p := s.Current()
	if p == nil {
		fail(w, http.StatusServiceUnavailable, "fahrplan_laedt")
		return
	}
	snap := s.live(r.Context())
	var out []mitFahrt
	if req.TripID != "" {
		out = p.mitEine(snap, req.TripID, time.Now())
	} else {
		slices.SortStableFunc(req.Spur, func(a, b spurPunkt) int { return cmp.Compare(a.T, b.T) })
		base := float64(DayBase(p.Day).Unix())
		for i := range req.Spur {
			req.Spur[i].T -= base
		}
		if t := req.Spur[len(req.Spur)-1].T; t < 0 || t >= 24*3600 {
			fail(w, http.StatusUnprocessableEntity, "anderer_betriebstag")
			return
		}
		out = p.mitSuche(snap, req.Spur, req.Manuell, req.Trips)
	}
	if out == nil {
		out = []mitFahrt{}
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	json.NewEncoder(w).Encode(map[string]any{"fahrten": out})
}
