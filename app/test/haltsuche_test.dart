import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/api.dart';
import 'package:schnellweg/namen.dart';
import 'package:schnellweg/ziel.dart';

void main() {
  test('Suchform: Umlaute, Umschrift, Satzzeichen, Hauptbahnhof', () {
    expect(suchForm('Übach'), 'ubach');
    expect(suchForm('uebach'), 'ubach');
    expect(suchForm('Übach-Palenberg, Bf.'), 'ubach palenberg bf');
    expect(suchForm('Köln Hauptbahnhof'), suchForm('koeln hbf'));
    expect(suchForm('Straße'), 'strasse');
    expect(suchForm(' .- '), '');
  });

  test('Treffer: Bahnsteige zusammen, gleiche Namen an fernen Orten getrennt, Reihenfolge bleibt', () {
    final t = haltTreffer([
      Halt('1', 'Rathaus H1', 50.7760, 6.0830),
      Halt('2', 'Markt', 50.7765, 6.0840),
      Halt('3', 'Rathaus H2', 50.7762, 6.0832),
      Halt('4', 'Rathaus', 50.9000, 6.2000),
    ]);
    expect([for (final o in t) o.name], ['Rathaus', 'Markt', 'Rathaus']);
    expect(t.first.lat, closeTo(50.7761, 1e-6));
    expect(t.last.lat, 50.9);
  });
}
