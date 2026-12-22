// Detailansicht einer Verbindung: Karte mit genau dieser Verbindung, darunter Schritt für Schritt
// Fußwege (Dauer, Länge) und Fahrten (Einstieg mit Bahnsteig, alle Halte unterwegs, Ausstieg hervorgehoben).
// Halt-Namen kommen aus der lokalen SQLite; Zeiten je Zwischenhalt liefert der Server nicht.
// Die Glocke oben startet die Ausstiegs-Erinnerung (aussteigen.dart). Die Seite erscheint auch über dem
// Sperrbildschirm (sperrbildschirm.dart). Frischt die Startseite die Verbindung auf (alle 10 s, D-54), zeigt die Seite
// den neuen Stand.
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:latlong2/latlong.dart';

import 'api.dart';
import 'aussteigen.dart';
import 'halte_db.dart';
import 'karte.dart';
import 'losgehen.dart';
import 'namen.dart';
import 'plattform.dart';
import 'schnellzugriff.dart';
import 'sperrbildschirm.dart';
import 'verkehr.dart';

String _uhr(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// Was die Detailseite zeigt; die Startseite ersetzt es, wenn sie die Verbindung auffrischt.
class DetailStand {
  final Verbindung v;
  final Map<String, Halt> halte; // alle Halte der Verbindung aus der SQLite
  final List<Strecke> strecken;
  final LatLng? standort;
  final Map<String, dynamic> zeiten; // wie Reise.zeiten: Zeiten je Halt, soweit bekannt
  final DateTime? stand; // gesetzt bei der gespeicherten Reise: von wann die Zeiten sind
  const DetailStand(this.v, this.halte, this.strecken, this.standort, {this.zeiten = const {}, this.stand});
}

/// Verbindung als Linien für die Karte: Halte aus der SQLite. Fußwege folgen der Wegform vom Server (sonst gerade),
/// Fahrten verbinden ihre Halte der Reihe nach (Linienverlauf liefert keiner der Feeds).
List<Strecke> streckenBauen(Verbindung v, Map<String, Halt> halte, LatLng start, LatLng ende) {
  LatLng? punkt(HaltRef? h, LatLng sonst) {
    if (h == null) return sonst;
    final x = halte[h.id];
    return x == null ? null : LatLng(x.lat, x.lon);
  }

  final strecken = <Strecke>[];
  for (final a in v.abschnitte) {
    final von = punkt(a.von, start), nach = punkt(a.nach, ende);
    if (von == null || nach == null || von == nach) continue;
    if (a.fahrt) {
      final unterwegs = [for (final id in a.halte) ?halte[id]].map((h) => LatLng(h.lat, h.lon)).toList();
      final punkte = unterwegs.length >= 2 ? unterwegs : [von, nach];
      strecken.add(Strecke(punkte, false, a.linie,
          zwischen: punkte.length > 2 ? punkte.sublist(1, punkte.length - 1) : const []));
    } else {
      final form = [for (final (lat, lon) in polyline(a.form)) LatLng(lat, lon)];
      // Losgelaufen oder gespeicherte Route: die Wegform beginnt am alten Start, kein Strich vom Standort dorthin zurück.
      final weg = a.von == null && form.isNotEmpty && const Distance()(von, form.first) > 100;
      strecken.add(Strecke([if (!weg) von, ...form, nach], !a.auto, a.auto ? 'Auto' : ''));
    }
  }
  return strecken;
}

class Details extends StatelessWidget {
  final ValueListenable<DetailStand> stand;
  final String zielName;
  final LatLng? ziel;
  final Widget Function(Verbindung)? warnung; // Umstiegs-Warnung (aktiv.dart)
  const Details({super.key, required this.stand, required this.zielName, required this.ziel, this.warnung});

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<DetailStand>(
        valueListenable: stand,
        builder: (context, s, _) => _seite(context, s),
      );

  Widget _seite(BuildContext context, DetailStand s) {
    final DetailStand(:v, :halte, :strecken, :standort, :zeiten) = s;
    return UeberSperrbildschirm(child: Scaffold(
      appBar: AppBar(
        title: Text('${_uhr(v.ab)} – ${_uhr(v.ankunft)} · ${minuten(v.ankunft.difference(v.ab))} min'),
        actions: [
          IconButton(icon: const Icon(Icons.share), tooltip: 'Teilen', onPressed: () => teilen(verbindungText(v, zielName))),
          if (!aufIos) LosgehKnopf(zielName: zielName),
          if (v.fahrten > 0 && !aufIos) ErinnerungKnopf(v: v, halte: halte),
        ],
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(20),
          child: Padding(
            padding: const EdgeInsets.only(left: 16, bottom: 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                s.stand == null ? v.artText : '${v.artText} · Stand ${_uhr(s.stand!)}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ),
        ),
      ),
      body: Column(children: [
        Expanded(
          flex: 4,
          child: Karte(standort: standort, ziel: ziel, strecken: strecken, meldungen: v.verkehr),
        ),
        Expanded(
          flex: 6,
          child: ListView(padding: const EdgeInsets.symmetric(vertical: 8), children: [
            if (warnung != null) warnung!(v),
            VerkehrListe(v),
            for (final (i, a) in v.abschnitte.indexed)
              if (a.fahrt)
                _Fahrt(a, halte, zeiten[a.tripId] as List?)
              else if (a.an.difference(a.ab).inSeconds >= 30 || a.form.isNotEmpty)
                _Fuss(a, ziel: i == v.abschnitte.length - 1 ? zielName : null),
            for (final a in v.abschnitte)
              if (a.schritte.isNotEmpty)
                ExpansionTile(title: Text('Wegbeschreibung (${a.schritte.length} Schritte)'), children: [
                  for (final s in a.schritte)
                    ListTile(
                      dense: true,
                      title: Text(s.text),
                      trailing: s.m == 0 ? null : Text(s.m < 1000 ? '${s.m} m' : '${(s.m / 1000).toStringAsFixed(1).replaceAll('.', ',')} km'),
                    ),
                ]),
            _Zeile(
              icon: Icons.place,
              farbe: Theme.of(context).colorScheme.error,
              titel: 'Ankunft $zielName',
              zeit: _uhr(v.ankunft),
              fett: true,
            ),
          ]),
        ),
      ]),
    ));
  }
}

/// Bahnsteig in Klammern hinter dem Namen, wenn der Feed einen trägt.
String _mitSteig(HaltRef h) {
  final s = bahnsteig(h.name);
  return s == null ? haltName(h.name) : '${haltName(h.name)}  ·  Steig $s';
}

class _Fuss extends StatelessWidget {
  final Abschnitt a;
  final String? ziel; // letzter Fußweg: zum Ziel statt zur Haltestelle
  const _Fuss(this.a, {this.ziel});

  @override
  Widget build(BuildContext context) {
    final min = (a.an.difference(a.ab).inSeconds / 60).round();
    final punkte = polyline(a.form);
    var meter = 0.0;
    for (var i = 1; i < punkte.length; i++) {
      meter += entfernung(punkte[i - 1].$1, punkte[i - 1].$2, punkte[i].$1, punkte[i].$2);
    }
    final wohin = a.nach != null ? 'zu ${_mitSteig(a.nach!)}' : 'zu ${ziel ?? 'Ziel'}';
    final laenge = meter > 0 ? ' · ${meter < 1000 ? '${(meter / 10).round() * 10} m' : '${(meter / 100).round() / 10} km'.replaceAll('.', ',')}' : '';
    return _Zeile(
      icon: a.auto
          ? Icons.directions_car
          : switch (a.wegArt) { 'rad' => Icons.directions_bike, 'eigen' => Icons.arrow_forward, _ => Icons.directions_walk },
      farbe: Theme.of(context).colorScheme.outline,
      titel: '${a.auto ? 'Fahren' : 'Gehen'} $wohin',
      unter: '${min < 1 ? '< 1' : min} min$laenge',
      zeit: _uhr(a.ab),
    );
  }
}

class _Fahrt extends StatefulWidget {
  final Abschnitt a;
  final Map<String, Halt> halte;
  final List? zeiten;
  const _Fahrt(this.a, this.halte, this.zeiten);

  @override
  State<_Fahrt> createState() => _FahrtState();
}

class _FahrtState extends State<_Fahrt> {
  bool _offen = false;

  @override
  Widget build(BuildContext context) {
    final a = widget.a, farbe = Theme.of(context).colorScheme, linie = linienFarbe(a.linie);
    // Halte zwischen Ein- und Ausstieg (Server liefert Einstieg … Ausstieg)
    final unterwegs = a.halte.length > 2 ? a.halte.sublist(1, a.halte.length - 1) : const <String>[];
    final um = <String, String>{
      for (final h in (widget.zeiten ?? const []).cast<Map>())
        h['id'] as String: _uhr(DateTime.parse((h['ab_rt'] ?? h['ab']) as String).toLocal())
    };
    final namen = [
      for (final id in unterwegs) '${um[id] == null ? '' : '${um[id]}  '}${haltName(widget.halte[id]?.name ?? '?')}'
    ];
    final anzahl = a.halte.length >= 2 ? a.halte.length - 1 : null; // Halte bis zum Ausstieg
    final vs = a.versp ?? 0;
    final vsAn = a.anRt == null ? 0 : (a.anRt!.difference(a.an).inSeconds / 60).round();

    String verspText(int m) => m == 0 ? '' : ' (${m > 0 ? '+' : ''}$m)';

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      _Zeile(
        icon: Icons.directions_bus,
        farbe: linie,
        titel: 'Einsteigen ${a.von == null ? '' : _mitSteig(a.von!)}',
        zeit: '${_uhr(a.ab)}${verspText(vs)}',
        zeitFarbe: vs > 0 ? farbe.error : (vs < 0 ? farbe.primary : null),
        fett: true,
      ),
      Padding(
        padding: const EdgeInsets.only(left: 56, right: 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text.rich(TextSpan(children: [
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(color: linie, borderRadius: BorderRadius.circular(4)),
                child: Text(a.linie, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
              ),
            ),
            TextSpan(text: '  Richtung ${zielName(a.ziel)}'),
            if (a.fern) TextSpan(text: '  · Fernverkehr €', style: TextStyle(color: farbe.tertiary)),
            if (a.eigen) TextSpan(text: '  · eigenes Ticket €', style: TextStyle(color: farbe.tertiary)),
            if (a.rad) TextSpan(text: '  · Fahrradticket nötig', style: TextStyle(color: farbe.tertiary)),
          ])),
          if (a.faelltAus) Text('Fahrt fällt aus', style: TextStyle(color: farbe.error, fontWeight: FontWeight.w600)),
          if (a.entfaellt) Text('Halt entfällt', style: TextStyle(color: farbe.error, fontWeight: FontWeight.w600)),
          if (a.risiko) Text('Anschluss gefährdet', style: TextStyle(color: farbe.error, fontWeight: FontWeight.w600)),
          if (anzahl != null)
            InkWell(
              onTap: namen.isEmpty ? null : () => setState(() => _offen = !_offen),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(children: [
                  Text('$anzahl ${anzahl == 1 ? 'Halt' : 'Halte'} · ${minuten(a.an.difference(a.ab))} min',
                      style: TextStyle(color: farbe.outline)),
                  if (namen.isNotEmpty) Icon(_offen ? Icons.expand_less : Icons.expand_more, color: farbe.outline),
                ]),
              ),
            ),
          if (_offen)
            for (final n in namen)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(children: [
                  Container(width: 8, height: 8, decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: linie, width: 2))),
                  const SizedBox(width: 8),
                  Expanded(child: Text(n)),
                ]),
              ),
          if (!_offen && namen.isNotEmpty)
            Text('davor: ${namen.last}', style: TextStyle(fontSize: 13, color: farbe.onSurfaceVariant)),
        ]),
      ),
      _Zeile(
        icon: Icons.logout,
        farbe: linie,
        titel: 'Aussteigen ${a.nach == null ? '' : _mitSteig(a.nach!)}',
        zeit: '${_uhr(a.an)}${verspText(vsAn)}',
        zeitFarbe: vsAn > 0 ? farbe.error : (vsAn < 0 ? farbe.primary : null),
        fett: true,
      ),
    ]);
  }
}

class _Zeile extends StatelessWidget {
  final IconData icon;
  final Color farbe;
  final String titel, zeit;
  final String? unter;
  final Color? zeitFarbe;
  final bool fett;
  const _Zeile({
    required this.icon,
    required this.farbe,
    required this.titel,
    required this.zeit,
    this.unter,
    this.zeitFarbe,
    this.fett = false,
  });

  @override
  Widget build(BuildContext context) => ListTile(
        dense: true,
        leading: Icon(icon, color: farbe),
        title: Text(titel, style: fett ? const TextStyle(fontWeight: FontWeight.w600) : null),
        subtitle: unter == null ? null : Text(unter!),
        trailing: Text(zeit, style: TextStyle(fontWeight: FontWeight.w600, color: zeitFarbe)),
      );
}
