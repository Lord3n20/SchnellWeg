import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/api.dart';

/// Verbindung mit Fußweg und den Fahrten [fahrten] als (Linie, Halt, Abfahrt hh:mm).
Verbindung _v(List<(String, String, String)> fahrten, {String an = '09:00'}) => Verbindung.json({
      'trips': fahrten.length,
      'dep': '2026-11-30T08:00:00+01:00',
      'arr': '2026-11-30T$an:00+01:00',
      'legs': [
        {'mode': 'walk', 'from': null, 'to': null, 'dep': '2026-11-30T08:00:00+01:00', 'arr': '2026-11-30T08:05:00+01:00'},
        for (final (linie, halt, ab) in fahrten)
          {
            'mode': 'ride',
            'line': linie,
            'from': {'id': halt, 'name': halt},
            'to': {'id': 'z', 'name': 'z'},
            'dep': '2026-11-30T$ab:00+01:00',
            'arr': '2026-11-30T$an:00+01:00',
          },
      ],
    });

void main() {
  test('gleiche Verbindung wird wiedergefunden, auch an anderer Stelle', () {
    final alt = _v([('33', 'a', '08:10')]);
    final neu = [_v([('5', 'b', '08:12')], an: '08:40'), _v([('33', 'a', '08:10')])];
    expect(wiederfinden(neu, alt), 1);
  });

  test('anderer Umstieg nach derselben ersten Fahrt zählt als dieselbe', () {
    final alt = _v([('33', 'a', '08:10'), ('5', 'c', '08:30')]);
    final neu = [_v([('7', 'b', '08:11')]), _v([('33', 'a', '08:10'), ('45', 'd', '08:32')])];
    expect(wiederfinden(neu, alt), 1);
  });

  test('abgefahrene Verbindung ist weg', () {
    final alt = _v([('33', 'a', '08:10')]);
    expect(wiederfinden([_v([('33', 'a', '08:20')])], alt), -1);
  });

  test('Weg ohne Fahrt wird an der Art erkannt', () {
    final alt = _v([]);
    expect(wiederfinden([_v([('33', 'a', '08:10')]), _v([], an: '08:50')], alt), 1);
  });
}
