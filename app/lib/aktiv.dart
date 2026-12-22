// Aktive Route auf der Startseite: die gespeicherte Reise (reise.dart), auch im Funkloch und nach einem Neustart,
// mit Stand. Solange die App vorne ist, alle 30 s neue Zeiten je Fahrt. Dazu die Umstiegs-Warnung mit Alternative.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import 'api.dart';
import 'aussteigen.dart';
import 'details.dart';
import 'kacheln.dart';
import 'losgehen.dart';
import 'namen.dart';
import 'plattform.dart';
import 'reise.dart';

String _uhr(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

typedef HalteHolen = Future<Map<String, Halt>> Function(Iterable<String>);

/// Alle Halte, die [v] braucht.
Iterable<String> _ids(Verbindung v) => [
      for (final a in v.abschnitte) ...[?a.von?.id, ?a.nach?.id, ...a.halte]
    ];

/// Frische Zeiten für die noch nicht beendeten Fahrten; was nicht antwortet, behält den alten Stand.
Future<Reise> auffrischen(Reise r, Api api, DateTime jetzt) async {
  final fahrten = <String, MitFahrt>{};
  await Future.wait([
    for (final a in r.v.abschnitte)
      if (a.fahrt && a.tripId.isNotEmpty && (a.anRt ?? a.an).add(const Duration(minutes: 30)).isAfter(jetzt))
        api.mitfahrt(tripId: a.tripId).then((l) {
          for (final f in l) {
            fahrten[f.tripId] = f;
          }
        }).catchError((_) {}),
  ]);
  return r.mit(fahrten, jetzt);
}

/// Die erste Verbindung ab dem gefährdeten Halt, die nicht wieder die verpasste Fahrt nimmt.
Future<Verbindung?> alternative(Api api, Umstieg u, Ort ziel, HalteHolen halteHolen) async {
  final id = u.von.nach?.id;
  if (id == null) return null;
  final h = (await halteHolen([id]))[id];
  if (h == null) return null;
  final (l, _) = await api.route(h.lat, h.lon, ziel.lat, ziel.lon, ab: u.ankunft);
  final passt = l
      .where((v) => !v.ab.isBefore(u.ankunft) && !v.abschnitte.any((a) => a.fahrt && a.tripId == u.nach.tripId))
      .toList()
    ..sort((a, b) => a.ankunft.compareTo(b.ankunft));
  return passt.firstOrNull;
}

/// Warnt vor dem ersten Umstieg von [v], der nicht sicher klappt, und zeigt die nächste Alternative.
class UmstiegWarnung extends StatefulWidget {
  final Verbindung v;
  final Ort ziel;
  final Api? api;
  final HalteHolen halteHolen;
  const UmstiegWarnung({super.key, required this.v, required this.ziel, required this.api, required this.halteHolen});

  @override
  State<UmstiegWarnung> createState() => _UmstiegWarnungState();
}

class _UmstiegWarnungState extends State<UmstiegWarnung> {
  String _fuer = ''; // wofür [_alt] gesucht wurde
  Verbindung? _alt;

  Future<void> _suchen(Umstieg u) async {
    final fuer = '${u.nach.tripId}@${u.ankunft.millisecondsSinceEpoch}';
    final api = widget.api;
    if (fuer == _fuer || api == null) return;
    _fuer = fuer;
    try {
      final v = await alternative(api, u, widget.ziel, widget.halteHolen);
      if (mounted && _fuer == fuer) setState(() => _alt = v);
    } catch (_) {
      _fuer = ''; // Funkloch: beim nächsten Stand wieder
    }
  }

  Future<void> _nehmen(Verbindung alt) async {
    final halte = await widget.halteHolen(_ids(alt));
    await Reise(alt, widget.ziel, halte, DateTime.now()).speichern();
    if (mounted) Navigator.of(context).popUntil((r) => r.isFirst);
  }

  @override
  Widget build(BuildContext context) {
    final u = umstiegsProblem(widget.v);
    if (u == null) return const SizedBox.shrink();
    unawaited(_suchen(u));
    final farbe = Theme.of(context).colorScheme;
    final wo = haltName(u.von.nach?.name ?? '');
    final alt = _alt;
    String? altText;
    if (alt != null) {
      final linien = [for (final a in alt.abschnitte) if (a.fahrt) a.linie].join(', ');
      altText = 'Alternative: ab ${_uhr(alt.ab)}, an ${_uhr(alt.ankunft)}${linien.isEmpty ? ' zu Fuß' : ' mit $linien'}';
    }
    return Card(
      color: farbe.errorContainer,
      margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: ListTile(
        dense: true,
        leading: Icon(Icons.warning_amber, color: farbe.onErrorContainer),
        title: Text(
          u.weg ? 'Anschluss ${u.nach.linie} in $wo wird verpasst' : 'Umstieg in $wo zur ${u.nach.linie} wird knapp',
          style: TextStyle(color: farbe.onErrorContainer, fontWeight: FontWeight.w600),
        ),
        subtitle: altText == null ? null : Text(altText, style: TextStyle(color: farbe.onErrorContainer)),
        trailing: alt == null ? null : TextButton(onPressed: () => _nehmen(alt), child: const Text('Nehmen')),
      ),
    );
  }
}

typedef Vorlader = Future<void> Function(Api api, List<List<(double, double)>> wege, int s);

Future<void> kachelnVorladen(Api api, List<List<(double, double)>> wege, int s) {
  Kacheln.instanz.start(api);
  return Kacheln.instanz.vorladen(wege, s);
}

class ReiseKarte extends StatefulWidget {
  final Api? api;
  final HalteHolen halteHolen;
  final LatLng? Function() standort;
  final Vorlader vorladen;
  const ReiseKarte({super.key, required this.api, required this.halteHolen, required this.standort, this.vorladen = kachelnVorladen});

  @override
  State<ReiseKarte> createState() => _ReiseKarteState();
}

class _ReiseKarteState extends State<ReiseKarte> with WidgetsBindingObserver {
  Timer? _timer;
  bool _laeuft = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Reise.aktuell.addListener(_vorladen);
    Reise.laden().then((_) => _auffrischen());
    Losgehen.instanz.laden(); // Vorlauf der Los-Meldung
    _takten();
  }

  void _takten() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 30), (_) => _auffrischen());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) {
      _takten();
      _auffrischen();
    } else if (s == AppLifecycleState.paused || s == AppLifecycleState.hidden) {
      _timer?.cancel();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    Reise.aktuell.removeListener(_vorladen);
    _timer?.cancel();
    super.dispose();
  }

  String _vorgeladen = '';

  /// Kartenkacheln der aktiven Route einmal je Route vorab holen.
  void _vorladen() {
    final r = Reise.aktuell.value, api = widget.api;
    if (r == null || api == null || !mounted) return;
    final route = '${r.ziel.lat},${r.ziel.lon} ${r.v.ab} ${r.v.an}';
    if (route == _vorgeladen) return;
    _vorgeladen = route;
    unawaited(widget.vorladen(
      api,
      [for (final s in _stand(r).strecken) [for (final p in s.punkte) (p.latitude, p.longitude)]],
      MediaQuery.devicePixelRatioOf(context) >= 1.5 ? 2 : 1,
    ));
  }

  Future<void> _auffrischen() async {
    final r = Reise.aktuell.value, api = widget.api;
    if (r == null || _laeuft) return;
    if (r.vorbei(DateTime.now())) return Reise.beenden();
    if (api == null) return;
    _laeuft = true;
    try {
      final neu = await auffrischen(r, api, DateTime.now());
      if (!identical(neu, r) && identical(Reise.aktuell.value, r)) {
        unawaited(erinnerungZeiten(neu.v, neu.halte));
        await neu.speichern();
      }
      if (!aufIos) await reiseWeckerNachstellen();
    } finally {
      _laeuft = false;
    }
  }

  DetailStand _stand(Reise r) {
    final ziel = LatLng(r.ziel.lat, r.ziel.lon);
    final hier = widget.standort();
    final erster = [for (final a in r.v.abschnitte) ?r.halte[a.von?.id]].firstOrNull;
    final start = hier ?? (erster == null ? ziel : LatLng(erster.lat, erster.lon));
    return DetailStand(r.v, r.halte, streckenBauen(r.v, r.halte, start, ziel), hier, zeiten: r.zeiten, stand: r.stand);
  }

  Future<void> _oeffnen(Reise r) async {
    final stand = ValueNotifier(_stand(r));
    void neu() {
      final x = Reise.aktuell.value;
      if (x != null) stand.value = _stand(x);
    }

    Reise.aktuell.addListener(neu);
    try {
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => Details(
          stand: stand,
          zielName: r.ziel.name,
          ziel: LatLng(r.ziel.lat, r.ziel.lon),
          warnung: (v) => UmstiegWarnung(v: v, ziel: r.ziel, api: widget.api, halteHolen: widget.halteHolen),
        ),
      ));
    } finally {
      Reise.aktuell.removeListener(neu);
    }
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Reise?>(
        valueListenable: Reise.aktuell,
        builder: (context, r, _) {
          if (r == null) return const SizedBox.shrink();
          final erste = r.v.abschnitte.where((a) => a.fahrt).firstOrNull;
          final ab = erste == null
              ? 'Los ${_uhr(r.v.ab)}'
              : '${erste.linie} ab ${_uhr(erste.abRt ?? erste.ab)} ${haltName(erste.von?.name ?? '')}'
                  '${erste.faelltAus ? ' · fällt aus' : ''}';
          return Column(mainAxisSize: MainAxisSize.min, children: [
            Card(
              margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: ListTile(
                dense: true,
                leading: const Icon(Icons.route),
                title: Text('Aktive Route nach ${r.ziel.name}', maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text('$ab\nAnkunft ${_uhr(r.v.ankunft)} · Stand ${_uhr(r.stand)}'),
                trailing: const IconButton(icon: Icon(Icons.close), tooltip: 'Route beenden', onPressed: Reise.beenden),
                onTap: () => _oeffnen(r),
              ),
            ),
            UmstiegWarnung(v: r.v, ziel: r.ziel, api: widget.api, halteHolen: widget.halteHolen),
          ]);
        },
      );
}
