package karte

import (
	"encoding/binary"
	"math"
	"os"
	"sort"

	"google.golang.org/protobuf/encoding/protowire"
)

// kodierePolyline6 (nur für Tests): Gegenstück zu Polyline6.
func kodierePolyline6(p [][2]float64) string {
	var out []byte
	var la, lo int64
	enc := func(v int64) {
		u := v << 1
		if v < 0 {
			u = ^u
		}
		for u >= 0x20 {
			out = append(out, byte((0x20|(u&0x1f))+63))
			u >>= 5
		}
		out = append(out, byte(u+63))
	}
	for _, q := range p {
		a, b := int64(math.Round(q[0]*1e6)), int64(math.Round(q[1]*1e6))
		enc(a - la)
		enc(b - lo)
		la, lo = a, b
	}
	return string(out)
}

// Testkarte: eine kleine PMTiles-Datei mit einer Kachel je Zoom 0…zmax um (lat, lon): Wasserfläche links,
// Straße mit Namen quer, Ort in der Mitte.
func testMVT() []byte {
	var keys, werte [][]byte
	str := func(s string) []byte {
		return protowire.AppendBytes(protowire.AppendTag(nil, 1, protowire.BytesType), []byte(s))
	}
	tagIdx := map[string]uint32{}
	tag := func(k, v string) []uint32 {
		ki, ok := tagIdx["k"+k]
		if !ok {
			ki = uint32(len(keys))
			keys = append(keys, []byte(k))
			tagIdx["k"+k] = ki
		}
		vi, ok := tagIdx["v"+v]
		if !ok {
			vi = uint32(len(werte))
			werte = append(werte, str(v))
			tagIdx["v"+v] = vi
		}
		return []uint32{ki, vi}
	}
	cmd := func(id, n uint32) uint32 { return id&7 | n<<3 }
	zz := func(v int32) uint32 { return uint32(protowire.EncodeZigZag(int64(v))) }
	merkmal := func(typ uint64, tags, geo []uint32) []byte {
		var b []byte
		pack := func(l []uint32) []byte {
			var p []byte
			for _, x := range l {
				p = protowire.AppendVarint(p, uint64(x))
			}
			return p
		}
		b = protowire.AppendTag(b, 2, protowire.BytesType)
		b = protowire.AppendBytes(b, pack(tags))
		b = protowire.AppendTag(b, 3, protowire.VarintType)
		b = protowire.AppendVarint(b, typ)
		b = protowire.AppendTag(b, 4, protowire.BytesType)
		return protowire.AppendBytes(b, pack(geo))
	}
	ebene := func(name string, merk ...[]byte) []byte {
		var b []byte
		b = protowire.AppendTag(b, 15, protowire.VarintType)
		b = protowire.AppendVarint(b, 2)
		b = protowire.AppendTag(b, 1, protowire.BytesType)
		b = protowire.AppendBytes(b, []byte(name))
		for _, m := range merk {
			b = protowire.AppendTag(b, 2, protowire.BytesType)
			b = protowire.AppendBytes(b, m)
		}
		for _, k := range keys {
			b = protowire.AppendTag(b, 3, protowire.BytesType)
			b = protowire.AppendBytes(b, k)
		}
		for _, w := range werte {
			b = protowire.AppendTag(b, 4, protowire.BytesType)
			b = protowire.AppendBytes(b, w)
		}
		b = protowire.AppendTag(b, 5, protowire.VarintType)
		return protowire.AppendVarint(b, 4096)
	}
	var kachel []byte
	add := func(l []byte) {
		kachel = protowire.AppendTag(kachel, 3, protowire.BytesType)
		kachel = protowire.AppendBytes(kachel, l)
		keys, werte, tagIdx = nil, nil, map[string]uint32{}
	}
	// Wasser: Rechteck x 0…1500 (im Uhrzeigersinn bei y nach unten)
	add(ebene("water", merkmal(3, tag("kind", "water"), []uint32{cmd(1, 1), zz(0), zz(0), cmd(2, 3), zz(1500), zz(0), zz(0), zz(4096), zz(-1500), zz(0), cmd(7, 1)})))
	add(ebene("roads", merkmal(2, append(tag("kind", "major_road"), tag("name", "Teststraße")...), []uint32{cmd(1, 1), zz(0), zz(3000), cmd(2, 1), zz(4096), zz(0)})))
	add(ebene("places", merkmal(1, append(append(tag("kind", "locality"), tag("name", "Testdorf")...), tag("population_rank", "9")...), []uint32{cmd(1, 1), zz(2600), zz(1500)})))
	return kachel
}

// schreibeTestArchiv legt eine PMTiles-Datei mit testMVT für alle Kacheln über (lat, lon) bis zmax an.
func schreibeTestArchiv(pfad string, lat, lon float64, zmax int, box [4]float64) error {
	daten := gz(testMVT())
	var e []eintrag
	for z := 0; z <= zmax; z++ {
		e = append(e, eintrag{KachelID(z, uint32(lonX(lon, z)), uint32(latY(lat, z))), 0, uint32(len(daten)), 1})
	}
	sort.Slice(e, func(i, j int) bool { return e[i].id < e[j].id })
	wurzel := kodiereVerzeichnis(e)
	meta := gz([]byte("{}"))
	k := make([]byte, kopfLaenge)
	copy(k, "PMTiles")
	k[7] = 3
	pu := func(i int, v uint64) { binary.LittleEndian.PutUint64(k[i:], v) }
	pu(8, kopfLaenge)
	pu(16, uint64(len(wurzel)))
	pu(24, kopfLaenge+uint64(len(wurzel)))
	pu(32, uint64(len(meta)))
	datenOff := kopfLaenge + uint64(len(wurzel)+len(meta))
	pu(40, datenOff)
	pu(56, datenOff)
	pu(64, uint64(len(daten)))
	k[97], k[98], k[99], k[100], k[101] = komprGzip, komprGzip, 1, 0, byte(zmax)
	pg := func(i int, v float64) { binary.LittleEndian.PutUint32(k[i:], uint32(int32(math.Round(v*1e7)))) }
	pg(102, box[0])
	pg(106, box[1])
	pg(110, box[2])
	pg(114, box[3])
	var b []byte
	b = append(append(append(append(b, k...), wurzel...), meta...), daten...)
	return os.WriteFile(pfad, b, 0o644)
}
