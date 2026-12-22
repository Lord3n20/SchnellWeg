import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/api.dart';
import 'package:schnellweg/mitfahr.dart';
import 'package:schnellweg/standort.dart';

String t(Duration d) => DateTime.now().add(d).toUtc().toIso8601String();

Map<String, dynamic> halt(String id, String name, int min) =>
    {'id': id, 'name': name, 'an': t(Duration(minutes: min)), 'ab': t(Duration(minutes: min))};

MitFahrt fahrt(String id, String linie) => MitFahrt.json({
      'trip_id': id,
      'linie': linie,
      'ziel': 'Endstation mit einem sehr langen Namen, Stadtteil',
      'versp': 3,
      'rt': true,
      'naechster': 1,
      'halte': [halt('a', 'Start', -2), halt('b', 'Mitte', 3), halt('c', 'Aachen Hauptbahnhof (tief)', 9)],
    });

class FakeApi extends Fake implements Api {
  List<Map<String, double>>? spur;
  bool? manuell;
  List<String>? trips;
  List<MitFahrt> antwort = [];

  @override
  Future<List<MitFahrt>> mitfahrt({List<Map<String, double>>? spur, bool manuell = false, List<String>? trips, String? tripId}) async {
    if (tripId != null) return [fahrt(tripId, tripId == 'T1' ? '33' : 'RE4')];
    this.spur = spur;
    this.manuell = manuell;
    this.trips = trips;
    return antwort;
  }
}

/// 1 Fix je Sekunde, 60 s, fährt nach Norden.
Stream<Fix> gps() => Stream.fromIterable([for (var i = 0; i < 60; i++) Fix(50.7 + i * 1e-4, 6.0, 10, 1000.0 * i, 11)]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dir = Directory.systemTemp.createTempSync('mit');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
  final datei = File('${dir.path}/mitfahrt.json');

  setUp(() {
    if (datei.existsSync()) datei.deleteSync();
  });

  Future<void> zeigen(WidgetTester w, FakeApi api) async {
    w.view.physicalSize = const Size(360, 640);
    w.view.devicePixelRatio = 1;
    addTearDown(w.view.reset);
    await w.runAsync(() async {
      await w.pumpWidget(MaterialApp(home: Scaffold(body: MitfahrLeiste(api: api, gps: gps))));
      await Future<void>.delayed(const Duration(milliseconds: 200)); // Datei lesen
    });
    await w.pumpAndSettle();
  }

  test('Zeitfenster', () {
    final jetzt = DateTime.now();
    Stueck s(int ab, int an) =>
        Stueck('T', '1', 'a', 'A', 'b', 'B', jetzt.add(Duration(minutes: ab)), jetzt.add(Duration(minutes: an)));
    expect(s(4, 20).laeuft(jetzt), isTrue);
    expect(s(6, 20).laeuft(jetzt), isFalse);
    expect(s(-90, -59).laeuft(jetzt), isTrue);
    expect(s(-90, -61).laeuft(jetzt), isFalse);
  });

  testWidgets('gewählte Route: Banner nach Neustart, Ausstieg und Umstieg', (w) async {
    datei.writeAsStringSync('[{"trip_id":"T1","linie":"33","von_id":"a","von":"Start","nach_id":"c","nach":"Aachen Hauptbahnhof (tief)",'
        '"ab":"${t(const Duration(minutes: -2))}","an":"${t(const Duration(minutes: 9))}"},'
        '{"trip_id":"T2","linie":"RE4","von_id":"a","von":"Start","nach_id":"c","nach":"Köln Messe/Deutz mit langem Zusatz",'
        '"ab":"${t(const Duration(minutes: 15))}","an":"${t(const Duration(minutes: 60))}"}]');
    final api = FakeApi()..antwort = [fahrt('T1', '33')];
    await zeigen(w, api);
    expect(api.trips, ['T1', 'T2']);
    expect(api.manuell, isFalse);
    // alle 5 s ein Punkt, 40 s
    expect(api.spur!.length, 9);
    expect(api.spur!.last['t']! - api.spur!.first['t']!, closeTo(40, 0.01));
    await w.tap(find.text('Du fährst mit 33'));
    await w.pumpAndSettle();
    expect(find.textContaining('An Aachen Hauptbahnhof (tief) um'), findsOneWidget);
    expect(find.textContaining('Ankunft am Ziel'), findsOneWidget);
    expect(find.textContaining('RE4: Start'), findsOneWidget);
    await w.tap(find.text('Mitte'));
    await w.pumpAndSettle();
    expect(find.textContaining('An Mitte um'), findsOneWidget);
    expect(w.takeException(), isNull);
  });

  testWidgets('Ich sitze drin: Kandidaten antippen, Ziel wählen', (w) async {
    final api = FakeApi()..antwort = [fahrt('T1', '33'), fahrt('T2', 'RE4')];
    await zeigen(w, api);
    expect(api.spur, isNull); // ohne Route kein GPS
    await w.tap(find.text('Ich sitze drin'));
    await w.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
    await w.pumpAndSettle();
    expect(api.manuell, isTrue);
    expect(api.spur!.length, 4);
    await w.tap(find.textContaining('RE4 →'));
    await w.pumpAndSettle();
    expect(find.text('Wo steigst du aus?'), findsOneWidget);
    await w.tap(find.text('Aachen Hauptbahnhof (tief)'));
    await w.pumpAndSettle();
    expect(find.textContaining('An Aachen Hauptbahnhof (tief) um'), findsOneWidget);
    expect(w.takeException(), isNull);
  });
}
