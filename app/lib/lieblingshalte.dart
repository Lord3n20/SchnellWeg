// Lieblingshaltestellen (D-68): das Feld unter der Karte lässt sich seitlich wischen. Erste Seite „in der Nähe“, je
// Lieblingshaltestelle eine Seite mit ihren nächsten Abfahrten (egal wo man ist), hinten „hinzufügen“. Gespeichert in
// lieblingshalte.json samt der zuletzt genutzten Seite; nur auf dem Gerät.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'abfahrten.dart';
import 'api.dart';
import 'halte_db.dart';
import 'namen.dart';

class LieblingsHalt {
  final String name;
  final double lat, lon;

  // Nur im Speicher: letzter Stand der Abfahrten.
  List<Abfahrt>? abfahrten;
  String? fehler;
  bool rt = true;

  LieblingsHalt(this.name, this.lat, this.lon);

  Ort get ort => Ort('halt', name, 'Haltestelle', lat, lon);

  /// Dieselbe Haltestelle: gleicher Name und nah beieinander (die Mitte schwankt mit den gefundenen Bahnsteigen).
  bool passt(Ort o) => haltSchluessel(o.name) == haltSchluessel(name) && entfernung(lat, lon, o.lat, o.lon) < 500;
}

class LieblingsHalte extends ChangeNotifier {
  LieblingsHalte._();
  static final instanz = LieblingsHalte._();

  final List<LieblingsHalt> halte = [];

  /// Zuletzt genutzte Seite: 0 = in der Nähe, i = halte[i − 1].
  int seite = 0;
  bool geladen = false;
  Future<void>? _laedt;
  Future<void> _schreibt = Future.value();

  @visibleForTesting
  void resetFuerTest() {
    halte.clear();
    seite = 0;
    geladen = false;
    _laedt = null;
    _schreibt = Future.value(); // Ketten aus einem früheren Test (FakeAsync) werden nie fertig
  }

  static Future<File> _datei() async =>
      File('${(await getApplicationSupportDirectory()).path}/lieblingshalte.json');

  Future<void> laden() => _laedt ??= _laden();

  Future<void> _laden() async {
    try {
      final f = await _datei();
      if (await f.exists()) {
        final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        for (final h in j['halte'] as List) {
          halte.add(LieblingsHalt(h['name'] as String, (h['lat'] as num).toDouble(), (h['lon'] as num).toDouble()));
        }
        seite = ((j['seite'] as num?)?.toInt() ?? 0).clamp(0, halte.length);
      }
    } catch (e) {
      debugPrint('Lieblingshaltestellen nicht lesbar: ${e.runtimeType}'); // ohne Inhalte: sind persönliche Orte
    }
    geladen = true;
    notifyListeners();
  }

  /// Nacheinander und über eine Zwischendatei, damit schnelles Wischen nichts Halbes hinterlässt.
  Future<void> _speichern() => _schreibt = _schreibt.then((_) async {
        try {
          final f = await _datei();
          final neu = File('${f.path}.neu');
          await neu.writeAsString(jsonEncode({
            'halte': [for (final h in halte) {'name': h.name, 'lat': h.lat, 'lon': h.lon}],
            'seite': seite,
          }));
          await neu.rename(f.path);
        } catch (e) {
          debugPrint('Lieblingshaltestellen nicht gespeichert: ${e.runtimeType}');
        }
      });

  /// Die Haltestelle der zuletzt genutzten Seite, null = „in der Nähe“.
  LieblingsHalt? get aktiv => seite > 0 && seite <= halte.length ? halte[seite - 1] : null;

  bool enthaelt(Ort o) => halte.any((h) => h.passt(o));

  Future<void> merkeSeite(int i) async {
    final neu = i.clamp(0, halte.length);
    if (neu == seite) return;
    seite = neu;
    notifyListeners();
    await _speichern();
  }

  /// Hängt [o] an (falls neu) und macht seine Seite zur zuletzt genutzten.
  Future<void> hinzufuegen(Ort o) async {
    await laden();
    var i = halte.indexWhere((h) => h.passt(o));
    if (i < 0) {
      halte.add(LieblingsHalt(o.name, o.lat, o.lon));
      i = halte.length - 1;
    }
    seite = i + 1;
    notifyListeners();
    await _speichern();
  }

  /// Entfernt [o]; die Ansicht bleibt auf derselben Haltestelle bzw. rückt eine zurück.
  Future<void> entfernen(Ort o) async {
    final i = halte.indexWhere((h) => h.passt(o));
    if (i < 0) return;
    halte.removeAt(i);
    if (seite > i) seite--;
    seite = seite.clamp(0, halte.length);
    notifyListeners();
    await _speichern();
  }
}

/// Stecknadel: Lieblingshaltestelle festlegen bzw. entfernen.
class LieblingsNadel extends StatelessWidget {
  final Ort halt;
  const LieblingsNadel(this.halt, {super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: LieblingsHalte.instanz,
        builder: (context, _) {
          final l = LieblingsHalte.instanz, drin = l.enthaelt(halt);
          return IconButton(
            visualDensity: VisualDensity.compact,
            icon: Icon(drin ? Icons.push_pin : Icons.push_pin_outlined,
                color: drin ? Theme.of(context).colorScheme.primary : null),
            tooltip: drin ? 'Lieblingshaltestelle entfernen' : 'Als Lieblingshaltestelle merken',
            onPressed: () => drin ? l.entfernen(halt) : l.hinzufuegen(halt),
          );
        },
      );
}

/// Das seitlich wischbare Feld unter der Karte, mit Kopfzeile.
class HaltFelder extends StatefulWidget {
  /// Seite „in der Nähe“.
  final Widget naehe;
  final bool naeheNurFahrplan;

  /// Eine andere Seite ist zu sehen (ihre Abfahrten holen).
  final VoidCallback onSeite;
  final Future<void> Function() onRefresh;
  final void Function(Ort) onHierhin;
  final VoidCallback onHinzufuegen;
  const HaltFelder(
      {super.key,
      required this.naehe,
      this.naeheNurFahrplan = false,
      required this.onSeite,
      required this.onRefresh,
      required this.onHierhin,
      required this.onHinzufuegen});

  @override
  State<HaltFelder> createState() => _HaltFelderState();
}

class _HaltFelderState extends State<HaltFelder> {
  final _l = LieblingsHalte.instanz;
  PageController? _seiten; // erst nach dem Laden, damit er gleich auf der gemerkten Seite steht
  bool _hinten = false; // die Seite „hinzufügen“ ist zu sehen; sie wird nicht gemerkt

  @override
  void initState() {
    super.initState();
    _l.addListener(_geaendert);
    _l.laden().then((_) => _geaendert());
  }

  @override
  void dispose() {
    _l.removeListener(_geaendert);
    _seiten?.dispose();
    super.dispose();
  }

  void _geaendert() {
    if (!mounted) return;
    setState(() {});
    // Hinzugefügt oder entfernt: zur gemerkten Seite (nach dem Aufbau, dann gibt es sie)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final c = _seiten;
      if (!mounted || c == null || !c.hasClients || c.position.isScrollingNotifier.value) return;
      if (c.page?.round() != _l.seite) {
        _hinten = false;
        c.jumpToPage(_l.seite);
      }
    });
  }

  void _gewechselt(int i) {
    setState(() => _hinten = i > _l.halte.length);
    if (_hinten) return;
    _l.merkeSeite(i);
    widget.onSeite();
  }

  @override
  Widget build(BuildContext context) {
    final farbe = Theme.of(context).colorScheme;
    if (!_l.geladen) return widget.naehe;
    _seiten ??= PageController(initialPage: _l.seite);
    final h = _hinten ? null : _l.aktiv;
    final nurFahrplan =
        !_hinten && (h == null ? widget.naeheNurFahrplan : (h.abfahrten?.isNotEmpty ?? false) && !h.rt);
    final punkt = MediaQuery.textScalerOf(context).scale(7);
    final jetztSeite = _hinten ? _l.halte.length + 1 : _l.seite;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 4, 0),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: kMinInteractiveDimension),
          child: Row(children: [
            Expanded(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(_hinten ? 'Lieblingshaltestelle' : h?.name ?? 'Haltestellen in der Nähe',
                    maxLines: h == null ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 4),
                // Seitenanzeige (bei sehr vielen Haltestellen als Zahl); Wrap bricht bei großer Schrift um
                Wrap(spacing: punkt * 2 / 3, runSpacing: 2, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  if (_l.halte.length > 6)
                    Text('${jetztSeite + 1}/${_l.halte.length + 2}', style: Theme.of(context).textTheme.bodySmall)
                  else
                    for (var i = 0; i <= _l.halte.length + 1; i++)
                      Container(
                        width: punkt,
                        height: punkt,
                        decoration: BoxDecoration(
                            shape: BoxShape.circle, color: i == jetztSeite ? farbe.primary : farbe.outlineVariant),
                      ),
                  if (nurFahrplan) Text('nur Fahrplan', style: TextStyle(fontSize: 12, color: farbe.outline)),
                ]),
              ]),
            ),
            if (h != null) ...[
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.directions),
                tooltip: 'Hierhin',
                onPressed: () => widget.onHierhin(h.ort),
              ),
              LieblingsNadel(h.ort),
            ],
            const SizedBox(width: 8),
          ]),
        ),
      ),
      Expanded(
        child: PageView(
          controller: _seiten,
          onPageChanged: _gewechselt,
          children: [
            widget.naehe,
            for (final x in _l.halte)
              HaltAbfahrten(
                  key: ObjectKey(x), abfahrten: x.abfahrten, fehler: x.fehler, onRefresh: widget.onRefresh),
            Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  FilledButton.tonalIcon(
                    onPressed: widget.onHinzufuegen,
                    icon: const Icon(Icons.add),
                    label: const Text('Haltestelle hinzufügen'),
                  ),
                  const SizedBox(height: 8),
                  Text('Ihre nächsten Abfahrten stehen dann immer hier, auch wenn du weit weg bist.',
                      textAlign: TextAlign.center, style: TextStyle(color: farbe.outline)),
                ]),
              ),
            ),
          ],
        ),
      ),
    ]);
  }
}

/// Haltestelle suchen; ohne Eingabe stehen die nächsten da. Gibt die gewählte als [Ort] zurück.
class HaltWaehlen extends StatefulWidget {
  final Future<List<Halt>> Function(String q) suchen;
  final Future<List<Halt>> Function(Halt h) umgebung;
  const HaltWaehlen({super.key, required this.suchen, required this.umgebung});

  @override
  State<HaltWaehlen> createState() => _HaltWaehlenState();
}

class _HaltWaehlenState extends State<HaltWaehlen> {
  List<Halt> _treffer = [];
  int _nr = 0;

  @override
  void initState() {
    super.initState();
    _suchen('');
  }

  Future<void> _suchen(String q) async {
    final nr = ++_nr;
    final rows = await widget.suchen(q);
    if (!mounted || nr != _nr) return;
    // Bahnsteige zu einer Zeile zusammenfassen (gleicher Name, nah beieinander)
    final out = <Halt>[];
    for (final h in rows) {
      final k = haltSchluessel(h.name);
      if (!out.any((x) => haltSchluessel(x.name) == k && entfernung(x.lat, x.lon, h.lat, h.lon) < 500)) out.add(h);
      if (out.length >= 40) break;
    }
    setState(() => _treffer = out);
  }

  Future<void> _gewaehlt(Halt h) async {
    final bahnsteige = bahnsteigeVon(h, await widget.umgebung(h));
    if (mounted) Navigator.of(context).pop(halteOrt(h, bahnsteige));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: TextField(
            autofocus: true,
            decoration: const InputDecoration(hintText: 'Haltestelle …', border: InputBorder.none),
            onChanged: _suchen,
          ),
        ),
        body: ListView(children: [
          for (final h in _treffer)
            ListTile(
              leading: const Icon(Icons.directions_bus_outlined),
              title: Text(haltName(h.name)),
              onTap: () => _gewaehlt(h),
            ),
        ]),
      );
}
