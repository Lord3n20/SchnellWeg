import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/api.dart';
import 'package:schnellweg/lieblingshalte.dart';

Ort halt(String n, double lat) => Ort('halt', n, 'Haltestelle', lat, 6);

String namen() => LieblingsHalte.instanz.halte.map((h) => h.name).join(' | ');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dir = Directory.systemTemp.createTempSync('lieb');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
  final l = LieblingsHalte.instanz;

  setUp(() {
    l.resetFuerTest();
    final f = File('${dir.path}/lieblingshalte.json');
    if (f.existsSync()) f.deleteSync();
  });

  test('speichern und laden samt Seite, nicht doppelt, entfernen', () async {
    await l.hinzufuegen(halt('Aachen Bushof', 50.777));
    await l.hinzufuegen(halt('Elisenbrunnen', 50.774));
    await l.hinzufuegen(halt('Aachen Bushof', 50.7771)); // schon da → nur dorthin
    expect(namen(), 'Aachen Bushof | Elisenbrunnen');
    expect(l.seite, 1);
    await l.merkeSeite(2);

    l.resetFuerTest();
    await l.laden();
    expect(namen(), 'Aachen Bushof | Elisenbrunnen');
    expect(l.seite, 2);
    expect(l.aktiv!.name, 'Elisenbrunnen');

    await l.entfernen(halt('Aachen Bushof', 50.777));
    expect(namen(), 'Elisenbrunnen');
    expect(l.aktiv!.name, 'Elisenbrunnen');
    await l.entfernen(halt('Elisenbrunnen', 50.774));
    expect(l.seite, 0);
    expect(l.aktiv, isNull);
  });

  Widget app(Size groesse, double skala) => MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: groesse, textScaler: TextScaler.linear(skala)),
          child: Scaffold(
            body: HaltFelder(
              naehe: const Center(child: Text('Nähe-Liste')),
              naeheNurFahrplan: true,
              onSeite: () {},
              onRefresh: () async {},
              onHierhin: (_) {},
              onHinzufuegen: () {},
            ),
          ),
        ),
      );

  for (final (groesse, skala) in [(const Size(320, 480), 1.6), (const Size(1000, 1400), 1.0)]) {
    testWidgets('wischen, Seite bleibt nach Neuaufbau ($groesse, Skala $skala)', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = groesse;
      addTearDown(t.view.reset);
      // Dateizugriffe brauchen echte Zeit
      await t.runAsync(() async {
        await l.hinzufuegen(halt('Aachen, Ponttor / Westbahnhof Richtung Innenstadt', 50.78));
        await l.merkeSeite(0);
      });
      l.halte.single
        ..rt = false
        ..abfahrten = [
          Abfahrt.json({
            'line': '45',
            'headsign': 'Uniklinik',
            'trip_id': 't',
            'dep': DateTime.now().add(const Duration(minutes: 4)).toIso8601String(),
          }),
        ];
      await t.pumpWidget(app(groesse, skala));
      await t.pumpAndSettle();
      expect(find.text('Nähe-Liste'), findsOneWidget);

      await t.fling(find.byType(PageView), Offset(-groesse.width / 2, 0), 1000);
      await t.pumpAndSettle();
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      expect(l.seite, 1);
      expect(find.textContaining('Ponttor'), findsOneWidget);
      expect(find.text('nur Fahrplan'), findsOneWidget);

      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(app(groesse, skala));
      await t.pumpAndSettle();
      expect(find.textContaining('Ponttor'), findsOneWidget);
      expect(find.text('Nähe-Liste'), findsNothing);

      // ganz hinten: „hinzufügen“, wird nicht gemerkt
      await t.fling(find.byType(PageView), Offset(-groesse.width / 2, 0), 1000);
      await t.pumpAndSettle();
      expect(find.text('Haltestelle hinzufügen'), findsOneWidget);
      expect(l.seite, 1);
      expect(t.takeException(), isNull);
    });
  }
}
