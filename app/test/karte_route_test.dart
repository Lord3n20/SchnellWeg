// „Route zeigen“, kein Strich zum alten Start, Kacheln entlang der Route.
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:schnellweg/api.dart';
import 'package:schnellweg/details.dart';
import 'package:schnellweg/kacheln.dart';
import 'package:schnellweg/karte.dart';

void main() {
  testWidgets('nach „Zurück zum Standort“ holt „Route zeigen“ die ganze Route zurück', (t) async {
    const ort = LatLng(50.7753, 6.0839), ziel = LatLng(50.9, 6.3);
    await t.pumpWidget(MaterialApp(
        home: Karte(standort: ort, ziel: ziel, strecken: [Strecke([ort, ziel], false, '55')])));
    await t.pump();
    LatLng mitte() => MapCamera.of(t.element(find.byType(CircleLayer).first)).center;
    final ganz = mitte();
    await t.tap(find.byTooltip('Zurück zum Standort'));
    await t.pump();
    expect(mitte().latitude, closeTo(ort.latitude, 1e-6));
    await t.tap(find.byTooltip('Route zeigen'));
    await t.pump();
    expect(mitte(), ganz);
  });

  test('losgelaufen: Fußweg ohne Strich vom Standort zum alten Start', () {
    // Polyline6 von (50.77, 6.08) nach (50.771, 6.081)
    String kodiert(List<int> werte) {
      final b = StringBuffer();
      for (var v in werte) {
        v = v < 0 ? ~(v << 1) : v << 1;
        while (v >= 0x20) {
          b.writeCharCode((0x20 | (v & 0x1f)) + 63);
          v >>= 5;
        }
        b.writeCharCode(v + 63);
      }
      return b.toString();
    }

    final v = Verbindung.json({
      'trips': 0,
      'dep': '2026-12-22T10:00:00Z',
      'arr': '2026-12-22T10:05:00Z',
      'legs': [
        {'mode': 'walk', 'dep': '2026-12-22T10:00:00Z', 'arr': '2026-12-22T10:05:00Z', 'shape': kodiert([50770000, 6080000, 1000, 1000])}
      ],
    });
    const ende = LatLng(50.771, 6.081);
    final nah = streckenBauen(v, const {}, const LatLng(50.7701, 6.08), ende).single.punkte;
    expect(nah.first, const LatLng(50.7701, 6.08));
    final weit = streckenBauen(v, const {}, const LatLng(50.78, 6.09), ende).single.punkte;
    expect(weit.first.latitude, closeTo(50.77, 1e-6));
  });

  test('Vorlade-Kacheln: Übersicht zuerst, lückenlos, gedeckelt', () {
    final l = vorladeKacheln([
      [(50.7753, 6.0839), (50.80, 6.20)]
    ]);
    expect(l.first.$1, 10);
    final x = l.where((k) => k.$1 == 14).map((k) => k.$2).toSet().toList()..sort();
    expect(x.last - x.first, x.length - 1);
    expect(vorladeKacheln([
      [(50.0, 6.0), (53.0, 10.0)]
    ], hoechstens: 40).length, 40);
  });
}
