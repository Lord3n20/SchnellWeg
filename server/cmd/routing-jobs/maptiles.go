package main

import (
	"context"

	"github.com/Lord3n20/SchnellWeg/server/internal/jobs"
)

// jobMap: Den Kartenbestand lädt seit D-59 routing-core selbst (Regionen aus dem Protomaps-Build, eigene
// Dateien unter /data/karten). Der Job bleibt nur als Name, damit alte Add-on-Optionen („…,map,…“) gültig
// bleiben; ein vorhandener map/current dient routing-core übergangsweise als Quelle.
func jobMap(ctx context.Context, w *jobs.Watch) (string, error) {
	return "Karte lädt routing-core selbst (D-59)", errSkip
}
