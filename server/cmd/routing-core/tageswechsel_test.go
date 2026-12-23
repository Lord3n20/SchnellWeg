package main

import (
	"errors"
	"slices"
	"testing"
	"time"

	"github.com/Lord3n20/SchnellWeg/server/internal/api"
)

func TestTageswechselVersuchtWeiter(t *testing.T) {
	tag := func(d int) time.Time { return time.Date(2026, 1, d, 0, 0, 0, 0, time.UTC) }
	jetzt := tag(2)
	var pausen []time.Duration
	var geladen []time.Time
	fehler, getauscht := 8, 0
	type ende struct{}
	func() {
		defer func() {
			if r := recover(); r != (ende{}) {
				panic(r)
			}
		}()
		tageswechsel(tag(1), func() time.Time { return jetzt },
			func(d time.Time) (*api.Plan, error) {
				geladen = append(geladen, d)
				if fehler > 0 {
					fehler--
					if fehler == 0 {
						jetzt = tag(3) // Ausfall bis über die nächste Mitternacht
					}
					return nil, errors.New("kaputt")
				}
				return nil, nil
			},
			func(*api.Plan) { getauscht++ },
			func(d time.Duration) {
				if getauscht > 0 {
					panic(ende{})
				}
				pausen = append(pausen, d)
			})
	}()
	m := time.Minute
	want := []time.Duration{m, 2 * m, 4 * m, 8 * m, 15 * m, 15 * m, 15 * m, 15 * m}
	if !slices.Equal(pausen, want) {
		t.Fatalf("Pausen %v", pausen)
	}
	if getauscht != 1 || len(geladen) != 9 || !geladen[8].Equal(tag(3)) {
		t.Fatalf("getauscht %d, geladen %v", getauscht, geladen)
	}
}
