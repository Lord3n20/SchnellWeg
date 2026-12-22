// Client für routing-core (server/internal/api). Koordinaten gehen nur im Request-Body von /v1/route raus;
// Abfahrten fragt die App nur mit Halte-IDs ab (app-ui.md, Datenschutz).
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'regionen.dart';
import 'standort.dart';
import 'zugang.dart';

class ApiFehler implements Exception {
  final String art; // Fehlertyp vom Server ("fahrplan_laedt" …) oder "netz"
  final Map? daten; // ganze Fehlerantwort (z. B. "seite", bei fussweg_lang die Schätzung "start"/"ziel")
  ApiFehler(this.art, [this.daten]);
  String? get seite => daten?['seite'] as String?;
  @override
  String toString() => art;
}

class Halt {
  final String id, name;
  final double lat, lon;
  Halt(this.id, this.name, this.lat, this.lon);
}

class Abfahrt {
  final String line, headsign, tripId;
  final DateTime dep;
  final DateTime? depRt;
  final bool canceled, fern, eigen; // eigen: eigenes Ticket des Anbieters (FlixBus …, D-62)

  Abfahrt.json(Map<String, dynamic> j)
      : line = j['line'] as String,
        headsign = (j['headsign'] as String?) ?? '',
        tripId = j['trip_id'] as String,
        dep = DateTime.parse(j['dep'] as String).toLocal(),
        depRt = j['dep_rt'] == null ? null : DateTime.parse(j['dep_rt'] as String).toLocal(),
        canceled = j['canceled'] == true,
        fern = j['fern'] == true,
        eigen = j['eigen'] == true;

  DateTime get erwartet => depRt ?? dep;

  /// Verspätung in ganzen Minuten, null ohne Echtzeit.
  int? get versp => depRt == null ? null : (depRt!.difference(dep).inSeconds / 60).round();
}

/// Suchtreffer: Adresse/Ort vom Server oder Haltestelle aus der lokalen SQLite.
class Ort {
  final String art; // adresse | strasse | ort | poi | halt | gebaeude | karte
  final String name, detail;
  final double lat, lon;
  Ort(this.art, this.name, this.detail, this.lat, this.lon);

  Ort.json(Map<String, dynamic> j)
      : art = j['kind'] as String,
        name = j['name'] as String,
        detail = (j['detail'] as String?) ?? '',
        lat = (j['lat'] as num).toDouble(),
        lon = (j['lon'] as num).toDouble();
}

/// Fassung der App auf dem Server (D-42).
class AppStand {
  final String version, sha256;
  final int code, bytes;

  /// Kurze Zusammenfassung, was das Update ändert; fehlt bei älteren Servern.
  final String? hinweis;

  AppStand(this.version, this.code, this.sha256, this.bytes, [this.hinweis]);

  factory AppStand.json(Map<String, dynamic> j) => AppStand(j['version'] as String, (j['code'] as num).toInt(),
      j['sha256'] as String, (j['bytes'] as num).toInt(), (j['hinweis'] as String?)?.trim());
}

class HaltRef {
  final String id, name;
  HaltRef.json(Map<String, dynamic> j)
      : id = j['id'] as String,
        name = j['name'] as String;
}

/// Abbiegehinweis auf einem Weg von Tür zu Tür; [i] = Stelle in der Wegform, ab der er gilt.
class Schritt {
  final String text;
  final int m, i, typ;
  Schritt.json(Map<String, dynamic> j)
      : text = j['text'] as String,
        m = (j['m'] as int?) ?? 0,
        i = (j['i'] as int?) ?? 0,
        typ = (j['typ'] as int?) ?? 0;
}

/// Dauer in ganzen Minuten, überall gleich gerundet.
int minuten(Duration d) => (d.inSeconds / 60).round();

class Abschnitt {
  final bool fahrt; // sonst Fußweg oder Autofahrt
  final bool auto; // Autofahrt von Tür zu Tür (D-32)
  final HaltRef? von, nach; // null = Start- bzw. Zielort
  final DateTime ab, an;
  final DateTime? abRt, anRt;
  final String linie, ziel, tripId; // tripId: "" ohne Fahrt
  final bool fern, eigen, risiko, faelltAus, entfaellt; // eigen: eigenes Ticket (FlixBus …, D-62)
  final bool rad; // Fahrrad fährt mit → Fahrradticket nötig (D-21)
  final String wegArt; // womit man den Weg ohne Fahrt zurücklegt: fuss | rad | eigen (Anzeige, D-34)
  final String form; // Fußweg/Auto: Wegform (encoded polyline, Genauigkeit 6), "" = unbekannt
  final List<String> halte; // Fahrt: Halte-IDs vom Ein- bis zum Ausstieg
  final List<Schritt> schritte;

  Abschnitt.json(Map<String, dynamic> j, {bool ticket = false, this.wegArt = 'fuss'})
      : fahrt = j['mode'] == 'ride',
        auto = j['mode'] == 'drive',
        von = j['from'] == null ? null : HaltRef.json(j['from'] as Map<String, dynamic>),
        nach = j['to'] == null ? null : HaltRef.json(j['to'] as Map<String, dynamic>),
        ab = _zeit(j['dep'])!,
        an = _zeit(j['arr'])!,
        abRt = _zeit(j['dep_rt']),
        anRt = _zeit(j['arr_rt']),
        linie = (j['line'] as String?) ?? '',
        ziel = (j['headsign'] as String?) ?? '',
        tripId = (j['trip_id'] as String?) ?? '',
        fern = j['fern'] == true,
        eigen = j['eigen'] == true,
        rad = j['rad'] == true || ticket && j['mode'] == 'ride',
        risiko = j['risk'] == true,
        faelltAus = j['canceled'] == true,
        entfaellt = j['skipped'] == true,
        form = (j['shape'] as String?) ?? '',
        halte = (j['stops'] as List?)?.cast<String>() ?? const [],
        schritte = [for (final s in ((j['schritte'] as List?) ?? const []).cast<Map<String, dynamic>>()) Schritt.json(s)];

  /// Verspätung der Abfahrt in ganzen Minuten, null ohne Echtzeit.
  int? get versp => abRt == null ? null : (abRt!.difference(ab).inSeconds / 60).round();
}

/// Meldung auf einer Autoroute (D-38): art = stau | sperrung | baustelle.
class Meldung {
  final String art, titel, richtung;
  final int verzMin, maxKmh;
  final bool gesperrt;
  final double lat, lon;
  final List<(double, double)> form; // nur Stau: Verlauf für die rote Linie
  Meldung.json(Map<String, dynamic> j)
      : art = j['art'] as String,
        titel = j['titel'] as String,
        richtung = (j['richtung'] as String?) ?? '',
        verzMin = (j['verz_min'] as int?) ?? 0,
        maxKmh = (j['max_kmh'] as int?) ?? 0,
        gesperrt = j['gesperrt'] == true,
        lat = (j['lat'] as num).toDouble(),
        lon = (j['lon'] as num).toDouble(),
        form = [for (final p in ((j['form'] as List?) ?? const []).cast<List>()) ((p[0] as num).toDouble(), (p[1] as num).toDouble())];
}

/// Reihenfolge der Liste: normale Route vor dem Angebot, gesperrte zuletzt, sonst früheste Ankunft; bei Gleichstand wie vom Server.
List<Verbindung> nachRang(List<Verbindung> l) {
  final v = [for (final (i, x) in l.indexed) (i, x)]
    ..sort((a, b) {
      if (a.$2.rang != b.$2.rang) return a.$2.rang - b.$2.rang;
      final c = a.$2.ankunft.compareTo(b.$2.ankunft);
      return c != 0 ? c : a.$1 - b.$1;
    });
  return [for (final (_, x) in v) x];
}

/// Erkennt dieselbe Verbindung in einer neuen Antwort wieder (D-54): ihre Fahrten mit Linie, Einstieg und geplanter
/// Abfahrt; ohne Fahrt zählt nur die Art (Auto, Rad, zu Fuß, Umfahrung).
String kennung(Verbindung v) {
  final f = [for (final a in v.abschnitte) if (a.fahrt) '${a.linie}@${a.von?.id}@${a.ab.millisecondsSinceEpoch}'];
  return f.isEmpty ? 'ohne:${v.auto}:${v.wegArt}:${v.umfahrung}' : f.join('|');
}

/// Stelle von [alt] in [neu]: erst genau gleich, sonst mit derselben ersten Fahrt (der Umstieg danach kann sich ändern); -1 = weg.
int wiederfinden(List<Verbindung> neu, Verbindung alt) {
  final k = kennung(alt);
  final i = neu.indexWhere((x) => kennung(x) == k);
  if (i >= 0 || k.startsWith('ohne:')) return i;
  final erste = k.split('|').first;
  return neu.indexWhere((x) => kennung(x).split('|').first == erste);
}

class Verbindung {
  final int fahrten;
  final DateTime ab, an;
  final DateTime? anRt;
  final String risiko; // "" | anschluss | ausfall
  final double? eilKmh; // nur mit diesem Tempo zum ersten Halt zu schaffen (D-31), null = normal erreichbar
  final String wegArt; // wie bei Abschnitt
  final List<Abschnitt> abschnitte;
  final List<Meldung> verkehr;
  final bool verkehrOk; // Verkehrslage war verfügbar
  final String umfahrung; // "" | stau | sperrung: Angebot statt der normalen Route (D-39)

  final Map<String, dynamic> roh; // Antwort des Servers, für die gespeicherte Reise (reise.dart)
  final bool ticket;

  Verbindung.json(Map<String, dynamic> j, {this.ticket = false, this.wegArt = 'fuss'})
      : roh = j,
        fahrten = j['trips'] as int,
        ab = _zeit(j['dep'])!,
        an = _zeit(j['arr'])!,
        anRt = _zeit(j['arr_rt']),
        risiko = (j['risk'] as String?) ?? '',
        eilKmh = (j['eil_kmh'] as num?)?.toDouble(),
        verkehr = [for (final m in ((j['verkehr'] as List?) ?? const []).cast<Map<String, dynamic>>()) Meldung.json(m)],
        verkehrOk = j['verkehr_ok'] == true,
        umfahrung = (j['umfahrung'] as String?) ?? '',
        abschnitte = [for (final l in (j['legs'] as List).cast<Map<String, dynamic>>()) Abschnitt.json(l, ticket: ticket, wegArt: wegArt)];

  DateTime get ankunft => anRt ?? an;
  bool get auto => abschnitte.any((a) => a.auto);
  bool get gesperrt => verkehr.any((m) => m.gesperrt);

  /// Reihenfolge in der Liste vor der Ankunftszeit: Eine Umfahrung ist nur ein Angebot und wird nie von selbst gewählt;
  /// vor ihr steht nur eine Route, die gesperrt ist, hinter ihr (D-39).
  int get rang => gesperrt ? 2 : (umfahrung.isNotEmpty ? 1 : 0);

  /// „direkt“, „1 Umstieg“ … für die Kopfzeilen.
  String get artText => auto
      ? 'mit dem Auto'
      : switch (fahrten - 1) { -1 => wegArt == 'fuss' ? 'nur zu Fuß' : 'ohne Bus und Bahn', 0 => 'direkt', 1 => '1 Umstieg', final n => '$n Umstiege' };
}

/// Dekodiert eine encoded polyline (Valhalla: Genauigkeit 6) zu (lat, lon)-Paaren; kaputte Eingaben → leer.
List<(double, double)> polyline(String s, {int stellen = 6}) {
  final teiler = stellen == 6 ? 1e6 : 1e5;
  final out = <(double, double)>[];
  var i = 0, lat = 0, lon = 0;
  int? zahl() {
    var wert = 0, shift = 0;
    while (i < s.length) {
      final b = s.codeUnitAt(i++) - 63;
      wert |= (b & 0x1f) << shift;
      shift += 5;
      if (b < 0x20) return (wert & 1) != 0 ? ~(wert >> 1) : wert >> 1;
    }
    return null;
  }

  while (i < s.length) {
    final dLat = zahl(), dLon = zahl();
    if (dLat == null || dLon == null) return const [];
    lat += dLat;
    lon += dLon;
    out.add((lat / teiler, lon / teiler));
  }
  return out;
}

// Oberste Ebene, damit der Abschluss nichts von Api (HttpClient) ins Isolate mitnimmt.
Future<List<Halt>> _halteImIsolate(Uint8List daten) => Isolate.run(() => _halteLesen(daten));

List<Halt> _halteLesen(Uint8List daten) {
  final rows = (utf8.decoder.fuse(json.decoder).convert(daten) as Map)['stops'] as List;
  return [for (final r in rows.cast<List>()) Halt(r[0] as String, r[1] as String, (r[2] as num).toDouble(), (r[3] as num).toDouble())];
}

DateTime? _zeit(Object? v) => v == null ? null : DateTime.parse(v as String).toLocal();

/// Halt einer laufenden Fahrt (D-64) mit Plan- und Echtzeit.
class MitHalt {
  final String id, name;
  final DateTime an, ab;
  final DateTime? anRt, abRt;
  final bool entfaellt;
  MitHalt.json(Map<String, dynamic> j)
      : id = j['id'] as String,
        name = j['name'] as String,
        an = _zeit(j['an'])!,
        ab = _zeit(j['ab'])!,
        anRt = _zeit(j['an_rt']),
        abRt = _zeit(j['ab_rt']),
        entfaellt = j['entfaellt'] == true;
  DateTime get ankunft => anRt ?? an;
}

/// Fahrt, in der man (vermutlich) sitzt; [naechster] = Index in [halte].
class MitFahrt {
  final String tripId, linie, ziel;
  final int versp, naechster;
  final bool rt, faelltAus;
  final List<MitHalt> halte;
  MitFahrt.json(Map<String, dynamic> j)
      : tripId = j['trip_id'] as String,
        linie = j['linie'] as String,
        ziel = j['ziel'] as String,
        versp = j['versp'] as int,
        naechster = j['naechster'] as int,
        rt = j['rt'] == true,
        faelltAus = j['faellt_aus'] == true,
        halte = [for (final h in (j['halte'] as List).cast<Map<String, dynamic>>()) MitHalt.json(h)];
}

class Api {
  final Zugang zugang;
  final HttpClient _http;
  Api(this.zugang) : _http = zugang.client();

  Future<(int, String?, Uint8List)> _anfrage(String methode, String pfad,
      {Object? body, Map<String, String> kopf = const {}, Duration zeit = const Duration(seconds: 8)}) async {
    try {
      final req = await _http.openUrl(methode, zugang.basis.resolve(pfad));
      kopf.forEach(req.headers.set);
      if (body != null) {
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(body));
      }
      final res = await req.close().timeout(zeit);
      // BytesBuilder statt List<int>: die Haltestellenliste (~6 MB) wäre sonst ein Vielfaches davon groß und langsam
      final daten = (await res.fold(BytesBuilder(copy: false), (b, d) => b..add(d)).timeout(zeit)).takeBytes();
      if (res.statusCode >= 400) {
        String art = 'http_${res.statusCode}';
        Map? m;
        try {
          m = jsonDecode(utf8.decode(daten)) as Map;
          art = m['error'] as String? ?? art;
        } catch (_) {}
        throw ApiFehler(art, m);
      }
      return (res.statusCode, res.headers.value('etag'), daten);
    } on ApiFehler {
      rethrow;
    } on Exception catch (e) {
      throw ApiFehler(e is HandshakeException || e is TlsException ? 'zertifikat' : 'netz');
    }
  }

  /// Wertet einen Messgang aus (D-44): Strecke mit Metern und Sekunden; Antwort je Steigung und Belag.
  Future<List<Map<String, dynamic>>> messung(List<List<double>> punkte) async {
    final (_, _, daten) = await _anfrage('POST', '/v1/messung', body: {'punkte': punkte}, zeit: const Duration(seconds: 30));
    return ((jsonDecode(utf8.decode(daten)) as Map)['stuecke'] as List? ?? const []).cast<Map<String, dynamic>>();
  }

  /// Sucht Fahrten des Fahrplans in einer aufgezeichneten Route (D-46); Punkte: Breite, Länge, Unix-Sekunden, m/s.
  Future<List<Map<String, dynamic>>> fahrten(List<List<double>> punkte) async {
    final (_, _, daten) = await _anfrage('POST', '/v1/fahrten', body: {'punkte': punkte}, zeit: const Duration(seconds: 30));
    return ((jsonDecode(utf8.decode(daten)) as Map)['fahrten'] as List? ?? const []).cast<Map<String, dynamic>>();
  }

  /// Laufende Fahrt aus einer kurzen GPS-Spur ([spur]) oder eine bekannte Fahrt auffrischen ([tripId]); D-64.
  Future<List<MitFahrt>> mitfahrt({List<Map<String, double>>? spur, bool manuell = false, List<String>? trips, String? tripId}) async {
    final (_, _, daten) = await _anfrage('POST', '/v1/mitfahrt', body: {
      if (spur != null) 'spur': spur,
      if (manuell) 'manuell': true,
      if (trips != null) 'trips': trips,
      if (tripId != null) 'trip_id': tripId,
    });
    return [for (final f in ((jsonDecode(utf8.decode(daten)) as Map)['fahrten'] as List).cast<Map<String, dynamic>>()) MitFahrt.json(f)];
  }

  /// Alle Halte; null, wenn sich seit [etag] nichts geändert hat.
  Future<(String?, List<Halt>)?> halte(String? etag) async {
    final (code, neu, daten) = await _anfrage('GET', '/v1/stops',
        kopf: etag == null ? const {} : {'If-None-Match': etag}, zeit: const Duration(seconds: 30));
    if (code == 304) return null;
    // ~110 000 Halte: Dekodieren in einem eigenen Isolate, sonst stockt die Oberfläche beim täglichen Abgleich
    return (neu, await _halteImIsolate(daten));
  }

  /// Nächste Abfahrten je Halt-ID (höchstens 30 IDs) und ob der Echtzeitstand verfügbar war.
  Future<(Map<String, List<Abfahrt>>, bool)> abfahrten(List<String> ids, {int n = 3, bool fernbus = false}) async {
    final (_, _, daten) = await _anfrage('POST', '/v1/departures', body: {'stops': ids, 'n': n, if (fernbus) 'fernbus': true});
    final j = jsonDecode(utf8.decode(daten)) as Map<String, dynamic>;
    final out = <String, List<Abfahrt>>{};
    (j['departures'] as Map<String, dynamic>).forEach((id, l) {
      out[id] = [for (final a in ((l as List?) ?? const []).cast<Map<String, dynamic>>()) Abfahrt.json(a)];
    });
    return (out, j['rt'] == true);
  }

  /// Adressen und Orte; der Suchtext geht nur im Body raus. [nahe]: ungefährer Standort, damit nahe Treffer
  /// vorn stehen – auf 0,05° (~4 km) gerundet, genauer muss der Server es nicht wissen.
  Future<List<Ort>> suche(String q, {int n = 10, Position? nahe}) async {
    double grob(double x) => (x * 20).round() / 20;
    final (_, _, daten) = await _anfrage('POST', '/v1/search', body: {
      'q': q,
      'n': n,
      if (nahe != null) 'near': [grob(nahe.lat), grob(nahe.lon)],
    });
    final hits = (jsonDecode(utf8.decode(daten)) as Map)['hits'] as List? ?? const [];
    return [for (final h in hits.cast<Map<String, dynamic>>()) Ort.json(h)];
  }

  /// Summen aller Bewertungen der Studentenverbindungen (D-51), je Haus.
  Future<Map<String, dynamic>> bummelWerte() async {
    final (_, _, daten) = await _anfrage('GET', '/v1/bummel');
    return ((jsonDecode(utf8.decode(daten)) as Map)['haeuser'] as Map?)?.cast<String, dynamic>() ?? const {};
  }

  /// Eigene Bewertung eines Hauses; ersetzt die vorige dieses Geräts, ohne Werte löscht sie sie.
  /// Favoriten dieses Geräts auf dem Server (D-57): Version und Einträge wie in favoriten.json.
  Future<(int, List)> favoritenLesen() async {
    final (_, _, daten) = await _anfrage('GET', '/v1/favoriten');
    final m = jsonDecode(utf8.decode(daten)) as Map;
    return ((m['version'] as num).toInt(), m['eintraege'] as List? ?? const []);
  }

  /// Schreibt die Favoriten auf Basis der Version [basis]; liefert die neue Version. Hat ein anderes Gerät
  /// inzwischen geschrieben, kommt [ApiFehler] „konflikt“ mit dem aktuellen Stand in daten (version, eintraege).
  Future<int> favoritenSchreiben(int basis, List eintraege) async {
    final (_, _, daten) = await _anfrage('PUT', '/v1/favoriten', body: {'basis': basis, 'eintraege': eintraege});
    return ((jsonDecode(utf8.decode(daten)) as Map)['version'] as num).toInt();
  }

  /// Kartenregionen des Servers (D-58/D-59) mit Status und Fortschritt.
  Future<List<Region>> kartenRegionen() async {
    final (_, _, daten) = await _anfrage('GET', '/v1/karte/regionen');
    return [
      for (final r in (jsonDecode(utf8.decode(daten)) as Map)['regionen'] as List? ?? const [])
        Region.json((r as Map).cast<String, dynamic>())
    ];
  }

  /// Bittet den Server, eine Region zu laden; Antwort 202 mit dem neuen Status.
  Future<Region> karteRegionLaden(String id) async {
    final (_, _, daten) = await _anfrage('POST', '/v1/karte/regionen/${Uri.encodeComponent(id)}');
    return Region.json((jsonDecode(utf8.decode(daten)) as Map).cast<String, dynamic>());
  }

  Future<void> bummelBewerten(Map<String, dynamic> stimme) async {
    await _anfrage('POST', '/v1/bummel', body: stimme);
  }

  /// Verbindungen (mehrere Abfahrten, ggf. knappe vorn) und ob der Echtzeitstand verfügbar war.
  Future<(List<Verbindung>, bool)> route(double vonLat, double vonLon, double nachLat, double nachLon,
      {DateTime? ab, bool ankunft = false, double? kmh, String? art, Map<String, dynamic>? meiden, bool ticket = false, String wegArt = 'fuss', bool fern = false, bool fernbus = false, bool lang = false, bool knapp = false}) async {
    final (_, _, daten) = await _anfrage('POST', '/v1/route',
        body: {
          'from': {'lat': vonLat, 'lon': vonLon},
          'to': {'lat': nachLat, 'lon': nachLon},
          if (ab != null) 'time': ab.toUtc().toIso8601String(),
          if (ab != null && ankunft) 'ankunft': true, // ab ist dann die späteste Ankunft (D-27)
          if (fern) 'fern': true,
          if (fernbus) 'fernbus': true, // FlixBus/FlixTrain/Fernbusse mit eigenem Ticket (D-62)
          'kmh': ?kmh,
          'art': ?art, // fuss | auto (D-32); sonst entscheidet meiden
          'meiden': ?meiden, // was die Route meiden soll (D-34)
          if (lang) 'lang': true, // auch mit Fußweg > 5 km genau rechnen (D-25)
          if (knapp && !ankunft) 'knapp': true, // auch Verbindungen, die nur mit schnellerem Zugangsweg klappen (D-31)
        },
        zeit: const Duration(seconds: 15));
    final j = jsonDecode(utf8.decode(daten)) as Map<String, dynamic>;
    return (
      [for (final v in (j['journeys'] as List? ?? const []).cast<Map<String, dynamic>>()) Verbindung.json(v, ticket: ticket, wegArt: wegArt)],
      j['rt'] == true
    );
  }

  /// Aktuelle App-Fassung auf dem Server; null, wenn er keine anbietet (auch ältere Server).
  Future<AppStand?> appStand() async {
    try {
      final (_, _, daten) = await _anfrage('GET', '/v1/app');
      return AppStand.json(jsonDecode(utf8.decode(daten)) as Map<String, dynamic>);
    } on ApiFehler catch (e) {
      if (e.art == 'app_fehlt' || e.art == 'http_404') return null;
      rethrow;
    }
  }

  /// Lädt die APK nach [ziel], fortsetzbar (Range).
  Future<void> apk(File ziel, {void Function(int geladen, int gesamt)? fortschritt}) =>
      _datei('/v1/app/apk', ziel, null, fortschritt);

  Future<bool> _datei(String pfad, File ziel, DateTime? stand, void Function(int geladen, int gesamt)? fortschritt) async {
    final teil = File('${ziel.path}.part');
    final teilStand = File('${ziel.path}.part.stand'); // Last-Modified des angefangenen Downloads
    try {
      var schon = await teil.exists() && await teilStand.exists() ? await teil.length() : 0;
      final req = await _http.getUrl(zugang.basis.resolve(pfad));
      if (stand != null) req.headers.ifModifiedSince = stand;
      if (schon > 0) {
        req.headers.set('Range', 'bytes=$schon-');
        req.headers.set('If-Range', (await teilStand.readAsString()).trim());
      }
      final res = await req.close().timeout(const Duration(seconds: 15));
      if (res.statusCode == 304) {
        await res.drain<void>();
        return false;
      }
      if (res.statusCode == 200) {
        schon = 0; // neu oder Serverstand geändert
      } else if (res.statusCode != 206) {
        await res.drain<void>();
        throw ApiFehler('http_${res.statusCode}');
      }
      final lm = res.headers.value('last-modified') ?? HttpDate.format(DateTime.now());
      await teilStand.writeAsString(lm);
      final gesamt = res.contentLength < 0 ? -1 : schon + res.contentLength;
      final aus = teil.openWrite(mode: schon > 0 ? FileMode.append : FileMode.write);
      var n = schon;
      try {
        await for (final b in res.timeout(const Duration(seconds: 30))) {
          aus.add(b);
          n += b.length;
          fortschritt?.call(n, gesamt);
        }
      } finally {
        await aus.close();
      }
      if (gesamt >= 0 && n != gesamt) throw ApiFehler('download_unvollstaendig');
      await teil.setLastModified(HttpDate.parse(lm));
      await teil.rename(ziel.path);
      await teilStand.delete();
      return true;
    } on ApiFehler {
      rethrow;
    } on Exception catch (e) {
      // .part bleibt für den nächsten Versuch
      throw ApiFehler(e is HandshakeException || e is TlsException ? 'zertifikat' : 'netz');
    }
  }

  Future<Map<String, dynamic>> status() async {
    final (_, _, daten) = await _anfrage('GET', '/v1/status');
    return jsonDecode(utf8.decode(daten)) as Map<String, dynamic>;
  }

  void schliessen() => _http.close(force: true);
}
