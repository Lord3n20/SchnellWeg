package api

import (
	"encoding/json"
	"errors"
	"io/fs"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
)

// Favoriten je Gerät (D-57): Die App und die Web-Oberfläche gleichen die gemerkten Ziele über den Server ab. Wer
// fragt, sagt das Client-Zertifikat: NPM reicht seinen Namen (CN) im Kopf NutzerKopf weiter; die Web-Oberfläche
// (nur HA-Ingress, D-56) gilt als WebNutzer. Gespeichert wird je Name eine Datei mit Versionsnummer; ein Schreiben
// auf einer veralteten Version wird mit dem aktuellen Stand abgelehnt (409), die Geräte führen dann zusammen.

const (
	NutzerKopf    = "X-SchnellWeg-Nutzer"
	favMaxBytes   = 256 << 10
	favMaxEintrag = 500
)

var nutzerName = regexp.MustCompile(`^[a-z0-9_-]{1,32}$`)

type Favoriten struct {
	Ordner string // Ablage, eine JSON-Datei je Nutzer; "" = aus
	mu     sync.Mutex
}

type favStand struct {
	Version   int               `json:"version"`
	Eintraege []json.RawMessage `json:"eintraege"`
}

type favEintrag struct {
	Ordner *string  `json:"ordner,omitempty"`
	Art    string   `json:"art,omitempty"`
	Name   string   `json:"name,omitempty"`
	Detail string   `json:"detail,omitempty"`
	Lat    *float64 `json:"lat,omitempty"`
	Lon    *float64 `json:"lon,omitempty"`
}

// gueltig prüft einen Eintrag: Ordner-Überschrift oder Ort mit Namen und Koordinaten.
func (e favEintrag) gueltig() bool {
	if e.Ordner != nil {
		return strings.TrimSpace(*e.Ordner) != "" && len(*e.Ordner) <= 100 && e.Lat == nil && e.Name == ""
	}
	return e.Name != "" && len(e.Name) <= 200 && len(e.Detail) <= 300 && len(e.Art) <= 20 &&
		point{e.Lat, e.Lon}.ok()
}

// cnAus liest den CN aus einem Subjekt wie "CN=pixel8" oder "CN=pixel8,O=…" (nginx $ssl_client_s_dn).
func cnAus(dn string) string {
	for _, t := range strings.Split(dn, ",") {
		if k, v, ok := strings.Cut(strings.TrimSpace(t), "="); ok && strings.EqualFold(k, "CN") {
			return strings.ToLower(strings.TrimSpace(v))
		}
	}
	return ""
}

// nutzer bestimmt, wessen Favoriten gemeint sind; "" = unbekannt.
func (s *Server) nutzer(r *http.Request) string {
	if s.webErlaubt(r) {
		if nutzerName.MatchString(s.WebNutzer) {
			return s.WebNutzer
		}
		return ""
	}
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return ""
	}
	a, err := netip.ParseAddr(host)
	if err != nil {
		return ""
	}
	vertraut := false
	for _, p := range s.NutzerVon {
		if p.Contains(a.Unmap()) {
			vertraut = true
			break
		}
	}
	if !vertraut {
		return ""
	}
	if n := cnAus(r.Header.Get(NutzerKopf)); nutzerName.MatchString(n) {
		return n
	}
	return ""
}

func (f *Favoriten) pfad(n string) string { return filepath.Join(f.Ordner, n+".json") }

func (f *Favoriten) lesen(n string) (favStand, error) {
	st := favStand{Eintraege: []json.RawMessage{}}
	b, err := os.ReadFile(f.pfad(n))
	if errors.Is(err, fs.ErrNotExist) {
		return st, nil
	}
	if err != nil {
		return st, err
	}
	if err := json.Unmarshal(b, &st); err != nil {
		return st, err
	}
	if st.Eintraege == nil {
		st.Eintraege = []json.RawMessage{}
	}
	return st, nil
}

func (f *Favoriten) schreiben(n string, st favStand) error {
	if err := os.MkdirAll(f.Ordner, 0o700); err != nil {
		return err
	}
	b, err := json.Marshal(st)
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(f.Ordner, n+".*.tmp")
	if err != nil {
		return err
	}
	_, err = tmp.Write(b)
	if err2 := tmp.Close(); err == nil {
		err = err2
	}
	if err != nil {
		os.Remove(tmp.Name())
		return err
	}
	return os.Rename(tmp.Name(), f.pfad(n))
}

func (s *Server) favoritenLesen(w http.ResponseWriter, r *http.Request) {
	n := s.nutzer(r)
	if s.Favoriten == nil || n == "" {
		fail(w, http.StatusForbidden, "nutzer_unbekannt")
		return
	}
	s.Favoriten.mu.Lock()
	st, err := s.Favoriten.lesen(n)
	s.Favoriten.mu.Unlock()
	if err != nil {
		fail(w, http.StatusInternalServerError, "favoriten_lesen")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	json.NewEncoder(w).Encode(st)
}

type favPut struct {
	Basis     int               `json:"basis"`
	Eintraege []json.RawMessage `json:"eintraege"`
}

func (s *Server) favoritenSchreiben(w http.ResponseWriter, r *http.Request) {
	n := s.nutzer(r)
	if s.Favoriten == nil || n == "" {
		fail(w, http.StatusForbidden, "nutzer_unbekannt")
		return
	}
	var req favPut
	dec := json.NewDecoder(http.MaxBytesReader(w, r.Body, favMaxBytes))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil || req.Eintraege == nil || len(req.Eintraege) > favMaxEintrag || req.Basis < 0 {
		fail(w, http.StatusBadRequest, "anfrage_ungueltig")
		return
	}
	for _, raw := range req.Eintraege {
		var e favEintrag
		d := json.NewDecoder(strings.NewReader(string(raw)))
		d.DisallowUnknownFields()
		if d.Decode(&e) != nil || !e.gueltig() {
			fail(w, http.StatusBadRequest, "anfrage_ungueltig")
			return
		}
	}
	f := s.Favoriten
	f.mu.Lock()
	defer f.mu.Unlock()
	st, err := f.lesen(n)
	if err != nil {
		fail(w, http.StatusInternalServerError, "favoriten_lesen")
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	if req.Basis != st.Version {
		w.WriteHeader(http.StatusConflict)
		json.NewEncoder(w).Encode(map[string]any{"error": "konflikt", "version": st.Version, "eintraege": st.Eintraege})
		return
	}
	neu := favStand{Version: st.Version + 1, Eintraege: req.Eintraege}
	if err := f.schreiben(n, neu); err != nil {
		fail(w, http.StatusInternalServerError, "favoriten_schreiben")
		return
	}
	json.NewEncoder(w).Encode(map[string]any{"version": neu.Version})
}

// ParseNetze liest „a.b.c.d/n,…“ (auch einzelne Adressen); Ungültiges wird übergangen.
func ParseNetze(s string) []netip.Prefix {
	var out []netip.Prefix
	for _, t := range strings.Split(s, ",") {
		t = strings.TrimSpace(t)
		if t == "" {
			continue
		}
		if p, err := netip.ParsePrefix(t); err == nil {
			out = append(out, p.Masked())
		} else if a, err := netip.ParseAddr(t); err == nil {
			out = append(out, netip.PrefixFrom(a, a.BitLen()))
		}
	}
	return out
}
