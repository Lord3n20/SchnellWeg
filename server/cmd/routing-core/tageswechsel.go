package main

import (
	"log"
	"time"

	"github.com/Lord3n20/SchnellWeg/server/internal/api"
)

const tageswechselMaxPause = 15 * time.Minute

// tageswechsel lädt nach Mitternacht den Plan des neuen Betriebstags. Schlägt das fehl, wird mit wachsendem Abstand
// weiterversucht, bis es klappt; bis dahin bleibt der alte Tag (Anfragen bekommen „anderer_betriebstag“).
func tageswechsel(geladen time.Time, heute func() time.Time, load func(time.Time) (*api.Plan, error),
	swap func(*api.Plan), schlafe func(time.Duration)) {
	pause := time.Minute
	for {
		tag := heute() // bei jedem Versuch neu: Ausfälle über Mitternacht laden den dann gültigen Tag
		if !tag.After(geladen) {
			schlafe(time.Until(geladen.AddDate(0, 0, 1)))
			continue
		}
		p, err := load(tag)
		if err != nil {
			log.Print("Fehler beim Tageswechsel: ", err)
			schlafe(pause)
			pause = min(2*pause, tageswechselMaxPause)
			continue
		}
		swap(p) // alter Plan wird frei, sobald die letzte Anfrage darauf fertig ist
		geladen, pause = tag, time.Minute
	}
}
