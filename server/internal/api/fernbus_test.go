package api

import (
	"strings"
	"testing"
	"time"
)

// D-63: Fahrten mit eigenem Ticket (FlixBus …) nur mit "fernbus": true, in Route und Abfahrten.
func TestFernbus(t *testing.T) {
	s := testServer(time.Date(2026, 10, 28, 0, 0, 0, 0, Berlin))
	s.Current().TT.Routes[0].Eigen = true
	von := `"from":{"lat":50.7701,"lon":6.08},"to":{"lat":50.7799,"lon":6.08},"time":"2026-10-28T08:05:00+01:00"`
	if w, r := post(s, `{`+von+`}`); w.Code == 200 && len(r.Journeys) > 0 {
		t.Fatalf("ohne fernbus gefunden: %s", w.Body)
	}
	w, r := post(s, `{`+von+`,"fernbus":true}`)
	if w.Code != 200 || len(r.Journeys) != 1 || !r.Journeys[0].Legs[1].Eigen {
		t.Fatalf("mit fernbus: Code %d %s", w.Code, w.Body)
	}
	zeit := `"time":"2026-10-28T07:58:00+01:00"`
	if b := postTo(s, "/v1/departures", `{"stops":["A"],`+zeit+`}`).Body.String(); !strings.Contains(b, `"A":[]`) {
		t.Fatalf("ohne fernbus: %s", b)
	}
	if b := postTo(s, "/v1/departures", `{"stops":["A"],"fernbus":true,`+zeit+`}`).Body.String(); !strings.Contains(b, `"eigen":true`) {
		t.Fatalf("mit fernbus: %s", b)
	}
}
