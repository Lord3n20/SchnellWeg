package raptor

import (
	"archive/zip"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestIsEigen(t *testing.T) {
	for _, c := range []struct {
		agentur string
		typ     int
		line    string
		want    bool
	}{
		{"Flixbus", 3, "001", true}, {"FlixTrain", 2, "FLX10", true}, {"", 2, "FLX20", true}, {"BlaBlaCar Bus", 3, "", true},
		{"Irgendwer", 202, "X", true}, {"ASEAG", 3, "33", false}, {"DB Regio", 2, "RE4", false}, {"", 3, "N1", false},
	} {
		if IsEigen(c.agentur, c.typ, c.line) != c.want {
			t.Errorf("%+v: erwartet %v", c, c.want)
		}
	}
}

// FlixBus aus de_nv: Agentur „Flixbus“, route_type 3, Linie „001“ → Eigen; der ASEAG-Bus nicht. Ohne fernbus
// (NoEigen) findet der Router nur den langsameren ASEAG-Bus (D-62).
func TestEigenLadenUndFiltern(t *testing.T) {
	pfad := filepath.Join(t.TempDir(), "g.zip")
	f, err := os.Create(pfad)
	if err != nil {
		t.Fatal(err)
	}
	w := zip.NewWriter(f)
	for n, inhalt := range map[string]string{
		"agency.txt": "agency_id,agency_name\n3m,Flixbus\nas,ASEAG\n",
		"stops.txt":  "stop_id,stop_name,stop_lat,stop_lon\na,A,50.77,6.08\nb,B,50.78,6.09\n",
		"routes.txt": "route_id,agency_id,route_short_name,route_type\nfx,3m,001,3\nbus,as,33,3\n",
		"trips.txt":  "route_id,service_id,trip_id\nfx,alle,f1\nbus,alle,b1\n",
		"stop_times.txt": "trip_id,arrival_time,departure_time,stop_id,stop_sequence\n" +
			"f1,08:00:00,08:00:00,a,1\nf1,08:10:00,08:10:00,b,2\nb1,08:00:00,08:00:00,a,1\nb1,08:30:00,08:30:00,b,2\n",
		"calendar.txt": "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date\nalle,1,1,1,1,1,1,1,20200101,20991231\n",
	} {
		d, _ := w.Create(n)
		d.Write([]byte(inhalt))
	}
	w.Close()
	f.Close()
	tt, err := Load([]string{pfad}, time.Date(2026, 12, 17, 0, 0, 0, 0, time.UTC), 0)
	if err != nil {
		t.Fatal(err)
	}
	eigen := 0
	for _, r := range tt.Routes {
		if r.Eigen != (r.Trips[0].Line == "001") || r.Trips[0].Eigen != r.Eigen {
			t.Errorf("Linie %s: Eigen=%v", r.Trips[0].Line, r.Eigen)
		}
		if r.Eigen {
			eigen++
		}
	}
	if eigen != 1 || len(tt.Routes) != 2 {
		t.Fatalf("%d Muster, %d mit eigenem Ticket", len(tt.Routes), eigen)
	}
	a, b := tt.StopIndex["0:a"], tt.StopIndex["0:b"]
	r := NewRouter(tt)
	if got := r.Query(7*3600+59*60, []Access{{a, 0}}, []Access{{b, 0}}, 2).ArrByTrips[1]; got != 8*3600+600 {
		t.Fatalf("mit Fernbus: Ankunft %d", got)
	}
	r.NoEigen = true
	if got := r.Query(7*3600+59*60, []Access{{a, 0}}, []Access{{b, 0}}, 2).ArrByTrips[1]; got != 8*3600+1800 {
		t.Fatalf("ohne Fernbus: Ankunft %d", got)
	}
}

// Fußwege dürfen nicht am Lauftag hängen: LoadHalte nimmt jeden je bedienten Halt, unbediente nicht.
func TestLoadHalte(t *testing.T) {
	pfad := filepath.Join(t.TempDir(), "g.zip")
	f, err := os.Create(pfad)
	if err != nil {
		t.Fatal(err)
	}
	w := zip.NewWriter(f)
	for n, inhalt := range map[string]string{
		"stops.txt":      "stop_id,stop_name,stop_lat,stop_lon\na,A,50.770,6.08\nb,B,50.771,6.08\nc,C,50.772,6.08\n",
		"stop_times.txt": "trip_id,arrival_time,departure_time,stop_id,stop_sequence\nt,08:00:00,08:00:00,a,1\nt,08:10:00,08:10:00,b,2\n",
	} {
		d, _ := w.Create(n)
		d.Write([]byte(inhalt))
	}
	w.Close()
	f.Close()
	tt, err := LoadHalte([]string{pfad}, 400)
	if err != nil {
		t.Fatal(err)
	}
	if len(tt.Footpaths[0]) != 1 || tt.Footpaths[0][0].To != 1 || len(tt.Footpaths[1]) != 1 || len(tt.Footpaths[2]) != 0 {
		t.Fatalf("Fußwege: %v", tt.Footpaths)
	}
}
