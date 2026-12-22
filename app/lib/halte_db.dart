// Lokale Haltestellen-SQLite: „Halte in der Nähe“ rechnet das Handy selbst, der Standort verlässt es nie.
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import 'api.dart';
import 'namen.dart';

class HalteDb {
  final Database _db;
  HalteDb._(this._db);

  static Future<HalteDb> oeffnen() async {
    final db = await openDatabase(p.join(await getDatabasesPath(), 'halte.db'), version: 2, onCreate: (db, _) async {
      await _anlegen(db);
    }, onUpgrade: (db, _, _) async {
      // Nur ein Abbild der Server-Liste: neu anlegen; ohne ETag lädt der nächste Abgleich alles
      await db.execute('DROP TABLE halt');
      await db.execute('DROP TABLE meta');
      await _anlegen(db);
    });
    return HalteDb._(db);
  }

  static Future<void> _anlegen(Database db) async {
    await db.execute(
        'CREATE TABLE halt (id TEXT PRIMARY KEY, name TEXT NOT NULL, lat REAL NOT NULL, lon REAL NOT NULL, such TEXT NOT NULL)');
    await db.execute('CREATE INDEX halt_lat ON halt(lat)');
    await db.execute('CREATE TABLE meta (k TEXT PRIMARY KEY, v TEXT)');
  }

  Future<String?> etag() async {
    final r = await _db.query('meta', where: 'k = ?', whereArgs: ['etag']);
    return r.isEmpty ? null : r.first['v'] as String?;
  }

  Future<int> anzahl() async => Sqflite.firstIntValue(await _db.rawQuery('SELECT count(*) FROM halt')) ?? 0;

  /// Ersetzt alle Halte in einer Transaktion.
  Future<void> ersetzen(String? etag, List<Halt> halte) => _db.transaction((tx) async {
        await tx.delete('halt');
        // In Stücken: ein Batch mit allen ~110 000 Zeilen wäre eine riesige Kanal-Nachricht, die der UI-Thread am
        // Stück kodiert; dazwischen kommt die Oberfläche zum Zeichnen.
        for (var i = 0; i < halte.length; i += 2000) {
          final b = tx.batch();
          for (final h in halte.skip(i).take(2000)) {
            b.insert('halt',
                {'id': h.id, 'name': h.name, 'lat': h.lat, 'lon': h.lon, 'such': suchForm(haltSchluessel(h.name))});
          }
          await b.commit(noResult: true);
        }
        await tx.insert('meta', {'k': 'etag', 'v': etag}, conflictAlgorithm: ConflictAlgorithm.replace);
      });

  /// Halte, deren Name alle Wörter von [q] enthält (siehe [suchForm]), höchstens [n]: erst der genaue Name, dann
  /// Namen, die so anfangen, dann die übrigen; darin jeweils die nächsten zu [lat]/[lon].
  Future<List<Halt>> suchen(String q, {int n = 400, double? lat, double? lon}) async {
    final form = suchForm(q);
    if (form.isEmpty) return [];
    final bedingungen = <String>[], werte = <Object>[];
    for (final w in form.split(' ')) {
      // „hauptb…“ beim Tippen: die Namen stehen als „hbf“ in der Tabelle
      final bahnhof = w.length >= 6 && 'hauptbahnhof'.startsWith(w);
      bedingungen.add(bahnhof ? '(such LIKE ? OR such LIKE ?)' : 'such LIKE ?');
      werte.addAll(['%$w%', if (bahnhof) '%hbf%']);
    }
    var naehe = '';
    if (lat != null && lon != null) {
      final k = cos(lat * pi / 180);
      naehe = ', (lat - ?) * (lat - ?) + (lon - ?) * (lon - ?) * ${k * k}';
      werte.addAll([form, '$form%', lat, lat, lon, lon]);
    } else {
      werte.addAll([form, '$form%']);
    }
    final rows = await _db.query('halt',
        where: bedingungen.join(' AND '),
        whereArgs: werte,
        orderBy: 'CASE WHEN such = ? THEN 0 WHEN such LIKE ? THEN 1 ELSE 2 END$naehe, name',
        limit: n);
    return [for (final r in rows) Halt(r['id'] as String, r['name'] as String, r['lat'] as double, r['lon'] as double)];
  }

  /// Koordinaten zu Halt-IDs (für die Karte).
  Future<Map<String, Halt>> holen(Iterable<String> ids) async {
    final l = ids.toSet().toList();
    if (l.isEmpty) return {};
    final rows = await _db.query('halt', where: 'id IN (${List.filled(l.length, '?').join(',')})', whereArgs: l);
    return {for (final r in rows) r['id'] as String: Halt(r['id'] as String, r['name'] as String, r['lat'] as double, r['lon'] as double)};
  }

  /// Halte im Umkreis [radius] Meter, nach Entfernung sortiert.
  Future<List<(Halt, double)>> naechste(double lat, double lon, {double radius = 800}) async {
    final dLat = radius / 111320, dLon = radius / (111320 * cos(lat * pi / 180));
    final rows = await _db.query('halt',
        where: 'lat BETWEEN ? AND ? AND lon BETWEEN ? AND ?', whereArgs: [lat - dLat, lat + dLat, lon - dLon, lon + dLon]);
    final out = <(Halt, double)>[];
    for (final r in rows) {
      final h = Halt(r['id'] as String, r['name'] as String, r['lat'] as double, r['lon'] as double);
      final d = entfernung(lat, lon, h.lat, h.lon);
      if (d <= radius) out.add((h, d));
    }
    out.sort((a, b) => a.$2.compareTo(b.$2));
    return out;
  }
}

/// Luftlinie in Metern (Haversine).
double entfernung(double lat1, double lon1, double lat2, double lon2) {
  const r = 6371000.0;
  final dLat = (lat2 - lat1) * pi / 180, dLon = (lon2 - lon1) * pi / 180;
  final a = sin(dLat / 2) * sin(dLat / 2) + cos(lat1 * pi / 180) * cos(lat2 * pi / 180) * sin(dLon / 2) * sin(dLon / 2);
  return 2 * r * asin(sqrt(a));
}
