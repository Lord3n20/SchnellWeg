// Paket karte rastert Kartenbilder serverseitig aus PMTiles (Protomaps-Basiskarte v4, MVT) und hält den
// Kartenbestand (Übersicht + Regionen) selbst aktuell (D-59).
package karte

import (
	"bytes"
	"compress/gzip"
	"container/list"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"sort"
	"sync"
)

// PMTiles v3: https://github.com/protomaps/PMTiles/blob/main/spec/v3/spec.md

const (
	komprKeine = 1
	komprGzip  = 2
	kopfLaenge = 127
)

type eintrag struct {
	id     uint64
	offset uint64
	laenge uint32
	lauf   uint32 // 0 = Verweis auf Blattverzeichnis
}

type kopf struct {
	wurzelOff, wurzelLen, metaOff, metaLen, blattOff, blattLen, datenOff, datenLen uint64
	innen, kachelKompr, typ                                                        byte
	minZoom, maxZoom                                                               int
	box                                                                            [4]float64 // minLon, minLat, maxLon, maxLat
}

func leseKopf(k []byte) (kopf, error) {
	if len(k) < kopfLaenge || string(k[:7]) != "PMTiles" || k[7] != 3 {
		return kopf{}, errors.New("kein PMTiles v3")
	}
	u := func(i int) uint64 { return binary.LittleEndian.Uint64(k[i:]) }
	g := func(i int) float64 { return float64(int32(binary.LittleEndian.Uint32(k[i:]))) / 1e7 }
	return kopf{u(8), u(16), u(24), u(32), u(40), u(48), u(56), u(64), k[97], k[98], k[99],
		int(k[100]), int(k[101]), [4]float64{g(102), g(106), g(110), g(114)}}, nil
}

// Archiv liest eine PMTiles-Datei (lokal oder per HTTP-Range). Wurzelverzeichnis im Speicher,
// Blattverzeichnisse in einem kleinen LRU; Kacheln werden je Anfrage gelesen.
type Archiv struct {
	r        io.ReaderAt
	k        kopf
	wurzel   []eintrag
	mu       sync.Mutex
	blaetter map[uint64]*list.Element
	lru      *list.List
	maxBl    int
}

type blattCache struct {
	off uint64
	e   []eintrag
}

// NeuesArchiv liest Kopf und Wurzelverzeichnis; maxBlaetter begrenzt die gemerkten Blattverzeichnisse.
func NeuesArchiv(r io.ReaderAt, maxBlaetter int) (*Archiv, error) {
	b := make([]byte, kopfLaenge)
	if _, err := r.ReadAt(b, 0); err != nil {
		return nil, err
	}
	k, err := leseKopf(b)
	if err != nil {
		return nil, err
	}
	if k.typ != 1 {
		return nil, errors.New("keine MVT-Kacheln")
	}
	a := &Archiv{r: r, k: k, blaetter: map[uint64]*list.Element{}, lru: list.New(), maxBl: maxBlaetter}
	a.wurzel, err = a.verzeichnis(k.wurzelOff, k.wurzelLen)
	return a, err
}

func (a *Archiv) MaxZoom() int { return a.k.maxZoom }

func (a *Archiv) roh(off, n uint64, kompr byte) ([]byte, error) {
	if n > 64<<20 {
		return nil, errors.New("Block zu groß")
	}
	b := make([]byte, n)
	if _, err := a.r.ReadAt(b, int64(off)); err != nil {
		return nil, err
	}
	return entpacke(b, kompr)
}

func entpacke(b []byte, kompr byte) ([]byte, error) {
	switch kompr {
	case komprKeine, 0:
		return b, nil
	case komprGzip:
		z, err := gzip.NewReader(bytes.NewReader(b))
		if err != nil {
			return nil, err
		}
		return io.ReadAll(io.LimitReader(z, 64<<20))
	}
	return nil, fmt.Errorf("Kompression %d unbekannt", kompr)
}

func (a *Archiv) verzeichnis(off, n uint64) ([]eintrag, error) {
	b, err := a.roh(off, n, a.k.innen)
	if err != nil {
		return nil, err
	}
	return dekodiereVerzeichnis(b)
}

func dekodiereVerzeichnis(b []byte) ([]eintrag, error) {
	r := bytes.NewReader(b)
	var err error
	v := func() uint64 {
		x, e := binary.ReadUvarint(r)
		if e != nil && err == nil {
			err = e
		}
		return x
	}
	anz := v()
	if anz > 1<<22 {
		return nil, errors.New("Verzeichnis zu groß")
	}
	e := make([]eintrag, anz)
	var id uint64
	for i := range e {
		id += v()
		e[i].id = id
	}
	for i := range e {
		e[i].lauf = uint32(v())
	}
	for i := range e {
		e[i].laenge = uint32(v())
	}
	for i := range e {
		o := v()
		if o == 0 && i > 0 {
			e[i].offset = e[i-1].offset + uint64(e[i-1].laenge)
		} else {
			e[i].offset = o - 1
		}
	}
	return e, err
}

func (a *Archiv) blatt(off uint64, n uint32) ([]eintrag, error) {
	a.mu.Lock()
	if el, ok := a.blaetter[off]; ok {
		a.lru.MoveToFront(el)
		e := el.Value.(*blattCache).e
		a.mu.Unlock()
		return e, nil
	}
	a.mu.Unlock()
	e, err := a.verzeichnis(a.k.blattOff+off, uint64(n))
	if err != nil {
		return nil, err
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if _, ok := a.blaetter[off]; !ok {
		a.blaetter[off] = a.lru.PushFront(&blattCache{off, e})
		for a.lru.Len() > a.maxBl {
			alt := a.lru.Back()
			a.lru.Remove(alt)
			delete(a.blaetter, alt.Value.(*blattCache).off)
		}
	}
	return e, nil
}

// suche liefert Lage und Länge der (gepackten) Kachel im Datenbereich; ok=false, wenn sie fehlt.
func (a *Archiv) suche(id uint64) (off uint64, n uint32, ok bool, err error) {
	dir := a.wurzel
	for tiefe := 0; tiefe < 4; tiefe++ {
		i := sort.Search(len(dir), func(i int) bool { return dir[i].id > id }) - 1
		if i < 0 {
			return 0, 0, false, nil
		}
		e := dir[i]
		if e.lauf == 0 {
			if dir, err = a.blatt(e.offset, e.laenge); err != nil {
				return 0, 0, false, err
			}
			continue
		}
		if id >= e.id+uint64(e.lauf) {
			return 0, 0, false, nil
		}
		return e.offset, e.laenge, true, nil
	}
	return 0, 0, false, errors.New("Verzeichnis zu tief")
}

// Kachel liefert die entpackte MVT-Kachel oder nil, wenn das Archiv sie nicht enthält.
func (a *Archiv) Kachel(z, x, y int) ([]byte, error) {
	if z < a.k.minZoom || z > a.k.maxZoom || x < 0 || y < 0 || x >= 1<<z || y >= 1<<z {
		return nil, nil
	}
	off, n, ok, err := a.suche(KachelID(z, uint32(x), uint32(y)))
	if !ok || err != nil {
		return nil, err
	}
	return a.roh(a.k.datenOff+off, uint64(n), a.k.kachelKompr)
}

// KachelID: Hilbert-Kurve je Zoomstufe, wie in der PMTiles-Spezifikation.
func KachelID(z int, x, y uint32) uint64 {
	acc := (uint64(1)<<(2*z) - 1) / 3
	for s := uint32(1) << z >> 1; s > 0; s >>= 1 {
		rx, ry := s&x, s&y
		acc += uint64((3*rx)^ry) * uint64(s)
		if ry == 0 {
			if rx != 0 {
				x, y = s-1-x, s-1-y
			}
			x, y = y, x
		}
	}
	return acc
}
