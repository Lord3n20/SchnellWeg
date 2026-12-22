// Häufig gesucht (D-65, wie app/lib/haeufig.dart): über die Suche gewählte Ziele und Verbindungen, nur im localStorage
// dieses Browsers. Ohne Ausgangsort-Gewicht: das Panel kennt keinen eigenen Standort.
"use strict";

const Haeufig = (() => {
  const SCHLUESSEL = "schnellweg.haeufig";
  const MIN_TREFFER = 2, MAX_TREFFER = 20, MAX_EINTRAEGE = 100, HALBWERT_TAGE = 30, MAX_TAGE = 180, TAG = 86400000;

  const meterZwischen = (a, b) => {
    const k = Math.PI / 180, x = (b.lon - a.lon) * k * Math.cos((a.lat + b.lat) / 2 * k), y = (b.lat - a.lat) * k;
    return Math.hypot(x, y) * 6371000;
  };
  const gleichOrt = (a, b) => !a || !b ? !a && !b : a.name === b.name && meterZwischen(a, b) < 200;
  // derselbe Ort, auch unter anderem Namen (umbenannter Favorit)
  const selberOrt = (a, b) => gleichOrt(a, b) || meterZwischen(a, b) < 30;
  const suchForm = (s) => s.toLowerCase().replace(/ß/g, "ss").normalize("NFD").replace(/[\u0300-\u036f]/g, "")
    .replace(/([aou])e/g, "$1").replace(/[^a-z0-9]+/g, " ").trim().replace(/hauptbahnhof/g, "hbf");

  let ersatz = []; // falls der Browser nichts speichern lässt
  function lesen() {
    try {
      const l = JSON.parse(localStorage.getItem(SCHLUESSEL) || "[]");
      return l.filter((v) => v && v.ziel && Array.isArray(v.treffer));
    } catch (_) { return ersatz; }
  }
  function speichern(l) {
    ersatz = l;
    try { localStorage.setItem(SCHLUESSEL, JSON.stringify(l)); } catch (_) {}
  }

  const tagesart = (d) => (d.getDay() >= 1 && d.getDay() <= 5 ? 1 : d.getDay() === 6 ? 6 : 7);
  function punkte(v, jetzt) {
    let summe = 0;
    for (const ms of v.treffer) {
      const t = new Date(ms);
      let w = Math.pow(0.5, Math.max(0, jetzt - t) / TAG / HALBWERT_TAGE);
      const abstand = Math.abs((jetzt.getHours() - t.getHours()) * 60 + jetzt.getMinutes() - t.getMinutes());
      if (Math.min(abstand, 1440 - abstand) <= 90) w *= 2;
      if (tagesart(jetzt) === tagesart(t)) w *= 1.3;
      summe += w;
    }
    return summe;
  }

  const ort = (o) => ({ art: o.art, name: o.name, detail: o.detail || "", lat: o.lat, lon: o.lon });

  // Eine Wahl aus der Suche zählen. start = null: von Zuhause.
  function merken(start, ziel, jetzt = new Date()) {
    let l = lesen();
    let v = l.find((x) => gleichOrt(x.start, start) && gleichOrt(x.ziel, ziel));
    if (!v) l.push(v = { start: start ? ort(start) : null, ziel: ort(ziel), treffer: [] });
    v.treffer.push(jetzt.getTime());
    if (v.treffer.length > MAX_TREFFER) v.treffer.shift();
    for (const x of l) x.treffer = x.treffer.filter((ms) => jetzt - ms <= MAX_TAGE * TAG);
    l = l.filter((x) => x.treffer.length);
    if (l.length > MAX_EINTRAEGE) l = l.sort((a, b) => b.treffer.at(-1) - a.treffer.at(-1)).slice(0, MAX_EINTRAEGE);
    speichern(l);
  }

  // Häufig Gesuchtes und Favoriten ohne Dubletten: ohne Eingabe q die n besten häufigen Suchen, beim Tippen alles
  // Häufige und alle Favoriten, deren Name oder Adresse passt. nurZiele (Startwahl): keine Verbindungen.
  function vorschlaege({ q = "", favoriten = [], nurZiele = false, n = 4, jetzt = new Date() } = {}) {
    const woerter = suchForm(q).split(" ").filter(Boolean);
    const passt = (o) => { const text = suchForm(o.name + " " + (o.detail || "")); return woerter.every((w) => text.includes(w)); };
    const l = [];
    let offen = favoriten.slice();
    for (const v of lesen()) {
      if (nurZiele && v.start) continue;
      // ein Favorit kann umbenannt sein: dann zählt der Ort, und er erscheint unter seinem Favoritennamen
      const f = v.start ? null : favoriten.find((x) => selberOrt(x, v.ziel));
      if (f) offen = offen.filter((x) => !selberOrt(x, f));
      if (v.treffer.length < MIN_TREFFER) { if (f) offen.push(f); continue; }
      if (!woerter.length || passt(v.ziel) || (f && passt(f)))
        l.push({ start: v.start, ziel: f || v.ziel, gemerkt: v, favorit: !!f, punkte: punkte(v, jetzt) });
    }
    l.sort((a, b) => b.punkte - a.punkte);
    if (!woerter.length) return l.slice(0, n);
    return l.concat(offen.filter(passt).map((f) => ({ start: null, ziel: f, gemerkt: null, favorit: true })));
  }

  // Aus dem Verlauf streichen (auch wenn unter dem Favoritennamen angezeigt).
  function entfernen(v) {
    const g = v.gemerkt;
    speichern(lesen().filter((x) => !(gleichOrt(x.start, g.start) && gleichOrt(x.ziel, g.ziel))));
  }

  return { merken, vorschlaege, entfernen, selberOrt };
})();
if (typeof module !== "undefined") module.exports = Haeufig;
