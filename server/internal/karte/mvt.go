package karte

import (
	"errors"
	"math"
	"strconv"

	"google.golang.org/protobuf/encoding/protowire"
)

// Mapbox Vector Tile 2.1, nur was zum Zeichnen nötig ist: Ebenen nach Name, Merkmale mit Typ, Tags
// und Geometrie (Ringe/Linien als flache int32-Paare in Kachelkoordinaten 0…extent).

const (
	geoPunkt   = 1
	geoLinie   = 2
	geoFlaeche = 3
)

type ebene struct {
	name   string
	extent float64
	keys   []string
	werte  []string // alle Werte als Text (Zahlen/Wahrheitswerte formatiert)
	merk   []merkmal
}

type merkmal struct {
	typ   int
	tags  []uint32
	teile [][]int32 // je Ring/Linie/Punktgruppe x0,y0,x1,y1,…
}

func (e *ebene) wert(m *merkmal, key string) string {
	for i := 0; i+1 < len(m.tags); i += 2 {
		k, v := int(m.tags[i]), int(m.tags[i+1])
		if k < len(e.keys) && e.keys[k] == key && v < len(e.werte) {
			return e.werte[v]
		}
	}
	return ""
}

func (e *ebene) zahl(m *merkmal, key string, sonst float64) float64 {
	if f, err := strconv.ParseFloat(e.wert(m, key), 64); err == nil {
		return f
	}
	return sonst
}

type kachel map[string]*ebene

// dekodiere liest die gewünschten Ebenen einer (entpackten) MVT-Kachel.
func dekodiere(b []byte, gewuenscht map[string]bool) (kachel, error) {
	k := kachel{}
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return nil, errors.New("MVT kaputt")
		}
		b = b[n:]
		if num == 3 && typ == protowire.BytesType {
			v, n := protowire.ConsumeBytes(b)
			if n < 0 {
				return nil, errors.New("MVT kaputt")
			}
			b = b[n:]
			if e, err := dekodiereEbene(v, gewuenscht); err != nil {
				return nil, err
			} else if e != nil {
				k[e.name] = e
			}
			continue
		}
		if n = protowire.ConsumeFieldValue(num, typ, b); n < 0 {
			return nil, errors.New("MVT kaputt")
		}
		b = b[n:]
	}
	return k, nil
}

func ebenenName(b []byte) string {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return ""
		}
		b = b[n:]
		if num == 1 && typ == protowire.BytesType {
			v, _ := protowire.ConsumeBytes(b)
			return string(v)
		}
		if n = protowire.ConsumeFieldValue(num, typ, b); n < 0 {
			return ""
		}
		b = b[n:]
	}
	return ""
}

func dekodiereEbene(b []byte, gewuenscht map[string]bool) (*ebene, error) {
	name := ebenenName(b)
	if !gewuenscht[name] {
		return nil, nil
	}
	e := &ebene{name: name, extent: 4096}
	var roh [][]byte
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return nil, errors.New("MVT-Ebene kaputt")
		}
		b = b[n:]
		switch {
		case num == 2 && typ == protowire.BytesType:
			v, n := protowire.ConsumeBytes(b)
			if n < 0 {
				return nil, errors.New("MVT-Ebene kaputt")
			}
			roh, b = append(roh, v), b[n:]
		case num == 3 && typ == protowire.BytesType:
			v, n := protowire.ConsumeBytes(b)
			if n < 0 {
				return nil, errors.New("MVT-Ebene kaputt")
			}
			e.keys, b = append(e.keys, string(v)), b[n:]
		case num == 4 && typ == protowire.BytesType:
			v, n := protowire.ConsumeBytes(b)
			if n < 0 {
				return nil, errors.New("MVT-Ebene kaputt")
			}
			e.werte, b = append(e.werte, wertText(v)), b[n:]
		case num == 5 && typ == protowire.VarintType:
			v, n := protowire.ConsumeVarint(b)
			if n < 0 {
				return nil, errors.New("MVT-Ebene kaputt")
			}
			if v > 0 {
				e.extent = float64(v)
			}
			b = b[n:]
		default:
			if n = protowire.ConsumeFieldValue(num, typ, b); n < 0 {
				return nil, errors.New("MVT-Ebene kaputt")
			}
			b = b[n:]
		}
	}
	e.merk = make([]merkmal, 0, len(roh))
	for _, r := range roh {
		m, err := dekodiereMerkmal(r)
		if err != nil {
			return nil, err
		}
		if len(m.teile) > 0 {
			e.merk = append(e.merk, m)
		}
	}
	return e, nil
}

func wertText(b []byte) string {
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return ""
		}
		b = b[n:]
		switch {
		case num == 1 && typ == protowire.BytesType:
			v, _ := protowire.ConsumeBytes(b)
			return string(v)
		case num == 2 && typ == protowire.Fixed32Type:
			v, _ := protowire.ConsumeFixed32(b)
			return strconv.FormatFloat(float64(math.Float32frombits(v)), 'g', -1, 32)
		case num == 3 && typ == protowire.Fixed64Type:
			v, _ := protowire.ConsumeFixed64(b)
			return strconv.FormatFloat(math.Float64frombits(v), 'g', -1, 64)
		case (num == 4 || num == 5) && typ == protowire.VarintType:
			v, _ := protowire.ConsumeVarint(b)
			if num == 4 {
				return strconv.FormatInt(int64(v), 10)
			}
			return strconv.FormatUint(v, 10)
		case num == 6 && typ == protowire.VarintType:
			v, _ := protowire.ConsumeVarint(b)
			return strconv.FormatInt(protowire.DecodeZigZag(v), 10)
		case num == 7 && typ == protowire.VarintType:
			v, _ := protowire.ConsumeVarint(b)
			return strconv.FormatBool(v != 0)
		}
		if n = protowire.ConsumeFieldValue(num, typ, b); n < 0 {
			return ""
		}
		b = b[n:]
	}
	return ""
}

func gepackt(b []byte) ([]uint32, error) {
	var out []uint32
	for len(b) > 0 {
		v, n := protowire.ConsumeVarint(b)
		if n < 0 {
			return nil, errors.New("MVT-Liste kaputt")
		}
		out, b = append(out, uint32(v)), b[n:]
	}
	return out, nil
}

func dekodiereMerkmal(b []byte) (merkmal, error) {
	var m merkmal
	var geo []uint32
	for len(b) > 0 {
		num, typ, n := protowire.ConsumeTag(b)
		if n < 0 {
			return m, errors.New("MVT-Merkmal kaputt")
		}
		b = b[n:]
		switch {
		case (num == 2 || num == 4) && typ == protowire.BytesType:
			v, n := protowire.ConsumeBytes(b)
			if n < 0 {
				return m, errors.New("MVT-Merkmal kaputt")
			}
			b = b[n:]
			l, err := gepackt(v)
			if err != nil {
				return m, err
			}
			if num == 2 {
				m.tags = l
			} else {
				geo = l
			}
		case num == 3 && typ == protowire.VarintType:
			v, n := protowire.ConsumeVarint(b)
			if n < 0 {
				return m, errors.New("MVT-Merkmal kaputt")
			}
			m.typ, b = int(v), b[n:]
		default:
			if n = protowire.ConsumeFieldValue(num, typ, b); n < 0 {
				return m, errors.New("MVT-Merkmal kaputt")
			}
			b = b[n:]
		}
	}
	m.teile = geometrie(geo)
	return m, nil
}

// geometrie wandelt die MVT-Befehle in Teile (Punkte, Linien, Ringe; Ringe ohne Wiederholung des Starts).
func geometrie(g []uint32) [][]int32 {
	var teile [][]int32
	var cur []int32
	var x, y int32
	for i := 0; i < len(g); {
		bef, anz := g[i]&7, int(g[i]>>3)
		i++
		switch bef {
		case 1, 2: // MoveTo, LineTo
			if bef == 1 && len(cur) > 0 {
				teile, cur = append(teile, cur), nil
			}
			for j := 0; j < anz && i+1 < len(g); j++ {
				x += int32(protowire.DecodeZigZag(uint64(g[i])))
				y += int32(protowire.DecodeZigZag(uint64(g[i+1])))
				i += 2
				cur = append(cur, x, y)
			}
		case 7: // ClosePath
		default:
			return teile
		}
	}
	if len(cur) > 0 {
		teile = append(teile, cur)
	}
	return teile
}
