// Homescreen-Widget (D-65): Inhalt rechnen. Einstellungen je Widget in widgets.json, der fertige Inhalt je Widget in
// widget_<id>.json; Kotlin (SchnellWidget.kt) zeichnet nur noch. Zeiten stehen als Uhrzeit da, nie als „in 3 min“:
// so bleibt ein alter Stand richtig. „bis“: ab dann ist eine Zeile überholt.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'abfahrten.dart' show bahnsteigeVon;
import 'aktiv.dart' show auffrischen;
import 'api.dart';
import 'favoriten.dart';
import 'halte_db.dart';
import 'namen.dart';
import 'reise.dart';
import 'zugang.dart';

const widgetKanal = MethodChannel('schnellweg/widget');
const maxWidgetZeilen = 8;

enum WidgetModus { auto, route, ziele, halt }

enum Verkehrsmittel { alle, bus, bahn }

/// Angaben, die man je Widget an- und abschalten kann.
const widgetFelder = {
  'linie': 'Linie',
  'verspaetung': 'Verspätung',
  'gleis': 'Gleis/Steig',
  'ankunft': 'Ankunft am Ziel',
  'fussweg': 'Fußweg zur Haltestelle',
  'stand': 'Datenstand',
};

class WidgetKonfig {
  WidgetModus modus = WidgetModus.auto;
  List<Ort> ziele = []; // leer: aus den Favoriten
  Ort? halt; // null: nächste Haltestelle
  String linien = ''; // „33, RE1“; leer: alle
  Verkehrsmittel mittel = Verkehrsmittel.alle;
  String richtung = ''; // Teil des Fahrtziels
  int zeilen = 4;
  Set<String> felder = widgetFelder.keys.toSet();
  int groesse = 1; // 0 klein, 1 normal, 2 groß
  String farbe = 'system'; // system | hell | dunkel
  int deckkraft = 90; // Prozent

  WidgetKonfig();

  Map<String, dynamic> toJson() => {
    'modus': modus.name,
    'ziele': [for (final o in ziele) _ortJson(o)],
    if (halt != null) 'halt': _ortJson(halt!),
    'linien': linien,
    'mittel': mittel.name,
    'richtung': richtung,
    'zeilen': zeilen,
    'felder': felder.toList(),
    'groesse': groesse,
    'farbe': farbe,
    'deckkraft': deckkraft,
  };

  WidgetKonfig.json(Map<String, dynamic> j) {
    modus = WidgetModus.values.asNameMap()[j['modus']] ?? modus;
    ziele = [for (final o in (j['ziele'] as List? ?? const [])) Ort.json(o as Map<String, dynamic>)];
    halt = j['halt'] == null ? null : Ort.json(j['halt'] as Map<String, dynamic>);
    linien = j['linien'] as String? ?? '';
    mittel = Verkehrsmittel.values.asNameMap()[j['mittel']] ?? mittel;
    richtung = j['richtung'] as String? ?? '';
    zeilen = (j['zeilen'] as int? ?? zeilen).clamp(1, maxWidgetZeilen);
    felder = (j['felder'] as List?)?.cast<String>().toSet() ?? felder;
    groesse = (j['groesse'] as int? ?? groesse).clamp(0, 2);
    farbe = j['farbe'] as String? ?? farbe;
    deckkraft = (j['deckkraft'] as int? ?? deckkraft).clamp(0, 100);
  }
}

Map<String, dynamic> _ortJson(Ort o) => {'kind': o.art, 'name': o.name, 'detail': o.detail, 'lat': o.lat, 'lon': o.lon};

String _uhr(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

class Zeile {
  final String text, rechts, unter;
  final DateTime? bis;
  final Ort? ziel; // Antippen startet die Suche dorthin
  Zeile(this.text, {this.rechts = '', this.unter = '', this.bis, this.ziel});

  Map<String, dynamic> toJson() => {
    'text': text,
    'rechts': rechts,
    'unter': unter,
    if (bis != null) 'bis': bis!.millisecondsSinceEpoch,
    if (ziel != null) 'ziel': _ortJson(ziel!),
  };

  Zeile.json(Map<String, dynamic> j)
    : text = j['text'] as String,
      rechts = j['rechts'] as String? ?? '',
      unter = j['unter'] as String? ?? '',
      bis = j['bis'] == null ? null : DateTime.fromMillisecondsSinceEpoch(j['bis'] as int),
      ziel = j['ziel'] == null ? null : Ort.json(j['ziel'] as Map<String, dynamic>);
}

class Inhalt {
  final String titel, hinweis;
  final List<Zeile> zeilen;
  final DateTime? stand; // Stand der Fahrplandaten; null: nichts, was veralten kann
  Inhalt(this.titel, this.zeilen, {this.hinweis = '', this.stand});
}

String _versp(DateTime plan, DateTime? rt, WidgetKonfig k) {
  if (rt == null || !k.felder.contains('verspaetung')) return '';
  final min = (rt.difference(plan).inSeconds / 60).round();
  return min == 0 ? '' : ' ${min > 0 ? '+' : ''}$min';
}

String _gleis(String halt, WidgetKonfig k) {
  final s = bahnsteig(halt);
  return s == null || !k.felder.contains('gleis') ? '' : 'Steig $s';
}

(String, DateTime)? _naechsterHalt(Reise r, Abschnitt a, DateTime jetzt) {
  for (final h in (r.zeiten[a.tripId] as List? ?? const []).cast<Map<String, dynamic>>()) {
    final an = DateTime.parse((h['an_rt'] ?? h['an']) as String).toLocal();
    if (an.isAfter(jetzt) && h['entfaellt'] != true) return (h['name'] as String, an);
  }
  return null;
}

/// Die laufende Route: je noch kommender Fahrt Ein- und Ausstieg.
Inhalt routeInhalt(Reise r, WidgetKonfig k, DateTime jetzt) {
  final zeilen = <Zeile>[];
  for (final a in r.v.abschnitte.where((a) => a.fahrt)) {
    final ab = a.abRt ?? a.ab, an = a.anRt ?? a.an;
    if (an.isBefore(jetzt)) continue;
    final linie = k.felder.contains('linie') ? '${a.linie} ' : '';
    final von = a.von?.name ?? '', nach = a.nach?.name ?? '';
    if (a.faelltAus || a.entfaellt) {
      zeilen.add(Zeile('$linie${haltName(von)}', rechts: 'fällt aus', bis: an));
      continue;
    }
    final naechster = ab.isAfter(jetzt) ? null : _naechsterHalt(r, a, jetzt);
    if (naechster != null && naechster.$1 != nach) {
      zeilen.add(Zeile('Nächster Halt: ${haltName(naechster.$1)}', rechts: _uhr(naechster.$2), bis: naechster.$2));
    }
    if (ab.isAfter(jetzt)) {
      zeilen.add(
        Zeile(
          '${linie}ab ${haltName(von)}',
          rechts: '${_uhr(ab)}${_versp(a.ab, a.abRt, k)}',
          unter: _gleis(von, k),
          bis: ab,
        ),
      );
    }
    zeilen.add(
      Zeile(
        '${linie}raus ${haltName(nach)}',
        rechts: '${_uhr(an)}${_versp(a.an, a.anRt, k)}',
        unter: _gleis(nach, k),
        bis: an,
      ),
    );
  }
  final an = r.v.anRt ?? r.v.an;
  if (zeilen.isEmpty) zeilen.add(Zeile('Zu Fuß zum Ziel', rechts: _uhr(an), bis: an));
  final ziel = zielName(r.ziel.name);
  return Inhalt(k.felder.contains('ankunft') ? '→ $ziel · an ${_uhr(an)}' : '→ $ziel', zeilen, stand: r.stand);
}

final _schnell = RegExp(r'zu ?hause|daheim|home|wohnung|\buni\b|rwth|arbeit', caseSensitive: false);

/// Schnellziele: die gewählten, sonst Zuhause/Uni/Arbeit aus den Favoriten, sonst die ersten.
Inhalt zielInhalt(WidgetKonfig k, List<Ort> favoriten) {
  var ziele = k.ziele;
  if (ziele.isEmpty) ziele = favoriten.where((o) => _schnell.hasMatch(o.name)).toList();
  if (ziele.isEmpty) ziele = favoriten;
  return Inhalt('Los nach …', [
    for (final o in ziele) Zeile(o.name, rechts: '›', ziel: o),
  ], hinweis: ziele.isEmpty ? 'In der App Favoriten anlegen (Stern)' : '');
}

final _bahn = RegExp(r'^(RE|RB|S|ICE|IC|EC|RJX?|TGV|THA|EST|NJ|FLX)\s?\d*$');

bool passt(Abfahrt a, WidgetKonfig k) {
  String glatt(String s) => s.replaceAll(' ', '').toUpperCase();
  final linien = k.linien.split(',').map(glatt).where((s) => s.isNotEmpty).toSet();
  if (linien.isNotEmpty && !linien.contains(glatt(a.line))) return false;
  if (k.mittel != Verkehrsmittel.alle && _bahn.hasMatch(a.line) != (k.mittel == Verkehrsmittel.bahn)) return false;
  return a.headsign.toLowerCase().contains(k.richtung.trim().toLowerCase());
}

/// Abfahrten einer Haltestelle; [meter] Luftlinie dorthin (null: unbekannt).
Inhalt haltInhalt(
  String name,
  Map<String, List<Abfahrt>> je,
  Map<String, Halt> steige,
  WidgetKonfig k,
  DateTime jetzt, {
  double? meter,
}) {
  final alle = [
    for (final e in je.entries)
      for (final a in e.value)
        if (passt(a, k) && !a.erwartet.isBefore(jetzt.subtract(const Duration(minutes: 1)))) (e.key, a),
  ]..sort((x, y) => x.$2.erwartet.compareTo(y.$2.erwartet));
  final gesehen = <String>{};
  final zeilen = [
    for (final (id, a) in alle)
      if (gesehen.add('${a.tripId}|${a.dep}'))
        Zeile(
          '${k.felder.contains('linie') ? '${a.line} ' : ''}${zielName(a.headsign)}',
          rechts: a.canceled ? 'fällt aus' : '${_uhr(a.erwartet)}${_versp(a.dep, a.depRt, k)}',
          unter: _gleis(steige[id]?.name ?? '', k),
          bis: a.erwartet,
        ),
  ];
  // 80 m/min auf 1,3-facher Luftlinie
  final weg = meter != null && k.felder.contains('fussweg') ? ' · ${(meter * 1.3 / 80).ceil()} min Fußweg' : '';
  return Inhalt(
    '$name$weg',
    zeilen.take(maxWidgetZeilen).toList(),
    hinweis: zeilen.isEmpty ? 'Keine passenden Abfahrten' : '',
    stand: jetzt,
  );
}

/// Was Kotlin zeichnet. [alt]: letzter Inhalt, wenn nichts Neues zu holen war (Funkloch).
Map<String, dynamic> widgetJson(Inhalt i, WidgetKonfig k, DateTime jetzt) {
  final zeilen = i.zeilen.take(k.zeilen).toList();
  final bis = zeilen.map((z) => z.bis).nonNulls.toList()..sort();
  DateTime? naechste = bis.firstOrNull;
  if (naechste != null) {
    // höchstens alle 2 min, mit Fahrplandaten mindestens alle 10 min
    final frueh = jetzt.add(const Duration(minutes: 2)), spaet = jetzt.add(const Duration(minutes: 10));
    naechste = naechste.isBefore(frueh) ? frueh : (naechste.isAfter(spaet) ? spaet : naechste);
  }
  return {
    'titel': i.titel,
    'hinweis': i.hinweis,
    'stand': i.stand == null || !k.felder.contains('stand') ? '' : 'Stand ${_uhr(i.stand!)}',
    'zeilen': [for (final z in zeilen) z.toJson()],
    if (naechste != null) 'naechste': naechste.millisecondsSinceEpoch,
    'groesse': k.groesse,
    'farbe': k.farbe,
    'deckkraft': k.deckkraft,
  };
}

/// Funkloch: alte Zeilen ohne die überholten, Titel und Stand bleiben.
Inhalt ausAltem(Map<String, dynamic>? alt, DateTime jetzt, String titel) {
  if (alt == null) return Inhalt(titel, const [], hinweis: 'Kein Netz');
  final zeilen = [for (final z in (alt['zeilen'] as List).cast<Map<String, dynamic>>()) Zeile.json(z)]
      .where((z) => z.bis == null || z.bis!.isAfter(jetzt))
      .toList();
  final stand = (alt['stand'] as String? ?? '').replaceFirst('Stand ', '');
  return Inhalt(alt['titel'] as String, zeilen, hinweis: 'Kein Netz${stand.isEmpty ? '' : ' · Stand $stand'}');
}

Future<File> _datei(String name) async => File('${(await getApplicationSupportDirectory()).path}/$name');

Future<Map<String, dynamic>?> _lesen(String name) async {
  try {
    return jsonDecode(await (await _datei(name)).readAsString()) as Map<String, dynamic>;
  } catch (_) {
    return null;
  }
}

Future<void> _schreiben(String name, Object wert) async {
  final f = await _datei(name), teil = File('${f.path}.part');
  await teil.writeAsString(jsonEncode(wert));
  await teil.rename(f.path);
}

Future<WidgetKonfig> konfigLaden(int id) async {
  final j = (await _lesen('widgets.json'))?['$id'];
  return j == null ? WidgetKonfig() : WidgetKonfig.json(j as Map<String, dynamic>);
}

Future<void> konfigSpeichern(int id, WidgetKonfig k) async =>
    _schreiben('widgets.json', {...?await _lesen('widgets.json'), '$id': k.toJson()});

Future<Inhalt> _rechnen(WidgetKonfig k, Map<String, dynamic>? alt, DateTime jetzt) async {
  var modus = k.modus;
  Reise? r;
  if (modus == WidgetModus.auto || modus == WidgetModus.route) {
    // nicht neu laden, wenn die App sie schon hat: laden() meldet eine Änderung und riefe wieder hierher
    r = Reise.aktuell.value ?? await Reise.laden();
    if (r != null && r.vorbei(jetzt)) r = null;
    if (modus == WidgetModus.auto) modus = r == null ? WidgetModus.ziele : WidgetModus.route;
  }
  switch (modus) {
    case WidgetModus.route:
      if (r == null) return Inhalt('Keine aktive Route', const [], hinweis: 'Antippen öffnet SchnellWeg');
      // Echtzeit nachholen, höchstens alle 2 min (speichern() ruft in der App wieder hierher)
      if (jetzt.difference(r.stand) > const Duration(minutes: 2)) {
        try {
          final zugang = await Zugang.laden();
          if (zugang != null) {
            final neu = await auffrischen(r, Api(zugang), jetzt);
            if (!identical(neu, r)) await (r = neu).speichern();
          }
        } catch (_) {} // Funkloch: gespeicherter Stand
      }
      return routeInhalt(r!, k, jetzt);
    case WidgetModus.ziele || WidgetModus.auto:
      await Favoriten.instanz.laden();
      return zielInhalt(k, Favoriten.instanz.liste);
    case WidgetModus.halt:
      var titel = k.halt?.name ?? 'Haltestelle';
      try {
        final db = await HalteDb.oeffnen();
        final ort = await _lesen('widget_ort.json');
        final lat = k.halt?.lat ?? (ort?['lat'] as num?)?.toDouble();
        final lon = k.halt?.lon ?? (ort?['lon'] as num?)?.toDouble();
        if (lat == null || lon == null) {
          return Inhalt('Nächste Haltestelle', const [], hinweis: '↻ antippen, um den Standort zu holen');
        }
        final nah = await db.naechste(lat, lon, radius: k.halt == null ? 1500 : 400);
        final schluessel = k.halt == null ? null : haltSchluessel(k.halt!.name);
        final erster = nah.where((e) => schluessel == null || haltSchluessel(e.$1.name) == schluessel).firstOrNull;
        if (erster == null) return Inhalt(titel, const [], hinweis: 'Keine Haltestelle in der Nähe');
        titel = haltName(erster.$1.name);
        final steige = bahnsteigeVon(erster.$1, nah.map((e) => e.$1));
        final zugang = await Zugang.laden();
        if (zugang == null) return Inhalt(titel, const [], hinweis: 'In der App Server-Zugang einrichten');
        final (je, _) = await Api(zugang).abfahrten([for (final h in steige) h.id], n: 10);
        return haltInhalt(
          titel,
          je,
          {for (final h in steige) h.id: h},
          k,
          jetzt,
          meter: k.halt == null ? erster.$2 : null,
        );
      } catch (_) {
        return ausAltem(alt, jetzt, titel);
      }
  }
}

/// Alle Widgets neu rechnen und zeichnen lassen.
Future<void> widgetsAktualisieren() async {
  try {
    final ids = await widgetKanal.invokeListMethod<int>('liste') ?? const [];
    for (final id in ids) {
      final k = await konfigLaden(id), jetzt = DateTime.now();
      final i = await _rechnen(k, await _lesen('widget_$id.json'), jetzt);
      await _schreiben('widget_$id.json', widgetJson(i, k, jetzt));
    }
    if (ids.isNotEmpty) await widgetKanal.invokeMethod('zeichnen');
  } catch (_) {} // Tests, iOS
}
