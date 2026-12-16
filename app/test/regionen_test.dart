import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/regionen.dart';

Region _r(String id, String status, List<double> box, {double f = 0}) => Region.json({
      'id': id,
      'name': id.toUpperCase(),
      'box': box,
      'zoom': 15,
      'status': status,
      'fortschritt': f,
    });

void main() {
  test('Region aus der Serverantwort', () {
    final r = Region.json({
      'id': 'be',
      'name': 'Berlin',
      'box': [13.08, 52.33, 13.77, 52.68],
      'zoom': 15,
      'vorab': true,
      'status': 'laedt',
      'fortschritt': 1.2,
      'bytes': 1 << 20,
      'stand': '2026-12-16T21:25:33Z',
    });
    expect(r.name, 'Berlin');
    expect(r.enthaelt(52.52, 13.4), isTrue);
    expect(r.enthaelt(50.77, 6.08), isFalse);
    expect(r.fortschritt, 1.0);
    expect(r.laeuft, isTrue);
    expect(regionText(r), 'wird geladen · 100 %');
  });

  test('Hinweis nur für fehlende Regionen, nicht bei Überlappung mit vorhandener', () {
    final reg = Regionen.instanz;
    reg.liste = [
      _r('uebersicht', 'fehlt', [5, 47, 15, 55]),
      _r('nw', 'da', [5.86, 50.32, 9.47, 52.53]),
      _r('grenzraum', 'fehlt', [5.55, 50.24, 6.42, 51.1]),
      _r('be', 'fehlt', [13.08, 52.33, 13.77, 52.68]),
    ];
    expect(reg.hinweis(52.52, 13.4, 14)?.id, 'be');
    expect(reg.hinweis(52.52, 13.4, 8), isNull); // Übersicht reicht
    expect(reg.hinweis(50.77, 6.08, 14), isNull); // Aachen: in NRW vorhanden
    expect(reg.hinweis(50.85, 5.69, 14)?.id, 'grenzraum'); // Maastricht
    expect(reg.hinweis(48.0, 2.0, 14), isNull); // keine Region
    expect(reg.fuer(50.77, 6.08)?.id, 'grenzraum'); // kleinste Box
  });
}
