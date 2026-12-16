import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/korporationen.dart';

void main() {
  final liste = Korporationen.lesen(File('assets/korporationen.json').readAsStringSync());

  test('Liste aus dem App-Paket: Deutschland, Österreich, Schweiz (und Löwen)', () {
    expect(liste.length, greaterThan(500));
    for (final k in liste) {
      expect(k.name, isNotEmpty);
      expect(k.lat, inInclusiveRange(45.5, 55.2));
      expect(k.lon, inInclusiveRange(4.0, 17.3));
    }
    final bei = (double lat, double lon) => Korporationen.instanz.naechste(lat, lon, n: 1, bisMeter: 10000);
    Korporationen.instanz.liste = liste;
    for (final (lat, lon) in [(52.52, 13.40), (48.14, 11.58), (50.94, 6.96), (48.21, 16.37)]) {
      expect(bei(lat, lon), isNotEmpty); // Berlin, München, Köln, Wien
    }
  });

  test('nächste vier nach Abstand, Grenze greift', () {
    Korporationen.instanz.liste = liste;
    final nah = Korporationen.instanz.naechste(50.7753, 6.0839); // Aachen Hbf
    expect(nah.length, 4);
    for (var i = 1; i < nah.length; i++) {
      expect(nah[i].$2, greaterThanOrEqualTo(nah[i - 1].$2));
    }
    expect(Korporationen.instanz.naechste(54.6, 4.0), isEmpty); // Nordsee: nichts in 25 km
  });

  test('Suche über Name und Anschrift', () {
    Korporationen.instanz.liste = liste;
    expect(Korporationen.instanz.suchen('nizzaallee').length, greaterThanOrEqualTo(2));
    expect(Korporationen.instanz.suchen(' '), isEmpty);
  });

  test('Farben mit Perkussion und unbekannten Namen', () {
    final (s, p) = farbenLesen('blue-white-orange@white');
    expect(s.length, 3);
    expect(p, isNotNull);
    expect(farbenLesen('black|white-quatsch').$1.length, 1);
    expect(farbenLesen('').$1, isEmpty);
  });

  test('Abstand ungefähr richtig', () {
    // Hbf → Elisenbrunnen ~ 650 m
    expect(meterZwischen(50.7677, 6.0912, 50.7741, 6.0859), inInclusiveRange(700, 900));
  });
}
