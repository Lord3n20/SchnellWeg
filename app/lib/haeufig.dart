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

  Future<void> entfernen(Vorschlag v) async {
    alle.remove(v);
    await _speichern();
  }

  /// Die [n] besten Vorschläge. Reine Ziele, die schon Favorit sind, stehen darunter ohnehin und fehlen hier.
  List<Vorschlag> beste(DateTime jetzt, Position? hier, {List<Ort> favoriten = const [], int n = 4}) {
    final l = [
      for (final v in alle)
        if (v.treffer.length >= _minTreffer && !(v.start == null && favoriten.any((f) => _gleich(f, v.ziel)))) v
    ]..sort((a, b) => punkte(b, jetzt, hier).compareTo(punkte(a, jetzt, hier)));
    return l.take(n).toList();
  }
}

/// Die Vorschläge in der Zielsuche: antippen wählt, das Kreuz entfernt.
class HaeufigListe extends StatelessWidget {
  final Position? hier;
  final bool nurZiele; // bei der Startwahl: keine Verbindungen
  final void Function(Ort) onWahl;
  const HaeufigListe({super.key, this.hier, this.nurZiele = false, required this.onWahl});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([Haeufig.instanz, Favoriten.instanz]),
        builder: (context, _) {
          final l = Haeufig.instanz
              .beste(DateTime.now(), hier, favoriten: Favoriten.instanz.liste, n: nurZiele ? _maxEintraege : 4)
              .where((v) => !nurZiele || v.start == null)
              .take(4);
          return Column(children: [
            for (final v in l)
              ListTile(
                leading: const Icon(Icons.history),
                title: Text(v.ziel.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                subtitle: v.start == null ? null : Text('ab ${v.start!.name}', maxLines: 1, overflow: TextOverflow.ellipsis),
                trailing: IconButton(
                  icon: const Icon(Icons.close),
                  tooltip: 'Vorschlag entfernen',
                  onPressed: () => Haeufig.instanz.entfernen(v),
                ),
                onTap: () => onWahl(v.ort),
              ),
            if (l.isNotEmpty) const Divider(),
          ]);
        },
      );
}
