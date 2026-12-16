// Kartenregionen auf dem Server (D-58, routing-core D-59): GET /v1/karte/regionen, POST /v1/karte/regionen/{id}.
// Liegt der Ausschnitt in einer Region, die dem Server fehlt, zeigt die Karte einen Hinweis zum Nachladen;
// die Einstellungen listen alle Regionen. Fortschritt wird nur abgefragt, solange etwas lädt, eine Ansicht
// mit Regionen sichtbar ist ([beobachten]) und die App im Vordergrund läuft.
import 'dart:async';
import 'dart:math';

import 'package:flutter/widgets.dart';

import 'api.dart';
import 'kacheln.dart';

const _takt = Duration(seconds: 3); // Fortschritt abfragen, solange etwas lädt
const _alt = Duration(minutes: 5); // Liste ohne Laden höchstens so alt, bevor sie neu geholt wird

class Region {
  final String id, name;
  final double minLon, minLat, maxLon, maxLat;
  final int zoom, bytes;
  final bool vorab;
  final String status; // da | fehlt | wartet | laedt | fehler
  final double fortschritt; // 0–1
  final DateTime? stand;
  final String? fehler;

  const Region({
    required this.id,
    required this.name,
    required this.minLon,
    required this.minLat,
    required this.maxLon,
    required this.maxLat,
    this.zoom = 0,
    this.bytes = 0,
    this.vorab = false,
    required this.status,
    this.fortschritt = 0,
    this.stand,
    this.fehler,
  });

  factory Region.json(Map<String, dynamic> j) {
    final b = [for (final v in j['box'] as List? ?? const [0, 0, 0, 0]) (v as num).toDouble()];
    return Region(
      id: j['id'] as String,
      name: j['name'] as String? ?? j['id'] as String,
      minLon: b[0],
      minLat: b[1],
      maxLon: b[2],
      maxLat: b[3],
      zoom: (j['zoom'] as num?)?.toInt() ?? 0,
      bytes: (j['bytes'] as num?)?.toInt() ?? 0,
      vorab: j['vorab'] == true,
      status: j['status'] as String? ?? 'fehlt',
      fortschritt: ((j['fortschritt'] as num?)?.toDouble() ?? 0).clamp(0.0, 1.0),
      stand: DateTime.tryParse(j['stand'] as String? ?? '')?.toLocal(),
      fehler: j['fehler'] as String?,
    );
  }

  bool enthaelt(double lat, double lon) => lat >= minLat && lat <= maxLat && lon >= minLon && lon <= maxLon;
  double get flaeche => (maxLon - minLon) * (maxLat - minLat);
  bool get laeuft => status == 'laedt' || status == 'wartet';
}

class Regionen extends ChangeNotifier with WidgetsBindingObserver {
  Regionen._();
  static final instanz = Regionen._();

  Api? _api;
  List<Region> liste = const [];
  String? fehler; // letzter Abruf schlug fehl (Art aus ApiFehler)
  DateTime? _geholt;
  int _beobachter = 0;
  bool _vorne = true;
  Timer? _timer;
  bool _holt = false;

  void start(Api api) {
    if (identical(api, _api)) return;
    if (_api == null) WidgetsBinding.instance.addObserver(this);
    _api = api;
    liste = const [];
    _geholt = null;
    if (_beobachter > 0) holen();
  }

  /// Ansicht mit Regionen wird sichtbar; holt die Liste, wenn sie alt ist. Mit [loslassen] paaren.
  void beobachten() {
    _beobachter++;
    final g = _geholt;
    if (g == null || DateTime.now().difference(g) > _alt) {
      holen();
    } else {
      _planen();
    }
  }

  void loslassen() {
    if (_beobachter > 0) _beobachter--;
    _planen();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    _vorne = s == AppLifecycleState.resumed;
    if (_vorne && _beobachter > 0 && liste.any((r) => r.laeuft)) {
      holen();
    } else {
      _planen();
    }
  }

  void _planen() {
    final weiter = _vorne && _beobachter > 0 && liste.any((r) => r.laeuft);
    if (!weiter) {
      _timer?.cancel();
      _timer = null;
    } else {
      _timer ??= Timer(_takt, () {
        _timer = null;
        holen();
      });
    }
  }

  Future<void> holen() async {
    final api = _api;
    if (api == null || _holt) return;
    _holt = true;
    try {
      final neu = await api.kartenRegionen();
      final vorher = {for (final r in liste) r.id: r.status};
      for (final r in neu) {
        final v = vorher[r.id];
        if (r.status == 'da' && v != null && v != 'da') await Kacheln.instanz.vergessen(r);
      }
      liste = neu;
      fehler = null;
      _geholt = DateTime.now();
    } on ApiFehler catch (e) {
      fehler = e.art;
    } finally {
      _holt = false;
      notifyListeners();
      _planen();
    }
  }

  /// Bittet den Server, die Region zu laden (202 + Status).
  Future<void> laden(String id) async {
    final api = _api;
    if (api == null) return;
    try {
      final r = await api.karteRegionLaden(id);
      liste = [for (final a in liste) a.id == id ? r : a];
      fehler = null;
    } on ApiFehler catch (e) {
      fehler = e.art;
    }
    notifyListeners();
    _planen();
  }

  /// Kleinste Region (ohne Übersicht) um den Punkt; null, wenn keine passt.
  Region? fuer(double lat, double lon) {
    Region? beste;
    for (final r in liste) {
      if (r.id == 'uebersicht' || !r.enthaelt(lat, lon)) continue;
      if (beste == null || r.flaeche < beste.flaeche) beste = r;
    }
    return beste;
  }

  /// Region am Punkt, wenn sie dem Server fehlt, lädt oder scheiterte – nur dann braucht die Karte einen Hinweis.
  /// Liegt der Punkt zugleich in einer vorhandenen Region (Überlappung an Grenzen), kein Hinweis.
  Region? hinweis(double lat, double lon, double zoom) {
    if (zoom < 10) return null; // darunter reicht die Übersicht
    Region? offen;
    for (final r in liste) {
      if (r.id == 'uebersicht' || !r.enthaelt(lat, lon)) continue;
      if (r.status == 'da') return null;
      if (offen == null || r.flaeche < offen.flaeche) offen = r;
    }
    return offen;
  }
}

/// Text zum Status einer Region, für Karte und Einstellungen.
String regionText(Region r) => switch (r.status) {
      'da' => 'auf dem Server${r.bytes > 0 ? ' · ${_groesse(r.bytes)}' : ''}${r.stand != null ? ' · Stand ${r.stand!.day}.${r.stand!.month}.' : ''}',
      'laedt' => 'wird geladen · ${(r.fortschritt * 100).floor()} %',
      'wartet' => 'wartet auf das Laden',
      'fehler' => 'Laden fehlgeschlagen${r.fehler != null ? ': ${r.fehler}' : ''}',
      _ => 'fehlt auf dem Server',
    };

String _groesse(int b) => b >= 1 << 30
    ? '${(b / (1 << 30)).toStringAsFixed(1).replaceAll('.', ',')} GB'
    : '${max(1, b >> 20)} MB';

