package karte

import (
	"bufio"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log"
	"math"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"sync"
	"syscall"
	"time"
)

// Regionen laden (D-59): der Server schneidet sich die Regionen selbst aus dem neuesten Protomaps-Build
// (HTTP-Range, nur die Kacheln im Rechteck bis zur Zoomstufe der Region) und schreibt eine eigene
// PMTiles-Datei. Eine Region nach der anderen, im Hintergrund.

// UserAgent für Abrufe bei Protomaps.
var UserAgent = "SchnellWeg-routing-core (+https://github.com/Lord3n20/SchnellWeg)"

type ladeStand struct {
	Status      string    `json:"status"` // wartet | laedt | fehler
	Fortschritt float64   `json:"fortschritt"`
	Fehler      string    `json:"fehler,omitempty"`
	Seit        time.Time `json:"seit"`
}

// RegionStatus für GET /v1/karte/regionen.
type RegionStatus struct {
	Region
	Status      string     `json:"status"` // da | fehlt | wartet | laedt | fehler
	Fortschritt float64    `json:"fortschritt,omitempty"`
	Bytes       int64      `json:"bytes,omitempty"`
	Stand       *time.Time `json:"stand,omitempty"`
	Fehler      string     `json:"fehler,omitempty"`
}

func (b *Bestand) Status() []RegionStatus {
	b.init()
	b.mu.Lock()
	defer b.mu.Unlock()
	out := make([]RegionStatus, 0, len(Regionen))
	for _, r := range Regionen {
		s := RegionStatus{Region: r, Status: "fehlt"}
		if d := b.offen[r.ID]; d != nil {
			s.Status = "da"
			t := d.stand.UTC().Truncate(time.Second)
			s.Stand = &t
			if st, err := os.Stat(d.pfad); err == nil {
				s.Bytes = st.Size()
			}
		}
		if l := b.laden[r.ID]; l != nil {
			if l.Status != "fehler" || s.Status != "da" {
				s.Status = l.Status
			}
			s.Fortschritt, s.Fehler = l.Fortschritt, l.Fehler
		}
		out = append(out, s)
	}
	return out
}

// Anfordern stellt eine Region zum Laden ein; false, wenn sie unbekannt ist.
func (b *Bestand) Anfordern(id string) bool {
	b.init()
	if _, ok := regionNach(id); !ok {
		return false
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if l := b.laden[id]; l != nil && l.Status != "fehler" {
		return true // wartet oder lädt schon
	}
	b.laden[id] = &ladeStand{Status: "wartet", Seit: time.Now()}
	select {
	case b.schlange <- id:
	default:
		b.laden[id] = &ladeStand{Status: "fehler", Fehler: "Warteschlange voll", Seit: time.Now()}
	}
	return true
}

// Starte arbeitet die Warteschlange ab und stellt fehlende oder veraltete Vorab-Regionen ein.
func (b *Bestand) Starte(ctx context.Context) {
	b.init()
	if b.Quelle == "" || b.Ordner == "" {
		return
	}
	if err := os.MkdirAll(b.Ordner, 0o755); err != nil {
		log.Printf("karte: %v", err)
		return
	}
	// Reste abgebrochener Downloads weg
	if m, _ := filepath.Glob(filepath.Join(b.Ordner, "*.part")); m != nil {
		for _, p := range m {
			os.Remove(p)
		}
	}
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case id := <-b.schlange:
				b.ladeRegion(ctx, id)
			}
		}
	}()
	go func() {
		for {
			for _, r := range Regionen {
				if !r.Vorab {
					continue
				}
				d := b.datei(r.ID)
				if d == nil || (b.Tage > 0 && time.Since(d.stand) > time.Duration(b.Tage)*24*time.Hour) {
					b.Anfordern(r.ID)
				}
			}
			select {
			case <-ctx.Done():
				return
			case <-time.After(6 * time.Hour):
			}
		}
	}()
}

func (b *Bestand) setze(id string, f func(*ladeStand)) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if l := b.laden[id]; l != nil {
		f(l)
	}
}

func (b *Bestand) ladeRegion(ctx context.Context, id string) {
	r, _ := regionNach(id)
	b.setze(id, func(l *ladeStand) { l.Status, l.Seit = "laedt", time.Now() })
	t := time.Now()
	n, err := b.schneide(ctx, r, func(f float64) { b.setze(id, func(l *ladeStand) { l.Fortschritt = f }) })
	if err != nil {
		log.Printf("karte: Region %s nicht geladen: %v", id, err)
		b.setze(id, func(l *ladeStand) { l.Status, l.Fehler = "fehler", err.Error() })
		return
	}
	b.oeffne(id)
	b.mu.Lock()
	delete(b.laden, id)
	b.mu.Unlock()
	log.Printf("karte: Region %s geladen, %d MB in %v", id, n>>20, time.Since(t).Round(time.Second))
}

// httpLeser liest Byte-Bereiche einer entfernten Datei.
type httpLeser struct {
	ctx context.Context
	url string
	c   *http.Client
}

func (h *httpLeser) ReadAt(p []byte, off int64) (int, error) {
	var err error
	for versuch := 0; versuch < 4; versuch++ {
		if versuch > 0 {
			select {
			case <-h.ctx.Done():
				return 0, h.ctx.Err()
			case <-time.After(time.Duration(versuch*versuch) * 5 * time.Second):
			}
		}
		var n int
		if n, err = h.einmal(p, off); err == nil {
			return n, nil
		}
	}
	return 0, err
}

func (h *httpLeser) einmal(p []byte, off int64) (int, error) {
	req, _ := http.NewRequestWithContext(h.ctx, http.MethodGet, h.url, nil)
	req.Header.Set("User-Agent", UserAgent)
	req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", off, off+int64(len(p))-1))
	resp, err := h.c.Do(req)
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusPartialContent {
		return 0, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return io.ReadFull(resp.Body, p)
}

func (b *Bestand) neuesterBuild(ctx context.Context) (string, error) {
	c := &http.Client{Timeout: 30 * time.Second}
	for d := 0; d < 8; d++ {
		url := b.Quelle + time.Now().UTC().AddDate(0, 0, -d).Format("20060102") + ".pmtiles"
		req, _ := http.NewRequestWithContext(ctx, http.MethodHead, url, nil)
		req.Header.Set("User-Agent", UserAgent)
		resp, err := c.Do(req)
		if err != nil {
			return "", fmt.Errorf("Protomaps nicht erreichbar: %w", err)
		}
		resp.Body.Close()
		if resp.StatusCode == http.StatusOK {
			return url, nil
		}
	}
	return "", errors.New("kein Protomaps-Build der letzten 7 Tage")
}

func lonX(lon float64, z int) int {
	return int(math.Floor((lon + 180) / 360 * math.Exp2(float64(z))))
}

func latY(lat float64, z int) int {
	s := math.Log(math.Tan(math.Pi/4 + lat*math.Pi/360))
	return int(math.Floor((1 - s/math.Pi) / 2 * math.Exp2(float64(z))))
}

// KachelIDs listet alle Kacheln im Rechteck von Zoom 0 bis zoom, aufsteigend.
func KachelIDs(box [4]float64, zoom int) []uint64 {
	var ids []uint64
	for z := 0; z <= zoom; z++ {
		n := 1<<z - 1
		x0, x1 := max(lonX(box[0], z), 0), min(lonX(box[2], z), n)
		y0, y1 := max(latY(box[3], z), 0), min(latY(box[1], z), n)
		for x := x0; x <= x1; x++ {
			for y := y0; y <= y1; y++ {
				ids = append(ids, KachelID(z, uint32(x), uint32(y)))
			}
		}
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	return ids
}

// schneide lädt die Region aus dem neuesten Build und schreibt Ordner/<id>.pmtiles; liefert die Größe.
func (b *Bestand) schneide(ctx context.Context, r Region, fortschritt func(float64)) (int64, error) {
	url, err := b.neuesterBuild(ctx)
	if err != nil {
		return 0, err
	}
	quelle, err := NeuesArchiv(&httpLeser{ctx, url, &http.Client{Timeout: 3 * time.Minute}}, 8)
	if err != nil {
		return 0, fmt.Errorf("Build lesen: %w", err)
	}
	return Schneide(ctx, quelle, r, filepath.Join(b.Ordner, r.ID+".pmtiles"), fortschritt)
}

type fund struct {
	id     uint64
	off    uint64
	laenge uint32
}

// Schneide schreibt den Ausschnitt r aus quelle nach ziel (erst ziel.part, dann umbenennen).
func Schneide(ctx context.Context, quelle *Archiv, r Region, ziel string, fortschritt func(float64)) (int64, error) {
	if quelle.k.innen != komprGzip && quelle.k.innen != komprKeine {
		return 0, errors.New("Verzeichnis-Kompression nicht unterstützt")
	}
	ids := KachelIDs(r.Box, min(r.Zoom, quelle.k.maxZoom))
	var funde []fund
	for i, id := range ids {
		if i%2000 == 0 {
			if err := ctx.Err(); err != nil {
				return 0, err
			}
			fortschritt(0.05 * float64(i) / float64(len(ids)))
		}
		off, n, ok, err := quelle.suche(id)
		if err != nil {
			return 0, err
		}
		if ok {
			funde = append(funde, fund{id, off, n})
		}
	}
	if len(funde) == 0 {
		return 0, errors.New("keine Kacheln im Ausschnitt")
	}
	// Inhalte nach Lage in der Quelle, Doppelte (gleicher Inhalt) nur einmal
	nachLage := make([]fund, len(funde))
	copy(nachLage, funde)
	sort.Slice(nachLage, func(i, j int) bool { return nachLage[i].off < nachLage[j].off })
	var gesamt uint64
	einzig := nachLage[:0:0]
	for i, f := range nachLage {
		if i > 0 && f.off == nachLage[i-1].off {
			continue
		}
		einzig = append(einzig, f)
		gesamt += uint64(f.laenge)
	}
	if err := platzPruefen(filepath.Dir(ziel), gesamt); err != nil {
		return 0, err
	}
	teil := ziel + ".part"
	out, err := os.Create(teil)
	if err != nil {
		return 0, err
	}
	ok := false
	defer func() {
		out.Close()
		if !ok {
			os.Remove(teil)
		}
	}()
	const datenStart = 16384 // Kopf + Wurzelverzeichnis passen davor (Spezifikation: erste 16 KiB)
	neu := make(map[uint64]uint64, len(einzig))
	var pos, geladen uint64
	w := bufio.NewWriterSize(&versetzt{out, datenStart}, 1<<20)
	// Bereiche zusammenfassen: Lücken bis 256 KiB mitlesen, höchstens 16 MiB je Abruf
	for i := 0; i < len(einzig); {
		j, ende := i+1, einzig[i].off+uint64(einzig[i].laenge)
		for j < len(einzig) && einzig[j].off-ende < 256<<10 && einzig[j].off+uint64(einzig[j].laenge)-einzig[i].off < 16<<20 {
			ende = max(ende, einzig[j].off+uint64(einzig[j].laenge))
			j++
		}
		start := einzig[i].off
		buf := make([]byte, ende-start)
		if _, err := quelle.r.ReadAt(buf, int64(quelle.k.datenOff+start)); err != nil {
			return 0, fmt.Errorf("Kacheln laden: %w", err)
		}
		for _, f := range einzig[i:j] {
			if _, err := w.Write(buf[f.off-start : f.off-start+uint64(f.laenge)]); err != nil {
				return 0, err
			}
			neu[f.off] = pos
			pos += uint64(f.laenge)
			geladen += uint64(f.laenge)
		}
		fortschritt(0.05 + 0.93*float64(geladen)/float64(gesamt))
		i = j
	}
	if err := w.Flush(); err != nil {
		return 0, err
	}
	// Einträge nach Kachel-ID, gleiche Inhalte in Folge als Lauf
	var eint []eintrag
	for _, f := range funde {
		o := neu[f.off]
		if n := len(eint); n > 0 && eint[n-1].offset == o && eint[n-1].id+uint64(eint[n-1].lauf) == f.id {
			eint[n-1].lauf++
			continue
		}
		eint = append(eint, eintrag{f.id, o, f.laenge, 1})
	}
	meta, err := quelle.roh(quelle.k.metaOff, quelle.k.metaLen, quelle.k.innen)
	if err != nil {
		return 0, fmt.Errorf("Metadaten: %w", err)
	}
	metaZ := gz(meta)
	wurzel, blaetter, err := verzeichnisse(eint)
	if err != nil {
		return 0, err
	}
	metaOff := datenStart + pos
	blattOff := metaOff + uint64(len(metaZ))
	if _, err := out.WriteAt(metaZ, int64(metaOff)); err != nil {
		return 0, err
	}
	if _, err := out.WriteAt(blaetter, int64(blattOff)); err != nil {
		return 0, err
	}
	k := make([]byte, kopfLaenge)
	copy(k, "PMTiles")
	k[7] = 3
	pu := func(i int, v uint64) { binary.LittleEndian.PutUint64(k[i:], v) }
	pu(8, kopfLaenge)
	pu(16, uint64(len(wurzel)))
	pu(24, metaOff)
	pu(32, uint64(len(metaZ)))
	pu(40, blattOff)
	pu(48, uint64(len(blaetter)))
	pu(56, datenStart)
	pu(64, pos)
	pu(72, uint64(len(funde)))
	pu(80, uint64(len(eint)))
	pu(88, uint64(len(einzig)))
	k[96] = 0 // nicht nach ID sortiert
	k[97], k[98], k[99] = komprGzip, quelle.k.kachelKompr, 1
	k[100], k[101] = 0, byte(min(r.Zoom, quelle.k.maxZoom))
	pg := func(i int, v float64) { binary.LittleEndian.PutUint32(k[i:], uint32(int32(math.Round(v*1e7)))) }
	pg(102, r.Box[0])
	pg(106, r.Box[1])
	pg(110, r.Box[2])
	pg(114, r.Box[3])
	k[118] = byte(min(r.Zoom, 10))
	pg(119, (r.Box[0]+r.Box[2])/2)
	pg(123, (r.Box[1]+r.Box[3])/2)
	if _, err := out.WriteAt(append(k, wurzel...), 0); err != nil {
		return 0, err
	}
	if err := out.Sync(); err != nil {
		return 0, err
	}
	st, _ := out.Stat()
	if err := out.Close(); err != nil {
		return 0, err
	}
	// Probe: neue Datei lesbar, erste Kachel da
	if f, err := os.Open(teil); err != nil {
		return 0, err
	} else {
		a, err := NeuesArchiv(f, 4)
		if err == nil {
			_, _, gefunden, e := a.suche(funde[0].id)
			if e != nil || !gefunden {
				err = errors.New("Probe: erste Kachel fehlt")
			}
		}
		f.Close()
		if err != nil {
			return 0, fmt.Errorf("Probe: %w", err)
		}
	}
	if err := os.Rename(teil, ziel); err != nil {
		return 0, err
	}
	ok = true
	fortschritt(1)
	return st.Size(), nil
}

// versetzt schreibt fortlaufend ab einer Startposition.
type versetzt struct {
	f   *os.File
	pos int64
}

func (v *versetzt) Write(p []byte) (int, error) {
	n, err := v.f.WriteAt(p, v.pos)
	v.pos += int64(n)
	return n, err
}

func gz(b []byte) []byte {
	var buf bytes.Buffer
	z, _ := gzip.NewWriterLevel(&buf, gzip.BestCompression)
	z.Write(b)
	z.Close()
	return buf.Bytes()
}

func kodiereVerzeichnis(e []eintrag) []byte {
	var b []byte
	b = binary.AppendUvarint(b, uint64(len(e)))
	var last uint64
	for _, x := range e {
		b = binary.AppendUvarint(b, x.id-last)
		last = x.id
	}
	for _, x := range e {
		b = binary.AppendUvarint(b, uint64(x.lauf))
	}
	for _, x := range e {
		b = binary.AppendUvarint(b, uint64(x.laenge))
	}
	for i, x := range e {
		if i > 0 && x.offset == e[i-1].offset+uint64(e[i-1].laenge) {
			b = binary.AppendUvarint(b, 0)
		} else {
			b = binary.AppendUvarint(b, x.offset+1)
		}
	}
	return gz(b)
}

// verzeichnisse baut Wurzel (≤ 16 KiB − Kopf) und, falls nötig, Blattverzeichnisse.
func verzeichnisse(e []eintrag) (wurzel, blaetter []byte, err error) {
	if w := kodiereVerzeichnis(e); len(w) <= 16384-kopfLaenge {
		return w, nil, nil
	}
	for groesse := 4096; groesse <= 1<<20; groesse *= 2 {
		var wurzelE []eintrag
		var bl []byte
		for i := 0; i < len(e); i += groesse {
			teil := kodiereVerzeichnis(e[i:min(i+groesse, len(e))])
			wurzelE = append(wurzelE, eintrag{e[i].id, uint64(len(bl)), uint32(len(teil)), 0})
			bl = append(bl, teil...)
		}
		if w := kodiereVerzeichnis(wurzelE); len(w) <= 16384-kopfLaenge {
			return w, bl, nil
		}
	}
	return nil, nil, errors.New("Verzeichnis zu groß")
}

var platzMu sync.Mutex

// platzPruefen: Ausschnitt plus 5 GB Reserve müssen frei sein.
func platzPruefen(ordner string, bytes uint64) error {
	platzMu.Lock()
	defer platzMu.Unlock()
	var s syscall.Statfs_t
	if err := syscall.Statfs(ordner, &s); err != nil {
		return nil // unbekannt: versuchen
	}
	frei := s.Bavail * uint64(s.Bsize)
	if frei < bytes+5<<30 {
		return fmt.Errorf("zu wenig Platz: %d MB frei, %d MB nötig (+5 GB Reserve)", frei>>20, bytes>>20)
	}
	return nil
}
