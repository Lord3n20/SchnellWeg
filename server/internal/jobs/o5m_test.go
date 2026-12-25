package jobs

import (
	"bytes"
	"encoding/binary"
	"testing"
)

func TestRenumberO5M(t *testing.T) {
	v := func(ids ...int64) (b []byte) {
		for _, i := range ids {
			b = binary.AppendVarint(b, i)
		}
		return
	}
	cat := func(p ...[]byte) []byte { return bytes.Join(p, nil) }
	rec := func(typ byte, body []byte) []byte {
		return cat([]byte{typ}, binary.AppendUvarint(nil, uint64(len(body))), body)
	}
	reset := []byte{0xff}
	// Knoten 70000 und 200000; Weg 500 → beide + fehlender Knoten 9; Relation 42 mit Weg und zwei Knoten.
	// Ohne Versionsangaben (Byte 0); Zeichenketten teils inline, teils als Verweis in die Tabelle.
	// Nach reset beginnen die Verweise wieder bei 0, die Relation steht also mit ihren eigenen Zählern da.
	build := func(n1, n2, w, miss int64) []byte {
		refs := v(n1, n2-n1, miss-n2)
		members := cat(
			v(w), []byte("\x001x\x00"), // Weg w, Rolle „x“
			v(n2), []byte("\x000\x00"), // Knoten n2, ohne Rolle
			v(miss-n2), []byte{1}, // Knoten miss, Verweis auf die letzte Zeichenkette
		)
		return cat(reset, rec(0xe0, []byte("o5m2")),
			rec(0x10, cat(v(n1), []byte{0}, v(10, 20), []byte("\x00a\x00b\x00"))),
			rec(0x10, cat(v(n2-n1), []byte{0}, v(1, 1), []byte{1})),
			reset,
			rec(0x11, cat(v(w), []byte{0}, binary.AppendUvarint(nil, uint64(len(refs))), refs)),
			reset,
			rec(0x12, cat(v(42), []byte{0}, binary.AppendUvarint(nil, uint64(len(members))), members)),
			[]byte{0xfe})
	}
	var out bytes.Buffer
	if err := RenumberO5M(&out, bytes.NewReader(build(70000, 200000, 500, 9))); err != nil {
		t.Fatal(err)
	}
	if want := build(1, 2, 1, 3); !bytes.Equal(out.Bytes(), want) {
		t.Fatalf("\n%x\n%x", out.Bytes(), want)
	}
	if err := RenumberO5M(&out, bytes.NewReader(build(200000, 70000, 500, 9))); err == nil {
		t.Fatal("unsortierte IDs nicht erkannt")
	}
}
