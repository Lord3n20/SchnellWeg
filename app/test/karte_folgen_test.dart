import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:schnellweg/karte.dart';

void main() {
  Strecke s(double x, {String linie = '55'}) => Strecke([LatLng(50.7, 6.0), LatLng(50.8, x)], false, linie);

  test('gleiche Route als neue Liste zählt als gleich (Karte bleibt, wo sie ist)', () {
    expect(gleicheStrecken([s(6.1), s(6.2)], [s(6.1), s(6.2)]), isTrue);
    expect(gleicheStrecken(const [], const []), isTrue);
  });

  test('andere Route zählt als neu (Karte passt sich ein)', () {
    expect(gleicheStrecken([s(6.1)], [s(6.3)]), isFalse);
    expect(gleicheStrecken([s(6.1)], [s(6.1, linie: '51')]), isFalse);
    expect(gleicheStrecken([s(6.1)], [s(6.1), s(6.2)]), isFalse);
  });
}
