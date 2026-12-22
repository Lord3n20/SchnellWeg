// Standort über Androids eigenen LocationManager (MainActivity.kt) statt geolocator & Co.,
// die die Play-Dienste einbinden. Kein Dauer-Tracking: eine Position, wenn die App danach fragt;
// laufend nur, solange eine Route offen ist (D-36), nichts wird gespeichert. Der Messgang nimmt selbst auf (messung.dart).
import 'package:flutter/services.dart';

class Position {
  final double lat, lon, genau; // genau = Radius in Metern
  Position(this.lat, this.lon, this.genau);
}

class Standort {
  static const _kanal = MethodChannel('schnellweg/standort');

  /// Aktuelle Position oder null (keine Berechtigung, Standort aus, Zeitüberschreitung).
  static Future<Position?> holen() async {
    try {
      final m = await _kanal.invokeMapMethod<String, double>('holen');
      if (m == null) return null;
      return Position(m['lat']!, m['lon']!, m['genau']!);
    } on PlatformException {
      return null;
    }
  }

  static const _laufend = EventChannel('schnellweg/standort/laufend');

  /// GPS etwa jede Sekunde, solange abonniert (Messgang, Route auf der Startseite); [bildschirmAn] hält dabei das Display an. Fehler: „erlaubnis“ oder „aus“.
  static Stream<Fix> laufend({bool bildschirmAn = true}) => Stream<Fix>.multi((c) {
        // Alle Hörer teilen sich ein Abo: ein zweites auf demselben Kanal würde dem ersten die Werte nehmen.
        // ponytail: [bildschirmAn] gilt vom ersten Hörer; zählt erst, wenn beide sich widersprechen und überlappen.
        if (_hoerer++ == 0) _strom = _laufend.receiveBroadcastStream(bildschirmAn);
        final abo = _strom!.listen((e) {
          final m = (e as Map).cast<String, double>();
          c.add(Fix(m['lat']!, m['lon']!, m['genau']!, m['zeit']!, m['tempo']!));
        }, onError: c.addError);
        c.onCancel = () {
          _hoerer--;
          return abo.cancel();
        };
      });

  static Stream<dynamic>? _strom;
  static int _hoerer = 0;
}

/// Eine laufende GPS-Position: zeit in ms (Systemuhr ab Start), tempo in m/s aus dem Doppler (< 0 = keins).
class Fix extends Position {
  final double zeit, tempo;
  Fix(super.lat, super.lon, super.genau, this.zeit, this.tempo);
}
