// Mitfahren (D-64): In welcher Fahrt sitzt man? Die gewählte Route bleibt gespeichert; läuft gerade ein Abschnitt,
// geht eine kurze GPS-Spur an den Server. Ohne Route sucht „Ich sitze drin“. GPS nur für diese Spur.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'api.dart';
import 'standort.dart';

const _spurAuto = Duration(seconds: 40); // Server will ≥30 s Bewegung sehen
const _spurKnopf = Duration(seconds: 15);
const _ohneFix = Duration(seconds: 30); // so lange zusätzlich auf den ersten GPS-Wert warten
const _abstandMs = 5000.0;

String _uhr(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

String _ohnePraefix(String id) => id.substring(id.indexOf(':') + 1);

/// Fahrt-Abschnitt der gewählten Route.
class Stueck {
  final String tripId, linie, vonId, von, nachId, nach;
  final DateTime ab, an;
  Stueck(this.tripId, this.linie, this.vonId, this.von, this.nachId, this.nach, this.ab, this.an);

  Stueck.json(Map<String, dynamic> j)
      : tripId = j['trip_id'] as String,
        linie = j['linie'] as String,
        vonId = j['von_id'] as String,
        von = j['von'] as String,
        nachId = j['nach_id'] as String,
        nach = j['nach'] as String,
        ab = DateTime.parse(j['ab'] as String).toLocal(),
        an = DateTime.parse(j['an'] as String).toLocal();

  Map<String, String> toJson() => {
        'trip_id': tripId,
        'linie': linie,
        'von_id': vonId,
        'von': von,
        'nach_id': nachId,
        'nach': nach,
        'ab': ab.toUtc().toIso8601String(),
        'an': an.toUtc().toIso8601String(),
      };

  /// Von 5 Minuten vor der Abfahrt bis 1 Stunde nach der Ankunft (Verspätung).
  bool laeuft(DateTime jetzt) =>
      !jetzt.isBefore(ab.subtract(const Duration(minutes: 5))) && !jetzt.isAfter(an.add(const Duration(hours: 1)));
}

/// Die gewählte Route auf dem Gerät.
class Mitfahr {
  static Future<File> _datei() async => File('${(await getApplicationSupportDirectory()).path}/mitfahrt.json');

  static Future<void> merken(Verbindung v) async {
    final s = [
      for (final a in v.abschnitte)
        if (a.fahrt && a.tripId.isNotEmpty && a.von != null && a.nach != null)
          Stueck(a.tripId, a.linie, a.von!.id, a.von!.name, a.nach!.id, a.nach!.name, a.ab, a.an)
    ];
    if (s.isEmpty) return; // Fuß- oder Autoweg: die letzte Fahrt bleibt
    try {
      await (await _datei()).writeAsString(jsonEncode(s));
    } catch (_) {} // ohne Speicher eben keine Erkennung nach Neustart
  }

  static Future<List<Stueck>> route() async {
    try {
      final j = jsonDecode(await (await _datei()).readAsString()) as List;
      return [for (final s in j.cast<Map<String, dynamic>>()) Stueck.json(s)];
    } catch (_) {
      return const [];
    }
  }
}

/// Banner „Du fährst mit …“ und Knopf „Ich sitze drin“ für die Startseite.
class MitfahrLeiste extends StatefulWidget {
  final Api api;
  final Stream<Fix> Function()? gps; // für Tests
  const MitfahrLeiste({super.key, required this.api, this.gps});

  @override
  State<MitfahrLeiste> createState() => _LeisteState();
}

class _LeisteState extends State<MitfahrLeiste> with WidgetsBindingObserver {
  List<Stueck> _route = const [];
  MitFahrt? _fahrt; // erkannt aus der gewählten Route
  bool _sucht = false;
  int _nr = 0; // neue Suche oder Pause: ältere Antwort verwerfen
  StreamSubscription<Fix>? _abo;
  Completer<void>? _fertig;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pruefen();
  }

  @override
  void didUpdateWidget(MitfahrLeiste alt) {
    super.didUpdateWidget(alt);
    if (alt.api != widget.api) _pruefen();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) {
      if (!_sucht) _pruefen();
    } else if (s == AppLifecycleState.paused || s == AppLifecycleState.hidden) {
      _nr++;
      _spurEnde();
      if (_sucht) setState(() => _sucht = false);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _nr++;
    _spurEnde();
    super.dispose();
  }

  void _spurEnde() {
    _abo?.cancel();
    _abo = null;
    if (_fertig?.isCompleted == false) _fertig!.complete();
  }

  /// Sammelt etwa alle 5 s einen Punkt, [dauer] ab dem ersten. Leer: kein GPS.
  Future<List<Map<String, double>>> _spur(Duration dauer) async {
    _spurEnde();
    final out = <Map<String, double>>[];
    final fertig = _fertig = Completer<void>();
    double? erst, zuletzt;
    var start = 0.0;
    var schluss = Timer(dauer + _ohneFix, _spurEnde);
    final gps = widget.gps?.call() ?? Standort.laufend(bildschirmAn: false);
    _abo = gps.listen((f) {
      if (erst == null) {
        erst = f.zeit;
        start = DateTime.now().millisecondsSinceEpoch / 1000;
        schluss.cancel();
        schluss = Timer(dauer + const Duration(seconds: 5), _spurEnde);
      }
      if (zuletzt != null && f.zeit - zuletzt! < _abstandMs) return;
      zuletzt = f.zeit;
      out.add({'lat': f.lat, 'lon': f.lon, 't': start + (f.zeit - erst!) / 1000, 'genau': f.genau});
      if (f.zeit - erst! >= dauer.inMilliseconds) _spurEnde();
    }, onError: (_) => _spurEnde());
    await fertig.future;
    schluss.cancel();
    return out;
  }

  Future<void> _pruefen() async {
    final nr = ++_nr;
    final route = await Mitfahr.route();
    if (!mounted || nr != _nr) return;
    final jetzt = DateTime.now();
    if (!route.any((s) => s.laeuft(jetzt))) {
      setState(() => _fahrt = null);
      return;
    }
    _route = route;
    final spur = await _spur(_spurAuto);
    if (!mounted || nr != _nr || spur.isEmpty) return;
    try {
      final f = await widget.api.mitfahrt(spur: spur, trips: [for (final s in route) s.tripId]);
      if (mounted && nr == _nr) setState(() => _fahrt = f.firstOrNull);
    } on ApiFehler {
      // still: der Knopf bleibt
    }
  }

  void _melden(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _sitzeDrin() async {
    final nr = ++_nr;
    setState(() => _sucht = true);
    // die einmalige Abfrage holt bei Bedarf die Berechtigung; die laufende tut das nicht
    if (widget.gps == null) await Standort.holen();
    if (!mounted || nr != _nr) return;
    final spur = await _spur(_spurKnopf);
    if (!mounted || nr != _nr) return;
    var f = const <MitFahrt>[];
    String? fehler = spur.isEmpty ? 'Kein Standort – ist GPS an und erlaubt?' : null;
    if (fehler == null) {
      try {
        f = await widget.api.mitfahrt(spur: spur, manuell: true);
        if (f.isEmpty) fehler = 'Keine passende Fahrt gefunden';
      } on ApiFehler catch (e) {
        fehler = e.art == 'netz' ? 'Keine Verbindung zum Server' : 'Suche fehlgeschlagen (${e.art})';
      }
    }
    _route = await Mitfahr.route();
    if (!mounted || nr != _nr) return;
    setState(() => _sucht = false);
    if (fehler != null) return _melden(fehler);
    final wahl = f.length == 1 ? f.first : await _waehlen(f);
    if (wahl != null && mounted) _oeffnen(wahl);
  }

  Future<MitFahrt?> _waehlen(List<MitFahrt> f) => showModalBottomSheet<MitFahrt>(
        context: context,
        builder: (c) => SafeArea(
          child: ListView(shrinkWrap: true, children: [
            const ListTile(title: Text('Worin sitzt du?')),
            for (final x in f)
              ListTile(
                leading: const Icon(Icons.directions_transit),
                title: Text('${x.linie} → ${x.ziel}'),
                subtitle: Text('Nächster Halt: ${x.halte[x.naechster].name}${x.versp > 0 ? ' · +${x.versp} min' : ''}'),
                onTap: () => Navigator.pop(c, x),
              ),
          ]),
        ),
      );

  void _oeffnen(MitFahrt f) => Navigator.of(context)
      .push(MaterialPageRoute(builder: (_) => MitfahrSeite(api: widget.api, fahrt: f, route: _route)));

  @override
  Widget build(BuildContext context) {
    final f = _fahrt;
    final farbe = Theme.of(context).colorScheme;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (f != null)
        Card(
          color: farbe.primaryContainer,
          child: ListTile(
            leading: const Icon(Icons.directions_transit),
            title: Text('Du fährst mit ${f.linie}'),
            subtitle: Text('Richtung ${f.ziel}${f.versp > 0 ? ' · +${f.versp} min' : ''}'),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _oeffnen(f),
          ),
        ),
      Align(
        alignment: Alignment.centerLeft,
        child: ActionChip(
          avatar: _sucht
              ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.directions_bus, size: 18),
          label: Text(_sucht ? 'Suche deine Fahrt …' : 'Ich sitze drin'),
          onPressed: _sucht ? null : _sitzeDrin,
        ),
      ),
    ]);
  }
}

/// Mitfahr-Ansicht: nächste Halte, Ausstieg antippen → Ankunft; bei gespeicherter Route die Umstiege danach.
class MitfahrSeite extends StatefulWidget {
  final Api api;
  final MitFahrt fahrt;
  final List<Stueck> route;
  const MitfahrSeite({super.key, required this.api, required this.fahrt, this.route = const []});

  @override
  State<MitfahrSeite> createState() => _SeiteState();
}

class _SeiteState extends State<MitfahrSeite> {
  late MitFahrt _f = widget.fahrt;
  final _weitere = <String, MitFahrt>{}; // Echtzeit der späteren Abschnitte
  late final List<Stueck> _danach;
  String? _zielId;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    final i = widget.route.indexWhere((s) => _ohnePraefix(s.tripId) == _ohnePraefix(_f.tripId));
    _danach = i < 0 ? const [] : widget.route.sublist(i + 1);
    if (i >= 0) _zielId = widget.route[i].nachId;
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => _auffrischen());
    WidgetsBinding.instance.addPostFrameCallback((_) => _auffrischen()); // ModalRoute geht erst nach initState
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _auffrischen() async {
    final zustand = WidgetsBinding.instance.lifecycleState;
    if (!mounted || zustand != null && zustand != AppLifecycleState.resumed) return;
    if (ModalRoute.of(context)?.isCurrent == false) return;
    try {
      final f = (await widget.api.mitfahrt(tripId: _f.tripId)).firstOrNull;
      for (final s in _danach) {
        final w = (await widget.api.mitfahrt(tripId: s.tripId)).firstOrNull;
        if (w != null) _weitere[s.tripId] = w;
      }
      if (mounted) setState(() => _f = f ?? _f);
    } on ApiFehler {
      // alter Stand bleibt stehen
    }
  }

  Widget _zeiten(DateTime plan, DateTime? rt) {
    final farbe = Theme.of(context).colorScheme;
    final spaet = rt != null && rt.difference(plan).inMinutes > 0;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
      Text(_uhr(plan)),
      if (rt != null) Text(_uhr(rt), style: TextStyle(color: spaet ? farbe.error : farbe.primary)),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final farbe = Theme.of(context).colorScheme;
    final ziel = _f.halte.where((h) => h.id == _zielId).firstOrNull;
    DateTime? gesamt;
    final danach = <Widget>[];
    for (final s in _danach) {
      final halte = _weitere[s.tripId]?.halte ?? const <MitHalt>[];
      final ein = halte.where((h) => h.id == s.vonId).firstOrNull;
      final aus = halte.where((h) => h.id == s.nachId).firstOrNull;
      gesamt = aus?.ankunft ?? s.an;
      danach.add(ListTile(
        leading: const Icon(Icons.transfer_within_a_station),
        title: Text('${s.linie}: ${s.von} → ${s.nach}'),
        subtitle: Text('ab ${_uhr(ein?.abRt ?? s.ab)} · an ${_uhr(gesamt)}'),
      ));
    }
    return Scaffold(
      appBar: AppBar(title: Text('${_f.linie} → ${_f.ziel}')),
      body: ListView(children: [
        if (_f.faelltAus) ListTile(title: Text('Fahrt fällt aus', style: TextStyle(color: farbe.error))),
        ListTile(
          title: ziel == null
              ? const Text('Wo steigst du aus?')
              : Text('An ${ziel.name} um ${_uhr(ziel.ankunft)}', style: text.titleLarge),
          subtitle: Text([
            if (gesamt != null) 'Ankunft am Ziel ${_uhr(gesamt)}',
            _f.rt ? (_f.versp > 0 ? '+${_f.versp} min' : 'pünktlich') : 'ohne Echtzeit',
          ].join(' · ')),
        ),
        const Divider(),
        for (final h in _f.halte.skip(_f.naechster))
          ListTile(
            selected: h.id == _zielId,
            leading: Icon(h.id == _zielId ? Icons.flag : Icons.circle_outlined),
            title: Text(h.name, style: h.entfaellt ? const TextStyle(decoration: TextDecoration.lineThrough) : null),
            subtitle: h.entfaellt ? const Text('entfällt') : null,
            trailing: _zeiten(h.an, h.anRt),
            onTap: h.entfaellt ? null : () => setState(() => _zielId = h.id),
          ),
        if (danach.isNotEmpty) ...[const Divider(), ...danach],
      ]),
    );
  }
}
