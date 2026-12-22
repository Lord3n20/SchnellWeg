// Einstellseite eines Homescreen-Widgets (D-65). Kotlin (WidgetEinstellen) startet dafür den Einstieg widgetKonfig.
import 'package:flutter/material.dart';

import 'abfahrten.dart' show halteOrt, bahnsteigeVon;
import 'api.dart';
import 'darstellung.dart';
import 'favoriten.dart';
import 'halte_db.dart';
import 'namen.dart';
import 'widget_daten.dart';

Future<void> widgetKonfig() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Darstellung.instanz.laden();
  await Favoriten.instanz.laden();
  final id = await widgetKanal.invokeMethod<int>('id') ?? 0;
  final k = await konfigLaden(id);
  const saat = Color(0xFF00549F);
  final d = Darstellung.instanz;
  runApp(
    MaterialApp(
      theme: ThemeData(colorSchemeSeed: saat),
      darkTheme: d.custom ? customThema(d.farben) : dunklesThema(saat, oled: d.oled),
      themeMode: d.themenModus,
      home: WidgetSeite(
        k,
        favoriten: Favoriten.instanz.liste,
        suchen: _halteSuchen,
        speichern: () async {
          await konfigSpeichern(id, k);
          await widgetsAktualisieren();
          await widgetKanal.invokeMethod('fertig');
        },
      ),
    ),
  );
}

Future<List<Ort>> _halteSuchen(String q) async {
  final treffer = await (await HalteDb.oeffnen()).suchen(q);
  final namen = <String>{};
  return [
    for (final h in treffer)
      if (namen.add(haltSchluessel(h.name))) halteOrt(h, bahnsteigeVon(h, treffer)),
  ].take(8).toList();
}

class WidgetSeite extends StatefulWidget {
  final WidgetKonfig k;
  final List<Ort> favoriten;
  final Future<List<Ort>> Function(String) suchen;
  final Future<void> Function() speichern;
  const WidgetSeite(this.k, {super.key, required this.favoriten, required this.suchen, required this.speichern});

  @override
  State<WidgetSeite> createState() => _WidgetSeiteState();
}

class _WidgetSeiteState extends State<WidgetSeite> {
  WidgetKonfig get k => widget.k;
  List<Ort> _treffer = const [];

  Widget _ueberschrift(String t) => Padding(
    padding: const EdgeInsets.only(top: 20, bottom: 8),
    child: Text(t, style: Theme.of(context).textTheme.titleSmall),
  );

  Widget _wahl<T>(Map<T, String> werte, T wert, void Function(T) setzen) => Wrap(
    spacing: 8,
    children: [
      for (final e in werte.entries)
        ChoiceChip(label: Text(e.value), selected: e.key == wert, onSelected: (_) => setState(() => setzen(e.key))),
    ],
  );

  Future<void> _sucheHalt(String q) async {
    final t = q.trim().length < 2 ? const <Ort>[] : await widget.suchen(q);
    if (mounted) setState(() => _treffer = t);
  }

  bool _gleich(Ort a, Ort b) => a.name == b.name && a.lat == b.lat && a.lon == b.lon;

  @override
  Widget build(BuildContext context) {
    final halt = k.modus == WidgetModus.halt, ziele = k.modus == WidgetModus.ziele || k.modus == WidgetModus.auto;
    return Scaffold(
      appBar: AppBar(title: const Text('Widget einrichten')),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: widget.speichern,
        icon: const Icon(Icons.check),
        label: const Text('Speichern'),
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 96),
          children: [
            _ueberschrift('Inhalt'),
            _wahl(
              const {
                WidgetModus.auto: 'Automatisch',
                WidgetModus.route: 'Aktive Route',
                WidgetModus.ziele: 'Schnellziele',
                WidgetModus.halt: 'Abfahrten',
              },
              k.modus,
              (m) => k.modus = m,
            ),
            if (k.modus == WidgetModus.auto) const Text('Unterwegs die aktive Route, sonst deine Schnellziele.'),
            if (ziele) ...[
              _ueberschrift('Ziele'),
              if (widget.favoriten.isEmpty) const Text('Noch keine Favoriten: in der App mit dem Stern anlegen.'),
              if (widget.favoriten.isNotEmpty)
                const Text('Nichts angehakt: Zuhause, Uni und Arbeit aus den Favoriten.'),
              for (final o in widget.favoriten)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(o.name),
                  value: k.ziele.any((z) => _gleich(z, o)),
                  onChanged: (an) =>
                      setState(() => an == true ? k.ziele.add(o) : k.ziele.removeWhere((z) => _gleich(z, o))),
                ),
            ],
            if (halt) ...[
              _ueberschrift('Haltestelle'),
              Wrap(
                spacing: 8,
                children: [
                  ChoiceChip(
                    label: const Text('Nächste'),
                    selected: k.halt == null,
                    onSelected: (_) => setState(() => k.halt = null),
                  ),
                  if (k.halt != null) ChoiceChip(label: Text(k.halt!.name), selected: true, onSelected: (_) {}),
                ],
              ),
              TextField(
                decoration: const InputDecoration(labelText: 'Feste Haltestelle suchen'),
                onChanged: _sucheHalt,
              ),
              for (final o in _treffer)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(o.name),
                  onTap: () => setState(() {
                    k.halt = o;
                    _treffer = const [];
                  }),
                ),
              _ueberschrift('Filter'),
              _wahl(
                const {Verkehrsmittel.alle: 'Alle', Verkehrsmittel.bus: 'Nur Bus', Verkehrsmittel.bahn: 'Nur Bahn'},
                k.mittel,
                (m) => k.mittel = m,
              ),
              TextFormField(
                initialValue: k.linien,
                decoration: const InputDecoration(labelText: 'Nur diese Linien (z. B. 33, RE1)'),
                onChanged: (t) => k.linien = t,
              ),
              TextFormField(
                initialValue: k.richtung,
                decoration: const InputDecoration(labelText: 'Nur Richtung (Teil des Fahrtziels)'),
                onChanged: (t) => k.richtung = t,
              ),
            ],
            _ueberschrift('Zeilen: ${k.zeilen}'),
            Slider(
              value: k.zeilen.toDouble(),
              min: 1,
              max: maxWidgetZeilen.toDouble(),
              divisions: maxWidgetZeilen - 1,
              onChanged: (v) => setState(() => k.zeilen = v.round()),
            ),
            _ueberschrift('Angaben'),
            Wrap(
              spacing: 8,
              children: [
                for (final e in widgetFelder.entries)
                  FilterChip(
                    label: Text(e.value),
                    selected: k.felder.contains(e.key),
                    onSelected: (an) => setState(() => an ? k.felder.add(e.key) : k.felder.remove(e.key)),
                  ),
              ],
            ),
            _ueberschrift('Schrift'),
            _wahl(const {0: 'Klein', 1: 'Normal', 2: 'Groß'}, k.groesse, (g) => k.groesse = g),
            _ueberschrift('Farbe'),
            _wahl(const {'system': 'Wie das System', 'hell': 'Hell', 'dunkel': 'Dunkel'}, k.farbe, (f) => k.farbe = f),
            _ueberschrift('Deckkraft des Hintergrunds: ${k.deckkraft} %'),
            Slider(
              value: k.deckkraft.toDouble(),
              max: 100,
              divisions: 20,
              onChanged: (v) => setState(() => k.deckkraft = v.round()),
            ),
          ],
        ),
      ),
    );
  }
}
