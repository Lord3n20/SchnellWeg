#!/usr/bin/env python3
"""Baut app/assets/korporationen.json aus der Couleurbummel-Liste (D-50).

Quelle: CSV „wikipedia-corporations-cleaned_V*.csv“ aus github.com/heinstalator/couleurbummel_database_failback
(Releases), aus Wikipedia-Listen erzeugt, nicht geprüft. Übernommen werden alle Häuser (DE/AT/CH) mit Anschrift oder
Koordinaten, die Karte reicht seit D-59 über die alte Region hinaus. Fehlen Koordinaten, sucht der eigene Server die Anschrift (/v1/search, mTLS); nur ein
Treffer der Art „adresse“ mit derselben Postleitzahl zählt. Kennt er sie nicht (Adressdatenbank lückenhaft), fragt das
Skript einmalig Nominatim (OSM, ODbL; nur die Anschrift des Hauses, 1 Anfrage/s). Was sich nicht finden lässt, wird
aufgelistet und fällt weg.

Aufruf: scripts/korporationen.py <csv> <basis-url> <cert.pem> <key.pem>
"""
import csv
import json
import ssl
import sys
import urllib.request
from pathlib import Path

WURZEL = Path(__file__).resolve().parent.parent
FARBEN = {0: "unbekannt", 1: "keine Farben", 2: "nadeltragend", 3: "farbenführend", 4: "fakultativ farbentragend", 5: "farbentragend"}
FECHTEN = {0: "unbekannt", 1: "nichtschlagend", 2: "frei schlagend", 3: "fakultativ schlagend", 4: "pflichtschlagend"}


def suche(basis, ctx, q):
    req = urllib.request.Request(basis.rstrip("/") + "/v1/search", data=json.dumps({"q": q, "n": 3}).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, context=ctx, timeout=10) as r:
        return json.load(r).get("hits") or []


def nominatim(strasse, plz, stadt, land):
    import time
    import urllib.parse
    time.sleep(1.1)  # Nutzungsregeln: höchstens 1 Anfrage je Sekunde
    q = urllib.parse.urlencode({"street": strasse, "postalcode": plz, "city": stadt, "countrycodes": land.lower(), "format": "jsonv2", "limit": 1})
    req = urllib.request.Request("https://nominatim.openstreetmap.org/search?" + q, headers={"User-Agent": "SchnellWeg-Datenaufbereitung/1"})
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            h = json.load(r)
    except OSError:
        return None
    return (float(h[0]["lat"]), float(h[0]["lon"])) if h else None


def zahl(s, sonst=0):
    try:
        return int(s)
    except ValueError:
        return sonst


def main():
    pfad, basis, cert, key = sys.argv[1:5]
    ctx = ssl.create_default_context()
    ctx.load_cert_chain(cert, key)
    aus, fehlt = [], []
    for z in csv.DictReader(open(pfad, encoding="utf-8")):
        if z.get("hidden", "").strip().lower() in ("1", "true"):
            continue
        strasse, plz, stadt = z["street"].strip(), z["postalCode"].strip(), z["city"].strip()
        lat, lon = z["latitude"].strip(), z["longitude"].strip()
        if lat and lon:
            lat, lon = float(lat), float(lon)
        elif strasse and plz:
            treffer = []
            if z["country"] == "DE":  # eigener Server kennt nur deutsche Anschriften
                try:
                    treffer = [h for h in suche(basis, ctx, f"{strasse}, {plz}") if h["kind"] == "adresse" and plz in h.get("detail", "")]
                except OSError:
                    pass
            if treffer:
                lat, lon = treffer[0]["lat"], treffer[0]["lon"]
            elif (n := nominatim(strasse, plz, stadt, z["country"] or "de")) is not None:
                lat, lon = n
            else:
                fehlt.append(f"{z['shortName']}: {strasse}, {plz} {stadt}")
                continue
        else:
            continue
        e = {"n": z["shortName"].strip(), "lat": round(lat, 6), "lon": round(lon, 6)}
        if z["longName"].strip() and z["longName"].strip() != e["n"]:
            e["l"] = z["longName"].strip()
        if strasse:
            e["a"] = f"{strasse}, {plz} {stadt}".strip(", ")
        for k, q in (("v", "organisations"), ("f", "colours"), ("g", "foundationDate"), ("w", "website"), ("j", "jourFixe"), ("m", "motto")):
            if z[q].strip():
                e[k] = z[q].strip()
        if zahl(z["coloursPrinciple"]):
            e["fp"] = FARBEN.get(zahl(z["coloursPrinciple"]), "")
        if zahl(z["fencingPrinciple"]):
            e["sp"] = FECHTEN.get(zahl(z["fencingPrinciple"]), "")
        aus.append(e)
    aus.sort(key=lambda e: (e["lat"], e["lon"]))
    ziel = WURZEL / "app/assets/korporationen.json"
    ziel.parent.mkdir(exist_ok=True)
    ziel.write_text(json.dumps({"quelle": "Wikipedia (CC BY-SA 4.0) über Couleurbummel-Liste v1.0.0alpha, ungeprüft", "eintraege": aus},
                               ensure_ascii=False, separators=(",", ":")) + "\n", encoding="utf-8")
    print(f"{len(aus)} Häuser → {ziel.relative_to(WURZEL)}")
    if fehlt:
        print(f"{len(fehlt)} Anschriften nicht gefunden:")
        print("\n".join("  " + f for f in fehlt))


if __name__ == "__main__":
    main()
