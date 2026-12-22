// Ausschnitt der Karte: selbst verschoben bleibt verschoben, auch wenn die stille Auffrischung die Route nachführt.
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:schnellweg/karte.dart';

void main() {
  const ziel = LatLng(50.78, 6.10);
  Widget app(LatLng ort, {String linie = '55', LatLng z = ziel, int nr = 0}) => MaterialApp(
        home: Karte(ausschnittNr: nr, standort: ort, ziel: z, strecken: [
          Strecke([ort, const LatLng(50.776, 6.085)], true, ''),
          Strecke([const LatLng(50.776, 6.085), z], false, linie),
        ]),
      );
  LatLng mitte(WidgetTester t) => MapCamera.of(t.element(find.byType(CircleLayer).first)).center;

  Future<LatLng> verschoben(WidgetTester t) async {
    await t.pumpWidget(app(const LatLng(50.7753, 6.0839)));
    await t.pump();
    final vorher = mitte(t);
    await t.drag(find.byType(FlutterMap), const Offset(150, 100));
    await t.pump(const Duration(seconds: 1));
    expect(mitte(t), isNot(vorher));
    return mitte(t);
  }

  testWidgets('gleiche Verbindung vom neuen Standort: Ausschnitt bleibt', (t) async {
    final m = await verschoben(t);
    await t.pumpWidget(app(const LatLng(50.7754, 6.0841)));
    await t.pump();
    expect(mitte(t), m);
  });

  testWidgets('andere Verbindung angetippt: Karte passt sich ein', (t) async {
    final m = await verschoben(t);
    await t.pumpWidget(app(const LatLng(50.7753, 6.0839), linie: '51', nr: 1));
    await t.pump();
    expect(mitte(t), isNot(m));
  });

  testWidgets('neues Ziel: Karte passt sich ein', (t) async {
    final m = await verschoben(t);
    await t.pumpWidget(app(const LatLng(50.7753, 6.0839), z: const LatLng(50.79, 6.12)));
    await t.pump();
    expect(mitte(t), isNot(m));
  });
}
