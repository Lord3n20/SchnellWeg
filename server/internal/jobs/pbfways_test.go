package jobs

import (
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"fmt"
	"testing"

	"github.com/paulmach/osm"
	"google.golang.org/protobuf/encoding/protowire"
)

func pbfField(b []byte, n protowire.Number, sub []byte) []byte {
	return protowire.AppendBytes(protowire.AppendTag(b, n, protowire.BytesType), sub)
}

func pbfNum(b []byte, n protowire.Number, v uint64) []byte {
	return protowire.AppendVarint(protowire.AppendTag(b, n, protowire.VarintType), v)
}

func pbfBlob(out *bytes.Buffer, typ string, blob []byte) {
	head := pbfNum(pbfField(nil, 1, []byte(typ)), 3, uint64(len(blob)))
	binary.Write(out, binary.BigEndian, uint32(len(head)))
	out.Write(head)
	out.Write(blob)
}

func TestPBFWays(t *testing.T) {
	var strs []byte
	for _, s := range []string{"", "highway", "residential", "surface", "sett", "name", "x"} {
		strs = pbfField(strs, 1, []byte(s))
	}
	way := pbfNum(nil, 1, 7)
	way = pbfField(way, 2, []byte{1, 3, 5})
	way = pbfField(way, 3, []byte{2, 4, 6})
	group := pbfField(pbfField(nil, 3, way), 3, pbfNum(nil, 1, 8))
	block := pbfField(pbfField(nil, 1, strs), 2, group)
	var zb bytes.Buffer
	z := zlib.NewWriter(&zb)
	z.Write(block)
	z.Close()

	var in bytes.Buffer
	pbfBlob(&in, "OSMHeader", pbfField(nil, 1, []byte("egal")))
	pbfBlob(&in, "OSMData", pbfField(pbfNum(nil, 2, uint64(len(block))), 3, zb.Bytes()))
	pbfBlob(&in, "OSMData", pbfField(nil, 1, block))

	var got []string
	err := PBFWays(bytes.NewReader(in.Bytes()), []string{"highway", "surface"}, func(id int64, tags osm.Tags) error {
		got = append(got, fmt.Sprint(id, tags))
		return nil
	})
	want := "[7 [{highway residential} {surface sett}] 8 [] 7 [{highway residential} {surface sett}] 8 []]"
	if err != nil || fmt.Sprint(got) != want {
		t.Fatal(err, got)
	}
	cut := in.Bytes()[:in.Len()-3]
	if PBFWays(bytes.NewReader(cut), nil, func(int64, osm.Tags) error { return nil }) == nil {
		t.Fatal("abgeschnittene Datei nicht bemerkt")
	}
}
