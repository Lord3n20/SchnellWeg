// Kacheln: nach Abbruch, Netzfehler oder kaputter Datei muss dieselbe Kachel beim nächsten Mal wieder laden.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:schnellweg/api.dart';
import 'package:schnellweg/kacheln.dart';
import 'package:schnellweg/zugang.dart';

final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');

class _Zugang extends Zugang {
  _Zugang(Uri basis) : super(basis, const [], '');
  @override
  HttpClient client() => HttpClient();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory tmp;
  late HttpServer server;
  var status = 200;
  Completer<void>? halt;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('kacheln');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (_) async => tmp.path);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      await halt?.future;
      r.response.statusCode = status;
      if (status == 200) r.response.add(_png);
      await r.response.close().catchError((_) {});
    });
    Kacheln.instanz.start(Api(_Zugang(Uri.parse('http://127.0.0.1:${server.port}'))));
  });
  tearDownAll(() async {
    await server.close(force: true);
    await tmp.delete(recursive: true);
  });

  final quelle = ServerKacheln(1);
  Future<bool> laden(int x, {Future<void>? abbruch}) {
    final c = Completer<bool>();
    quelle
        .getImageWithCancelLoadingSupport(TileCoordinates(x, 1, 14), TileLayer(), abbruch ?? Completer<void>().future)
        .resolve(ImageConfiguration.empty)
        .addListener(ImageStreamListener((_, _) => c.complete(true), onError: (_, _) => c.complete(false)));
    return c.future.timeout(const Duration(seconds: 5));
  }

  test('Serverfehler: sichtbare Kachel kommt von selbst nach', () async {
    status = 503;
    final erst = laden(1);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    status = 200;
    expect(await erst, isTrue);
  });

  test('nach 404 lädt die Kachel beim nächsten Mal wieder', () async {
    status = 404;
    expect(await laden(4), isFalse);
    status = 200;
    expect(await laden(4), isTrue);
  });

  test('nach einem Abbruch (weggeschoben) lädt die Kachel wieder', () async {
    halt = Completer();
    final ab = Completer<void>();
    final erst = laden(2, abbruch: ab.future);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    ab.complete();
    expect(await erst, isFalse);
    halt!.complete();
    halt = null;
    expect(await laden(2), isTrue);
  });

  test('kaputte Datei im Plattencache wird neu geholt', () async {
    final f = File('${tmp.path}/kacheln/1-14-3-1.png');
    await f.create(recursive: true);
    await f.writeAsBytes([1, 2, 3]);
    expect(await laden(3), isTrue);
  });
}
