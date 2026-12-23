// Startseite nach docs/app-ui.md: Von/Nach, Karte, Haltestellen in der Nähe mit nächster Abfahrt.
// Abfahrten werden nur abgefragt, solange die Seite sichtbar ist (alle 30 s, kein Hintergrund-Polling; auch nicht,
// solange eine Unterseite sie verdeckt).
// Mit Ziel und „jetzt“ rechnet sie alle 10 s still neu, ob es einen schnelleren Weg gibt, auch unter Unterseiten (D-54).
// Ziel per Suche oder durch Antippen der Karte; eine angetippte Haltestelle (Karte oder Liste) öffnet ihre Abfahrten. Mit gewähltem Ziel zeigt die Seite statt der Haltestellen kurze Zusammenfassungen der Verbindungen.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:latlong2/latlong.dart';

import 'abfahrten.dart';
import 'abweichung.dart';
import 'aktiv.dart';
import 'aktualisieren.dart';
import 'api.dart';
import 'bummel.dart';
import 'details.dart';
import 'einstellungen.dart';
import 'einstellungen_seite.dart';
import 'fahren.dart';
import 'favoriten.dart';
import 'haeufig.dart';
import 'halte_db.dart';
import 'karte.dart';
import 'kacheln.dart';
import 'regionen.dart';
import 'korporationen.dart';
import 'lernen.dart';
import 'lieblingshalte.dart';
import 'losgehen.dart';
import 'messung.dart';
import 'mitfahr.dart';
import 'namen.dart';
import 'plattform.dart';
import 'reise.dart';
import 'schnellzugriff.dart';
import 'sperrbildschirm.dart';
import 'standort.dart';
import 'tempo.dart';
import 'verkehr.dart';
import 'zugang.dart';
import 'widget_daten.dart';
import 'ziel.dart';

const _takt = Duration(seconds: 30);
const _routenTakt = Duration(seconds: 10); // schnellsten Weg auffrischen (D-54)

/// Meldet der Startseite, wann eine Unterseite sie verdeckt (dann ruht der Abfahrten-Takt); Dialoge zählen nicht.
final seitenBeobachter = RouteObserver<PageRoute<dynamic>>();
const _maxNamen = 5; // so viele Haltestellen (nach Name zusammengefasst) zeigt die Liste
const _maxIds = 30; // Grenze von /v1/departures

/// Oberste Zeile der Haltestellenliste: nächster Termin mit Ort und wann man los muss.
class _TerminZeile extends StatelessWidget {
  final Losgehplan p;
  final VoidCallback onTap;
  const _TerminZeile(this.p, {required this.onTap});

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Icon(Icons.event, color: Theme.of(context).colorScheme.primary),
        title: Text('${_uhr(p.termin.beginn)} ${p.termin.titel}', maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(losText(p), maxLines: 2),
        onTap: p.ziel == null ? null : onTap,
      );
}

class _Gruppe {
  final String name;
  final double meter;
  final List<String> ids;
  final Halt naechster;
  List<Abfahrt> abfahrten = [];
  _Gruppe(this.name, this.meter, this.ids, this.naechster);
}

/// Angetippte Haltestelle: ersetzt unten die Liste bzw. die Verbindungen, die Karte bleibt sichtbar.
const _neuAbstand = Duration(seconds: 15); // höchstens so oft neu berechnen, wenn man abgewichen ist

class _GewaehlterHalt {
  final Ort ort;
  final List<String> ids;
  List<Abfahrt>? abfahrten;
  bool rt = true;
  String? fehler;
  _GewaehlterHalt(this.ort, this.ids);
}

class Start extends StatefulWidget {
  const Start({super.key});

  @override
  State<Start> createState() => _StartState();
}

class _StartState extends State<Start> with WidgetsBindingObserver, RouteAware {
  Zugang? _zugang;
  Api? _api;
  HalteDb? _db;
  Timer? _timer;
  bool _verdeckt = false; // eine Unterseite liegt darüber
  Position? _pos;
  List<_Gruppe> _gruppen = [];
  bool _rt = false;
  String? _hinweis;
  Ort? _ziel;
  Ort? _start; // null = eigener Standort
  _GewaehlterHalt? _halt;
  List<Verbindung>? _verbindungen; // null = wird berechnet
  bool _routeRt = false;
  String? _routeHinweis;
  bool _langFrage = false; // Hinweis ist eine grobe Schätzung (Fußweg > 5 km): Knopf „trotzdem genau berechnen“
  DateTime? _zeit; // geplante Abfahrt bzw. Ankunft; null = jetzt
  bool _ankunft = false;
  int _gewaehlt = 0; // Verbindung, die die Karte zeigt
  List<Strecke> _strecken = [];
  int _ausschnittNr = 0; // hochgezählt, wenn die Karte die Route neu einpassen soll
  Map<String, Halt> _halteDerVerbindung = {};
  List<LatLng> _naheHalte = [];
  StreamSubscription<Fix>? _gps; // nur solange eine Route sichtbar ist, die man gerade abläuft oder abfährt (D-36)
  Abweichung? _abweichung;
  DateTime? _wegBis; // danach sitzt man in der ersten Fahrt, deren Linie nur von Halt zu Halt gerade ist
  DateTime? _neuBerechnet;
  List<LatLng> _schrittForm = [];
  List<Schritt> _schritte = [];
  (Schritt, double)? _naechster; // Abbiegehinweis über der Karte
  TempoProfil _tempo = TempoProfil('entspannt', 'fuss', standardKmh); // bis tempo.json gelesen ist
  List<(Korporation, double, Verbindung?)>? _vorschlaege; // Bummelrunde ohne Ziel: nächste Häuser mit schnellstem Weg
  bool _vorschlaegeLaufen = false;
  Timer? _routenTimer; // läuft, solange die App vorne ist; rechnet nur mit Ziel und „jetzt“
  int _ladeNr = 0; // nur die jüngste Routenanfrage zählt
  bool _stillLaeuft = false; // eine stille Auffrischung wartet noch auf den Server
  bool _eigeneWahl = false; // der Nutzer hat eine andere als die schnellste Verbindung gewählt
  bool _faehrt = false; // Fahransicht offen, sie frischt selbst auf
  ValueNotifier<DetailStand>? _detail; // offene Detailseite, bekommt die aufgefrischte Verbindung

  @override
  void initState() {
    super.initState();
    Favoriten.instanz.laden().then((_) {
      if (!mounted) return;
      _kurzbefehleSetzen();
      Favoriten.instanz.addListener(_kurzbefehleSetzen);
      Favoriten.instanz.addListener(_widgetsBald);
      _widgetsBald();
    });
    Reise.aktuell.addListener(_widgetsBald);
    Kurzbefehle.beiNeu(_kurzbefehlAbholen);
    Losgehen.instanz.laden();
    Korporationen.instanz.laden().then((_) {
      if (mounted) setState(() {});
    });
    Bummel.instanz.laden();
    Bummel.instanz.addListener(_bummelGeaendert);
    WidgetsBinding.instance.addObserver(this);
    _routenTaktStarten();
    _starten();
    _aufzeichnungPruefen();
  }

  Timer? _widgetTimer;

  // kurz warten: die Reise steht erst nach dem Melden auf der Platte
  void _widgetsBald() {
    _widgetTimer?.cancel();
    _widgetTimer = Timer(const Duration(seconds: 2), widgetsAktualisieren);
  }

  void _kurzbefehleSetzen() => Kurzbefehle.setzen(Favoriten.instanz.liste.take(4).toList());

  /// App über einen Favoriten am Icon geöffnet: Route von hier und jetzt dorthin.
  Future<void> _kurzbefehlAbholen() async {
    if (_api == null) return; // bleibt liegen, bis der Zugang steht
    final o = await Kurzbefehle.abholen();
    if (o == null || !mounted) return;
    Navigator.of(context).popUntil((r) => r.isFirst);
    _start = null;
    _zeit = null;
    _ankunft = false;
    await _zielSetzen(o);
  }

  bool _zeichnet = false; // eine Route wird gerade aufgezeichnet
  bool _fragt = false;

  /// Stand der Aufzeichnung holen und offene Fragen zu erkannten Fahrten stellen.
  Future<void> _aufzeichnungPruefen() async {
    final z = await Messung.routeOffen() && await Messung.laeuft();
    if (!mounted) return;
    setState(() => _zeichnet = z);
    if (_fragt || _verdeckt) return;
    _fragt = true;
    try {
      for (final f in await lernFragen()) {
        if (!mounted) return;
        final ja = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text('Linie ${f.linie} gefahren?'),
            content: Text('Von ${f.vonName} bis ${f.nachName}. Die Antwort fließt in dein Profil ein.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Nein')),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Ja')),
            ],
          ),
        );
        if (ja == null) return; // weggetippt: beim nächsten Öffnen wieder
        await lernAntwort(f, ja);
      }
      await _tempoNeuLesen();
    } finally {
      _fragt = false;
    }
  }

  Future<void> _aufzeichnen(int i) async {
    final v = _verbindungen, ziel = _ziel;
    if (v == null || ziel == null || i >= v.length) return;
    final m = ScaffoldMessenger.of(context);
    if (await Messung.offen() != null) {
      m.showSnackBar(const SnackBar(content: Text('Beende zuerst die laufende Messung unter Profile.')));
      return;
    }
    try {
      await Messung.starten(_tempo.name, _tempo.anzeige, route: routeKopf(v[i], _halteDerVerbindung), ziel: (ziel.lat, ziel.lon));
      if (mounted) setState(() => _zeichnet = true);
    } on PlatformException {
      m.showSnackBar(const SnackBar(content: Text('GPS ist aus oder nicht erlaubt.')));
    }
  }

  Future<void> _aufzeichnungBeenden() async {
    await Messung.abschliessen();
    if (mounted) setState(() => _zeichnet = false);
    Future.delayed(const Duration(seconds: 8), () {
      if (mounted) _aufzeichnungPruefen();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final r = ModalRoute.of(context);
    if (r is PageRoute) seitenBeobachter.subscribe(this, r);
  }

  @override
  void didPushNext() {
    _verdeckt = true;
    _timer?.cancel();
    _wegStopp();
  }

  @override
  void didPopNext() {
    _verdeckt = false;
    _aktualisieren();
    _wegBeobachten();
  }

  @override
  void dispose() {
    Favoriten.instanz.removeListener(_kurzbefehleSetzen);
    Favoriten.instanz.removeListener(_widgetsBald);
    Reise.aktuell.removeListener(_widgetsBald);
    _widgetTimer?.cancel();
    Bummel.instanz.removeListener(_bummelGeaendert);
    seitenBeobachter.unsubscribe(this);
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _routenTimer?.cancel();
    _wegStopp();
    _api?.schliessen();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) {
      if (!_verdeckt) {
        _aktualisieren(standortNeu: true);
        _wegBeobachten();
      }
      _tempoNeuLesen(); // die Schnelleinstellung „Verkehrsmittel“ kann es geändert haben
      _aufzeichnungPruefen();
      _routenTaktStarten();
      _routeStill();
      Favoriten.instanz.abgleichen(); // ein anderes Gerät oder das Web kann sie geändert haben
    } else if (s == AppLifecycleState.paused || s == AppLifecycleState.hidden) {
      _timer?.cancel();
      _routenTimer?.cancel();
      _routenTimer = null;
      _wegStopp();
    }
  }

  Future<void> _tempoNeuLesen() async {
    final t = await Tempo.laden();
    if (!mounted || t.gleich(_tempo)) return;
    setState(() => _tempo = t);
    if (_ziel != null) await _routeBerechnen();
  }

  Future<void> _starten() async {
    final (db, tempo, z) = await (HalteDb.oeffnen(), Tempo.laden(), Zugang.laden()).wait;
    _db = db;
    _tempo = tempo;
    if (z == null) return _zugangEinrichten();
    _setzeZugang(z);
  }

  void _setzeZugang(Zugang z) {
    _api?.schliessen();
    _zugang = z;
    _api = Api(z);
    Bummel.instanz.api = _api;
    Favoriten.instanz.api = _api;
    Favoriten.instanz.abgleichen();
    // Mit gespeicherten Halten gleich Abfahrten zeigen, der Abgleich läuft nebenher; nur ein neuer Stand oder die
    // erste Liste (frisch installiert) löst danach noch eine Aktualisierung aus.
    final db = _db!;
    db.anzahl().then((n) {
      if (n > 0) _aktualisieren(standortNeu: true);
      _halteAbgleichen().then((neu) {
        if (neu || n == 0) _aktualisieren(standortNeu: true);
      });
    });
    Kacheln.instanz.start(_api!);
    Regionen.instanz.start(_api!);
    Aktualisieren.instanz.start(_api!);
    _kurzbefehlAbholen();
  }

  Future<void> _zugangEinrichten() async {
    final z = await Navigator.of(context).push<Zugang>(MaterialPageRoute(builder: (_) => Einstellungen(alt: _zugang)));
    if (z != null) _setzeZugang(z);
  }

  /// Haltestellenliste vom Server holen, wenn sie sich geändert hat (ETag = Fahrplanstand); true = neu geladen.
  Future<bool> _halteAbgleichen() async {
    final db = _db!, api = _api!;
    try {
      final neu = await api.halte(await db.etag());
      if (neu == null) return false;
      await db.ersetzen(neu.$1, neu.$2);
      return true;
    } on ApiFehler catch (e) {
      if (await db.anzahl() == 0 && mounted) setState(() => _hinweis = 'Haltestellen nicht geladen ($e)');
      return false;
    }
  }

  Future<void> _zielWaehlen() async {
    if (_api == null || _db == null) return;
    final o = await Navigator.of(context).push<Ort>(
        MaterialPageRoute(builder: (_) => ZielSuche(api: _api!, db: _db!, nahe: _pos)));
    if (o?.art == artBummel) return _bummelBeginnen();
    if (o == null) return;
    if (o is OrtVon) _start = o.start;
    _merken(o);
    await _zielSetzen(o);
  }

  /// Wahl aus der Suche für „Häufig gesucht“ zählen (nur auf dem Handy).
  void _merken(Ort ziel) {
    final start = _start?.art == artHier ? null : _start;
    if (ziel.art != artHier) Haeufig.instanz.merken(start, ziel, _pos);
  }

  Future<void> _startWaehlen() async {
    if (_api == null || _db == null) return;
    final o = await Navigator.of(context).push<Ort>(MaterialPageRoute(
        builder: (_) => ZielSuche(api: _api!, db: _db!, nahe: _pos, hinweis: 'Start: Haltestelle, Adresse, Ort …', mitBummel: false)));
    if (o == null) return;
    final ziel = _ziel;
    final laeuft = _startSetzen(o);
    if (ziel != null) _merken(ziel);
    await laeuft;
  }

  /// [o] null = wieder vom eigenen Standort.
  Future<void> _startSetzen(Ort? o) async {
    setState(() {
      _start = o;
      _strecken = [];
    });
    if (_ziel != null) await _routeBerechnen();
  }

  Future<void> _rueckweg() async {
    final ziel = _ziel;
    if (ziel == null) return;
    final t = tauschen(_start, ziel, _pos);
    if (t == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Standort noch nicht bekannt.')));
      return;
    }
    setState(() {
      _start = t.$1;
      _ziel = t.$2;
      _halt = null;
      _strecken = [];
    });
    await _routeBerechnen();
  }

  Future<void> _zielSetzen(Ort o) async {
    setState(() {
      _ziel = o;
      _halt = null;
      _strecken = [];
    });
    await _routeBerechnen();
  }

  /// Abfahrten dieser Haltestelle (alle Bahnsteige gleichen Namens in der Nähe) unter der Karte zeigen.
  Future<void> _haltOeffnen(Halt h) async {
    final db = _db;
    if (db == null) return;
    final bahnsteige = bahnsteigeVon(h, [for (final (x, _) in await db.naechste(h.lat, h.lon, radius: 400)) x]);
    if (!mounted) return;
    setState(() => _halt = _GewaehlterHalt(halteOrt(h, bahnsteige), [for (final x in bahnsteige) x.id]));
    await _aktualisieren();
  }

  void _bummelGeaendert() {
    if (mounted) setState(() {});
  }

  /// Bummelrunde gestartet (oder wieder aufgenommen): Ziel weg, Vorschläge rechnen.
  Future<void> _bummelBeginnen() async {
    _zielWeg();
    _start = null; // die Runde geht vom eigenen Standort aus
    _vorschlaege = null;
    await _vorschlaegeLaden();
  }

  /// Die drei besten Häuser für die Runde, je mit der schnellsten Verbindung von hier und jetzt.
  Future<void> _vorschlaegeLaden() async {
    final b = Bummel.instanz, api = _api;
    if (!b.aktiv || api == null || _vorschlaegeLaufen) return;
    _vorschlaegeLaufen = true;
    try {
      final p = await Standort.holen() ?? _pos;
      if (p == null) {
        if (mounted) setState(() => _vorschlaege = const []);
        return;
      }
      _pos = p;
      await Korporationen.instanz.laden();
      if (!b.werteGeladen) await b.werteHolen();
      final roh = b.vorschlaege(p.lat, p.lon);
      if (!mounted) return;
      setState(() => _vorschlaege = [for (final (k, m) in roh) (k, m, null)]);
      final wege = await Future.wait([
        for (final (k, _) in roh)
          api
              .route(p.lat, p.lon, k.lat, k.lon,
                  kmh: _tempo.kmh, art: _tempo.serverArt, meiden: _tempo.serverMeiden, ticket: _tempo.ticket, wegArt: _tempo.wegArt, fern: _tempo.fern, fernbus: _tempo.fernbus)
              .then<Verbindung?>((r) => r.$1.isEmpty ? null : r.$1.reduce((a, c) => c.ankunft.isBefore(a.ankunft) ? c : a),
                  onError: (Object _) => null),
      ]);
      if (!mounted || !b.aktiv || _ziel != null) return;
      setState(() => _vorschlaege = [for (final (i, (k, m)) in roh.indexed) (k, m, wege[i])]);
    } finally {
      _vorschlaegeLaufen = false;
    }
  }

  /// Ist das Ziel ein Haus der Runde: abhaken und (freiwillig) bewerten.
  Future<void> _hausAbhaken() async {
    final z = _ziel;
    if (z == null || z.art != artKorporation || Bummel.instanz.besucht.contains(z.name)) return;
    final k = Korporationen.instanz.liste.where((x) => x.name == z.name).firstOrNull;
    await Bummel.instanz.abhaken(z.name);
    if (k != null && mounted) await bummelBewerten(context, k);
  }

  /// „Weiter“: aktuelles Haus abhaken, die nächsten drei vorschlagen.
  Future<void> _bummelWeiter() async {
    await _hausAbhaken();
    if (!mounted) return;
    _zielWeg();
    _vorschlaege = null;
    await _vorschlaegeLaden();
  }

  /// „Zurück“: ab jetzt über andere Häuser zum Ende der Runde.
  Future<void> _bummelZurueck() async {
    await _hausAbhaken();
    await Bummel.instanz.zurueck();
    if (!mounted) return;
    _zielWeg();
    _vorschlaege = null;
    await _vorschlaegeLaden();
  }

  /// „Ende“: Runde beenden und direkt nach Hause bzw. zum gewählten Bund.
  Future<void> _bummelEnde() async {
    final ende = Bummel.instanz.endeOrt;
    await _hausAbhaken();
    await Bummel.instanz.beenden();
    if (!mounted) return;
    _vorschlaege = null;
    _start = null;
    _zeit = null;
    _ankunft = false;
    if (ende == null) return _zielWeg();
    await _zielSetzen(ende);
  }

  Widget _bummelListe() {
    final v = _vorschlaege;
    if (v == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _vorschlaegeLaden());
      return const Center(child: CircularProgressIndicator());
    }
    if (v.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
              _pos == null
                  ? 'Kein Standort (Berechtigung oder GPS aus?)'
                  : Bummel.instanz.zurueckPhase
                      ? 'Kein passendes Haus mehr auf dem Weg – „Ende“ führt direkt hin.'
                      : Bummel.instanz.besucht.isEmpty
                          ? 'Kein Haus im Umkreis von 15 km passt zum Filter.'
                          : 'Keine weiteren Häuser – „Zurück“ oder „Ende“?',
              textAlign: TextAlign.center),
        ),
      );
    }
    final gast = Bummel.instanz.filter?.gast ?? '';
    return RefreshIndicator(
      onRefresh: () async {
        _vorschlaege = null;
        await _vorschlaegeLaden();
      },
      child: ListView(children: [
        for (final (k, m, weg) in v)
          _VorschlagZeile(k, m, weg, gast: gast, onTap: () => _zielSetzen(k.ort), onInfo: () => _korporationOeffnen(k)),
      ]),
    );
  }

  /// Studentenverbindung (Karte oder Liste): Angaben mit „Hierhin“.
  void _korporationOeffnen(Korporation k) {
    final p = _pos;
    korporationZeigen(context, k,
        hierhin: _zielSetzen, meter: p == null ? null : meterZwischen(p.lat, p.lon, k.lat, k.lon));
  }

  void _haltZu() {
    setState(() => _halt = null);
    _aktualisieren();
  }

  /// Karte angetippt: auf einer Haltestelle ihre Abfahrten, sonst der Punkt als Ziel, benannt nach der nächsten
  /// Haltestelle, weil es keine Rückwärtssuche gibt.
  Future<void> _karteAngetippt(LatLng p, double trefferMeter) async {
    if (_api == null || _db == null) return;
    if (trefferMeter > 0) {
      final treffer = await _db!.naechste(p.latitude, p.longitude, radius: trefferMeter);
      if (treffer.isNotEmpty) return _haltOeffnen(treffer.first.$1);
    }
    final nah = await _db!.naechste(p.latitude, p.longitude, radius: 300);
    final name = nah.isEmpty ? 'Punkt auf der Karte' : 'Punkt bei ${haltName(nah.first.$1.name)}';
    if (!mounted) return;
    setState(() {
      _ziel = Ort('karte', name, '', p.latitude, p.longitude);
      _halt = null;
      _strecken = [];
    });
    await _routeBerechnen();
  }

  void _zielWeg() => setState(() {
        _wegStopp();
        _ziel = null;
        _verbindungen = null;
        _routeHinweis = null;
        _strecken = [];
      });

  /// Verbindung [i] als Linien für die Karte: Halte aus der SQLite, Start/Ziel aus Standort und Suchtreffer.
  /// Fußwege folgen der Wegform vom Server (sonst gerade), Fahrten verbinden ihre Halte der Reihe nach
  /// (Linienverlauf liefert keiner der Feeds).
  /// [beobachten] false: das GPS nicht neu starten (stille Auffrischung derselben Verbindung).
  /// [einpassen] false: die Karte bleibt, wo der Nutzer sie hingeschoben hat.
  Future<void> _waehlen(int i, {bool beobachten = true, bool einpassen = true}) async {
    final v = _verbindungen, ziel = _ziel, von = _start;
    final pos = von == null ? _pos : Position(von.lat, von.lon, 0);
    if (v == null || i >= v.length || ziel == null || pos == null) return;
    final halte = await _db!.holen([
      for (final a in v[i].abschnitte) ...[?a.von?.id, ?a.nach?.id, ...a.halte]
    ]);
    final strecken = streckenBauen(v[i], halte, LatLng(pos.lat, pos.lon), LatLng(ziel.lat, ziel.lon));
    if (!mounted || _ziel != ziel || _start != von) return;
    setState(() {
      _gewaehlt = i;
      if (einpassen && !gleicheStrecken(_strecken, strecken)) _ausschnittNr++;
      _strecken = strecken;
      _halteDerVerbindung = halte;
    });
    final p = _pos;
    _detail?.value = DetailStand(v[i], halte, strecken, p == null ? null : LatLng(p.lat, p.lon));
    if (beobachten) _wegBeobachten();
  }

  void _wegStopp() {
    _gps?.cancel();
    _gps = null;
    _abweichung = null;
    _naechster = null;
  }

  /// GPS mitlaufen lassen, solange die gewählte Verbindung gerade läuft: ohne Fahrt bis zum Ziel, mit Fahrt nur auf dem
  /// Fußweg zum ersten Halt. Geplante Fahrten (andere Zeit gewählt) und verdeckte Seiten brauchen das nicht.
  void _wegBeobachten() {
    _wegStopp();
    final v = _verbindungen;
    if (v == null || _gewaehlt >= v.length || _zeit != null || _start != null || _verdeckt || _strecken.isEmpty) return;
    final erste = v[_gewaehlt].abschnitte.where((a) => a.fahrt).firstOrNull;
    if (erste != null && !_strecken.first.fuss) return; // beginnt direkt mit der Fahrt
    final weg = erste == null ? [for (final s in _strecken) ...s.punkte] : _strecken.first.punkte;
    if (erste != null && !DateTime.now().isBefore(erste.ab)) return;
    _wegBis = erste?.ab;
    _abweichung = Abweichung(weg, _tempo.art == 'auto' ? schwelleAuto : schwelleSonst);
    final tuer = erste == null && v[_gewaehlt].abschnitte.length == 1 ? v[_gewaehlt].abschnitte.first : null;
    _schritte = tuer?.schritte ?? const [];
    _schrittForm = tuer == null ? const [] : [for (final (lat, lon) in polyline(tuer.form)) LatLng(lat, lon)];
    // Beim Auto bleibt das Display an wie bei einer Navigation, zu Fuß geht es normal aus (dann pausiert auch das GPS)
    _gps = Standort.laufend(bildschirmAn: _tempo.art == 'auto')
        .listen(_fix, onError: (_) => _wegStopp()); // keine Erlaubnis oder GPS aus: dann eben nicht
  }

  void _fix(Fix f) {
    final a = _abweichung, ziel = _ziel;
    if (a == null || ziel == null || !mounted) return;
    final bis = _wegBis;
    if ((bis != null && DateTime.now().isAfter(bis)) || abstandZumWeg(f.lat, f.lon, [a.weg.last]) < 30) return _wegStopp();
    final p = _pos;
    if (p == null || entfernung(p.lat, p.lon, f.lat, f.lon) > 10) {
      setState(() {
        _pos = f; // Punkt auf der Karte läuft mit
        _naechster = naechsterSchritt(_schrittForm, _schritte, f.lat, f.lon);
      });
    }
    if (!a.pruefen(f.lat, f.lon, f.genau)) return;
    final zuletzt = _neuBerechnet;
    if (zuletzt != null && DateTime.now().difference(zuletzt) < _neuAbstand) return;
    _neuBerechnet = DateTime.now();
    _routeBerechnen(von: f);
  }

  /// Nächste Verbindungen nach der spätesten aus der Liste; das Kreuz am Zeit-Chip führt zurück zu „jetzt“.
  Future<void> _spaeter() async {
    final t = spaeterAb(_verbindungen ?? const [], DateTime.now());
    if (t == null) return;
    setState(() {
      _zeit = t;
      _ankunft = false;
    });
    await _routeBerechnen();
  }

  /// Fahransicht (D-40) für die gewählte Autoroute.
  Future<void> _fahren(int i) async {
    final v = _verbindungen, ziel = _ziel, pos = _pos, api = _api;
    if (v == null || ziel == null || pos == null || api == null || i >= v.length) return;
    final tempo = _tempo;
    _faehrt = true;
    try {
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => Fahren(
          v: v[i],
          angebot: v.where((x) => x.umfahrung.isNotEmpty && x != v[i]).firstOrNull,
          start: LatLng(pos.lat, pos.lon),
          ziel: LatLng(ziel.lat, ziel.lon),
          neu: (von) async {
            final (roh, _) = await api.route(von.lat, von.lon, ziel.lat, ziel.lon,
                kmh: tempo.kmh, art: tempo.serverArt, meiden: tempo.serverMeiden, ticket: tempo.ticket, wegArt: tempo.wegArt, fern: tempo.fern, fernbus: tempo.fernbus);
            return nachRang(roh);
          },
        ),
      ));
    } finally {
      _faehrt = false;
    }
  }

  /// Verbindung auf der Karte zeigen und die Detailseite öffnen.
  Future<void> _details(int i) async {
    await _waehlen(i, einpassen: i != _gewaehlt);
    final v = _verbindungen, ziel = _ziel;
    if (!mounted || v == null || ziel == null || _gewaehlt != i) return;
    _eigeneWahl = i != _standard(v); // die schnellste angetippt: weiter der schnellsten folgen
    unawaited(Mitfahr.merken(v[i])); // für „Du fährst mit …“, auch nach einem Neustart (D-64)
    unawaited(Reise(v[i], ziel, _halteDerVerbindung, DateTime.now()).speichern()); // offline und nach Neustart da
    final stand = ValueNotifier(DetailStand(v[i], _halteDerVerbindung, _strecken, _pos == null ? null : LatLng(_pos!.lat, _pos!.lon)));
    _detail = stand;
    try {
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => Details(
          stand: stand,
          zielName: ziel.name,
          ziel: LatLng(ziel.lat, ziel.lon),
          warnung: (v) => UmstiegWarnung(v: v, ziel: ziel, api: _api, halteHolen: _db!.holen),
        ),
      ));
    } finally {
      if (_detail == stand) _detail = null;
    }
  }

  void _routenTaktStarten() {
    _routenTimer?.cancel();
    _routenTimer = Timer.periodic(_routenTakt, (_) => _routeStill());
  }

  /// Karte zeigt zuerst die schnellste normal erreichbare Verbindung, nicht die knappe (D-31).
  static int _standard(List<Verbindung> v) {
    final n = v.indexWhere((x) => x.eilKmh == null);
    return n < 0 ? 0 : n;
  }

  /// Welche Verbindung nach einer Auffrischung gewählt ist: wer die schnellste hatte, folgt der neuen schnellsten;
  /// eine selbst gewählte bleibt, solange sie sich wiederfinden lässt (D-54).
  int _wahlNach(List<Verbindung>? alt, List<Verbindung> neu) {
    if (!_eigeneWahl || alt == null || _gewaehlt >= alt.length) return _standard(neu);
    final j = wiederfinden(neu, alt[_gewaehlt]);
    if (j >= 0) return j;
    _eigeneWahl = false; // abgefahren oder weggefallen: wieder die schnellste
    return _standard(neu);
  }

  /// Alle 10 s still neu rechnen, ob es inzwischen einen schnelleren Weg gibt (D-54): nur mit Ziel und „jetzt“, solange
  /// die App vorne ist, auch unter Unterseiten (nicht unter der Fahransicht, die frischt selbst auf). Die Liste bleibt
  /// stehen; Fehler und leere Antworten ändern nichts, in 10 s gibt es den nächsten Versuch.
  Future<void> _routeStill() async {
    final ziel = _ziel, start = _start, api = _api, alt = _verbindungen, tempo = _tempo;
    if (!mounted || ziel == null || api == null || alt == null || _zeit != null || _langFrage || _stillLaeuft || _faehrt) return;
    _stillLaeuft = true;
    final nr = ++_ladeNr;
    try {
      final Position? p;
      if (start != null) {
        p = Position(start.lat, start.lon, 0);
      } else if (_gps != null && _pos != null) {
        p = _pos; // läuft schon mit
      } else {
        p = await Standort.holen() ?? _pos;
      }
      if (p == null || !mounted || nr != _ladeNr) return;
      final (roh, rt) = await api.route(p.lat, p.lon, ziel.lat, ziel.lon,
          kmh: tempo.kmh, art: tempo.serverArt, meiden: tempo.serverMeiden, ticket: tempo.ticket, wegArt: tempo.wegArt, fern: tempo.fern, fernbus: tempo.fernbus, knapp: start == null);
      final v = nachGelerntem(nachRang(roh), tempo);
      if (!mounted || nr != _ladeNr || v.isEmpty || _ziel != ziel || _start != start || _zeit != null || !tempo.gleich(_tempo)) return;
      final vorher = _verbindungen;
      final altKennung = vorher != null && _gewaehlt < vorher.length ? kennung(vorher[_gewaehlt]) : null;
      final i = _wahlNach(vorher, v);
      setState(() {
        if (start == null) _pos = p;
        _verbindungen = v;
        _routeRt = rt;
        _routeHinweis = null;
        _gewaehlt = i;
      });
      await _waehlen(i, beobachten: kennung(v[i]) != altKennung, einpassen: false);
    } on ApiFehler {
      // alte Route bleibt
    } finally {
      _stillLaeuft = false;
    }
  }

  /// [von]: abgewichen, ab hier neu berechnen. Die alte Route bleibt stehen, bis die neue da ist, und bleibt bei einem Fehler.
  Future<void> _routeBerechnen({bool lang = false, Position? von}) async {
    final ziel = _ziel, start = _start;
    if (ziel == null || _api == null) return;
    final nr = ++_ladeNr; // eine noch laufende stille Auffrischung zählt nicht mehr
    if (von == null) {
      _eigeneWahl = false;
      _wegStopp();
      setState(() {
        _verbindungen = null;
        _routeHinweis = null;
        _langFrage = false;
      });
    }
    final p = von ?? (start != null ? Position(start.lat, start.lon, 0) : await Standort.holen() ?? _pos);
    if (p == null) {
      if (nr == _ladeNr) setState(() => _routeHinweis = 'Kein Standort (Berechtigung oder GPS aus?)');
      return;
    }
    if (start == null) _pos = p; // ein gewählter Start bewegt den eigenen Punkt nicht
    try {
      final (roh, rt) = await _api!.route(p.lat, p.lon, ziel.lat, ziel.lon, kmh: _tempo.kmh, art: _tempo.serverArt, meiden: _tempo.serverMeiden, ticket: _tempo.ticket, wegArt: _tempo.wegArt, fern: _tempo.fern, fernbus: _tempo.fernbus, lang: lang, ab: _zeit, ankunft: _ankunft, knapp: start == null);
      final v = nachGelerntem(nachRang(roh), _tempo);
      if (!mounted || nr != _ladeNr || _ziel != ziel || _start != start || (von != null && v.isEmpty)) return;
      if (von != null) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Route neu berechnet')));
      final i = v.isEmpty ? 0 : _wahlNach(_verbindungen, v);
      setState(() {
        _verbindungen = v;
        _routeRt = rt;
        if (v.isEmpty) _routeHinweis = 'Keine Verbindung gefunden';
        if (v.isNotEmpty) _gewaehlt = i;
      });
      await _waehlen(i);
    } on ApiFehler catch (e) {
      if (!mounted || nr != _ladeNr || _ziel != ziel || _start != start || von != null) return;
      setState(() {
        _verbindungen = [];
        _langFrage = e.art == 'fussweg_lang';
        _routeHinweis = switch (e.art) {
          'fussweg_lang' => _langText(e.daten, zuFuss: _tempo.art == 'fuss'),
          'keine_haltestelle_in_reichweite' => switch (e.seite) {
              'start' => 'Start liegt außerhalb des Fahrplangebiets (bisher NRW)',
              'ziel' => 'Ziel liegt außerhalb des Fahrplangebiets (bisher NRW)',
              _ => 'Start und Ziel liegen außerhalb des Fahrplangebiets (bisher NRW)',
            },
          'anderer_betriebstag' => 'Fahrplan für diesen Tag noch nicht geladen',
          'fahrplan_laedt' => 'Server lädt gerade den Fahrplan',
          'kein_autoweg' => 'Keine Autoroute gefunden (Straßendaten bisher nur Raum Aachen, Köln, Bonn, Lüttich)',
          'auto_aus' => 'Autorouten gerade nicht verfügbar',
          'kein_weg' => 'Keinen direkten Weg gefunden (Wegedaten bisher nur Raum Aachen, Köln, Bonn, Lüttich)',
          'weg_aus' => 'Direkte Wege gerade nicht verfügbar',
          _ => 'Route nicht berechnet ($e)',
        };
      });
    }
  }

  static String _uhr(DateTime t) {
    final heute = DateUtils.isSameDay(t, DateTime.now());
    final h = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    return heute ? h : '${t.day}.${t.month}. $h';
  }

  /// Abfahrt oder Ankunft planen (Fahrplan gilt bisher nur für den heutigen Betriebstag).
  Future<void> _zeitWaehlen() async {
    var ankunft = _ankunft;
    final ok = await showModalBottomSheet<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setz) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: false, label: Text('Abfahrt'), icon: Icon(Icons.logout)),
                  ButtonSegment(value: true, label: Text('Ankunft'), icon: Icon(Icons.flag_outlined)),
                ],
                selected: {ankunft},
                onSelectionChanged: (v) => setz(() => ankunft = v.first),
              ),
              const SizedBox(height: 16),
              FilledButton.icon(
                icon: const Icon(Icons.schedule),
                label: const Text('Uhrzeit wählen'),
                onPressed: () => Navigator.of(c).pop(true),
              ),
            ]),
          ),
        ),
      ),
    );
    if (ok != true || !mounted) return;
    final jetzt = DateTime.now(), alt = _zeit ?? jetzt;
    final u = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(alt),
      helpText: ankunft ? 'Ankommen bis' : 'Losgehen ab',
    );
    if (u == null || !mounted) return;
    var t = DateTime(jetzt.year, jetzt.month, jetzt.day, u.hour, u.minute);
    if (!ankunft && t.isBefore(jetzt.subtract(const Duration(minutes: 1)))) t = jetzt; // Vergangenheit = jetzt
    setState(() {
      _zeit = t;
      _ankunft = ankunft;
    });
    await _routeBerechnen();
  }

  /// Grobe Schätzung des Servers (Luftlinie × 1,3) als Text, z. B. „Vom Start bis zum nächsten Halt ca. 6,5 km zu Fuß (~1 h 30 min).“
  static String _langText(Map? d, {required bool zuFuss}) {
    final wie = zuFuss ? 'zu Fuß' : 'selbst unterwegs';
    String teil(String wer, Map? s) {
      if (s == null) return '';
      final km = (s['km'] as num).toDouble();
      final min = (s['min'] as num).toInt();
      final dauer = min >= 60 ? '${min ~/ 60} h ${min % 60} min' : '$min min';
      return '$wer ca. ${km.toStringAsFixed(km % 1 == 0 ? 0 : 1).replaceAll('.', ',')} km $wie (~$dauer).\n';
    }

    return '${teil('Vom Start bis zum nächsten Halt', d?['start'] as Map?)}'
        '${teil('Vom letzten Halt bis zum Ziel', d?['ziel'] as Map?)}'
        'Das dauert $wie lange (grobe Schätzung).';
  }

  Future<void> _aktualisieren({bool standortNeu = false}) async {
    _timer?.cancel();
    if (_api == null || !mounted) return;
    if (standortNeu || _pos == null) {
      final p = await Standort.holen();
      if (p == null && _pos == null) {
        setState(() => _hinweis = 'Kein Standort (Berechtigung oder GPS aus?)');
        // angetippte und Lieblingshaltestellen brauchen keinen Standort
      } else {
        _pos = p ?? _pos;
        _gruppen = await _gruppieren(_pos!);
        Losgehen.instanz.pruefen(_api!, _pos!, _tempo).ignore(); // nebenher, höchstens alle 5 min
      }
    }
    final ids = [for (final g in _gruppen) ...g.ids].take(_maxIds).toList();
    if (_halt case final halt?) {
      // Nur die gewählte Haltestelle abfragen; die Liste darunter ist nicht zu sehen.
      try {
        final (abf, rt) = await _api!.abfahrten(halt.ids, n: 10, fernbus: _tempo.fernbus);
        halt.abfahrten = [for (final id in halt.ids) ...?abf[id]]..sort((a, b) => a.erwartet.compareTo(b.erwartet));
        halt.rt = rt;
        halt.fehler = null;
      } on ApiFehler catch (e) {
        halt.fehler = 'Abfahrten nicht geladen ($e)';
      }
    } else if (_ziel == null && !Bummel.instanz.aktiv && LieblingsHalte.instanz.aktiv != null) {
      await _lieblingAbfragen(LieblingsHalte.instanz.aktiv!);
    } else if (ids.isNotEmpty) {
      try {
        final (abf, rt) = await _api!.abfahrten(ids, fernbus: _tempo.fernbus);
        for (final g in _gruppen) {
          g.abfahrten = [for (final id in g.ids) ...?abf[id]]..sort((a, b) => a.erwartet.compareTo(b.erwartet));
        }
        _rt = rt;
        _hinweis = null;
      } on ApiFehler catch (e) {
        _hinweis = 'Abfahrten nicht geladen ($e)';
      }
    } else if (_pos != null) {
      _hinweis = 'Keine Haltestelle im Umkreis';
    }
    if (!mounted) return;
    setState(() {});
    _timer?.cancel(); // überlappende Aufrufe (Start, Abgleich, Rückkehr) sollen nur einen Takt hinterlassen
    if (!_verdeckt) _timer = Timer(_takt, _aktualisieren);
  }

  /// Abfahrten einer Lieblingshaltestelle; die Halt-IDs immer frisch aus der Liste (sie ändern sich mit dem Fahrplan).
  Future<void> _lieblingAbfragen(LieblingsHalt h) async {
    final db = _db;
    if (db == null) return;
    final k = haltSchluessel(h.name);
    final ids = [
      for (final (x, _) in await db.naechste(h.lat, h.lon, radius: 400))
        if (haltSchluessel(x.name) == k) x.id
    ].take(_maxIds).toList();
    if (ids.isEmpty) {
      h.fehler = 'Haltestelle nicht in der Haltestellenliste';
      return;
    }
    try {
      final (abf, rt) = await _api!.abfahrten(ids, n: 10, fernbus: _tempo.fernbus);
      h.abfahrten = [for (final id in ids) ...?abf[id]]..sort((a, b) => a.erwartet.compareTo(b.erwartet));
      h.rt = rt;
      h.fehler = null;
    } on ApiFehler catch (e) {
      h.fehler = 'Abfahrten nicht geladen ($e)';
    }
  }

  Future<void> _lieblingHinzufuegen() async {
    final db = _db;
    if (db == null) return;
    final p = _pos;
    final o = await Navigator.of(context).push<Ort>(MaterialPageRoute(
      builder: (_) => HaltWaehlen(
        suchen: (q) async => q.trim().isEmpty
            ? [if (p != null) for (final (h, _) in await db.naechste(p.lat, p.lon, radius: 1500)) h]
            : await db.suchen(q, lat: p?.lat, lon: p?.lon),
        umgebung: (h) async => [for (final (x, _) in await db.naechste(h.lat, h.lon, radius: 400)) x],
      ),
    ));
    if (o == null || !mounted) return;
    await LieblingsHalte.instanz.hinzufuegen(o);
    await _aktualisieren();
  }

  /// Bahnsteige gleichen Namens zu einer Haltestelle zusammenfassen; Entfernung = nächster Bahnsteig.
  Future<List<_Gruppe>> _gruppieren(Position p) async {
    final halte = await _db!.naechste(p.lat, p.lon);
    _naheHalte = [for (final (h, _) in halte.take(40)) LatLng(h.lat, h.lon)];
    final gruppen = <String, _Gruppe>{};
    for (final (h, m) in halte) {
      final k = haltSchluessel(h.name);
      final g = gruppen[k];
      if (g != null) {
        g.ids.add(h.id);
      } else if (gruppen.length < _maxNamen) {
        gruppen[k] = _Gruppe(haltName(h.name), m, [h.id], h);
      }
    }
    return gruppen.values.toList();
  }

  @override
  Widget build(BuildContext context) {
    final farbe = Theme.of(context).colorScheme;
    final halt = _halt;
    return PopScope(
      canPop: halt == null, // Zurück schließt zuerst die Haltestelle
      onPopInvokedWithResult: (geschlossen, _) {
        if (!geschlossen && _halt != null) _haltZu();
      },
      child: Scaffold(
      appBar: AppBar(
        title: const Text('SchnellWeg'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings),
            tooltip: 'Einstellungen',
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => EinstellungenSeite(
                tempo: _tempo,
                zugang: _zugang,
                tempoGeaendert: (p) {
                  setState(() => _tempo = p);
                  _routeBerechnen();
                },
                zugangGeaendert: _setzeZugang,
              ),
            )),
          ),
        ],
      ),
      body: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
          child: Column(children: [
            _Feld(
              label: 'Von',
              text: _start?.name ?? 'Mein Standort',
              onTap: _startWaehlen,
              icon: _start == null ? Icons.my_location : Icons.close,
              onIcon: _start == null ? () => _aktualisieren(standortNeu: true) : () => _startSetzen(null),
            ),
            const SizedBox(height: 8),
            _Feld(
              label: 'Nach',
              text: _ziel?.name ?? 'Ziel …',
              leer: _ziel == null,
              onTap: _zielWaehlen,
              icon: _ziel == null ? null : Icons.close,
              onIcon: _zielWeg,
            ),
            if (_ziel != null)
              Align(
                alignment: Alignment.centerLeft,
                child: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Wrap(spacing: 6, children: [
                    InputChip(
                      avatar: const Icon(Icons.schedule, size: 18),
                      label: Text(_zeit == null ? 'Jetzt losgehen' : '${_ankunft ? 'Ankunft' : 'Abfahrt'} ${_uhr(_zeit!)}'),
                      onPressed: _zeitWaehlen,
                      onDeleted: _zeit == null
                          ? null
                          : () {
                              setState(() => _zeit = null);
                              _routeBerechnen();
                            },
                    ),
                    ActionChip(
                      avatar: Icon(_tempo.icon, size: 18),
                      label: Text(_tempo.anzeige),
                      tooltip: 'Verkehrsmittel',
                      onPressed: () async {
                        final p = await verkehrsmittelWaehlen(context);
                        if (p == null || !mounted) return;
                        setState(() => _tempo = p);
                        _routeBerechnen();
                      },
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.swap_vert, size: 18),
                      label: const Text('Rückweg'),
                      onPressed: _rueckweg,
                    ),
                  ]),
                ),
              ),
            if (_ziel == null)
              ListenableBuilder(
                listenable: Favoriten.instanz,
                builder: (context, _) => Favoriten.instanz.eintraege.isEmpty
                    ? const SizedBox.shrink()
                    : SizedBox(
                        height: 44,
                        child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.only(top: 6), children: [
                          for (final f in Favoriten.instanz.oben)
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: GestureDetector(
                                onLongPress: () => favoritBearbeiten(context, f),
                                child: ActionChip(
                                  avatar: Icon(Icons.star, size: 18, color: Colors.amber.shade700),
                                  label: Text(f.name),
                                  onPressed: () => _zielSetzen(f),
                                ),
                              ),
                            ),
                          for (final (name, orte) in Favoriten.instanz.ordner)
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: GestureDetector(
                                onLongPress: () => favoritenOrdnen(context),
                                child: ActionChip(
                                  avatar: const Icon(Icons.folder_outlined, size: 18),
                                  label: Text('$name (${orte.length})'),
                                  onPressed: () async {
                                    final o = await ausOrdnerWaehlen(context, name, orte);
                                    if (o != null && mounted) _zielSetzen(o);
                                  },
                                ),
                              ),
                            ),
                        ]),
                      ),
              ),
            if (_db case final db?)
              ReiseKarte(
                api: _api,
                halteHolen: db.holen,
                standort: () => _pos == null ? null : LatLng(_pos!.lat, _pos!.lon),
              ),
            if (_api case final api?) MitfahrLeiste(key: const ValueKey('mitfahr'), api: api),
          ]),
        ),
        if (_naechster case (final s, final m))
          Container(
            width: double.infinity,
            color: farbe.primaryContainer,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            child: Text('${inMetern(m)}: ${s.text}',
                maxLines: 2, overflow: TextOverflow.ellipsis,
                style: TextStyle(fontWeight: FontWeight.w600, color: farbe.onPrimaryContainer)),
          ),
        Expanded(
          flex: 5,
          child: Karte(
            standort: _pos == null ? null : LatLng(_pos!.lat, _pos!.lon),
            ziel: _ziel == null ? null : LatLng(_ziel!.lat, _ziel!.lon),
            halte: _naheHalte,
            strecken: _strecken,
            ausschnittNr: _ausschnittNr,
            meldungen: _strecken.isEmpty || _gewaehlt >= (_verbindungen?.length ?? 0) ? const [] : _verbindungen![_gewaehlt].verkehr,
            markiert: halt == null ? null : LatLng(halt.ort.lat, halt.ort.lon),
            onAntippen: _karteAngetippt,
            korporationen: Korporationen.instanz.liste,
            onKorporation: _korporationOeffnen,
          ),
        ),
        if (Bummel.instanz.aktiv) ...[
          const UeberSperrbildschirm(child: SizedBox.shrink()), // Runde auch bei gesperrtem Handy sichtbar
          BummelLeiste(
              onWeiter: _ziel?.art == artKorporation ? _bummelWeiter : null,
              onZurueck: Bummel.instanz.zurueckPhase && _ziel?.art != artKorporation ? null : _bummelZurueck,
              onEnde: _bummelEnde),
        ],
        if (halt != null) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 4, 0),
            child: Row(children: [
              Expanded(
                child: Text(halt.ort.name,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.titleSmall),
              ),
              if (halt.abfahrten?.isNotEmpty == true && !halt.rt)
                Text('nur Fahrplan', style: TextStyle(fontSize: 12, color: farbe.outline)),
              LieblingsNadel(halt.ort),
              FavoritStern(halt.ort),
              IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.directions),
                  tooltip: 'Hierhin',
                  onPressed: () => _zielSetzen(halt.ort)),
              IconButton(
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close),
                  tooltip: 'Schließen',
                  onPressed: _haltZu),
            ]),
          ),
          Expanded(
            flex: 6,
            child: HaltAbfahrten(abfahrten: halt.abfahrten, fehler: halt.fehler, onRefresh: _aktualisieren),
          ),
        ] else if (_ziel == null && !Bummel.instanz.aktiv)
          Expanded(
            flex: 6,
            child: HaltFelder(
              naehe: _halteListe(),
              naeheNurFahrplan: _gruppen.isNotEmpty && !_rt,
              onSeite: _aktualisieren,
              onRefresh: _aktualisieren,
              onHierhin: _zielSetzen,
              onHinzufuegen: _lieblingHinzufuegen,
            ),
          )
        else ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Row(children: [
              Text(
                  _ziel == null
                      ? (Bummel.instanz.zurueckPhase ? 'Auf dem Weg zurück' : 'Nächste Häuser')
                      : 'Verbindungen',
                  style: Theme.of(context).textTheme.titleSmall),
              const Spacer(),
              if (_ziel != null && _ziel!.art != artHier) FavoritStern(_ziel!, klein: true),
              if (_ziel != null && (_verbindungen?.any((v) => v.fahrten > 0) ?? false) && !_routeRt)
                Text('nur Fahrplan', style: TextStyle(fontSize: 12, color: farbe.outline)),
            ]),
          ),
          Expanded(flex: 6, child: _ziel == null ? _bummelListe() : _routeListe()),
        ],
      ]),
      ),
    );
  }

  Widget _halteListe() => _hinweis != null && _gruppen.every((g) => g.abfahrten.isEmpty)
      ? Center(child: Text(_hinweis!))
      : RefreshIndicator(
          onRefresh: () => _aktualisieren(standortNeu: true),
          child: ListenableBuilder(
            listenable: Losgehen.instanz,
            builder: (context, _) => ListView(children: [
              if (Losgehen.instanz.plan case final p?) _TerminZeile(p, onTap: () => _terminAlsZiel(p)),
              for (final g in _gruppen) _HaltZeile(g, onTap: () => _haltOeffnen(g.naechster)),
              ..._korporationenListe(),
            ]),
          ),
        );

  /// Die vier nächsten Studentenverbindungen unter den Haltestellen (D-50), nur mit bekanntem Standort.
  List<Widget> _korporationenListe() {
    final p = _pos;
    if (p == null) return const [];
    final nah = Korporationen.instanz.naechste(p.lat, p.lon);
    if (nah.isEmpty) return const [];
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 2),
        child: Text('Studentenverbindungen in der Nähe', style: Theme.of(context).textTheme.titleSmall),
      ),
      for (final (k, m) in nah) KorporationZeile(k, m, onTap: () => _korporationOeffnen(k)),
    ];
  }

  /// Nächster Termin des Losgeh-Weckers als Ziel, mit Ankunft bis Beginn − Puffer.
  void _terminAlsZiel(Losgehplan p) {
    final ziel = p.ziel;
    if (ziel == null) return;
    _zeit = p.termin.beginn.subtract(Duration(minutes: Losgehen.instanz.puffer));
    _ankunft = true;
    _start = null; // der Wecker rechnet vom eigenen Standort
    _zielSetzen(Ort(ziel.art, p.termin.titel, ziel.name, ziel.lat, ziel.lon));
  }

  Widget _routeListe() {
    final v = _verbindungen;
    if (v == null) return const Center(child: CircularProgressIndicator());
    if (v.isEmpty && _langFrage) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(_routeHinweis ?? '', textAlign: TextAlign.center),
            const SizedBox(height: 16),
            FilledButton(onPressed: () => _routeBerechnen(lang: true), child: const Text('Trotzdem genau berechnen')),
          ]),
        ),
      );
    }
    if (v.isEmpty) return Center(child: Text(_routeHinweis ?? 'Keine Verbindung gefunden'));
    return RefreshIndicator(
      onRefresh: _routeBerechnen,
      child: ListView(children: [
        for (final (i, x) in v.indexed) _VerbindungZeile(x, kmh: _tempo.kmh, zuFuss: _tempo.art == 'fuss', bezug: _ankunft || _start != null ? null : _zeit ?? DateTime.now(), gewaehlt: i == _gewaehlt, onTap: () => _details(i),
            onFahren: x.auto && i == _gewaehlt && _zeit == null && _start == null ? () => _fahren(i) : null,
            onAufzeichnen: x.auto || aufIos || !_tempo.messbar || i != _gewaehlt || _zeit != null || _start != null ? null : _zeichnet ? _aufzeichnungBeenden : () => _aufzeichnen(i),
            zeichnet: _zeichnet),
        if (v.any((x) => x.fahrten > 0))
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
            child: OutlinedButton.icon(onPressed: _spaeter, icon: const Icon(Icons.expand_more), label: const Text('Spätere Verbindungen')),
          ),
      ]),
    );
  }
}

class _Feld extends StatelessWidget {
  final String label, text;
  final IconData? icon;
  final VoidCallback? onIcon, onTap;
  final bool leer; // Platzhaltertext blass zeigen
  const _Feld({required this.label, required this.text, this.icon, this.onIcon, this.onTap, this.leer = false});

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(4),
        child: InputDecorator(
          decoration: InputDecoration(
            labelText: label,
            border: const OutlineInputBorder(),
            isDense: true,
            suffixIcon: icon == null ? null : IconButton(icon: Icon(icon), onPressed: onIcon),
          ),
          child: Text(text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: leer ? TextStyle(color: Theme.of(context).colorScheme.outline) : null),
        ),
      );
}

class _HaltZeile extends StatelessWidget {
  final _Gruppe g;
  final VoidCallback onTap;
  const _HaltZeile(this.g, {required this.onTap});

  @override
  Widget build(BuildContext context) {
    final farbe = Theme.of(context).colorScheme;
    final jetzt = DateTime.now();
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text(g.name, style: const TextStyle(fontWeight: FontWeight.w600))),
            Text('${(g.meter / 10).round() * 10} m', style: TextStyle(color: farbe.outline)),
          ]),
          for (final a in g.abfahrten.take(3))
            Padding(padding: const EdgeInsets.only(left: 12, top: 2), child: AbfahrtZeile(a, jetzt)),
        ]),
      ),
    );
  }
}

/// Vorschlag der Bummelrunde: Fahne, Name, Werte, schnellster Weg.
class _VorschlagZeile extends StatelessWidget {
  final Korporation k;
  final double meter;
  final Verbindung? weg;
  final String gast;
  final VoidCallback onTap, onInfo;
  const _VorschlagZeile(this.k, this.meter, this.weg, {required this.gast, required this.onTap, required this.onInfo});

  @override
  Widget build(BuildContext context) {
    final farbe = Theme.of(context).colorScheme;
    final w = weg;
    final min = w == null ? null : w.ankunft.difference(DateTime.now()).inMinutes.clamp(0, 999);
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
        child: Row(children: [
          FarbBand(k.farben),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(k.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
              Text(bummelKurz(k, gast), maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall),
            ]),
          ),
          const SizedBox(width: 8),
          Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Text(min == null ? '${(meter / 10).round() * 10} m' : '$min min', style: const TextStyle(fontWeight: FontWeight.w600)),
            Text(w == null ? 'Luftlinie' : 'an ${_uhr(w.ankunft)} · ${w.artText}', style: TextStyle(fontSize: 12, color: farbe.outline)),
          ]),
          IconButton(icon: const Icon(Icons.info_outline), tooltip: 'Angaben', onPressed: onInfo),
        ]),
      ),
    );
  }
}

String _uhr(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// Kurzfassung nach app-ui.md: 🚶 4 min → 33 Elisenbrunnen 12:41 (+1) → 🚶 2 min → an 13:02 · 1 Umstieg
class _VerbindungZeile extends StatelessWidget {
  final Verbindung v;
  final double kmh; // gewähltes Tempo, für den Hinweis bei knappen Verbindungen
  final bool zuFuss;
  final DateTime? bezug; // ab wann man losgehen kann; null im Ankunftsmodus (kein Gehhinweis)
  final bool gewaehlt;
  final VoidCallback onTap;
  final VoidCallback? onFahren; // gewählte Autoroute: Fahransicht starten
  final VoidCallback? onAufzeichnen; // gewählte Route: aufzeichnen und daraus lernen (D-46)
  final bool zeichnet;
  const _VerbindungZeile(this.v, {required this.kmh, required this.zuFuss, this.bezug, required this.gewaehlt, required this.onTap, this.onFahren, this.onAufzeichnen, this.zeichnet = false});

  @override
  Widget build(BuildContext context) {
    final farbe = Theme.of(context).colorScheme;
    final teile = <InlineSpan>[];
    void pfeil() {
      if (teile.isNotEmpty) teile.add(TextSpan(text: '  →  ', style: TextStyle(color: farbe.outline)));
    }

    for (final a in v.abschnitte) {
      final min = (a.an.difference(a.ab).inSeconds / 60).round();
      if (!a.fahrt) {
        if (min < 1) continue;
        pfeil();
        teile.add(TextSpan(text: '${a.auto ? '🚗' : const {'rad': '🚲', 'eigen': '➡️'}[a.wegArt] ?? '🚶'} $min min'));
        continue;
      }
      pfeil();
      teile.add(TextSpan(
          text: a.linie,
          style: TextStyle(
              fontWeight: FontWeight.w700, color: a.faelltAus || a.entfaellt ? farbe.error : null,
              decoration: a.faelltAus ? TextDecoration.lineThrough : null)));
      teile.add(TextSpan(text: ' ${haltName(a.von?.name ?? '')} ${_uhr(a.ab)}'));
      final vs = a.versp ?? 0;
      if (vs != 0) {
        teile.add(TextSpan(
            text: ' (${vs > 0 ? '+' : ''}$vs)', style: TextStyle(color: vs > 0 ? farbe.error : farbe.primary)));
      }
      if (a.fern || a.eigen) teile.add(TextSpan(text: ' €', style: TextStyle(color: farbe.tertiary)));
      if (a.rad) teile.add(TextSpan(text: ' 🚲€', style: TextStyle(color: farbe.tertiary)));
      if (a.risiko) teile.add(TextSpan(text: ' ⚠', style: TextStyle(color: farbe.error)));
    }

    final kopf = [
      '${_uhr(v.ab)} – ${_uhr(v.ankunft)}',
      '${minuten(v.ankunft.difference(v.ab))} min',
      v.artText,
    ].join(' · ');
    String zahl(double x) => x.toStringAsFixed(x == x.roundToDouble() ? 0 : 1).replaceAll('.', ',');
    final eil = v.eilKmh;
    // Gehhinweis mit Puffer (D-33): nur zu Fuß, nur wenn die Verbindung mit einem Fußweg zum ersten Halt beginnt
    (Color, String)? gehen;
    if (eil == null && zuFuss && bezug != null && v.abschnitte.length >= 2 && !v.abschnitte[0].fahrt && v.abschnitte[1].fahrt) {
      final (w, f) = (v.abschnitte[0], v.abschnitte[1]);
      final weg = w.an.difference(w.ab), frei = (f.abRt ?? f.ab).difference(bezug!);
      final luft = (frei - weg).inMinutes;
      final luftText = luft > 0 ? ' · $luft min Luft' : '';
      gehen = switch (gehHinweis(weg, frei, kmh)) {
        (GehStufe.entspannter, final n) => (farbe.primary, '🌿 Entspannt: ${n < 2 ? 'viel Zeit' : '${zahl(n)} km/h reichen'}$luftText'),
        (GehStufe.normal, _) => (farbe.outline, '🚶 Normales Tempo passt$luftText'),
        (GehStufe.schneller, final n) => (farbe.tertiary, '⚡ Schneller gehen: ${zahl(n)} km/h (sonst ${zahl(kmh)})'),
        null => null,
      };
    }
    final warnung = switch (v.risiko) {
      'anschluss' => 'Anschluss gefährdet',
      'ausfall' => 'Fahrt fällt aus',
      _ => null,
    };

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: gewaehlt ? farbe.primary : Colors.transparent, width: 2),
      ),
      child: InkWell(onTap: onTap, child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text(kopf, style: const TextStyle(fontWeight: FontWeight.w600))),
            if (v.anRt != null && _uhr(v.anRt!) != _uhr(v.an))
              Text('statt ${_uhr(v.an)}', style: TextStyle(fontSize: 12, color: farbe.outline)),
          ]),
          const SizedBox(height: 4),
          Text.rich(TextSpan(children: teile)),
          for (final z in verkehrKurz(v))
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(z, style: TextStyle(fontSize: 13, color: farbe.onSurfaceVariant)),
            ),
          if (eil != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text('⚡ Knapp: nur mit ${zahl(eil)} km/h zum ersten Halt (sonst ${zahl(kmh)}) – sofort los',
                  style: TextStyle(color: farbe.tertiary, fontWeight: FontWeight.w600)),
            ),
          if (gehen != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(gehen.$2, style: TextStyle(color: gehen.$1)),
            ),
          if (warnung != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(warnung, style: TextStyle(color: farbe.error, fontWeight: FontWeight.w600)),
            ),
          if (onFahren != null)
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(onPressed: onFahren, icon: const Icon(Icons.navigation), label: const Text('Start')),
            ),
          if (onAufzeichnen != null)
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: onAufzeichnen,
                icon: Icon(zeichnet ? Icons.stop : Icons.fiber_manual_record),
                label: Text(zeichnet ? 'Aufzeichnung beenden' : 'Start'),
              ),
            ),
        ]),
      )),
    );
  }
}
