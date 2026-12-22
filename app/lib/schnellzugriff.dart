// Kleine Abkürzungen (D-47): Verbindung als Text teilen, Rückweg (Start und Ziel tauschen) und Favoriten als
// Kurzbefehle am App-Icon. Alles bleibt auf dem Handy, nur das Teilen übergibt Text an die App, die man wählt.
import 'package:flutter/services.dart';

import 'api.dart';
import 'namen.dart';
import 'standort.dart';

String _uhr(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// „Komme um 17:42 in Köln Hbf mit der RB25 an“ (letzte Fahrt, mit Echtzeit).
String ankunftSatz(Verbindung v, String zielName) {
  final letzte = v.abschnitte.where((a) => a.fahrt).lastOrNull;
  return 'Komme um ${_uhr(v.ankunft)} in $zielName ${letzte == null ? '' : 'mit der ${letzte.linie} '}an';
}

/// Text zum Weiterschicken: Ankunft als Satz zuerst, darunter jede Fahrt mit Echtzeit, wenn bekannt. Der Startort kommt nicht vor.
String verbindungText(Verbindung v, String zielName) => [
      ankunftSatz(v, zielName),
      'Los ${_uhr(v.ab)} · ${minuten(v.ankunft.difference(v.ab))} min · ${v.artText}',
      for (final a in v.abschnitte)
        if (a.fahrt)
          '${_uhr(a.abRt ?? a.ab)} ${a.linie}: ${haltName(a.von?.name ?? '')} → ${haltName(a.nach?.name ?? '')}, '
              'an ${_uhr(a.anRt ?? a.an)}${a.faelltAus ? ' (fällt aus)' : ''}',
    ].join('\n');

/// Ab wann „Spätere Verbindungen“ sucht: eine Minute nach der spätesten Abfahrt mit Bus oder Bahn, nie aus der Vergangenheit.
/// null, wenn die Liste keine solche Verbindung enthält (nur Fußweg oder Auto).
DateTime? spaeterAb(List<Verbindung> v, DateTime jetzt) {
  final mit = v.where((x) => x.fahrten > 0);
  if (mit.isEmpty) return null;
  final letzte = mit.map((x) => x.ab).reduce((a, b) => a.isAfter(b) ? a : b);
  return (letzte.isBefore(jetzt) ? jetzt : letzte).add(const Duration(minutes: 1));
}

/// Android-Auswahl „Teilen“ mit [text].
Future<void> teilen(String text) => const MethodChannel('schnellweg/teilen').invokeMethod('teilen', text);

/// Art eines Orts, der nur für den Rückweg aus dem eigenen Standort entsteht.
const artHier = 'standort';

/// Start und Ziel tauschen: gibt (neuer Start, neues Ziel) zurück, Start null = eigener Standort.
/// null, wenn der Rückweg zum eigenen Standort führen soll, der aber noch nicht bekannt ist.
(Ort?, Ort)? tauschen(Ort? start, Ort ziel, Position? hier) {
  final neu = start ?? (hier == null ? null : Ort(artHier, 'Mein Standort', '', hier.lat, hier.lon));
  if (neu == null) return null;
  return (ziel.art == artHier ? null : ziel, neu);
}

/// Favoriten beim langen Drücken auf das App-Icon.
class Kurzbefehle {
  static const _kanal = MethodChannel('schnellweg/kurzbefehl');

  static Future<void> setzen(List<Ort> orte) async {
    await _kanal.invokeMethod('setzen', [
      for (final o in orte) {'art': o.art, 'name': o.name, 'detail': o.detail, 'lat': o.lat, 'lon': o.lon}
    ]);
  }

  /// Der Kurzbefehl, mit dem die App gerade geöffnet wurde; einmalig, danach null.
  static Future<Ort?> abholen() async {
    final m = await _kanal.invokeMapMethod<String, dynamic>('abholen');
    return m == null ? null : Ort(m['art'] as String, m['name'] as String, m['detail'] as String, m['lat'] as double, m['lon'] as double);
  }

  /// [neu] läuft, wenn ein Kurzbefehl die schon offene App trifft.
  static void beiNeu(void Function() neu) => _kanal.setMethodCallHandler((c) async {
        if (c.method == 'neu') neu();
      });
}
