import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/api.dart';
import 'package:schnellweg/reise.dart';
import 'package:schnellweg/widget_daten.dart';
import 'package:schnellweg/widget_seite.dart';

final jetzt = DateTime(2026, 12, 22, 17, 0);
String iso(int min) => jetzt.add(Duration(minutes: min)).toUtc().toIso8601String();

Reise reise({int? versp, bool ausfall = false}) => Reise(
  Verbindung.json({
    'trips': 1,
    'dep': iso(-5),
    'arr': iso(30),
    if (versp != null) 'arr_rt': iso(30 + versp),
    'legs': [
      {
        'mode': 'ride',
        'trip_id': 't',
        'line': 'RE1',
        'headsign': 'Köln',
        'from': {'id': 'a', 'name': 'Aachen Hbf'},
        'to': {'id': 'b', 'name': 'Köln Hbf'},
        'dep': iso(5),
        'arr': iso(30),
        if (versp != null) 'dep_rt': iso(5 + versp),
        if (versp != null) 'arr_rt': iso(30 + versp),
        if (ausfall) 'canceled': true,
      },
    ],
  }),
  Ort('ort', 'Köln', '', 50.9, 6.9),
  const {},
  jetzt,
);

Abfahrt abfahrt(String linie, int min, {String ziel = 'Vaals', String? trip}) =>
    Abfahrt.json({'line': linie, 'headsign': ziel, 'trip_id': trip ?? '$linie$min', 'dep': iso(min)});

void main() {
  test('Route: Verspätung, Ankunft und nächste Aktualisierung', () {
    final k = WidgetKonfig();
    final i = routeInhalt(reise(versp: 3), k, jetzt);
    expect(i.titel, '→ Köln · an 17:33');
    expect(
      [for (final z in i.zeilen) '${z.text} ${z.rechts}'],
      ['RE1 ab Aachen Hbf 17:08 +3', 'RE1 raus Köln Hbf 17:33 +3'],
    );
    expect(widgetJson(i, k, jetzt)['naechste'], jetzt.add(const Duration(minutes: 8)).millisecondsSinceEpoch);
    k.felder.removeAll(['verspaetung', 'ankunft', 'linie']);
    final ohne = routeInhalt(reise(versp: 3), k, jetzt);
    expect(ohne.titel, '→ Köln');
    expect(ohne.zeilen.first.rechts, '17:08');
    expect(routeInhalt(reise(ausfall: true), k, jetzt).zeilen.single.rechts, 'fällt aus');
  });

  test('Ziele: Zuhause und Uni vor anderen Favoriten', () {
    final f = [
      for (final n in ['Kino', 'Zuhause', 'Uni']) Ort('ort', n, '', 50, 6),
    ];
    expect(zielInhalt(WidgetKonfig(), f).zeilen.map((z) => z.text), ['Zuhause', 'Uni']);
    expect(zielInhalt(WidgetKonfig()..ziele = [f.first], f).zeilen.single.ziel!.name, 'Kino');
    expect(zielInhalt(WidgetKonfig(), const []).hinweis, isNotEmpty);
  });

  test('Abfahrten: Filter nach Linie, Verkehrsmittel und Richtung', () {
    final je = {
      'a': [abfahrt('33', 4), abfahrt('RE1', 2, ziel: 'Köln'), abfahrt('33', -10)],
      'b': [abfahrt('45', 1, ziel: 'Uniklinik'), abfahrt('33', 4)],
    };
    List<String> zeilen(WidgetKonfig k) => [for (final z in haltInhalt('X', je, const {}, k, jetzt).zeilen) z.text];
    expect(zeilen(WidgetKonfig()), ['45 Uniklinik', 'RE1 Köln', '33 Vaals']);
    expect(zeilen(WidgetKonfig()..mittel = Verkehrsmittel.bahn), ['RE1 Köln']);
    expect(zeilen(WidgetKonfig()..linien = 're 1, 45'), ['45 Uniklinik', 'RE1 Köln']);
    expect(zeilen(WidgetKonfig()..richtung = 'vaals'), ['33 Vaals']);
    expect(haltInhalt('X', je, const {}, WidgetKonfig(), jetzt, meter: 200).titel, 'X · 4 min Fußweg');
  });

  test('Funkloch: alter Stand ohne überholte Zeilen', () {
    final k = WidgetKonfig();
    final alt = widgetJson(
      haltInhalt(
        'X',
        {
          'a': [abfahrt('33', 1), abfahrt('45', 9)],
        },
        const {},
        k,
        jetzt,
      ),
      k,
      jetzt,
    );
    final i = ausAltem(alt, jetzt.add(const Duration(minutes: 3)), 'X');
    expect(i.zeilen.map((z) => z.text), ['45 Vaals']);
    expect(i.hinweis, 'Kein Netz · Stand 17:00');
    expect(ausAltem(null, jetzt, 'X').hinweis, 'Kein Netz');
  });

  test('Einstellungen bleiben beim Speichern erhalten', () {
    final k = WidgetKonfig()
      ..modus = WidgetModus.halt
      ..halt = Ort('halt', 'Ponttor', '', 50, 6)
      ..zeilen = 6
      ..deckkraft = 40;
    expect(WidgetKonfig.json(k.toJson()).toJson(), k.toJson());
  });

  testWidgets('Einstellseite auf kleinem Handy mit großer Schrift', (t) async {
    t.view.physicalSize = const Size(320, 640);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final k = WidgetKonfig();
    var gespeichert = false;
    await t.pumpWidget(
      MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(size: Size(320, 640), textScaler: TextScaler.linear(1.6)),
          child: WidgetSeite(
            k,
            favoriten: [Ort('ort', 'Ein sehr langer Favoritenname in Aachen-Burtscheid', '', 50, 6)],
            suchen: (q) async => [Ort('halt', 'Ponttor', '', 50, 6)],
            speichern: () async => gespeichert = true,
          ),
        ),
      ),
    );
    await t.tap(find.text('Abfahrten'));
    await t.pump();
    await t.enterText(find.byType(TextField).first, 'pont');
    await t.pump();
    await t.ensureVisible(find.text('Ponttor'));
    await t.tap(find.text('Ponttor'));
    await t.pump();
    expect(k.halt?.name, 'Ponttor');
    await t.tap(find.text('Speichern'));
    expect(gespeichert, isTrue);
    expect(t.takeException(), isNull);
  });
}
