// Häufig gesucht (D-65): welche Ziele und Verbindungen über die Suche gewählt wurden, nur in suche_haeufig.json auf
// diesem Handy (kein Abgleich mit dem Server). Die Zielsuche zeigt ohne Eingabe die besten als Vorschläge: Zahl der
// Treffer, neuere zählen mehr, dazu Aufschlag für ähnliche Uhrzeit, gleiche Tagesart und den gleichen Ausgangsort.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'api.dart';
import 'favoriten.dart';
import 'halte_db.dart';
import 'namen.dart';
import 'standort.dart';

const _minTreffer = 2; // einmal gesucht ist noch keine Gewohnheit
const _maxTreffer = 20, _maxEintraege = 100;
const _halbwertTage = 30.0, _maxTage = 180;

/// Ziel mit festem Start: so gibt die Zielsuche einen Verbindungs-Vorschlag zurück.
class OrtVon extends Ort {
  final Ort start;
  OrtVon(this.start, Ort ziel) : super(ziel.art, ziel.name, ziel.detail, ziel.lat, ziel.lon);
}

/// Eine Suche: Zeitpunkt und, wenn bekannt, wo man dabei war (auf ~100 m gerundet).
class Treffer {
  final DateTime zeit;
  final double? lat, lon;
  Treffer(this.zeit, [this.lat, this.lon]);
}

class Vorschlag {
  final Ort? start; // null = eigener Standort
  final Ort ziel;
  final List<Treffer> treffer;
  Vorschlag(this.start, this.ziel, this.treffer);

  Ort get ort => start == null ? ziel : OrtVon(start!, ziel);
}

bool _gleich(Ort? a, Ort? b) => a == null || b == null
    ? a == null && b == null
    : a.name == b.name && entfernung(a.lat, a.lon, b.lat, b.lon) < 200;

int _tagesart(DateTime t) => t.weekday <= DateTime.friday ? 0 : t.weekday;

double punkte(Vorschlag v, DateTime jetzt, Position? hier) {
  var summe = 0.0;
  for (final t in v.treffer) {
    var w = pow(0.5, max(0, jetzt.difference(t.zeit).inHours) / 24 / _halbwertTage).toDouble();
    final abstand = ((jetzt.hour * 60 + jetzt.minute) - (t.zeit.hour * 60 + t.zeit.minute)).abs();
    if (min(abstand, 24 * 60 - abstand) <= 90) w *= 2;
    if (_tagesart(jetzt) == _tagesart(t.zeit)) w *= 1.3;
    if (hier != null && t.lat != null && entfernung(hier.lat, hier.lon, t.lat!, t.lon!) < 500) w *= 2;
    summe += w;
  }
  return summe;
}

class Haeufig extends ChangeNotifier {
  Haeufig._();
  static final instanz = Haeufig._();

  List<Vorschlag> alle = [];
  Future<void>? _geladen;

  @visibleForTesting
  void resetFuerTest() {
    alle = [];
    _geladen = null;
  }

  static Future<File> _datei() async => File('${(await getApplicationSupportDirectory()).path}/suche_haeufig.json');

  Future<void> laden() => _geladen ??= _lesen();

  Future<void> _lesen() async {
    try {
      final l = jsonDecode(await (await _datei()).readAsString()) as List;
      alle = [
        for (final j in l.cast<Map>())
          Vorschlag(
            j['start'] == null ? null : Favoriten.ausJson([j['start']]).single as Ort,
            Favoriten.ausJson([j['ziel']]).single as Ort,
            [
              for (final t in (j['treffer'] as List).cast<List>())
                Treffer(DateTime.fromMillisecondsSinceEpoch(t[0] as int), (t[1] as num?)?.toDouble(),
                    (t[2] as num?)?.toDouble())
            ],
          )
      ];
    } on FileSystemException {
      // noch nichts gesucht
    } on FormatException {
      alle = [];
    } on TypeError {
      alle = [];
    }
    notifyListeners();
  }

  Future<void> _speichern() async {
    notifyListeners();
    await (await _datei()).writeAsString(jsonEncode([
      for (final v in alle)
        {
          if (v.start != null) 'start': Favoriten.alsJson([v.start!]).single,
          'ziel': Favoriten.alsJson([v.ziel]).single,
          'treffer': [
            for (final t in v.treffer) [t.zeit.millisecondsSinceEpoch, t.lat, t.lon]
          ],
        }
    ]));
  }

  /// Eine Wahl aus der Suche zählen. [hier]: eigener Standort, falls bekannt.
  Future<void> merken(Ort? start, Ort ziel, Position? hier, {DateTime? jetzt}) async {
    await laden();
    final t = jetzt ?? DateTime.now();
    double grob(double x) => (x * 1000).round() / 1000;
    var v = alle.where((v) => _gleich(v.start, start) && _gleich(v.ziel, ziel)).firstOrNull;
    if (v == null) {
      // als schlichter Ort ablegen (ziel kann ein OrtVon sein)
      v = Vorschlag(start, Ort(ziel.art, ziel.name, ziel.detail, ziel.lat, ziel.lon), []);
      alle.add(v);
    }
    v.treffer.add(Treffer(t, hier == null ? null : grob(hier.lat), hier == null ? null : grob(hier.lon)));
    if (v.treffer.length > _maxTreffer) v.treffer.removeAt(0);
    for (final x in alle) {
      x.treffer.removeWhere((y) => t.difference(y.zeit).inDays > _maxTage);
    }
    alle.removeWhere((x) => x.treffer.isEmpty);
    if (alle.length > _maxEintraege) {
      alle.sort((a, b) => b.treffer.last.zeit.compareTo(a.treffer.last.zeit));
      alle.removeRange(_maxEintraege, alle.length);
    }
    await _speichern();
  }

  /// Vorschläge für die Zielsuche: häufig Gesuchtes und Favoriten, ohne Dubletten. Ohne Eingabe [q] die [n] besten
  /// häufigen Suchen (Favoriten ohne solche stehen darunter ohnehin); beim Tippen alles Häufige und alle Favoriten,
  /// deren Name oder Adresse passt. [nurZiele] (Startwahl): keine Verbindungen.
  List<Vorschlag> vorschlaege(DateTime jetzt, Position? hier,
      {String q = '', List<Ort> favoriten = const [], bool nurZiele = false, int n = 4}) {
    final woerter = suchForm(q).split(' ').where((w) => w.isNotEmpty).toList();
    bool passt(Ort o) {
      final text = suchForm('${o.name} ${o.detail}');
      return woerter.every(text.contains);
    }

    final l = <Vorschlag>[];
    final offen = [...favoriten];
    for (final v in alle) {
      if (nurZiele && v.start != null) continue;
      // ein Favorit kann umbenannt sein: dann zählt der Ort, und er erscheint unter seinem Favoritennamen
      final f = v.start == null ? favoriten.where((f) => istOrt(f, v.ziel)).firstOrNull : null;
      if (f != null) offen.removeWhere((x) => istOrt(x, f));
      if (v.treffer.length < _minTreffer) {
        if (f != null) offen.add(f);
        continue;
      }
      if (woerter.isEmpty || passt(v.ziel) || (f != null && passt(f))) {
        l.add(f == null ? v : Vorschlag(v.start, f, v.treffer));
      }
    }
    l.sort((a, b) => punkte(b, jetzt, hier).compareTo(punkte(a, jetzt, hier)));
    if (woerter.isEmpty) return l.take(n).toList();
    return [...l, for (final f in offen) if (passt(f)) Vorschlag(null, f, [])];
  }

  /// Vorschlag aus dem Verlauf streichen (auch wenn er unter dem Favoritennamen angezeigt wird).
  Future<void> entfernen(Vorschlag v) async {
    alle.removeWhere((x) => identical(x.treffer, v.treffer));
    await _speichern();
  }
}

/// Derselbe Ort, auch unter anderem Namen (umbenannter Favorit).
bool istOrt(Ort a, Ort b) => _gleich(a, b) || entfernung(a.lat, a.lon, b.lat, b.lon) < 30;

/// Die Vorschläge oben in der Zielsuche: antippen wählt, das Kreuz streicht aus dem Verlauf, Favoriten tragen den Stern.
class HaeufigListe extends StatelessWidget {
  final List<Vorschlag> vorschlaege;
  final void Function(Ort) onWahl;
  const HaeufigListe(this.vorschlaege, {super.key, required this.onWahl});

  @override
  Widget build(BuildContext context) => Column(children: [
        for (final v in vorschlaege) _zeile(context, v),
        if (vorschlaege.isNotEmpty) const Divider(),
      ]);

  Widget _zeile(BuildContext context, Vorschlag v) {
    final favorit = v.start == null && Favoriten.instanz.liste.any((f) => istOrt(f, v.ziel));
    return ListTile(
      leading: favorit ? Icon(Icons.star, color: Colors.amber.shade700) : const Icon(Icons.history),
      title: Text(v.ziel.name, maxLines: 2, overflow: TextOverflow.ellipsis),
      subtitle: v.start == null ? null : Text('ab ${v.start!.name}', maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: v.treffer.isEmpty
          ? null
          : IconButton(
              icon: const Icon(Icons.close),
              tooltip: 'Aus dem Verlauf entfernen',
              onPressed: () => Haeufig.instanz.entfernen(v),
            ),
      onTap: () => onWahl(v.ort),
      onLongPress: favorit ? () => favoritBearbeiten(context, v.ziel) : null,
    );
  }
}
