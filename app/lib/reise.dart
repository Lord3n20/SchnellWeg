// Aktive Reise: die gewählte Verbindung samt Halten und Zeiten in reise.json, damit sie im Funkloch und nach einem
// Neustart da ist. Gespeichert wird die Antwort des Servers; Echtzeit aus /v1/mitfahrt wird dort hineingeschrieben.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'api.dart';

String _zeit(DateTime t) => t.toUtc().toIso8601String();

class Reise {
  final Verbindung v;
  final Ort ziel;
  final Map<String, Halt> halte;
  final Map<String, dynamic> zeiten; // trip_id → alle Halte der Fahrt mit Plan- und Echtzeit
  final DateTime stand; // letzter Stand vom Server
  DateTime? wecker; // „Wann muss ich los?“: gestellte Meldung, null = aus (losgehen.dart)
  Reise(this.v, this.ziel, this.halte, this.stand, [this.zeiten = const {}, this.wecker]);

  Reise mitWecker(DateTime? w) => Reise(v, ziel, halte, stand, zeiten, w);

  /// Vorbei eine Stunde nach der Ankunft.
  bool vorbei(DateTime jetzt) => jetzt.isAfter(v.ankunft.add(const Duration(hours: 1)));

  Map<String, dynamic> toJson() => {
        'v': v.roh,
        'ticket': v.ticket,
        'weg_art': v.wegArt,
        'ziel': {'kind': ziel.art, 'name': ziel.name, 'detail': ziel.detail, 'lat': ziel.lat, 'lon': ziel.lon},
        'halte': [for (final h in halte.values) [h.id, h.name, h.lat, h.lon]],
        'stand': _zeit(stand),
        'zeiten': zeiten,
        if (wecker != null) 'wecker': _zeit(wecker!),
      };

  factory Reise.json(Map<String, dynamic> j) => Reise(
        Verbindung.json(j['v'] as Map<String, dynamic>, ticket: j['ticket'] == true, wegArt: j['weg_art'] as String),
        Ort.json(j['ziel'] as Map<String, dynamic>),
        {
          for (final h in (j['halte'] as List).cast<List>())
            h[0] as String: Halt(h[0] as String, h[1] as String, (h[2] as num).toDouble(), (h[3] as num).toDouble())
        },
        DateTime.parse(j['stand'] as String).toLocal(),
        (j['zeiten'] as Map?)?.cast<String, dynamic>() ?? const {},
        j['wecker'] == null ? null : DateTime.parse(j['wecker'] as String).toLocal(),
      );

  /// Neuer Stand aus den Fahrten; ohne Echtzeit bleiben die letzten bekannten Zeiten stehen.
  Reise mit(Map<String, MitFahrt> fahrten, DateTime jetzt) {
    if (fahrten.isEmpty) return this;
    final roh = jsonDecode(jsonEncode(v.roh)) as Map<String, dynamic>;
    final neu = Map<String, dynamic>.of(zeiten);
    int? versp; // Sekunden an der letzten Fahrt
    for (final l in (roh['legs'] as List).cast<Map<String, dynamic>>()) {
      if (l['mode'] != 'ride') continue;
      final f = fahrten[l['trip_id']];
      if (f != null) {
        if (f.faelltAus) l['canceled'] = true;
        for (final h in f.halte) {
          if (h.id == (l['from'] as Map?)?['id'] && h.abRt != null) l['dep_rt'] = _zeit(h.abRt!);
          if (h.id == (l['to'] as Map?)?['id']) {
            if (h.anRt != null) l['arr_rt'] = _zeit(h.anRt!);
            if (h.entfaellt) l['skipped'] = true;
          }
        }
        neu[f.tripId] = [
          for (final h in f.halte)
            {
              'id': h.id,
              'name': h.name,
              'an': _zeit(h.an),
              'ab': _zeit(h.ab),
              if (h.anRt != null) 'an_rt': _zeit(h.anRt!),
              if (h.abRt != null) 'ab_rt': _zeit(h.abRt!),
              if (h.entfaellt) 'entfaellt': true,
            }
        ];
      }
      versp = l['arr_rt'] == null
          ? null
          : DateTime.parse(l['arr_rt'] as String).difference(DateTime.parse(l['arr'] as String)).inSeconds;
    }
    if (versp != null) roh['arr_rt'] = _zeit(DateTime.parse(roh['arr'] as String).add(Duration(seconds: versp)));
    return Reise(Verbindung.json(roh, ticket: v.ticket, wegArt: v.wegArt), ziel, halte, jetzt, neu, wecker);
  }

  /// Die laufende Reise, für die Karte auf der Startseite.
  static final aktuell = ValueNotifier<Reise?>(null);

  static Future<File> _datei() async => File('${(await getApplicationSupportDirectory()).path}/reise.json');

  Future<void> speichern() async {
    final alt = aktuell.value;
    aktuell.value = this;
    if (alt != null && !identical(alt, this) && alt.wecker != null) {
      // Dieselbe Verbindung noch einmal geöffnet: der Wecker bleibt; eine andere Route löscht ihn.
      if (alt.ziel.name == ziel.name && alt.v.ab == v.ab && alt.v.an == v.an) {
        wecker ??= alt.wecker;
      } else {
        await weckerLoeschen();
      }
    }
    try {
      final f = await _datei(), teil = File('${f.path}.part');
      await teil.writeAsString(jsonEncode(this));
      await teil.rename(f.path);
    } catch (_) {} // ohne Speicher eben nur, solange die App läuft
  }

  static Future<Reise?> laden() async {
    try {
      final r = Reise.json(jsonDecode(await (await _datei()).readAsString()) as Map<String, dynamic>);
      if (r.vorbei(DateTime.now())) {
        await beenden();
        return null;
      }
      return aktuell.value = r;
    } catch (_) {
      return null;
    }
  }

  static Future<void> weckerLoeschen() async {
    try {
      await const MethodChannel('schnellweg/losgehen').invokeMethod('loeschenReise');
    } catch (_) {} // Tests, iOS
  }

  static Future<void> beenden() async {
    aktuell.value = null;
    await weckerLoeschen();
    try {
      await (await _datei()).delete();
    } catch (_) {}
  }
}

/// Umstieg, der bei der aktuellen Lage nicht sicher klappt. [ankunft]/[ab]: ab hier und dann die Alternative suchen.
class Umstieg {
  final Abschnitt von, nach;
  final bool weg; // sonst knapp
  final DateTime ankunft;
  Umstieg(this.von, this.nach, this.weg, this.ankunft);
}

/// Erster gefährdeter Umstieg; Puffer = Abfahrt − Ankunft − Fußweg dazwischen.
Umstieg? umstiegsProblem(Verbindung v) {
  Abschnitt? vorher;
  var fussweg = Duration.zero;
  for (final a in v.abschnitte) {
    if (!a.fahrt) {
      fussweg += a.an.difference(a.ab);
      continue;
    }
    if (vorher != null) {
      final an = vorher.anRt ?? vorher.an;
      final puffer = (a.abRt ?? a.ab).difference(an) - fussweg;
      final weg = puffer.isNegative || a.faelltAus || vorher.faelltAus || vorher.entfaellt;
      if (weg || puffer < const Duration(minutes: 2) && an.isAfter(vorher.an)) return Umstieg(vorher, a, weg, an);
    }
    vorher = a;
    fussweg = Duration.zero;
  }
  return null;
}
