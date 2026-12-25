package jobs

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"math/bits"
	"slices"
)

// RenumberO5M kopiert einen nach Typ und ID sortierten o5m-Strom und nummeriert Knoten und Wege ab 1 neu
// (Relationen behalten ihre ID, sie sind klein). Ersatz für „osmium renumber“, das je ID 8 Byte hält und für
// die Region rund 1,8 GB brauchte; hier sind es 2 Byte je ID. Verweise auf fehlende Objekte bekommen Nummern
// hinter den vorhandenen.
func RenumberO5M(dst io.Writer, src io.Reader) error {
	in := bufio.NewReaderSize(src, 1<<20)
	out := bufio.NewWriterSize(dst, 1<<20)
	var r renumber
	var buf, enc []byte
	for {
		typ, err := in.ReadByte()
		if err != nil {
			return fmt.Errorf("o5m: Ende fehlt: %w", err)
		}
		out.WriteByte(typ)
		if typ == 0xfe {
			return out.Flush()
		}
		if typ >= 0xf0 {
			if typ == 0xff {
				r.reset()
			}
			continue
		}
		n, err := binary.ReadUvarint(in)
		if err != nil || n > 64<<20 {
			return errors.New("o5m: Länge unlesbar")
		}
		buf = slices.Grow(buf[:0], int(n))[:n]
		if _, err := io.ReadFull(in, buf); err != nil {
			return fmt.Errorf("o5m: %w", err)
		}
		data := buf
		if typ >= 0x10 && typ <= 0x12 {
			if enc, err = r.object(enc[:0], typ, buf); err != nil {
				return err
			}
			data = enc
		}
		var l [binary.MaxVarintLen64]byte
		out.Write(l[:binary.PutUvarint(l[:], uint64(len(data)))])
		if _, err := out.Write(data); err != nil {
			return err
		}
	}
}

type renumber struct {
	inID, outID   int64    // ID des vorigen Objekts
	inRef, outRef [3]int64 // voriger Verweis je Typ (Knoten, Weg, Relation)
	time          int64
	sets          [2]idSet // Knoten, Wege
	// Zeichenketten-Tabelle des Formats, hier nur das erste Byte je Eintrag (Typ eines Relationsglieds)
	table [15000]byte
	strs  int
}

func (r *renumber) reset() {
	r.inID, r.outID, r.time = 0, 0, 0
	r.inRef, r.outRef = [3]int64{}, [3]int64{}
	r.strs = 0
}

var errO5M = errors.New("o5m: Datensatz beschädigt")

// str überliest eine Zeichenkette (parts = 2: Paar) oder einen Verweis darauf und liefert ihr erstes Byte.
func (r *renumber) str(b []byte, parts int) (first byte, rest []byte, err error) {
	if len(b) == 0 {
		return 0, nil, errO5M
	}
	if b[0] != 0 {
		ref, n := binary.Uvarint(b)
		if n <= 0 || ref > uint64(min(r.strs, len(r.table))) {
			return 0, nil, errO5M
		}
		return r.table[(r.strs-int(ref))%len(r.table)], b[n:], nil
	}
	i, size := 1, 0
	for range parts {
		j := i
		for j < len(b) && b[j] != 0 {
			j++
		}
		if j == len(b) {
			return 0, nil, errO5M
		}
		size += j - i
		i = j + 1
	}
	if size <= 250 {
		r.table[r.strs%len(r.table)] = b[1]
		r.strs++
	}
	return b[1], b[i:], nil
}

func (r *renumber) object(dst []byte, typ byte, b []byte) ([]byte, error) {
	var err error
	num := func() int64 {
		v, n := binary.Varint(b)
		if n <= 0 {
			err, b = errO5M, nil
			return 0
		}
		b = b[n:]
		return v
	}
	unum := func() uint64 {
		v, n := binary.Uvarint(b)
		if n <= 0 {
			err, b = errO5M, nil
			return 0
		}
		b = b[n:]
		return v
	}
	r.inID += num()
	id := r.inID
	if typ < 0x12 {
		if id, err = r.sets[typ-0x10].add(r.inID); err != nil {
			return nil, err
		}
	}
	dst = binary.AppendVarint(dst, id-r.outID)
	r.outID = id

	// Versionsangaben unverändert übernehmen
	head := b
	if unum() != 0 {
		if r.time += num(); r.time != 0 {
			num()
			if err == nil {
				_, b, err = r.str(b, 2)
			}
		}
	}
	if err != nil {
		return nil, err
	}
	dst = append(dst, head[:len(head)-len(b)]...)

	if typ != 0x10 && len(b) > 0 {
		n := unum()
		if err != nil || n > uint64(len(b)) {
			return nil, errO5M
		}
		refs, tags := b[:n], b[n:]
		b = refs
		var neu []byte
		for len(b) > 0 && err == nil {
			delta := num()
			t, role := 0, []byte(nil) // Weg: nur Knoten
			if typ == 0x12 && err == nil {
				start := b
				var c byte
				if c, b, err = r.str(b, 1); err != nil {
					break
				}
				role = start[:len(start)-len(b)]
				if t = int(c) - '0'; t < 0 || t > 2 {
					return nil, errO5M
				}
			}
			r.inRef[t] += delta
			ref := r.inRef[t]
			if t < 2 {
				ref = r.sets[t].get(ref)
			}
			neu = binary.AppendVarint(neu, ref-r.outRef[t])
			r.outRef[t] = ref
			neu = append(neu, role...)
		}
		if err != nil {
			return nil, err
		}
		dst = binary.AppendUvarint(dst, uint64(len(neu)))
		dst = append(dst, neu...)
		b = tags
	}

	// Rest (Koordinaten, Tags) unverändert; Tags füllen die Tabelle
	dst = append(dst, b...)
	if typ == 0x10 && len(b) > 0 {
		num()
		num()
	}
	for len(b) > 0 && err == nil {
		_, b, err = r.str(b, 2)
	}
	return dst, err
}

// idSet hält aufsteigend eingefügte IDs in 64k-Blöcken; die neue Nummer ist der Rang (ab 1).
type idSet struct {
	blocks  []idBlock
	cur     []uint16
	last    int64
	count   int64
	missing map[int64]int64
}

type idBlock struct {
	before int64 // IDs in früheren Blöcken
	low    []uint16
}

func (s *idSet) add(id int64) (int64, error) {
	if id <= s.last || bits.Len64(uint64(id)) > 40 {
		return 0, fmt.Errorf("o5m: ID %d nicht aufsteigend", id)
	}
	if id>>16 != s.last>>16 {
		s.flush()
	}
	for int(id>>16) >= len(s.blocks) {
		s.blocks = append(s.blocks, idBlock{before: s.count})
	}
	s.cur = append(s.cur, uint16(id))
	s.last = id
	s.count++
	return s.count, nil
}

// flush legt den laufenden Block in passender Größe ab.
func (s *idSet) flush() {
	if len(s.cur) > 0 {
		s.blocks[s.last>>16].low = slices.Clone(s.cur)
		s.cur = s.cur[:0]
	}
}

func (s *idSet) get(id int64) int64 {
	s.flush() // erster Zugriff nach dem letzten add
	if h := id >> 16; h >= 0 && h < int64(len(s.blocks)) {
		if i, ok := slices.BinarySearch(s.blocks[h].low, uint16(id)); ok {
			return s.blocks[h].before + int64(i) + 1
		}
	}
	if n, ok := s.missing[id]; ok {
		return n
	}
	if s.missing == nil {
		s.missing = map[int64]int64{}
	}
	n := s.count + int64(len(s.missing)) + 1
	s.missing[id] = n
	return n
}
