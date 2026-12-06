import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/api.dart';
import 'package:schnellweg/favoriten.dart';

Ort ort(String n, double lat) => Ort('ort', n, '', lat, 6);

String folge(List<Object> l) => [for (final e in l) e is FavOrdner ? '[${e.name}]' : (e as Ort).name].join(' ');

/// Server im Speicher mit Versionsprüfung wie routing-core (D-57).
class FakeApi extends Fake implements Api {
  int version = 0;
  List eintraege = [];
  int schreibe = 0;

  @override
  Future<(int, List)> favoritenLesen() async => (version, List.of(eintraege));

  @override
  Future<int> favoritenSchreiben(int basis, List neu) async {
    schreibe++;
    if (basis != version) throw ApiFehler('konflikt', {'version': version, 'eintraege': eintraege});
    eintraege = List.of(neu);
    return ++version;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dir = Directory.systemTemp.createTempSync('favsync');
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (_) async => dir.path);
  final fav = Favoriten.instanz;

  group('zusammenfuehren', () {
    final basis = <Object>[ort('a', 1), ort('b', 2), const FavOrdner('Uni'), ort('c', 3)];

    test('lokal neu, gelöscht und umbenannt auf neuen Serverstand', () {
      final lokal = <Object>[ort('a', 1), ort('B2', 2), const FavOrdner('Uni'), ort('d', 4)]; // c weg, d neu, b umbenannt
      final server = <Object>[ort('b', 2), ort('a', 1), ort('x', 9), const FavOrdner('Uni'), ort('c', 3)]; // x neu
      expect(folge(zusammenfuehren(basis, lokal, server)), 'B2 a x d [Uni]');
    });

    test('lokal gelöschter Ordner: Inhalt rückt nach oben, lokal neuer Ordner hinten', () {
      final lokal = <Object>[ort('a', 1), ort('b', 2), ort('c', 3), const FavOrdner('Sport')];
      final server = List<Object>.of(basis);
      expect(folge(zusammenfuehren(basis, lokal, server)), 'a b c [Sport]');
    });

    test('ohne lokale Änderung gilt der Server', () {
      final server = <Object>[ort('c', 3), const FavOrdner('Uni'), ort('a', 1)];
      expect(folge(zusammenfuehren(basis, basis, server)), 'c [Uni] a');
    });
  });

  group('abgleichen', () {
    late FakeApi api;
    setUp(() async {
      await fav.laden();
      api = FakeApi();
      fav.api = api;
    });

    test('erste Verbindung lädt Vorhandenes hoch', () async {
      fav.eintraege = [ort('a', 1)];
      fav.syncFuerTest(offen: true);
      await fav.abgleichen();
      expect(api.version, 1);
      expect(folge(Favoriten.ausJson(api.eintraege)), 'a');
    });

    test('ohne eigene Änderung übernimmt die App den Serverstand', () async {
      fav.eintraege = [ort('a', 1)];
      fav.syncFuerTest(version: 1, basis: [ort('a', 1)]);
      api
        ..version = 2
        ..eintraege = Favoriten.alsJson([ort('a', 1), ort('w', 7)]);
      await fav.abgleichen();
      expect(folge(fav.eintraege), 'a w');
      expect(api.schreibe, 0);
    });

    test('Konflikt: beide Seiten geändert → zusammengeführt und geschrieben', () async {
      fav.eintraege = [ort('a', 1), ort('n', 5)]; // lokal n dazu
      fav.syncFuerTest(version: 1, basis: [ort('a', 1)], offen: true);
      api
        ..version = 2
        ..eintraege = Favoriten.alsJson([ort('a', 1), ort('w', 7)]); // Web: w dazu
      await fav.abgleichen();
      expect(folge(fav.eintraege), 'a w n');
      expect(folge(Favoriten.ausJson(api.eintraege)), 'a w n');
      expect(api.version, 3);
    });

    test('Server kennt das Gerät nicht: still, keine weiteren Versuche', () async {
      final api2 = _Unbekannt();
      fav.api = api2;
      fav.eintraege = [ort('a', 1)];
      fav.syncFuerTest(offen: true);
      await fav.abgleichen();
      await fav.abgleichen();
      expect(api2.fragen, 1);
    });
  });
}

class _Unbekannt extends Fake implements Api {
  int fragen = 0;
  @override
  Future<(int, List)> favoritenLesen() async {
    fragen++;
    throw ApiFehler('nutzer_unbekannt');
  }
}
