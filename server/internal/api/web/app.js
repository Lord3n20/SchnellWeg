// SchnellWeg im Browser (D-56): Startseite mit Karte und Abfahrten vor der Tür, Verbindungssuche (ÖPNV).
// Alle Adressen relativ, weil HA-Ingress die Seite unter einem eigenen Pfad ausliefert.
"use strict";

const $ = (id) => document.getElementById(id);
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };
const abs = (p) => new URL(p, document.baseURI).href;
const NAH_M = 320;         // „vor der Tür“: Halte bis zu dieser Luftlinie um Zuhause
const TAKT_MS = 30000;     // Abfahrten auffrischen, nur bei sichtbarer Seite

const zustand = {
  zuhause: null,           // [lat, lon] aus der Add-on-Option
  halte: null,             // {ids, namen, lat, lon, index: Map id→i}
  von: null, nach: null,   // {name, lat, lon}
  verbindungen: null, gewaehlt: -1,
  ansicht: "start",        // start | halt | verbindungen
  haltName: null,          // gewählter Halt (Name; alle Steige)
  marker: [],
  fav: null,               // {version, eintraege, basis} oder null = kein Abgleich (D-57)
};

async function api(pfad, body) {
  const r = await fetch(abs(pfad), body === undefined ? {} : {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
  if (!r.ok) {
    let art = "HTTP " + r.status;
    try { art = (await r.json()).error || art; } catch (_) {}
    throw new Error(art);
  }
  return r.json();
}

// ---------- Zeit ----------
const uhr = (t) => new Date(t).toLocaleTimeString("de-DE", { hour: "2-digit", minute: "2-digit" });
const minuten = (ms) => Math.round(ms / 60000);
function dauer(ms) {
  const m = minuten(ms);
  return m < 60 ? m + " min" : Math.floor(m / 60) + " h " + String(m % 60).padStart(2, "0");
}

// ---------- Entfernung ----------
function meter(a, b) {
  const k = Math.PI / 180, x = (b[1] - a[1]) * k * Math.cos((a[0] + b[0]) / 2 * k), y = (b[0] - a[0]) * k;
  return Math.hypot(x, y) * 6371000;
}

// ---------- Karte ----------
let karte;
function karteAufbauen() {
  // Rasterkacheln vom Server (D-59), im Dunkelmodus invertiert wie in der App
  const dunkel = matchMedia("(prefers-color-scheme: dark)").matches;
  const zentrum = zustand.zuhause ? [zustand.zuhause[1], zustand.zuhause[0]] : [6.0839, 50.7753];
  const s = (window.devicePixelRatio || 1) > 1.2 ? 2 : 1;
  karte = new maplibregl.Map({
    container: "karte",
    style: {
      version: 8,
      sources: { grund: { type: "raster", tiles: [abs("v1/karte/{z}/{x}/{y}.png?s=" + s)], tileSize: 256, minzoom: 0, maxzoom: 18,
        attribution: "© OpenStreetMap · Protomaps" } },
      layers: [{ id: "grund", type: "raster", source: "grund",
        paint: dunkel ? { "raster-brightness-min": 1, "raster-brightness-max": 0, "raster-saturation": -0.3 } : {} }],
    },
    center: zentrum, zoom: 15, maxZoom: 18, attributionControl: { compact: true },
  });
  karte.addControl(new maplibregl.NavigationControl({ showCompass: false }), "top-right");
  karte.once("style.load", () => {
    karte.addSource("weg", { type: "geojson", data: leer() });
    karte.addLayer({ id: "weg-fuss", type: "line", source: "weg", filter: ["==", ["get", "art"], "walk"],
      paint: { "line-color": "#777", "line-width": 4, "line-dasharray": [1, 1.5] }, layout: { "line-cap": "round" } });
    karte.addLayer({ id: "weg-fahrt", type: "line", source: "weg", filter: ["==", ["get", "art"], "ride"],
      paint: { "line-color": ["get", "farbe"], "line-width": 6 }, layout: { "line-cap": "round", "line-join": "round" } });
    zeichnen();
  });
  karte.on("click", (e) => {
    const p = { name: "Punkt auf der Karte", lat: e.lngLat.lat, lon: e.lngLat.lng };
    const box = el("div");
    box.append(el("div", "mt", "Punkt auf der Karte"));
    const k = el("div", "popup-knoepfe");
    const pop = new maplibregl.Popup({ closeButton: false }).setLngLat(e.lngLat);
    for (const [txt, feld] of [["Von hier", "von"], ["Hierhin", "nach"]]) {
      const b = el("button", "knopf", txt);
      b.onclick = () => { pop.remove(); setze(feld, p); suchen(); };
      k.append(b);
    }
    box.append(k);
    pop.setDOMContent(box).addTo(karte);
  });
}
const leer = () => ({ type: "FeatureCollection", features: [] });
const FARBEN = ["#0b6bcb", "#c2185b", "#2e7d32", "#ef6c00", "#6a1b9a", "#00838f"];

function punkt(lat, lon, cls, titel, klick) {
  const d = el("div", "punkt " + cls);
  if (titel) d.title = titel;
  if (klick) d.addEventListener("click", (e) => { e.stopPropagation(); klick(); });
  const m = new maplibregl.Marker({ element: d }).setLngLat([lon, lat]).addTo(karte);
  zustand.marker.push(m);
}

// Karte passend zur Ansicht: Startseite = Zuhause + Halte in der Nähe, Verbindung = Weg + Start/Ziel.
function zeichnen() {
  if (!karte || !karte.getSource("weg")) return;
  zustand.marker.forEach((m) => m.remove());
  zustand.marker = [];
  const fc = leer();
  const v = zustand.verbindungen && zustand.verbindungen[zustand.gewaehlt];
  if (zustand.ansicht === "verbindungen" && v) {
    const pkt = [];
    v.legs.forEach((l, i) => {
      const linie = l.mode === "walk" ? wegForm(l, v, i) : fahrtForm(l);
      if (linie.length > 1) {
        fc.features.push({ type: "Feature", properties: { art: l.mode === "walk" ? "walk" : "ride", farbe: FARBEN[i % FARBEN.length] },
          geometry: { type: "LineString", coordinates: linie } });
        pkt.push(...linie);
      }
    });
    if (zustand.von) punkt(zustand.von.lat, zustand.von.lon, "start", zustand.von.name);
    if (zustand.nach) punkt(zustand.nach.lat, zustand.nach.lon, "ziel", zustand.nach.name);
    if (pkt.length) {
      const b = new maplibregl.LngLatBounds(pkt[0], pkt[0]);
      pkt.forEach((p) => b.extend(p));
      karte.fitBounds(b, { padding: 50, maxZoom: 16, duration: 400 });
    }
  } else if (zustand.zuhause) {
    punkt(zustand.zuhause[0], zustand.zuhause[1], "heim", "Zuhause");
    for (const g of nahGruppen()) {
      for (const i of g.idx) punkt(zustand.halte.lat[i], zustand.halte.lon[i], "halt-p", g.name, () => haltZeigen(g.name));
    }
  }
  karte.getSource("weg").setData(fc);
}

// Fußweg: Form von Valhalla (polyline6), sonst gerade Linie zwischen den Enden.
function wegForm(l, v, i) {
  if (l.shape) return polyline6(l.shape);
  const a = l.from ? haltPos(l.from.id) : (i === 0 && zustand.von ? [zustand.von.lon, zustand.von.lat] : null);
  const b = l.to ? haltPos(l.to.id) : (i === v.legs.length - 1 && zustand.nach ? [zustand.nach.lon, zustand.nach.lat] : null);
  return a && b ? [a, b] : [];
}
function fahrtForm(l) {
  const ids = l.stops && l.stops.length ? l.stops : [l.from && l.from.id, l.to && l.to.id];
  return ids.map(haltPos).filter(Boolean);
}
function haltPos(id) {
  const i = id != null && zustand.halte ? zustand.halte.index.get(id) : undefined;
  return i === undefined ? null : [zustand.halte.lon[i], zustand.halte.lat[i]];
}
function polyline6(s) {
  const out = []; let i = 0, lat = 0, lon = 0;
  while (i < s.length) {
    for (const k of [0, 1]) {
      let shift = 0, res = 0, b;
      do { b = s.charCodeAt(i++) - 63; res |= (b & 31) << shift; shift += 5; } while (b >= 32);
      const d = res & 1 ? ~(res >> 1) : res >> 1;
      if (k === 0) lat += d; else lon += d;
    }
    out.push([lon / 1e6, lat / 1e6]);
  }
  return out;
}

// ---------- Halte ----------
async function halteLaden() {
  const d = await api("v1/stops");
  const n = d.stops.length, h = { ids: new Array(n), namen: new Array(n), lat: new Float64Array(n), lon: new Float64Array(n), index: new Map() };
  d.stops.forEach((s, i) => { h.ids[i] = s[0]; h.namen[i] = s[1]; h.lat[i] = s[2]; h.lon[i] = s[3]; h.index.set(s[0], i); });
  zustand.halte = h;
}
// Halte um Zuhause, nach Namen gebündelt (beide Richtungen zusammen), nächster zuerst.
let nahCache = null;
function nahGruppen() {
  if (nahCache) return nahCache;
  const h = zustand.halte, z = zustand.zuhause;
  if (!h || !z) return [];
  const gruppen = new Map();
  for (let i = 0; i < h.ids.length; i++) {
    if (Math.abs(h.lat[i] - z[0]) > 0.004 || Math.abs(h.lon[i] - z[1]) > 0.006) continue;
    const m = meter(z, [h.lat[i], h.lon[i]]);
    if (m > NAH_M) continue;
    const name = anzeigeName(h.namen[i]);
    const g = gruppen.get(name) || { name, m, idx: [] };
    g.m = Math.min(g.m, m); g.idx.push(i);
    gruppen.set(name, g);
  }
  nahCache = [...gruppen.values()].sort((a, b) => a.m - b.m);
  return nahCache;
}
// Feed-Namen tragen oft „sw“/„lw“ (Steig) und den Ort; für die Anzeige reicht der Kern.
const anzeigeName = (n) => n.replace(/\s+(sw|lw)$/i, "").replace(/^Aachen\s+/, "");

function gruppeIdx(name) {
  const h = zustand.halte, out = [];
  if (!h) return out;
  const nah = nahGruppen().find((g) => g.name === name);
  if (nah) return nah.idx;
  for (let i = 0; i < h.ids.length; i++) if (anzeigeName(h.namen[i]) === name) out.push(i);
  return out.slice(0, 30);
}

// ---------- Abfahrten ----------
async function abfahrten(idx, n) {
  const ids = idx.slice(0, 30).map((i) => zustand.halte.ids[i]);
  const d = await api("v1/departures", { stops: ids, n });
  const liste = [];
  for (const id of ids) for (const a of d.departures[id] || []) liste.push(a);
  const t = (a) => new Date(a.dep_rt || a.dep).getTime();
  liste.sort((a, b) => t(a) - t(b));
  const gesehen = new Set();
  return { rt: d.rt, liste: liste.filter((a) => !gesehen.has(a.trip_id) && gesehen.add(a.trip_id)) };
}

function abfahrtZeile(a) {
  const z = el("div", "abf");
  const lin = el("span", "linie" + (a.fern ? " fern" : ""), a.line);
  const richt = el("span", "richtung" + (a.canceled ? " weg" : ""), (a.headsign || "").replace(/\s+(sw|lw)\b.*$/i, ""));
  const plan = new Date(a.dep).getTime(), echt = a.dep_rt ? new Date(a.dep_rt).getTime() : null;
  const bis = minuten((echt || plan) - Date.now());
  const min = el("span", "min");
  if (a.canceled) { min.textContent = "fällt aus"; min.className += " spaet"; }
  else {
    min.textContent = bis < -1 ? "überfällig" : bis <= 0 ? "jetzt" : "in " + bis + " min";
    const vsp = echt == null ? null : minuten(echt - plan);
    const zu = el("small", vsp == null ? "mt" : vsp > 0 ? "spaet" : "puenktlich",
      " " + uhr(plan) + (vsp == null ? "" : vsp > 0 ? " +" + vsp : " ✓"));
    min.append(zu);
  }
  z.append(lin, richt, min);
  return z;
}

async function haltKarte(g, n, ziel) {
  const box = el("div", "halt");
  const kopf = el("div", "halt-kopf");
  kopf.append(el("span", null, g.name), el("small", null, g.m != null ? Math.round(g.m) + " m" : ""));
  kopf.onclick = () => haltZeigen(g.name);
  box.append(kopf);
  ziel.append(box);
  try {
    const { liste } = await abfahrten(g.idx, n);
    if (!liste.length) box.append(el("div", "mt", "Gerade keine Abfahrten."));
    liste.slice(0, n).forEach((a) => box.append(abfahrtZeile(a)));
  } catch (e) { box.append(el("div", "fehler", "Abfahrten nicht verfügbar (" + e.message + ")")); }
}

// ---------- Favoriten (D-57, wie in der App) ----------
const gleich = (a, b) => Math.abs(a.lat - b.lat) < 2e-4 && Math.abs(a.lon - b.lon) < 3e-4;
const istOrt = (e) => e.ordner === undefined;

async function favLaden() {
  try {
    const d = await api("v1/favoriten");
    zustand.fav = { version: d.version, eintraege: d.eintraege || [], basis: d.eintraege || [] };
  } catch (_) { zustand.fav = null; }
}

// Eigene Änderungen seit basis auf den Serverstand anwenden (gleiche Regeln wie zusammenfuehren in der App).
function zusammenfuehren(basis, lokal, server) {
  const bO = basis.filter(istOrt), lO = lokal.filter(istOrt);
  const bD = new Set(basis.filter((e) => !istOrt(e)).map((e) => e.ordner));
  const lD = new Set(lokal.filter((e) => !istOrt(e)).map((e) => e.ordner));
  const geloescht = bO.filter((o) => !lO.some((x) => gleich(x, o)));
  const neu = lO.filter((o) => !bO.some((x) => gleich(x, o)));
  const out = [], nachOben = [];
  let imWeg = false;
  for (const e of server) {
    if (!istOrt(e)) { imWeg = bD.has(e.ordner) && !lD.has(e.ordner); if (!imWeg) out.push(e); continue; }
    if (geloescht.some((x) => gleich(x, e))) continue;
    const l = lO.find((x) => gleich(x, e)), b = bO.find((x) => gleich(x, e));
    const o = l && b && l.name !== b.name ? { ...e, name: l.name } : e;
    (imWeg ? nachOben : out).push(o);
  }
  const dazu = [...nachOben, ...neu.filter((n) => !out.some((x) => istOrt(x) && gleich(x, n)))];
  const oben = out.findIndex((e) => !istOrt(e));
  out.splice(oben < 0 ? out.length : oben, 0, ...dazu);
  for (const n of lD) if (!bD.has(n) && !out.some((e) => e.ordner === n)) out.push({ ordner: n });
  return out;
}

async function favSchreiben(lokal) {
  const f = zustand.fav;
  let basis = f.version, ziel = lokal;
  for (let i = 0; i < 3; i++) {
    const r = await fetch(abs("v1/favoriten"), { method: "PUT", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ basis, eintraege: ziel }) });
    const d = await r.json().catch(() => ({}));
    if (r.ok) { zustand.fav = { version: d.version, eintraege: ziel, basis: ziel }; return true; }
    if (r.status !== 409) return false;
    ziel = zusammenfuehren(f.basis, lokal, d.eintraege || []);
    basis = d.version; // eigene Änderungen bleiben die seit f.basis, angewandt auf den jüngsten Serverstand
  }
  return false;
}

const favOrte = () => (zustand.fav ? zustand.fav.eintraege.filter(istOrt) : []);
const istFavorit = (p) => !!p && favOrte().some((o) => gleich(o, p));

async function favUmschalten(p) {
  const l = zustand.fav.eintraege.slice();
  const i = l.findIndex((e) => istOrt(e) && gleich(e, p));
  if (i >= 0) l.splice(i, 1);
  else {
    const oben = l.findIndex((e) => !istOrt(e));
    l.splice(oben < 0 ? l.length : oben, 0, { art: p.art || "karte", name: p.name, detail: p.detail || "", lat: p.lat, lon: p.lon });
  }
  if (!(await favSchreiben(l))) alert("Favoriten konnten nicht gespeichert werden.");
}

function favListe(ziel) {
  const f = zustand.fav;
  if (!f || !f.eintraege.length) return;
  ziel.append(el("h2", null, "Favoriten"));
  const box = el("div", "favs");
  for (const e of f.eintraege) {
    if (!istOrt(e)) { box.append(el("div", "fav-ordner", e.ordner)); continue; }
    const b = el("button", "fav", e.name);
    b.title = e.detail || "";
    b.onclick = () => { setze("nach", { name: e.name, lat: e.lat, lon: e.lon, art: e.art, detail: e.detail }); suchen(); };
    box.append(b);
  }
  ziel.append(box);
}

// ---------- Ansichten ----------
let takt = null;
function auffrischen(fn) {
  clearInterval(takt);
  takt = setInterval(() => { if (!document.hidden) fn(); }, TAKT_MS);
}

async function startZeigen() {
  zustand.ansicht = "start"; zustand.verbindungen = null;
  const ziel = $("inhalt");
  const render = async () => {
    const neu = el("div");
    favListe(neu);
    neu.append(el("h2", null, "Abfahrten vor der Tür"));
    if (!zustand.zuhause) neu.append(el("div", "mt", "Zuhause ist nicht eingestellt (Add-on-Option web_zuhause)."));
    else if (!zustand.halte) neu.append(el("div", "mt", "Lade Haltestellen …"));
    else {
      const gs = nahGruppen();
      if (!gs.length) neu.append(el("div", "mt", "Keine Haltestelle im Umkreis von " + NAH_M + " m."));
      await Promise.all(gs.map((g) => haltKarte(g, 4, neu)));
    }
    if (zustand.ansicht === "start") ziel.replaceChildren(neu);
  };
  await render();
  zeichnen();
  auffrischen(render);
}

async function haltZeigen(name) {
  zustand.ansicht = "halt"; zustand.haltName = name;
  const ziel = $("inhalt");
  const render = async () => {
    const neu = el("div");
    const k = el("div", "knopfzeile");
    const zur = el("button", "knopf", "← Zurück"); zur.onclick = startZeigen;
    const hin = el("button", "knopf", "Hierhin");
    const idx = gruppeIdx(name);
    hin.onclick = () => { const i = idx[0]; setze("nach", { name, lat: zustand.halte.lat[i], lon: zustand.halte.lon[i] }); suchen(); };
    k.append(zur, hin);
    neu.append(k, el("h2", null, name));
    await haltKarte({ name, idx, m: null }, 12, neu);
    if (zustand.ansicht === "halt" && zustand.haltName === name) ziel.replaceChildren(neu);
  };
  await render();
  const i = gruppeIdx(name)[0];
  if (i !== undefined && karte) karte.easeTo({ center: [zustand.halte.lon[i], zustand.halte.lat[i]], zoom: 16 });
  auffrischen(render);
}

async function suchen() {
  const von = zustand.von || (zustand.zuhause && { name: "Zuhause", lat: zustand.zuhause[0], lon: zustand.zuhause[1] });
  const nach = zustand.nach;
  if (!von || !nach) { $(nach ? "von" : "nach").focus(); return; }
  zustand.von = von;
  zustand.ansicht = "verbindungen";
  clearInterval(takt);
  const ziel = $("inhalt");
  ziel.replaceChildren(el("div", "mt", "Suche Verbindungen …"));
  const art = $("zeitart").value, body = { from: { lat: von.lat, lon: von.lon }, to: { lat: nach.lat, lon: nach.lon } };
  if (art !== "jetzt" && $("zeit").value) { body.time = new Date($("zeit").value).toISOString(); body.ankunft = art === "an"; }
  try {
    const d = await api("v1/route", body);
    zustand.verbindungen = (d.journeys || []).filter((j) => j.legs && j.legs.length);
    zustand.gewaehlt = zustand.verbindungen.length ? 0 : -1;
    verbindungenZeigen(d.rt);
  } catch (e) {
    ziel.replaceChildren(el("div", "fehler", "Keine Antwort vom Server (" + e.message + ")."));
  }
}

function verbindungenZeigen(rt) {
  const ziel = $("inhalt"), neu = el("div");
  const k = el("div", "knopfzeile");
  const zur = el("button", "knopf", "← Start"); zur.onclick = () => { setze("nach", null); startZeigen(); };
  const spaeter = el("button", "knopf", "Später");
  spaeter.onclick = () => {
    const v = zustand.verbindungen; if (!v || !v.length) return;
    const t = new Date(new Date(v[0].dep).getTime() + 60000);
    $("zeitart").value = "ab"; $("zeit").hidden = false; $("zeit").value = lokal(t); suchen();
  };
  k.append(zur, spaeter);
  if (zustand.fav && zustand.nach) {
    const stern = el("button", "knopf", istFavorit(zustand.nach) ? "★ Gemerkt" : "☆ Merken");
    stern.onclick = async () => { await favUmschalten(zustand.nach); verbindungenZeigen(rt); };
    k.append(stern);
  }
  neu.append(k, el("h2", null, (zustand.von ? zustand.von.name : "") + " → " + (zustand.nach ? zustand.nach.name : "")));
  if (!rt) neu.append(el("div", "mt", "Nur Fahrplan, Echtzeit gerade nicht verfügbar."));
  if (!zustand.verbindungen.length) neu.append(el("div", "mt", "Keine Verbindung gefunden."));
  zustand.verbindungen.forEach((v, i) => neu.append(verbindung(v, i)));
  ziel.replaceChildren(neu);
  zeichnen();
}

function verbindung(v, i) {
  const box = el("div", "verb" + (i === zustand.gewaehlt ? " aktiv" : ""));
  const an = v.arr_rt || v.arr;
  const kopf = el("div", "verb-kopf");
  const zeiten = el("span", null, uhr(v.dep) + " – " + uhr(an));
  if (v.arr_rt && minuten(new Date(v.arr_rt) - new Date(v.arr)) > 0) zeiten.append(el("small", "spaet", " +" + minuten(new Date(v.arr_rt) - new Date(v.arr))));
  kopf.append(zeiten, el("span", null, dauer(new Date(an) - new Date(v.dep))));
  box.append(kopf);
  const lin = el("div", "verb-linien");
  const fahrten = v.legs.filter((l) => l.mode === "ride");
  if (!fahrten.length) lin.append(el("span", null, "🚶 zu Fuß"));
  fahrten.forEach((l, j) => {
    if (j) lin.append(el("span", null, "›"));
    lin.append(el("span", "linie" + (l.fern ? " fern" : ""), l.line));
  });
  const erste = fahrten[0];
  if (erste) lin.append(el("span", null, "ab " + anzeigeName(erste.from.name) + " " + uhr(erste.dep_rt || erste.dep)));
  lin.append(el("span", null, "· " + (fahrten.length > 1 ? fahrten.length - 1 + " Umstieg" + (fahrten.length > 2 ? "e" : "") : "direkt")));
  box.append(lin);
  if (v.risk === "anschluss") box.append(el("div", "warn", "⚠ Anschluss laut Prognose gefährdet"));
  if (v.risk === "ausfall") box.append(el("div", "warn", "⚠ Eine Fahrt oder ein Halt fällt aus"));
  if (fahrten.some((l) => l.fern)) box.append(el("div", "warn", "Fernverkehr: nicht im Deutschlandticket"));
  if (i === zustand.gewaehlt) box.append(schritte(v));
  box.onclick = () => { zustand.gewaehlt = i; verbindungenZeigen(true); };
  return box;
}

function schritte(v) {
  const ul = el("ul", "schritte");
  for (const l of v.legs) {
    const li = el("li", l.mode === "ride" ? "fahrt" : "");
    li.append(el("span", "zeit", uhr(l.dep_rt || l.dep)));
    if (l.mode === "ride") {
      li.append(el("span", "linie" + (l.fern ? " fern" : ""), l.line), " ");
      li.append(document.createTextNode((l.headsign ? "→ " + l.headsign.replace(/\s+(sw|lw)\b.*$/i, "") : "") +
        " · " + anzeigeName(l.from.name) + " bis " + anzeigeName(l.to.name) + " (an " + uhr(l.arr_rt || l.arr) + ")"));
      if (l.canceled) li.append(el("div", "warn", "fällt aus"));
      if (l.risk) li.append(el("div", "warn", "Anschluss gefährdet"));
    } else {
      const ziel = l.to ? anzeigeName(l.to.name) : (zustand.nach ? zustand.nach.name : "Ziel");
      li.append(document.createTextNode("🚶 " + dauer(new Date(l.arr) - new Date(l.dep)) + " zu Fuß bis " + ziel));
    }
    ul.append(li);
  }
  return ul;
}

// ---------- Eingabe ----------
const lokal = (t) => new Date(t.getTime() - t.getTimezoneOffset() * 60000).toISOString().slice(0, 16);

function setze(feld, p) {
  zustand[feld] = p;
  $(feld).value = p ? p.name : "";
}

// Wahl aus der Suche für „Häufig gesucht“ zählen; Start Zuhause = ohne festen Start.
function merken() {
  const { von, nach, zuhause } = zustand;
  if (!nach) return;
  const daheim = von && zuhause && gleich(von, { lat: zuhause[0], lon: zuhause[1] });
  Haeufig.merken(daheim ? null : von, nach);
}

function vorschlaege(feld) {
  const inp = $(feld), liste = $(feld + "-liste");
  let warte = null, nr = 0, treffer = [], aktiv = -1;
  const zeigen = () => {
    liste.replaceChildren();
    treffer.forEach((t, i) => {
      const li = el("li", i === aktiv ? "aktiv" : "");
      const text = el("span", "text", t.name);
      if (t.detail) text.append(el("small", null, t.detail));
      if (t.zeichen) li.append(el("span", "zeichen" + (t.zeichen === "★" ? " stern" : ""), t.zeichen));
      li.append(text);
      if (t.vorschlag && t.vorschlag.gemerkt) {
        const x = el("button", "weg-damit", "×");
        x.type = "button";
        x.title = "Aus dem Verlauf entfernen";
        x.setAttribute("aria-label", x.title);
        x.onmousedown = (e) => { e.preventDefault(); e.stopPropagation(); Haeufig.entfernen(t.vorschlag); neuAufbauen(); };
        li.append(x);
      }
      li.onmousedown = (e) => { e.preventDefault(); waehlen(i); };
      liste.append(li);
    });
    liste.hidden = !treffer.length;
  };
  const waehlen = (i) => {
    const t = treffer[i]; if (!t) return;
    const v = t.vorschlag;
    if (v && v.start) { setze("von", v.start); setze("nach", v.ziel); }
    else if (v) setze(feld, v.ziel);
    else setze(feld, { name: t.name, lat: t.lat, lon: t.lon, art: t.kind || t.art, detail: t.detail });
    merken();
    treffer = []; zeigen();
    if (feld === "nach" || zustand.nach) suchen(); else $("nach").focus();
  };
  // Zuhause, häufig Gesuchtes und Favoriten; ohne Eingabe stehen die übrigen Favoriten darunter.
  const eigene = (q) => {
    const out = [], k = q.toLowerCase(), favoriten = favOrte();
    if (zustand.zuhause && "zuhause".startsWith(k)) out.push({ name: "Zuhause", lat: zustand.zuhause[0], lon: zustand.zuhause[1] });
    const oben = Haeufig.vorschlaege({ q, favoriten, nurZiele: feld === "von" });
    for (const v of oben) out.push({ name: v.ziel.name, lat: v.ziel.lat, lon: v.ziel.lon, vorschlag: v,
      detail: v.start ? "ab " + v.start.name : v.ziel.detail, zeichen: v.favorit ? "★" : "↺" });
    if (!k) for (const f of favoriten) if (!oben.some((v) => !v.start && Haeufig.selberOrt(v.ziel, f))) out.push({ ...f, zeichen: "★" });
    return out.slice(0, 14);
  };
  // Suchtreffer ohne die, die schon oben stehen
  const mitTreffern = (q, hits) => {
    const oben = eigene(q);
    return oben.concat(hits.filter((h) => !oben.some((o) => o.vorschlag && !o.vorschlag.start && Haeufig.selberOrt(o, h))));
  };
  // eigene Vorschläge sofort neu (beim Tippen, nach dem Streichen), bisherige Suchtreffer bleiben bis zur Antwort
  const neuAufbauen = () => {
    const q = inp.value.trim();
    treffer = mitTreffern(q, treffer.filter((t) => !t.zeichen && !t.vorschlag && t.name !== "Zuhause"));
    aktiv = -1; zeigen();
  };
  inp.addEventListener("focus", () => { if (!inp.value.trim()) { treffer = eigene(""); aktiv = -1; zeigen(); } });
  inp.addEventListener("input", () => {
    zustand[feld] = null;
    clearTimeout(warte);
    const q = inp.value.trim();
    if (q.length < 2) { treffer = q ? eigene(q) : []; aktiv = -1; zeigen(); return; }
    neuAufbauen();
    warte = setTimeout(async () => {
      const mein = ++nr;
      const near = zustand.zuhause ? [Math.round(zustand.zuhause[0] * 20) / 20, Math.round(zustand.zuhause[1] * 20) / 20] : undefined;
      try {
        const d = await api("v1/search", { q, n: 8, near });
        if (mein !== nr) return;
        treffer = mitTreffern(q, d.hits || []); aktiv = treffer.length ? 0 : -1; zeigen();
      } catch (_) { treffer = eigene(q); zeigen(); }
    }, 200);
  });
  inp.addEventListener("keydown", (e) => {
    if (liste.hidden) return;
    if (e.key === "ArrowDown") { aktiv = Math.min(aktiv + 1, treffer.length - 1); zeigen(); e.preventDefault(); }
    else if (e.key === "ArrowUp") { aktiv = Math.max(aktiv - 1, 0); zeigen(); e.preventDefault(); }
    else if (e.key === "Enter" && aktiv >= 0) { waehlen(aktiv); e.preventDefault(); }
    else if (e.key === "Escape") { treffer = []; zeigen(); }
  });
  inp.addEventListener("blur", () => setTimeout(() => { liste.hidden = true; }, 100));
}

function eingabe() {
  vorschlaege("von");
  vorschlaege("nach");
  $("tauschen").onclick = () => {
    const v = zustand.von || (zustand.zuhause && { name: "Zuhause", lat: zustand.zuhause[0], lon: zustand.zuhause[1] });
    const n = zustand.nach;
    setze("von", n); setze("nach", v);
    if (zustand.nach) suchen();
  };
  $("zeitart").onchange = () => {
    const z = $("zeit");
    z.hidden = $("zeitart").value === "jetzt";
    if (!z.hidden && !z.value) z.value = lokal(new Date());
  };
  $("suche").onsubmit = (e) => { e.preventDefault(); suchen(); };
  document.addEventListener("visibilitychange", async () => {
    if (document.hidden) return;
    if (zustand.fav) await favLaden(); // App kann sie geändert haben
    if (zustand.ansicht === "start") startZeigen();
    else if (zustand.ansicht === "halt") haltZeigen(zustand.haltName);
  });
}

// ---------- Start ----------
(async function () {
  eingabe();
  try { zustand.zuhause = (await api("web/einstellungen.json")).zuhause || null; } catch (_) {}
  karteAufbauen();
  await favLaden();
  startZeigen();
  try { await halteLaden(); } catch (e) { $("inhalt").replaceChildren(el("div", "fehler", "Haltestellen nicht ladbar (" + e.message + ").")); return; }
  if (zustand.ansicht === "start") startZeigen();
})();
