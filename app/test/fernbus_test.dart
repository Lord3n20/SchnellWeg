// D-63: Fernbusse/FlixBus (eigenes Ticket) sind ein Profil-Schalter, standardmäßig aus.
import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/api.dart';
import 'package:schnellweg/tempo.dart';

void main() {
  test('Profil: fernbus standardmäßig aus, bleibt beim Speichern und Kopieren', () {
    final p = TempoProfil('p1', 'eigen', 5.0);
    expect(p.fernbus, isFalse);
    expect(p.toJson().containsKey('fernbus'), isFalse);
    p.fernbus = true;
    expect(p.toJson()['fernbus'], isTrue);
    expect(p.kopie().fernbus, isTrue);
    expect(TempoProfil.json('p2', {'art': 'fuss', 'kmh': 5.0}).fernbus, isFalse);
  });

  test('Abfahrt und Abschnitt lesen eigen', () {
    final a = Abfahrt.json({'line': '001', 'trip_id': 't', 'dep': '2026-12-17T08:00:00+01:00', 'eigen': true});
    expect((a.eigen, a.fern), (true, false));
    final l = Abschnitt.json({'mode': 'ride', 'dep': '2026-12-17T08:00:00+01:00', 'arr': '2026-12-17T08:10:00+01:00', 'line': '001', 'eigen': true});
    expect(l.eigen, isTrue);
    expect(Abfahrt.json({'line': '1', 'trip_id': 't', 'dep': '2026-12-17T08:00:00+01:00'}).eigen, isFalse);
  });
}
