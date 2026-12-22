// Karte als Rasterkacheln vom Server (D-58, kacheln.dart), darüber zeichnet das Handy eigenen Standort,
// Halte in der Nähe, gewählte Verbindung, Fahransicht und Meldungen.
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart' hide Path;

import 'api.dart';
import 'darstellung.dart';
import 'kacheln.dart';
import 'korporationen.dart';
import 'regionen.dart';

const _blickVersatz = 0.2; // Standort so viel der Kartenhöhe unter der Mitte
const _treffer = 24.0; // so viele Pixel um den Finger gilt ein Antippen als Treffer auf eine Haltestelle
const _trefferAb = 14.0; // darunter liegen zu viele Halte unter dem Finger: Antippen meint den Punkt
const _korporationenAb = 14.0; // ab dieser Zoomstufe stehen die Studentenverbindungen als Fahnen auf der Karte (D-50)
final _aachen = LatLng(50.7753, 6.0839); // Hbf, bis der Standort da ist

// Dunkle Karte aus den hellen Kacheln: Helligkeit umkehren, Farbton zurückdrehen (Wasser bleibt blau, Grün grün).
const _dunkelFilter = ColorFilter.matrix([
  0.574, -1.430, -0.144, 0, 255, //
  -0.426, -0.430, -0.144, 0, 255,
  -0.426, -1.430, 0.856, 0, 255,
  0, 0, 0, 1, 0,
]);
// OLED: wie dunkel, etwas kräftiger und um 30 tiefer, damit Hintergrund und Land schwarz werden.
const _schwarzFilter = ColorFilter.matrix([
  0.631, -1.573, -0.158, 0, 251, //
  -0.469, -0.473, -0.158, 0, 251,
  -0.469, -1.573, 0.942, 0, 251,
  0, 0, 0, 1, 0,
]);

/// Ein Stück der Verbindung auf der Karte.
class Strecke {
  final List<LatLng> punkte;
  final bool fuss;
  final String linie;
  final List<LatLng> zwischen; // Fahrt: Zwischenhalte als kleine Punkte
  Strecke(this.punkte, this.fuss, this.linie, {this.zwischen = const []});
}

/// Inhaltsvergleich: dieselbe Route kommt beim Neuladen als neue Liste.
bool gleicheStrecken(List<Strecke> a, List<Strecke> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i].fuss != b[i].fuss || a[i].linie != b[i].linie || !listEquals(a[i].punkte, b[i].punkte)) return false;
  }
  return true;
}

/// Linienfarbe, stabil je Liniennummer.
Color linienFarbe(String linie) {
  const farben = [
    Color(0xFF00549F), Color(0xFFCC071E), Color(0xFF57AB27), Color(0xFFF6A800),
    Color(0xFF7A6FAC), Color(0xFF0098A1), Color(0xFFE30066), Color(0xFF8D6E63),
  ];
  return farben[linie.codeUnits.fold<int>(7, (h, c) => (h * 31 + c) & 0x7fffffff) % farben.length];
}

/// Kameraposition der Fahransicht (D-40): Standort, Kurs in Grad, Zoom.
class Fahrblick {
  final LatLng pos;
  final double kurs, zoom;
  const Fahrblick(this.pos, this.kurs, this.zoom);
}

class Karte extends StatefulWidget {
  final LatLng? standort, ziel;
  final List<LatLng> halte;
  final List<Strecke> strecken;
  final LatLng? markiert; // angetippte Haltestelle
  final List<Meldung> meldungen; // Stau, Sperrung, Baustelle auf der Route (D-38)
  final ValueListenable<Fahrblick?>? fahrblick; // Fahransicht: Karte in Fahrtrichtung, nur die Kamera bewegt sich
  final void Function(LatLng, double trefferMeter)? onAntippen; // trefferMeter: Umkreis für Haltestellen, 0 = keine
  final List<Korporation> korporationen; // Häuser als Fahnen (ab Zoom 14, nicht in der Fahransicht)
  final void Function(Korporation)? onKorporation;
  final int ausschnittNr; // neue Nummer = Route neu einpassen; stille Auffrischungen lassen den Ausschnitt in Ruhe
  const Karte({
    super.key,
    this.standort,
    this.ziel,
    this.halte = const [],
    this.strecken = const [],
    this.markiert,
    this.meldungen = const [],
    this.fahrblick,
    this.onAntippen,
    this.korporationen = const [],
    this.onKorporation,
    this.ausschnittNr = 0,
  });

  @override
  State<Karte> createState() => _KarteState();
}

class _KarteState extends State<Karte> {
  final _kamera = MapController();
  bool _bereit = false; // FlutterMap gebaut, Kamera darf bewegt werden
  bool _folgen = true; // Ausschnitt passt sich an, bis der Nutzer selbst verschiebt
  ServerKacheln? _quelle;
  bool _fahnen = false; // nah genug für die Studentenverbindungen
  Region? _hinweis; // Ausschnitt liegt in einer Region, die dem Server fehlt (oder lädt)
  bool _beobachtet = false; // bei Regionen angemeldet, solange die Karte sichtbar ist

  @override
  void initState() {
    super.initState();
    Kacheln.instanz.stand.addListener(_zugangGeaendert);
    Regionen.instanz.addListener(_regionenGeaendert);
    final cache = PaintingBinding.instance.imageCache; // Kacheln ~1 MB je Bild: Speicher begrenzen
    if (cache.maximumSizeBytes > 64 << 20) cache.maximumSizeBytes = 64 << 20;
    widget.fahrblick?.addListener(_blickGeaendert);
  }

  @override
  void didUpdateWidget(Karte alt) {
    super.didUpdateWidget(alt);
    // nach eigenem Verschieben nur auf Ansage oder bei neuem Ziel neu einpassen: die Strecken ändern sich beim Gehen alle
    // 10 s (sie beginnen am Standort)
    if (alt.ausschnittNr != widget.ausschnittNr || alt.ziel != widget.ziel) _folgen = true;
    final m = widget.markiert;
    if (m != null && m != alt.markiert && _bereit && !_kamera.camera.visibleBounds.contains(m)) {
      _folgen = false; // Haltestelle aus der Liste liegt außerhalb des Ausschnitts: hinbewegen, Zoom bleibt
      WidgetsBinding.instance.addPostFrameCallback((_) => _kamera.move(m, _kamera.camera.zoom));
    }
    if (_folgen) WidgetsBinding.instance.addPostFrameCallback((_) => _ausschnitt());
  }

  @override
  void dispose() {
    Kacheln.instanz.stand.removeListener(_zugangGeaendert);
    Regionen.instanz.removeListener(_regionenGeaendert);
    if (_beobachtet) Regionen.instanz.loslassen();
    widget.fahrblick?.removeListener(_blickGeaendert);
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // verdeckte Seiten (andere Route darüber) haben TickerMode aus: dann keinen Fortschritt abfragen
    final sichtbar = TickerMode.of(context);
    if (sichtbar != _beobachtet) {
      _beobachtet = sichtbar;
      sichtbar ? Regionen.instanz.beobachten() : Regionen.instanz.loslassen();
    }
  }

  void _regionenGeaendert() {
    if (_bereit && mounted) _pruefeRegion(_kamera.camera);
  }

  void _zugangGeaendert() {
    if (mounted) setState(() {});
  }

  void _pruefeRegion(MapCamera c) {
    final fahnen = c.zoom >= _korporationenAb;
    final m = c.center, h = Regionen.instanz.hinweis(m.latitude, m.longitude, c.zoom);
    if (fahnen != _fahnen || h?.id != _hinweis?.id || h?.status != _hinweis?.status || h?.fortschritt != _hinweis?.fortschritt) {
      setState(() {
        _fahnen = fahnen;
        _hinweis = h;
      });
    }
  }

  /// Standort liegt auf dem Bildschirm unter der Mitte (Pfeil in [build]), damit man vorausblickt.
  void _blickGeaendert() {
    final b = widget.fahrblick?.value;
    if (b == null || !_bereit || !mounted) return;
    final hoch = _kamera.camera.nonRotatedSize.y;
    final mProPx = 156543.03 * cos(b.pos.latitude * pi / 180) / pow(2, b.zoom);
    final voraus = _blickVersatz * hoch * mProPx, w = b.kurs * pi / 180;
    final mitte = LatLng(b.pos.latitude + cos(w) * voraus / 111320,
        b.pos.longitude + sin(w) * voraus / (111320 * cos(b.pos.latitude * pi / 180)));
    _kamera.moveAndRotate(mitte, b.zoom, -b.kurs);
  }

  void _ausschnitt() {
    if (!_bereit || !mounted || widget.fahrblick != null) return;
    final punkte = [
      for (final s in widget.strecken) ...s.punkte,
      ?widget.standort,
      ?widget.ziel,
    ];
    if (widget.strecken.isEmpty && widget.ziel == null) {
      if (widget.standort != null) _kamera.move(widget.standort!, 16);
      return;
    }
    if (punkte.length < 2) return;
    _kamera.fitCamera(CameraFit.coordinates(
        coordinates: punkte, padding: const EdgeInsets.all(36), maxZoom: 17));
  }

  double _trefferMeter(LatLng p) {
    final zoom = _kamera.camera.zoom;
    if (zoom < _trefferAb) return 0;
    return _treffer * 156543.03 * cos(p.latitude * pi / 180) / pow(2, zoom); // Meter je Pixel (Web-Mercator)
  }

  @override
  Widget build(BuildContext context) {
    final farbe = Theme.of(context).colorScheme;
    final dunkel = Theme.of(context).brightness == Brightness.dark;
    final filter = dunkel ? (oledAktiv(context) ? _schwarzFilter : _dunkelFilter) : null;
    final dichte = MediaQuery.devicePixelRatioOf(context) >= 1.5 ? 2 : 1; // hochauflösend: 512-px-Kacheln
    // gleiche Quelle bei jedem Neuzeichnen, sonst lädt der TileLayer alle Kacheln neu
    final quelle = _quelle?.s == dichte ? _quelle! : (_quelle = ServerKacheln(dichte));
    return Stack(children: [
      FlutterMap(
        mapController: _kamera,
        options: MapOptions(
          initialCenter: widget.standort ?? _aachen,
          initialZoom: 16,
          minZoom: 5,
          maxZoom: 19,
          backgroundColor: farbe.surfaceContainerHighest,
          interactionOptions: InteractionOptions(flags: widget.fahrblick != null ? InteractiveFlag.none : InteractiveFlag.all & ~InteractiveFlag.rotate),
          onMapReady: () {
            _bereit = true;
            _ausschnitt();
            _blickGeaendert();
            _pruefeRegion(_kamera.camera);
          },
          onTap: widget.onAntippen == null ? null : (_, p) => widget.onAntippen!(p, _trefferMeter(p)),
          onPositionChanged: (c, vomNutzer) {
            if (vomNutzer) _folgen = false;
            _pruefeRegion(c);
          },
        ),
        children: [
          TileLayer(
            key: ValueKey('kacheln$dichte${Kacheln.instanz.stand.value}'),
            tileProvider: quelle,
            maxNativeZoom: 18,
            keepBuffer: 1,
            panBuffer: 0,
            evictErrorTileStrategy: EvictErrorTileStrategy.notVisibleRespectMargin,
            tileBuilder: filter == null ? null : (context, kachel, _) => ColorFiltered(colorFilter: filter, child: kachel),
          ),
          PolylineLayer(polylines: [
            for (final s in widget.strecken)
              Polyline(
                points: s.punkte,
                strokeWidth: widget.fahrblick != null ? 10 : (s.fuss ? 4 : 6),
                color: widget.fahrblick != null ? const Color(0xFF1A73E8) : (s.fuss ? farbe.outline : linienFarbe(s.linie)),
                pattern: s.fuss ? StrokePattern.dashed(segments: const [8, 6]) : const StrokePattern.solid(),
                borderStrokeWidth: s.fuss ? 0 : 1.5,
                borderColor: farbe.surface,
              ),
            for (final m in widget.meldungen)
              if (m.form.length >= 2)
                Polyline(
                  points: [for (final (lat, lon) in m.form) LatLng(lat, lon)],
                  strokeWidth: widget.fahrblick != null ? 10 : 6,
                  color: const Color(0xFFD93025), // Stau
                ),
          ]),
          CircleLayer(circles: [
            if (widget.strecken.isEmpty)
              for (final h in widget.halte)
                CircleMarker(point: h, radius: 5, color: farbe.surface, borderColor: farbe.primary, borderStrokeWidth: 2),
            for (final s in widget.strecken)
              for (final p in s.zwischen)
                CircleMarker(point: p, radius: 2.5, color: farbe.surface, borderColor: linienFarbe(s.linie), borderStrokeWidth: 1.5),
            // Umstiege und Ein-/Ausstiege
            for (final s in widget.strecken.where((s) => !s.fuss))
              for (final p in [s.punkte.first, s.punkte.last])
                CircleMarker(point: p, radius: 5, color: farbe.surface, borderColor: linienFarbe(s.linie), borderStrokeWidth: 3),
            if (widget.markiert != null)
              CircleMarker(point: widget.markiert!, radius: 9, color: farbe.primary, borderColor: farbe.surface, borderStrokeWidth: 3),
            if (widget.standort != null && widget.fahrblick == null) ...[
              CircleMarker(point: widget.standort!, radius: 11, color: farbe.primary.withValues(alpha: 0.2)),
              CircleMarker(point: widget.standort!, radius: 6, color: farbe.primary, borderColor: Colors.white, borderStrokeWidth: 2),
            ],
          ]),
          if (_fahnen && widget.fahrblick == null && widget.korporationen.isNotEmpty)
            MarkerLayer(markers: [
              for (final k in widget.korporationen)
                Marker(
                  point: LatLng(k.lat, k.lon),
                  width: 30,
                  height: 24,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: widget.onKorporation == null ? null : () => widget.onKorporation!(k),
                    child: Center(child: FarbBand(k.farben, breite: 20, hoehe: 14)),
                  ),
                ),
            ]),
          if (widget.meldungen.isNotEmpty)
            MarkerLayer(markers: [
              for (final m in widget.meldungen)
                Marker(
                  point: LatLng(m.lat, m.lon),
                  rotate: true,
                  width: 26,
                  height: 26,
                  child: Icon(
                    switch (m.art) { 'sperrung' => Icons.block, 'baustelle' => Icons.construction, _ => Icons.warning_rounded },
                    size: 24,
                    color: m.art == 'baustelle' ? Colors.orange.shade800 : farbe.error,
                  ),
                ),
            ]),
          if (widget.ziel != null)
            MarkerLayer(markers: [
              Marker(
                point: widget.ziel!,
                rotate: true,
                width: 36,
                height: 36,
                alignment: Alignment.topCenter,
                child: Icon(Icons.place, size: 36, color: farbe.error),
              ),
            ]),
          const _Hinweis(),
        ],
      ),
      if (widget.fahrblick != null)
        IgnorePointer(
          child: Align(
            alignment: const Alignment(0, 2 * _blickVersatz),
            child: Container(
              decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle, boxShadow: [BoxShadow(blurRadius: 6, color: Colors.black38)]),
              padding: const EdgeInsets.all(4),
              child: const Icon(Icons.navigation, size: 34, color: Color(0xFF1A73E8)),
            ),
          ),
        ),
      if (_hinweis != null && widget.fahrblick == null)
        Positioned(
          left: 8,
          right: 8,
          top: 8,
          child: SafeArea(bottom: false, child: Center(child: _RegionHinweis(_hinweis!))),
        ),
      if (widget.fahrblick == null)
        Positioned(
          right: 8,
          bottom: 28, // über dem Quellenhinweis
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (widget.strecken.isNotEmpty)
              IconButton.filledTonal(
                tooltip: 'Route zeigen',
                icon: const Icon(Icons.route),
                onPressed: () {
                  _folgen = true;
                  _ausschnitt();
                },
              ),
            if (widget.standort != null)
              IconButton.filledTonal(
                tooltip: 'Zurück zum Standort',
                icon: const Icon(Icons.my_location),
                onPressed: () {
                  if (widget.strecken.isEmpty) {
                    _folgen = true;
                    _ausschnitt();
                  } else {
                    _folgen = false; // die Route bleibt über „Route zeigen“ erreichbar
                    _kamera.move(widget.standort!, 16);
                  }
                },
              ),
          ]),
        ),
    ]);
  }
}

String groesse(int bytes) => bytes >= 1 << 30
    ? '${(bytes / (1 << 30)).toStringAsFixed(1).replaceAll('.', ',')} GB'
    : '${(bytes / (1 << 20)).round()} MB';

/// Quellenangabe (ODbL), klein unten rechts.
class _Hinweis extends StatelessWidget {
  const _Hinweis();

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.bottomRight,
        child: Container(
          margin: const EdgeInsets.all(4),
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
          color: Theme.of(context).colorScheme.surface.withValues(alpha: 0.7),
          child: const Text('© OpenStreetMap', style: TextStyle(fontSize: 10)),
        ),
      );
}

/// Hinweis oben auf der Karte: Region fehlt dem Server (Knopf lädt sie), lädt gerade (Fortschritt) oder scheiterte.
class _RegionHinweis extends StatelessWidget {
  final Region r;
  const _RegionHinweis(this.r);

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final laedt = r.laeuft;
    return Material(
      color: t.colorScheme.surfaceContainerHigh,
      elevation: 2,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(laedt ? Icons.cloud_download_outlined : Icons.map_outlined, size: 20, color: t.colorScheme.primary),
          const SizedBox(width: 8),
          Flexible(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                switch (r.status) {
                  'laedt' => '${r.name} wird auf den Server geladen · ${(r.fortschritt * 100).floor()} %',
                  'wartet' => '${r.name} wartet aufs Laden',
                  'fehler' => '${r.name}: Laden fehlgeschlagen',
                  _ => '${r.name} fehlt',
                },
                style: t.textTheme.bodyMedium,
              ),
              if (r.status == 'laedt')
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: LinearProgressIndicator(value: r.fortschritt),
                ),
            ]),
          ),
          if (!laedt) ...[
            const SizedBox(width: 4),
            TextButton(
              onPressed: () => Regionen.instanz.laden(r.id),
              child: Text(r.status == 'fehler' ? 'Erneut laden' : 'Auf den Server laden'),
            ),
          ] else
            const SizedBox(width: 6),
        ]),
      ),
    );
  }
}
