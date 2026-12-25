package jobs

import (
	"bufio"
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"slices"

	"github.com/paulmach/osm"
	"google.golang.org/protobuf/encoding/protowire"
)

var errPBF = errors.New("pbf: Datensatz beschädigt")

// PBFWays ruft fn für jeden Weg eines PBF-Stroms auf; tags enthält nur die Schlüssel aus keys und gilt nur
// während des Aufrufs. Ersatz für osmpbf, das rund zehn Blöcke dekodiert vorhält: osmconvert schreibt Blöcke bis
// 32 MB, das waren 1,4 GB (gemessen 26.12.). Hier liegt immer nur ein Block im Speicher.
func PBFWays(r io.Reader, keys []string, fn func(id int64, tags osm.Tags) error) error {
	p := pbfWays{keys: keys, fn: fn}
	in := bufio.NewReaderSize(r, 1<<20)
	var head, blob []byte
	var data bytes.Buffer
	var z io.ReadCloser
	for {
		var l [4]byte
		if _, err := io.ReadFull(in, l[:]); err == io.EOF {
			return nil
		} else if err != nil {
			return fmt.Errorf("pbf: %w", err)
		}
		var err error
		if head, err = readN(in, head, uint64(binary.BigEndian.Uint32(l[:])), 64<<10); err != nil {
			return err
		}
		var typ []byte
		var size uint64
		if err := fields(head, func(n protowire.Number, v uint64, b []byte) error {
			switch n {
			case 1:
				typ = b
			case 3:
				size = v
			}
			return nil
		}); err != nil {
			return err
		}
		isData := string(typ) == "OSMData"
		if blob, err = readN(in, blob, size, 64<<20); err != nil {
			return err
		}
		if !isData {
			continue
		}
		var raw, packed []byte
		var rawSize uint64
		if err := fields(blob, func(n protowire.Number, v uint64, b []byte) error {
			switch n {
			case 1:
				raw = b
			case 2:
				rawSize = v
			case 3:
				packed = b
			}
			return nil
		}); err != nil {
			return err
		}
		if packed != nil {
			src := bytes.NewReader(packed)
			if z == nil {
				z, err = zlib.NewReader(src)
			} else {
				err = z.(zlib.Resetter).Reset(src, nil)
			}
			if err != nil || rawSize > 64<<20 {
				return errPBF
			}
			data.Reset()
			data.Grow(int(rawSize) + bytes.MinRead)
			if _, err := data.ReadFrom(z); err != nil {
				return fmt.Errorf("pbf: %w", err)
			}
			raw = data.Bytes()
		}
		if err := p.block(raw); err != nil {
			return err
		}
	}
}

func readN(r io.Reader, buf []byte, n, limit uint64) ([]byte, error) {
	if n > limit {
		return buf, errPBF
	}
	buf = slices.Grow(buf[:0], int(n))[:n]
	if _, err := io.ReadFull(r, buf); err != nil {
		return buf, fmt.Errorf("pbf: %w", err)
	}
	return buf, nil
}

// fields ruft fn je Feld auf: v bei Varints, sub bei längenbegrenzten Feldern.
func fields(b []byte, fn func(n protowire.Number, v uint64, sub []byte) error) error {
	for len(b) > 0 {
		num, typ, l := protowire.ConsumeTag(b)
		if l < 0 {
			return errPBF
		}
		b = b[l:]
		var v uint64
		var sub []byte
		switch typ {
		case protowire.VarintType:
			v, l = protowire.ConsumeVarint(b)
		case protowire.BytesType:
			sub, l = protowire.ConsumeBytes(b)
		default:
			l = protowire.ConsumeFieldValue(num, typ, b)
		}
		if l < 0 {
			return errPBF
		}
		b = b[l:]
		if err := fn(num, v, sub); err != nil {
			return err
		}
	}
	return nil
}

type pbfWays struct {
	keys   []string
	fn     func(int64, osm.Tags) error
	strs   [][]byte
	groups [][]byte
	key    []int8 // je Eintrag der Zeichenkettentabelle: Index in keys oder -1
	k, v   []uint64
	tags   osm.Tags
}

func (p *pbfWays) block(b []byte) error {
	p.strs, p.groups, p.key = p.strs[:0], p.groups[:0], p.key[:0]
	if err := fields(b, func(n protowire.Number, _ uint64, sub []byte) error {
		switch n {
		case 1:
			return fields(sub, func(n protowire.Number, _ uint64, s []byte) error {
				if n == 1 {
					p.strs = append(p.strs, s)
				}
				return nil
			})
		case 2:
			p.groups = append(p.groups, sub)
		}
		return nil
	}); err != nil {
		return err
	}
	for _, s := range p.strs {
		i := int8(-1)
		for j, k := range p.keys {
			if string(s) == k {
				i = int8(j)
			}
		}
		p.key = append(p.key, i)
	}
	for _, g := range p.groups {
		if err := fields(g, func(n protowire.Number, _ uint64, way []byte) error {
			if n != 3 {
				return nil
			}
			return p.way(way)
		}); err != nil {
			return err
		}
	}
	return nil
}

func (p *pbfWays) way(b []byte) error {
	var id uint64
	p.k, p.v, p.tags = p.k[:0], p.v[:0], p.tags[:0]
	if err := fields(b, func(n protowire.Number, v uint64, sub []byte) error {
		switch n {
		case 1:
			id = v
		case 2, 3:
			for len(sub) > 0 {
				x, l := protowire.ConsumeVarint(sub)
				if l < 0 {
					return errPBF
				}
				sub = sub[l:]
				if n == 2 {
					p.k = append(p.k, x)
				} else {
					p.v = append(p.v, x)
				}
			}
		}
		return nil
	}); err != nil {
		return err
	}
	if len(p.k) != len(p.v) {
		return errPBF
	}
	for i, k := range p.k {
		if k >= uint64(len(p.strs)) || p.v[i] >= uint64(len(p.strs)) {
			return errPBF
		}
		if j := p.key[k]; j >= 0 {
			p.tags = append(p.tags, osm.Tag{Key: p.keys[j], Value: string(p.strs[p.v[i]])})
		}
	}
	return p.fn(int64(id), p.tags)
}
