package api

import (
	"compress/gzip"
	"context"
	"encoding/json"
	"io"
	"net/http"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/Lord3n20/SchnellWeg/server/internal/raptor"
	"github.com/Lord3n20/SchnellWeg/server/internal/rt"
)

// rawID entfernt das Feed-Präfix ("0:") einer Halte- oder Fahrt-ID; der Echtzeit-Feed kennt nur die rohen IDs.
func rawID(id string) string {
	if _, r, ok := strings.Cut(id, ":"); ok {
		return r
	}
	return id
}

// tripIDs sammelt die rohen Fahrt-IDs eines Fahrplans für den Echtzeit-Filter.
func tripIDs(tt *raptor.Timetable) map[string]struct{} {
	m := map[string]struct{}{}
	for _, r := range tt.Routes {
		for _, t := range r.Trips {
			m[rawID(t.ID)] = struct{}{}
		}
	}
	return m
}

// live holt den Echtzeitstand für eine Anfrage (nil = nur Fahrplan). Wartet höchstens das Zeitbudget.
func (s *Server) live(ctx context.Context) *rt.Snapshot {
	if s.Live == nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, s.LiveWait)
	defer cancel()
	return s.Live.Get(ctx)
}

// tripLive liefert die Prognose einer Fahrt je Halt der Route (nil = keine Echtzeit für diese Fahrt).
type tripLive struct {
	canceled       bool
	gesehen        int // letzter Halt (Position in der Route), an dem der Feed die Fahrt beobachtet hat, -1 = keiner
	arr, dep       []int32
	known, skipped []bool
}

func (p *Plan) tripLive(snap *rt.Snapshot, ri, ti int32) *tripLive {
	if snap == nil {
		return nil
	}
	r := &p.TT.Routes[ri]
	info := r.Trips[ti]
	day := p.Day
	if info.PrevDay {
		day = day.AddDate(0, 0, -1)
	}
	t := snap.Trips[rt.TripKey{ID: rawID(info.ID), Date: day.Format("20060102")}]
	if t == nil {
		return nil
	}
	stops := make([]string, len(r.Stops))
	for i, s := range r.Stops {
		stops[i] = rawID(p.TT.Stops[s].ID)
	}
	tl := &tripLive{canceled: t.Canceled}
	tl.arr, tl.dep, tl.known, tl.skipped = t.Delays(stops)
	tl.gesehen = t.Gesehen(stops)
	return tl
}

// late sammelt die laut snap verspäteten Fahrten je Route für die Suche (D-15), einmal je Echtzeitstand.
func (p *Plan) late(snap *rt.Snapshot) map[int32][]raptor.LateTrip {
	if snap == nil {
		return nil
	}
	p.lateMu.Lock()
	defer p.lateMu.Unlock()
	if p.lateSnap == snap {
		return p.lateMap
	}
	heute, gestern := p.Day.Format("20060102"), p.Day.AddDate(0, 0, -1).Format("20060102")
	m := map[int32][]raptor.LateTrip{}
	for ri := range p.TT.Routes {
		for ti, info := range p.TT.Routes[ri].Trips {
			day := heute
			if info.PrevDay {
				day = gestern
			}
			if t := snap.Trips[rt.TripKey{ID: rawID(info.ID), Date: day}]; t == nil || t.Canceled {
				continue
			}
			tl := p.tripLive(snap, int32(ri), int32(ti))
			if slices.ContainsFunc(tl.dep, func(d int32) bool { return d > 0 }) {
				m[int32(ri)] = append(m[int32(ri)], raptor.LateTrip{Trip: int32(ti), Arr: tl.arr, Dep: tl.dep, Skip: tl.skipped, Seen: tl.gesehen})
			}
		}
	}
	p.lateSnap, p.lateMap = snap, m
	return m
}

// liveOut sind die Echtzeitfelder einer Abfahrt oder eines Fahrtabschnitts; ohne Prognose bleiben sie leer.
type liveOut struct {
	DepRT    *time.Time `json:"dep_rt,omitempty"` // erwartete Abfahrt
	ArrRT    *time.Time `json:"arr_rt,omitempty"` // erwartete Ankunft
	Canceled bool       `json:"canceled,omitempty"`
	Skipped  bool       `json:"skipped,omitempty"` // Halt entfällt
}

// annotate ergänzt die Fahrtabschnitte um Prognosen und markiert gefährdete Umstiege: Kommt die Fahrt laut
// Prognose später an, als die nächste (prognostiziert) abfährt, abzüglich Fußweg, gilt der Anschluss als
// gefährdet. Die Suche selbst kennt
// nur Verspätungen (late), keine Ausfälle (D-15); die App zeigt die Warnung.
func (p *Plan) annotate(snap *rt.Snapshot, j raptor.Journey, out *journeyOut) {
	if snap == nil {
		return
	}
	base := DayBase(p.Day)
	at := func(sec int32) *time.Time { t := base.Add(time.Duration(sec) * time.Second); return &t }
	var lastArr int32 = -1 // prognostizierte Ankunft der vorigen Fahrt
	var walk int32         // Fußweg seitdem
	for i, l := range j.Legs {
		lo := &out.Legs[i]
		if l.Kind != raptor.Ride {
			walk += l.Arr - l.Dep
			continue
		}
		r := &p.TT.Routes[l.Route]
		from, to := stopPos(r, l.From, 0), int32(-1)
		if from >= 0 {
			to = stopPos(r, l.To, from+1)
		}
		dep, arr := l.Dep, l.Arr
		if tl := p.tripLive(snap, l.Route, l.Trip); tl != nil && from >= 0 && to >= 0 {
			out.RT = true
			lo.Canceled = tl.canceled
			lo.Skipped = tl.skipped[from] || tl.skipped[to]
			if tl.known[from] {
				dep += tl.dep[from]
				lo.DepRT = at(dep)
			}
			if tl.known[to] {
				arr += tl.arr[to]
				lo.ArrRT = at(arr)
			}
		}
		if lo.Canceled || lo.Skipped {
			out.Risk = "ausfall"
		} else if lastArr >= 0 && lastArr+walk > dep && out.Risk == "" {
			out.Risk = "anschluss"
			lo.Risk = true
		}
		lastArr, walk = arr, 0
	}
	// erwartete Ankunft am Ziel: letzte Fahrt + restlicher Fußweg
	if lastArr >= 0 && out.RT {
		t := *at(lastArr + walk)
		out.ArrRT = &t
	}
}

// stopPos sucht Halt s in der Route ab Position from (Routen können einen Halt mehrfach anfahren).
func stopPos(r *raptor.Route, s, from int32) int32 {
	for i := from; i < int32(len(r.Stops)); i++ {
		if r.Stops[i] == s {
			return i
		}
	}
	return -1
}

type depReq struct {
	Stops []string   `json:"stops"` // Halte-IDs wie in /v1/stops
	Time  *time.Time `json:"time"`
	N     int        `json:"n"` // Abfahrten je Halt, Standard 3
	// Fernbus: auch Fahrten mit eigenem Ticket (FlixBus …, D-62); sonst ausgeblendet
	Fernbus bool `json:"fernbus"`
}

type depOut struct {
	Line     string    `json:"line"`
	Headsign string    `json:"headsign,omitempty"`
	Dep      time.Time `json:"dep"`
	TripID   string    `json:"trip_id"`
	Fern     bool      `json:"fern,omitempty"`
	Eigen    bool      `json:"eigen,omitempty"` // eigenes Ticket (D-62)
	liveOut
	delay int32 // zum Sortieren
}

const (
	maxDepStops = 30
	depWindow   = 2 * time.Hour
	depBack     = 30 * time.Minute // verspätete Fahrten mit früherer Planzeit noch zeigen
	// Nachlauf nach der erwarteten Abfahrt (D-55): Der Feed kennt nur die Verspätung am zuletzt passierten Halt und
	// meldet oft minutenlang nichts Neues; wird der Bus unterwegs langsamer, wäre er sonst weg, bevor er ankommt.
	nachlaufVor  = 5 * time.Minute // Fahrt noch nicht an diesem Halt gesehen: höchstens so lange über die Prognose hinaus
	nachlaufPlan = 2 * time.Minute // ohne Echtzeit nach der Planzeit
	nachlaufNach = time.Minute     // schon an diesem Halt oder danach gesehen
)

// departures liefert je Halt die nächsten Abfahrten (Fahrplan + Echtzeit). Der Server sieht nur Halte-IDs,
// nie einen Standort: welche Halte in der Nähe liegen, bestimmt die App aus /v1/stops.
func (s *Server) departures(w http.ResponseWriter, r *http.Request) {
	p := s.Current()
	if p == nil {
		fail(w, http.StatusServiceUnavailable, "fahrplan_laedt")
		return
	}
	var req depReq
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil || len(req.Stops) == 0 || len(req.Stops) > maxDepStops || req.N < 0 || req.N > 10 {
		fail(w, http.StatusBadRequest, "anfrage_ungueltig")
		return
	}
	if req.N == 0 {
		req.N = 3
	}
	now := time.Now()
	if req.Time != nil {
		now = *req.Time
	}
	base := DayBase(p.Day)
	t0 := int32(now.Sub(base) / time.Second)
	if t0 < 0 || t0 >= 24*3600 {
		fail(w, http.StatusUnprocessableEntity, "anderer_betriebstag")
		return
	}
	snap := s.live(r.Context())
	tt := p.TT
	out := map[string][]depOut{}
	for _, id := range req.Stops {
		si, ok := tt.StopIndex[id]
		if !ok {
			out[id] = []depOut{} // unbekannt (anderer Fahrplanstand); nie null: ältere Apps brechen daran ab
			continue
		}
		list := p.stopDeps(snap, si, base, t0, req.Fernbus)
		if len(list) > req.N {
			list = list[:req.N]
		}
		out[id] = list
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	json.NewEncoder(w).Encode(map[string]any{"departures": out, "rt": snap != nil})
}

// stopDeps liefert die Abfahrten eines Halts im Zeitfenster um t0 (Fahrplan + Echtzeit, mit Nachlauf), sortiert
// nach erwarteter Zeit. Fahrten mit eigenem Ticket (D-62) nur mit fernbus.
func (p *Plan) stopDeps(snap *rt.Snapshot, si int32, base time.Time, t0 int32, fernbus bool) []depOut {
	tt := p.TT
	list := []depOut{} // auch ohne Abfahrt im Zeitfenster eine Liste, nie null
	for k, ri := range tt.StopRoutes[si] {
		rr := &tt.Routes[ri]
		pos := tt.StopPos[si][k]
		if int(pos) == len(rr.Stops)-1 || rr.Eigen && !fernbus {
			continue // Endhalt: keine Abfahrt; eigenes Ticket nur auf Wunsch
		}
		n := len(rr.Stops)
		for ti := 0; ti < rr.NTrips; ti++ {
			dep := rr.Dep[ti*n+int(pos)]
			if dep < t0-int32(depBack/time.Second) || dep > t0+int32(depWindow/time.Second) {
				continue
			}
			info := rr.Trips[ti]
			d := depOut{Line: info.Line, Headsign: info.Headsign, Dep: base.Add(time.Duration(dep) * time.Second),
				TripID: info.ID, Fern: rr.Fern, Eigen: rr.Eigen}
			exp, nachlauf := dep, nachlaufPlan
			if tl := p.tripLive(snap, ri, int32(ti)); tl != nil {
				d.Canceled, d.Skipped = tl.canceled, tl.skipped[pos]
				if tl.known[pos] {
					exp += tl.dep[pos]
					e := base.Add(time.Duration(exp) * time.Second)
					d.DepRT, d.delay = &e, tl.dep[pos]
					nachlauf = nachlaufNach
					if tl.gesehen < int(pos) {
						nachlauf = nachlaufVor
					}
				}
			}
			if exp+int32(nachlauf/time.Second) < t0 && (!d.Canceled || d.DepRT == nil) {
				continue // schon weg (Prognose bzw. Planzeit plus Nachlauf vorbei)
			}
			list = append(list, d)
		}
	}
	sort.Slice(list, func(a, b int) bool {
		ea, eb := list[a].Dep.Add(time.Duration(list[a].delay)*time.Second), list[b].Dep.Add(time.Duration(list[b].delay)*time.Second)
		return ea.Before(eb)
	})
	return list
}

// stops liefert alle Halte mit Abfahrten als [id, name, lat, lon] für die Halte-Datenbank der App. Ändert sich
// nur mit dem Fahrplan; ETag = Ladezeitpunkt des Fahrplans.
func (s *Server) stops(w http.ResponseWriter, r *http.Request) {
	p := s.Current()
	if p == nil {
		fail(w, http.StatusServiceUnavailable, "fahrplan_laedt")
		return
	}
	etag := `"` + p.Loaded.UTC().Format("20060102T150405") + `"`
	w.Header().Set("ETag", etag)
	if r.Header.Get("If-None-Match") == etag {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	rows := make([][4]any, 0, len(p.TT.Stops))
	for i, st := range p.TT.Stops {
		if len(p.TT.StopRoutes[i]) == 0 {
			continue
		}
		rows = append(rows, [4]any{st.ID, st.Name, round6(st.Lat), round6(st.Lon)})
	}
	w.Header().Set("Content-Type", "application/json")
	var out io.Writer = w
	// Mit dem NRW-Fahrplan (D-24) ~6 MB JSON; gzip macht etwa ein Viertel daraus. Selten abgerufen (ETag).
	if strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
		w.Header().Set("Content-Encoding", "gzip")
		w.Header().Add("Vary", "Accept-Encoding")
		z, _ := gzip.NewWriterLevel(w, gzip.BestSpeed)
		defer z.Close()
		out = z
	}
	json.NewEncoder(out).Encode(map[string]any{"day": p.Day.Format("2006-01-02"), "stops": rows})
}

func round6(x float64) float64 { return float64(int64(x*1e6+0.5*sign(x))) / 1e6 }

func sign(x float64) float64 {
	if x < 0 {
		return -1
	}
	return 1
}

// liveStatus beschreibt den Echtzeitstand für /v1/status, ohne einen Abruf auszulösen.
func (s *Server) liveStatus() map[string]any {
	if s.Live == nil {
		return map[string]any{"on": false}
	}
	m := map[string]any{"on": true, "error": s.Live.LastErr()}
	if snap := s.Live.Peek(); snap != nil {
		m["fetched"] = snap.Fetched.Format(time.RFC3339)
		m["feed"] = snap.FeedTime.Format(time.RFC3339)
		m["trips"] = len(snap.Trips)
	}
	return m
}
