// Ziel wählen: Haltestellen sucht das Handy in der eigenen SQLite, Adressen und Orte fragt es bei /v1/search
// (Suchtext nur im Body), RWTH-Gebäude live bei RWTH Maps (D-18). Alles parallel; Haltestellen oben, weil sofort da.
// Ohne Eingabe stehen die Favoriten da (Ordner aufklappbar) und darüber „Bummelrunde“ (D-51: Filter wählen, dann
// gibt die Suche Art „bummel“ zurück und die Startseite wechselt in den Modus);
// jeder Treffer hat einen Stern. Studentenverbindungen sucht das Handy in der eigenen Liste (korporationen.dart).
import 'dart:async';

import 'package:flutter/material.dart';

import 'api.dart';
import 'bummel.dart';
import 'favoriten.dart';
import 'haeufig.dart';
import 'halte_db.dart';
import 'korporationen.dart';
import 'namen.dart';
import 'rwth.dart';
import 'standort.dart';

const _warten = Duration(milliseconds: 250);
final _osmTag = RegExp(r'^[a-z_]+$'); // Orte ohne Adresse tragen als Detail nur ihren OSM-Typ („charging_station“)

class ZielSuche extends StatefulWidget {
  final Api api;
  final HalteDb db;
  final Position? nahe; // schon bekannter Standort der Startseite (spart den GPS-Start)
  final String hinweis; // Platzhalter im Suchfeld
  final bool mitBummel; // Eintrag „Bummelrunde“ (nur bei der Zielwahl der Startseite)
  const ZielSuche(
      {super.key, required this.api, required this.db, this.nahe, this.hinweis = 'Ziel: Haltestelle, Adresse, Ort …', this.mitBummel = true});

  @override
  State<ZielSuche> createState() => _ZielSucheState();
}

class _ZielSucheState extends State<ZielSuche> {
  final _feld = TextEditingController();
  Timer? _timer;
  int _nr = 0; // verwirft Antworten auf veraltete Eingaben
  List<Ort> _halte = [], _orte = [], _gebaeude = [], _korps = [];
  String? _fehler;
  bool _laeuft = false;
  Position? _nahe;

  @override
  void initState() {
    super.initState();
    Favoriten.instanz.laden();
    Haeufig.instanz.laden();
    Korporationen.instanz.laden();
    _nahe = widget.nahe; // für die Adresssuche: nahe Treffer zuerst
    if (_nahe == null) {
      Standort.holen().then((p) {
        if (mounted) setState(() => _nahe = p);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _feld.dispose();
    super.dispose();
  }

  void _eingabe(String q) {
    setState(() {}); // Favoriten und häufig Gesuchtes passen sofort
    _timer?.cancel();
    _timer = Timer(_warten, () => _suchen(q));
  }

  Future<void> _suchen(String q) async {
    final nr = ++_nr;
    if (q.trim().length < 2) {
      return setState(() {
        _halte = [];
        _orte = [];
        _gebaeude = [];
        _korps = [];
        _fehler = null;
      });
    }
    setState(() {
      _laeuft = true;
      _korps = [for (final k in Korporationen.instanz.suchen(q)) k.ort];
    });
    // Alle drei gleichzeitig: die Server-Suche wartet nicht mehr auf die SQLite
    widget.db.suchen(q, lat: _nahe?.lat, lon: _nahe?.lon).then((halte) {
      if (nr == _nr && mounted) setState(() => _halte = haltTreffer(halte));
    });
    rwthSuche(q).then((g) {
      if (nr == _nr && mounted) setState(() => _gebaeude = g);
    });
    try {
      final orte = await widget.api.suche(q, nahe: _nahe);
      if (nr != _nr || !mounted) return;
      setState(() {
        _orte = orte;
        _fehler = null;
      });
    } on ApiFehler catch (e) {
      if (nr == _nr && mounted) setState(() => _fehler = 'Adresssuche nicht erreichbar ($e)');
    } finally {
      if (nr == _nr && mounted) setState(() => _laeuft = false);
    }
  }

  static IconData _icon(String art) => switch (art) {
        'halt' => Icons.directions_bus,
        'gebaeude' => Icons.school_outlined,
        'adresse' => Icons.home_outlined,
        'strasse' => Icons.add_road,
        'ort' => Icons.location_city,
        artKorporation => Icons.flag_outlined,
        _ => Icons.place_outlined,
      };

  Widget _favZeile(Ort o) => ListTile(
        leading: Icon(Icons.star, color: Colors.amber.shade700),
        title: Text(o.name),
        subtitle: o.detail.isEmpty || _osmTag.hasMatch(o.detail) ? null : Text(o.detail),
        onTap: () => Navigator.of(context).pop(o),
        onLongPress: () => favoritBearbeiten(context, o),
      );

  @override
  Widget build(BuildContext context) {
    // Gebäude vom Server nur, wenn die Live-Abfrage sie nicht schon hat (oder ausgefallen ist)
    final live = {for (final g in _gebaeude) g.name};
    final orte = _orte.where((o) => o.art != 'gebaeude' || !live.contains(o.name));
    final nachNr = RegExp(r'^\d{3,4}[a-zA-Z]?$').hasMatch(_feld.text.trim()); // „1010“: Gebäude zuerst
    final treffer = nachNr ? [..._gebaeude, ..._halte, ..._korps, ...orte] : [..._halte, ..._korps, ..._gebaeude, ...orte];
    return Scaffold(
      appBar: AppBar(
        title: TextField(
          controller: _feld,
          autofocus: true,
          decoration: InputDecoration(hintText: widget.hinweis, border: InputBorder.none),
          textInputAction: TextInputAction.search,
          onChanged: _eingabe,
          onSubmitted: _suchen,
        ),
        // Immer dieselbe Leiste, nur der Balken wechselt: ein wechselndes `bottom` baut das Suchfeld neu auf, dann
        // verbindet sich die Tastatur neu und springt z. B. von den Ziffern zurück auf Buchstaben.
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(2),
          child: _laeuft ? const LinearProgressIndicator(minHeight: 2) : const SizedBox(height: 2),
        ),
      ),
      body: ListenableBuilder(
        listenable: Listenable.merge([Favoriten.instanz, Haeufig.instanz]),
        builder: (context, _) {
          final vorschlaege = Haeufig.instanz.vorschlaege(DateTime.now(), _nahe,
              q: _feld.text, favoriten: Favoriten.instanz.liste, nurZiele: !widget.mitBummel);
          final oben = HaeufigListe(vorschlaege, onWahl: (o) => Navigator.of(context).pop(o));
          return ListView(children: [
          if (_fehler != null) ListTile(leading: const Icon(Icons.cloud_off), title: Text(_fehler!)),
          if (_feld.text.trim().length >= 2) oben,
          if (_feld.text.trim().length < 2) ...[
            if (widget.mitBummel)
            ListTile(
              leading: const Icon(Icons.sports_bar_outlined),
              title: const Text('Bummelrunde'),
              subtitle: Text(Bummel.instanz.aktiv ? 'läuft – zurück zur Runde' : 'von Haus zu Haus, mit Filtern'),
              onTap: () async {
                final nav = Navigator.of(context);
                final los = Bummel.instanz.aktiv ||
                    await nav.push<bool>(MaterialPageRoute(
                            builder: (_) => BummelStart(api: widget.api, db: widget.db, nahe: _nahe))) ==
                        true;
                if (los && mounted) nav.pop(Ort(artBummel, 'Bummelrunde', '', 0, 0));
              },
            ),
            oben,
            for (final o in Favoriten.instanz.oben)
              if (!vorschlaege.any((v) => v.start == null && istOrt(v.ziel, o))) _favZeile(o),
            for (final (name, orte) in Favoriten.instanz.ordner)
              ExpansionTile(
                leading: const Icon(Icons.folder_outlined),
                title: Text(name),
                subtitle: Text(orte.length == 1 ? '1 Favorit' : '${orte.length} Favoriten'),
                childrenPadding: const EdgeInsets.only(left: 24),
                children: [for (final o in orte) _favZeile(o)],
              ),
            if (Favoriten.instanz.eintraege.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.swap_vert),
                title: const Text('Favoriten ordnen'),
                onTap: () => favoritenOrdnen(context),
              ),
          ],
          for (final o in treffer)
            if (!vorschlaege.any((v) => v.start == null && istOrt(v.ziel, o)))
              ListTile(
                leading: Icon(_icon(o.art)),
                title: Text(o.name),
                subtitle: o.detail.isEmpty || _osmTag.hasMatch(o.detail) ? null : Text(o.detail),
                trailing: FavoritStern(o),
                onTap: () => Navigator.of(context).pop(o),
              ),
          ]);
        },
      ),
    );
  }
}

/// Bahnsteige gleichen Namens zu einem Treffer, Koordinate = Mittelpunkt (wie die Liste auf der Startseite). Gleiche
/// Namen weiter als 1 km auseinander sind verschiedene Orte. Reihenfolge wie [halte], höchstens [n] Treffer.
List<Ort> haltTreffer(List<Halt> halte, {int n = 8}) {
  final gruppen = <List<Halt>>[];
  final jeName = <String, List<List<Halt>>>{};
  for (final h in halte) {
    final gleiche = jeName.putIfAbsent(haltSchluessel(h.name), () => []);
    final i = gleiche.indexWhere((g) => entfernung(g.first.lat, g.first.lon, h.lat, h.lon) < 1000);
    if (i >= 0) {
      gleiche[i].add(h);
    } else {
      final g = [h];
      gleiche.add(g);
      gruppen.add(g);
    }
  }
  return [
    for (final g in gruppen.take(n))
      Ort('halt', haltName(g.first.name), 'Haltestelle', g.map((h) => h.lat).reduce((a, b) => a + b) / g.length,
          g.map((h) => h.lon).reduce((a, b) => a + b) / g.length)
  ];
}
