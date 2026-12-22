import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/api.dart';
import 'package:schnellweg/haeufig.dart';
import 'package:schnellweg/standort.dart';

Ort ort(String n, double lat) => Ort('ort', n, '', lat, 6);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dir = Directory.systemTemp.createTempSync('haeufig');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
  final h = Haeufig.instanz;
  final jetzt = DateTime(2026, 12, 22, 8);

  setUp(() {
    h.resetFuerTest();
    final f = File('${dir.path}/suche_haeufig.json');
    if (f.existsSync()) f.deleteSync();
  });

  List<String> namen({Position? hier, List<Ort> favoriten = const []}) =>
      [for (final v in h.vorschlaege(jetzt, hier, favoriten: favoriten)) v.ziel.name];

  Future<void> oft(String n, double lat, int mal, DateTime t, {Ort? start, Position? hier}) async {
    for (var i = 0; i < mal; i++) {
      await h.merken(start, ort(n, lat), hier, jetzt: t.subtract(Duration(days: 7 * i)));
    }
  }

  test('erst ab zwei Treffern, häufigeres und neueres zuerst', () async {
    await oft('einmal', 1, 1, jetzt);
    await oft('alt', 2, 3, jetzt.subtract(const Duration(days: 120)));
    await oft('neu', 3, 3, jetzt);
    await oft('selten', 4, 2, jetzt);
    expect(namen(), ['neu', 'selten', 'alt']);
  });

  test('Uhrzeit und Ausgangsort zählen', () async {
    await oft('morgens', 1, 2, jetzt);
    await oft('abends', 2, 3, jetzt.add(const Duration(hours: 10)));
    expect(namen().first, 'morgens');
    await oft('von hier', 3, 2, jetzt, hier: Position(50, 6, 0));
    expect(namen(hier: Position(50, 6, 0)).first, 'von hier');
  });

  test('Favoriten beim Tippen und ohne Dubletten, auch umbenannt', () async {
    await oft('Kölner Straße', 1, 2, jetzt);
    await oft('Ponttor', 2, 2, jetzt);
    final fav = [ort('Zuhause', 1), ort('Koelnmesse', 5)];
    List<String> suche(String q) => [for (final v in h.vorschlaege(jetzt, null, q: q, favoriten: fav)) v.ziel.name];
    expect(suche(''), containsAll(['Zuhause', 'Ponttor']));
    expect(suche('').length, 2);
    expect(suche('köln'), ['Zuhause', 'Koelnmesse']);
    expect(suche('zuh'), ['Zuhause']);
    expect(suche('xyz'), isEmpty);
  });

  test('Verbindungen bleiben neben Favoriten; speichern und entfernen', () async {
    await oft('a', 1, 2, jetzt);
    await oft('a', 1, 2, jetzt, start: ort('s', 9));
    final v = h.vorschlaege(jetzt, null, favoriten: [ort('a', 1)]);
    expect([for (final x in v) x.start?.name], unorderedEquals([null, 's']));
    expect(h.vorschlaege(jetzt, null, nurZiele: true).single.start, isNull);
    h.resetFuerTest();
    await h.laden();
    expect(h.alle.length, 2);
    expect(h.alle.last.ort, isA<OrtVon>());
    await h.entfernen(h.alle.first);
    h.resetFuerTest();
    await h.laden();
    expect(h.alle.length, 1);
  });

  testWidgets('schmales Handy mit großer Schrift: kein Überlauf, antippen und entfernen', (t) async {
    t.view.physicalSize = const Size(320, 568);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    const lang = 'Aachen, Eine sehr lange Haltestellenbezeichnung am Westbahnhof Nordausgang';
    await t.runAsync(() async {
      for (var i = 0; i < 2; i++) {
        await h.merken(ort(lang, 9), ort(lang, 1), null);
      }
    });
    Ort? gewaehlt;
    await t.pumpWidget(MaterialApp(
        home: MediaQuery(
            data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
            child: Scaffold(body: ListView(children: [
              ListenableBuilder(
                  listenable: Haeufig.instanz,
                  builder: (_, _) => HaeufigListe(h.vorschlaege(jetzt, null), onWahl: (o) => gewaehlt = o))
            ])))));
    await t.pump();
    expect(t.takeException(), isNull);
    await t.tap(find.text(lang));
    expect(gewaehlt, isA<OrtVon>());
    await t.runAsync(() async {
      await t.tap(find.byTooltip('Aus dem Verlauf entfernen'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await t.pump();
    expect(find.text(lang), findsNothing);
  });
}
