import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/aktiv.dart';
import 'package:schnellweg/api.dart';
import 'package:schnellweg/losgehen.dart';
import 'package:schnellweg/reise.dart';
import 'package:schnellweg/schnellzugriff.dart';

final jetzt = DateTime.now();
String t(int min) => jetzt.add(Duration(minutes: min)).toUtc().toIso8601String();

Map<String, dynamic> ride(String trip, String linie, String von, String nach, int ab, int an) => {
      'mode': 'ride',
      'trip_id': trip,
      'line': linie,
      'from': {'id': von, 'name': 'Aachen Halt $von mit sehr langem Namen'},
      'to': {'id': nach, 'name': 'Aachen Halt $nach mit sehr langem Namen'},
      'dep': t(ab),
      'arr': t(an),
      'stops': [von, nach],
    };

/// 33 von a nach b (an in 10 min), 5 min Umstieg, RE4 nach c.
Verbindung verbindung() => Verbindung.json({
      'trips': 2,
      'dep': t(1),
      'arr': t(30),
      'legs': [ride('T1', '33', 'a', 'b', 2, 10), ride('T2', 'RE4', 'b', 'c', 15, 30)],
    });

final ziel = Ort('adresse', 'Templergraben 55, ein sehr langer Zielname in Aachen', '', 50.78, 6.07);
final halte = {for (final id in ['a', 'b', 'c']) id: Halt(id, 'Halt $id', 50.7, 6.0)};

MitFahrt fahrt(String id, String von, String nach, int ab, int an, int versp) => MitFahrt.json({
      'trip_id': id,
      'linie': '33',
      'ziel': 'Ende',
      'versp': versp,
      'rt': true,
      'naechster': 0,
      'halte': [
        {'id': von, 'name': von, 'an': t(ab), 'ab': t(ab), 'ab_rt': t(ab + versp)},
        {'id': nach, 'name': nach, 'an': t(an), 'ab': t(an), 'an_rt': t(an + versp)},
      ],
    });

class FakeApi extends Fake implements Api {
  bool funkloch = false;
  int versp = 0; // der ersten Fahrt

  @override
  Future<List<MitFahrt>> mitfahrt({List<Map<String, double>>? spur, bool manuell = false, List<String>? trips, String? tripId}) async {
    if (funkloch) throw const SocketException('kein Netz');
    return [tripId == 'T1' ? fahrt('T1', 'a', 'b', 2, 10, versp) : fahrt('T2', 'b', 'c', 15, 30, 0)];
  }

  @override
  Future<(List<Verbindung>, bool)> route(double vonLat, double vonLon, double nachLat, double nachLon,
          {DateTime? ab, bool ankunft = false, double? kmh, String? art, Map<String, dynamic>? meiden, bool ticket = false, String wegArt = 'fuss', bool fern = false, bool fernbus = false, bool lang = false, bool knapp = false}) async =>
      (
        [
          Verbindung.json({
            'trips': 1,
            'dep': t(25),
            'arr': t(45),
            'legs': [ride('T3', 'RE9', 'b', 'c', 25, 45)],
          })
        ],
        true
      );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dir = Directory.systemTemp.createTempSync('reise');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);

  setUp(() => Reise.beenden());

  test('speichern, neu laden, beenden', () async {
    await Reise(verbindung(), ziel, halte, jetzt).speichern();
    Reise.aktuell.value = null; // Neustart
    final r = (await Reise.laden())!;
    expect(r.v.abschnitte.map((a) => a.linie), ['33', 'RE4']);
    expect(r.halte['b']!.name, 'Halt b');
    expect(r.ziel.name, ziel.name);
    expect(Reise.aktuell.value, same(r));
    await Reise.beenden();
    expect(await Reise.laden(), isNull);
  });

  test('Verspätung kommt an, im Funkloch bleibt der alte Stand', () async {
    final api = FakeApi()..versp = 4;
    final alt = Reise(verbindung(), ziel, halte, jetzt);
    final r = await auffrischen(alt, api, jetzt.add(const Duration(minutes: 1)));
    expect(r.v.abschnitte.first.versp, 4);
    expect(r.stand, isNot(alt.stand));
    api.funkloch = true;
    expect(await auffrischen(r, api, jetzt.add(const Duration(minutes: 2))), same(r));
  });

  test('Umstieg: sicher, knapp, verpasst mit Alternative', () async {
    final api = FakeApi();
    Future<Reise> mit(int versp) => auffrischen(Reise(verbindung(), ziel, halte, jetzt), api..versp = versp, jetzt);
    expect(umstiegsProblem((await mit(0)).v), isNull);
    expect(umstiegsProblem((await mit(4)).v)!.weg, isFalse);
    final u = umstiegsProblem((await mit(8)).v)!;
    expect(u.weg, isTrue);
    final alt = await alternative(api, u, ziel, (_) async => halte);
    expect(alt!.abschnitte.single.linie, 'RE9');
  });

  testWidgets('Karte zeigt Route mit Stand und Warnung auf Handygröße', (w) async {
    w.view.physicalSize = const Size(320, 640);
    w.view.devicePixelRatio = 1;
    addTearDown(w.view.reset);
    final api = FakeApi()..versp = 8;
    await w.runAsync(() async {
      await Reise(verbindung(), ziel, halte, jetzt).speichern();
      await w.pumpWidget(MaterialApp(
          home: Scaffold(body: ReiseKarte(api: api, halteHolen: (_) async => halte, standort: () => null, vorladen: (_, _, _) async {}))));
      await Future<void>.delayed(const Duration(milliseconds: 300));
    });
    await w.pump();
    await w.pump();
    expect(find.textContaining('Stand'), findsOneWidget);
    expect(find.textContaining('wird verpasst'), findsOneWidget);
    expect(find.textContaining('Alternative'), findsOneWidget);
    await w.tap(find.byIcon(Icons.close));
    await w.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await w.pump();
    expect(find.textContaining('Aktive Route'), findsNothing);
    await w.pumpWidget(const SizedBox());
  });

  test('Los-Zeit verschiebt sich mit der ersten Fahrt, Wecker bleibt beim Speichern und Auffrischen', () async {
    final v = verbindung();
    final r = Reise(v, ziel, halte, jetzt, const {}, jetzt);
    final neu = r.mit({'T1': fahrt('T1', 'a', 'b', 2, 10, 4)}, jetzt);
    expect(losZeit(neu.v).difference(losZeit(v)), const Duration(minutes: 4));
    expect(neu.wecker, r.wecker);
    expect(Reise.json(jsonDecode(jsonEncode(r)) as Map<String, dynamic>).wecker, isNotNull);
    expect(losZeile(neu.v), contains('Linie 33 ab'));
  });

  test('Ankunft teilen: erste Zeile ist ein Satz', () {
    final v = verbindung();
    final zeit = v.ankunft;
    String z(int n) => n.toString().padLeft(2, '0');
    expect(verbindungText(v, 'Köln Hbf').split('\n').first,
        'Komme um ${z(zeit.hour)}:${z(zeit.minute)} in Köln Hbf mit der RE4 an');
  });
}

