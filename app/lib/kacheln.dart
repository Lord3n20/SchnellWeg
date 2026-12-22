// Karte als Rasterkacheln vom Server (D-58): GET /v1/karte/{z}/{x}/{y}.png?s=1|2 über den mTLS-Zugang.
// Ersetzt das Zeichnen aus PMTiles auf dem Handy (D-20), das beim Kartenladen RAM und CPU sprengte.
// Speicher-Cache: Flutters ImageCache (begrenzt), Plattencache: Cache-Ordner, höchstens [_platteMax], älteste zuerst raus.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:path_provider/path_provider.dart';

import 'api.dart';
import 'regionen.dart';

const _platteMax = 150 << 20; // Plattencache höchstens so groß
const _frisch = Duration(days: 30); // ältere Kacheln werden neu geholt (alte bleiben bis dahin sichtbar)
const _gleichzeitig = 8; // Kachelabrufe parallel (eigene Verbindungen, Routenabfragen bleiben frei)
const _welleMs = 40; // Anfragen mit weniger Abstand gehören zu einem Bildaufbau

class Kacheln {
  Kacheln._();
  static final instanz = Kacheln._();

  HttpClient? _http;
  Uri? _basis;
  Directory? _ordner;
  int _belegt = -1; // Plattencache in Bytes, -1 = noch nicht gezählt
  int _laeuft = 0;
  final _warten = <_Wartend>[];
  int _welle = 0, _nr = 0;
  DateTime _zuletzt = DateTime(0);
  final stand = ValueNotifier(0); // ändert sich mit dem Zugang: Kacheln neu holen

  /// Mit dem (neuen) Zugang starten; räumt beim ersten Mal die alten Offline-Karten weg.
  void start(Api api) {
    if (_basis == api.zugang.basis && _http != null) return;
    _http?.close(force: true);
    _http = api.zugang.client()
      ..maxConnectionsPerHost = _gleichzeitig
      ..idleTimeout = const Duration(seconds: 30);
    _basis = api.zugang.basis;
    stand.value++;
    _altesWeg().ignore();
  }

  /// Bis 0.2.22 lagen PMTiles-Dateien unter karten/ (nur Kartendaten, keine Nutzerdaten).
  Future<void> _altesWeg() async {
    try {
      final app = (await getApplicationSupportDirectory()).path;
      final d = Directory('$app/karten');
      if (await d.exists()) await d.delete(recursive: true);
      for (final n in ['karte.pmtiles', 'karte.pmtiles.geprueft', 'karte.pmtiles.part']) {
        final f = File('$app/$n'); // Raum Aachen vor D-20
        if (await f.exists()) await f.delete();
      }
    } catch (_) {}
  }

  Future<Directory> _ordnerHolen() async =>
      _ordner ??= await Directory('${(await getApplicationCacheDirectory()).path}/kacheln').create(recursive: true);

  Future<File> _datei(int z, int x, int y, int s) async => File('${(await _ordnerHolen()).path}/$s-$z-$x-$y.png');

  /// Kachel als PNG-Bytes: Platte, sonst Server (dann auf die Platte). Wirft bei Netzfehler ohne Plattenstand.
  Future<Uint8List> holen(int z, int x, int y, int s, {Future<void>? abbruch}) async {
    final f = await _datei(z, x, y, s);
    Uint8List? alt;
    try {
      if (await f.exists()) {
        alt = await f.readAsBytes();
        if (DateTime.now().difference(await f.lastModified()) < _frisch) return alt;
      }
    } catch (_) {}
    var abgebrochen = false;
    abbruch?.then((_) => abgebrochen = true);
    if (!await _platz(abbruch)) {
      if (alt != null) return alt;
      throw const _Abbruch();
    }
    try {
      if (abgebrochen) throw const _Abbruch();
      final daten = await _laden(z, x, y, s, abbruch);
      _speichern(f, daten).ignore();
      return daten;
    } catch (e) {
      if (alt != null) return alt; // offline: alter Stand ist besser als nichts
      rethrow;
    } finally {
      _frei();
    }
  }

  int _vorladung = 0;

  /// Kacheln entlang der Route vorab auf die Platte holen (Funkloch unterwegs). Einzeln und nur, wenn die sichtbare
  /// Karte Abrufe frei lässt; eine neue Route löst die alte ab, nach drei Fehlern ist Schluss (kein Netz).
  Future<void> vorladen(List<List<(double, double)>> wege, int s) async {
    final nr = ++_vorladung;
    var fehler = 0;
    for (final (z, x, y) in vorladeKacheln(wege)) {
      while (_laeuft >= _gleichzeitig ~/ 2 && nr == _vorladung) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      if (nr != _vorladung || _http == null) return;
      try {
        await holen(z, x, y, s);
        fehler = 0;
      } catch (_) {
        if (++fehler >= 3) return;
      }
    }
  }

  /// Wartet auf einen freien Abruf; false, wenn die Kachel vorher abgebrochen wurde (nicht mehr sichtbar).
  Future<bool> _platz(Future<void>? abbruch) async {
    if (_laeuft < _gleichzeitig) {
      _laeuft++;
      return true;
    }
    final jetzt = DateTime.now();
    if (jetzt.difference(_zuletzt).inMilliseconds > _welleMs) _welle++;
    _zuletzt = jetzt;
    final w = _Wartend(_welle, _nr++);
    _warten.add(w);
    abbruch?.then((_) {
      if (_warten.remove(w)) w.c.complete(false); // aus der Schlange, ohne einen Platz zu belegen
    });
    return w.c.future; // _frei() übergibt den Platz direkt
  }

  /// Gibt den Platz weiter: an den neuesten Bildaufbau (da schaut der Nutzer gerade hin), darin in Anfragereihenfolge
  /// (flutter_map fragt von der Mitte nach außen).
  void _frei() {
    if (_warten.isEmpty) {
      _laeuft--;
      return;
    }
    var b = _warten.first;
    for (final w in _warten) {
      if (w.welle > b.welle || (w.welle == b.welle && w.nr < b.nr)) b = w;
    }
    _warten.remove(b);
    b.c.complete(true);
  }

  Future<Uint8List> _laden(int z, int x, int y, int s, Future<void>? abbruch) async {
    final http = _http, basis = _basis;
    if (http == null || basis == null) throw const _Abbruch();
    final req = await http.getUrl(basis.resolve('/v1/karte/$z/$x/$y.png?s=$s')).timeout(const Duration(seconds: 15));
    // nicht mehr sichtbar (verschoben, gezoomt): Abruf abbrechen, damit der Platz sofort frei wird
    var fertig = false; // danach gehört die Verbindung wieder dem Pool: nicht mehr abbrechen
    abbruch?.then((_) {
      if (fertig) return;
      try {
        req.abort(const _Abbruch());
      } catch (_) {}
    });
    final res = await req.close().timeout(const Duration(seconds: 15));
    final daten = (await res.fold(BytesBuilder(copy: false), (b, d) => b..add(d)).timeout(const Duration(seconds: 20)))
        .takeBytes();
    fertig = true;
    if (res.statusCode != 200 || daten.isEmpty) throw _Status(res.statusCode);
    return daten;
  }

  /// Kachel von der Platte werfen (Datei nicht lesbar, z. B. nach leerem Akku mitten im Schreiben).
  Future<void> verwerfen(int z, int x, int y, int s) async {
    try {
      await (await _datei(z, x, y, s)).delete();
    } catch (_) {}
  }

  Future<void> _speichern(File f, Uint8List daten) async {
    try {
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsBytes(daten, flush: false);
      await tmp.rename(f.path);
      if (_belegt < 0) _belegt = await belegt();
      _belegt += daten.length;
      if (_belegt > _platteMax) await _ausduennen();
    } catch (_) {}
  }

  /// Älteste Kacheln löschen, bis der Plattencache auf drei Viertel des Höchstwerts geschrumpft ist.
  Future<void> _ausduennen() async {
    final d = await _ordnerHolen();
    final l = <(File, DateTime, int)>[];
    await for (final e in d.list()) {
      if (e is File) {
        final st = await e.stat();
        l.add((e, st.modified, st.size));
      }
    }
    l.sort((a, b) => a.$2.compareTo(b.$2));
    var n = l.fold<int>(0, (s, e) => s + e.$3);
    for (final (f, _, g) in l) {
      if (n <= _platteMax * 3 ~/ 4) break;
      try {
        await f.delete();
        n -= g;
      } catch (_) {}
    }
    _belegt = n;
  }

  /// Region ist auf dem Server neu da: Kacheln aus ihrem Gebiet, die vorher leer oder grob kamen, von der Platte
  /// werfen und alle Kacheln neu anfordern.
  Future<void> vergessen(Region r) async {
    try {
      await for (final e in (await _ordnerHolen()).list()) {
        if (e is! File || !e.path.endsWith('.png')) continue;
        final t = e.uri.pathSegments.last.replaceAll('.png', '').split('-');
        if (t.length != 4) continue;
        final z = int.tryParse(t[1]), x = int.tryParse(t[2]), y = int.tryParse(t[3]);
        if (z == null || x == null || y == null || !_ueberlappt(z, x, y, r)) continue;
        try {
          await e.delete();
        } catch (_) {}
      }
    } catch (_) {}
    _belegt = -1;
    stand.value++;
  }

  static bool _ueberlappt(int z, int x, int y, Region r) {
    final n = 1 << z;
    double lon(int x) => x / n * 360 - 180;
    double lat(int y) => atan(_sinh(pi * (1 - 2 * y / n))) * 180 / pi;
    return lon(x) <= r.maxLon && lon(x + 1) >= r.minLon && lat(y + 1) <= r.maxLat && lat(y) >= r.minLat;
  }

  static double _sinh(double v) => (exp(v) - exp(-v)) / 2;

  /// Plattencache in Bytes.
  Future<int> belegt() async {
    var n = 0;
    try {
      await for (final e in (await _ordnerHolen()).list()) {
        if (e is File) n += await e.length();
      }
    } catch (_) {}
    return n;
  }
}

/// Kacheln (z, x, y) entlang der Wege (Punkte als lat, lon): erst die Übersicht, dann näher, höchstens [hoechstens].
List<(int, int, int)> vorladeKacheln(List<List<(double, double)>> wege, {int hoechstens = 250}) {
  final alle = <(int, int, int)>{};
  for (final z in const [10, 12, 14, 16]) {
    final n = 1 << z;
    (double, double) kachel((double, double) p) {
      final b = p.$1 * pi / 180;
      return ((p.$2 + 180) / 360 * n, (1 - log(tan(b) + 1 / cos(b)) / pi) / 2 * n);
    }

    for (final w in wege) {
      for (var i = 0; i < w.length; i++) {
        final a = kachel(w[i]), b = kachel(w[i + 1 < w.length ? i + 1 : i]);
        final schritte = max(1, (max((b.$1 - a.$1).abs(), (b.$2 - a.$2).abs()) * 2).ceil()); // höchstens halbe Kachel
        for (var j = 0; j <= schritte; j++) {
          alle.add((z, (a.$1 + (b.$1 - a.$1) * j / schritte).floor(), (a.$2 + (b.$2 - a.$2) * j / schritte).floor()));
          if (alle.length >= hoechstens) return alle.toList();
        }
      }
    }
  }
  return alle.toList();
}

class _Wartend {
  final int welle, nr;
  final c = Completer<bool>();
  _Wartend(this.welle, this.nr);
}

class _Status implements Exception {
  final int code;
  const _Status(this.code);
}

class _Abbruch implements Exception {
  const _Abbruch();
}

/// TileProvider für flutter_map: Kacheln vom Server, s=2 auf hochauflösenden Displays.
class ServerKacheln extends TileProvider {
  final int s;
  ServerKacheln(this.s);

  @override
  bool get supportsCancelLoading => true;

  @override
  ImageProvider getImageWithCancelLoadingSupport(TileCoordinates c, TileLayer options, Future<void> cancelLoading) =>
      _Kachel(c.z, c.x, c.y, s, Kacheln.instanz.stand.value, cancelLoading);
}

class _Kachel extends ImageProvider<_Kachel> {
  final int z, x, y, s, stand;
  final Future<void>? abbruch;
  const _Kachel(this.z, this.x, this.y, this.s, this.stand, [this.abbruch]);

  @override
  Future<_Kachel> obtainKey(ImageConfiguration configuration) => SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(_Kachel key, ImageDecoderCallback decode) => OneFrameImageStreamCompleter(_laden(key, decode));

  /// Flutters ImageCache behält auch gescheiterte Abrufe; ohne evict bliebe die Kachel grau, bis die App neu startet.
  Future<ImageInfo> _laden(_Kachel key, ImageDecoderCallback decode) async {
    var fertig = false, weg = false;
    void raus() {
      if (fertig || weg) return;
      weg = true;
      PaintingBinding.instance.imageCache.evict(key);
    }

    abbruch?.then((_) => raus()); // sofort, damit ein Zurückschieben nicht noch am abgebrochenen Abruf hängt
    try {
      final info = await _versuchen(decode, () => weg);
      fertig = true;
      return info;
    } catch (_) {
      scheduleMicrotask(raus); // erst nach dem Eintrag in den Cache
      rethrow;
    }
  }

  /// Bei Funkloch oder Serverfehler erneut versuchen, solange die Kachel sichtbar ist (2, 4, 8 … höchstens 30 s Abstand).
  Future<ImageInfo> _versuchen(ImageDecoderCallback decode, bool Function() weg) async {
    var pause = 2, defekt = false;
    while (true) {
      final Uint8List daten;
      try {
        daten = await Kacheln.instanz.holen(z, x, y, s, abbruch: abbruch);
      } catch (e) {
        if (weg() || e is _Abbruch || (e is _Status && e.code < 500)) rethrow;
        await _warten(pause);
        if (weg()) rethrow;
        pause = min(pause * 2, 30);
        continue;
      }
      try {
        final codec = await decode(await ui.ImmutableBuffer.fromUint8List(daten));
        return ImageInfo(image: (await codec.getNextFrame()).image);
      } catch (_) {
        await Kacheln.instanz.verwerfen(z, x, y, s); // kaputte Datei: einmal frisch vom Server
        if (defekt || weg()) rethrow;
        defekt = true;
      }
    }
  }

  Future<void> _warten(int sekunden) {
    final c = Completer<void>();
    final t = Timer(Duration(seconds: sekunden), c.complete);
    abbruch?.then((_) {
      if (c.isCompleted) return;
      t.cancel();
      c.complete();
    });
    return c.future;
  }

  @override
  bool operator ==(Object o) => o is _Kachel && o.z == z && o.x == x && o.y == y && o.s == s && o.stand == stand;

  @override
  int get hashCode => Object.hash(z, x, y, s, stand);
}
