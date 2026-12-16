// Einstellungen als Menü mit Unterpunkten: Tempo-Profile, Darstellung,
// Losgeh-Wecker, Favoriten, Zugang, App-Update.
import 'package:flutter/material.dart';

import 'aktualisieren.dart';
import 'darstellung.dart';
import 'einstellungen.dart';
import 'favoriten.dart';
import 'losgehen.dart';
import 'plattform.dart';
import 'regionen.dart';
import 'tempo.dart';
import 'tempo_messen.dart';
import 'zugang.dart';

class EinstellungenSeite extends StatefulWidget {
  final TempoProfil tempo;
  final Zugang? zugang;
  final ValueChanged<TempoProfil> tempoGeaendert;
  final ValueChanged<Zugang> zugangGeaendert;

  const EinstellungenSeite({
    super.key,
    required this.tempo,
    required this.zugang,
    required this.tempoGeaendert,
    required this.zugangGeaendert,
  });

  @override
  State<EinstellungenSeite> createState() => _EinstellungenSeiteState();
}

class _EinstellungenSeiteState extends State<EinstellungenSeite> {
  late TempoProfil _tempo = widget.tempo;
  late Zugang? _zugang = widget.zugang;

  Future<void> _tempoAendern() async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const TempoSeite()));
    final p = await Tempo.laden();
    if (!mounted || p.gleich(_tempo)) return;
    setState(() => _tempo = p);
    widget.tempoGeaendert(p);
  }

  Future<void> _zugangAendern() async {
    final z = await Navigator.of(context).push<Zugang>(MaterialPageRoute(builder: (_) => Einstellungen(alt: _zugang)));
    if (z == null || !mounted) return;
    setState(() => _zugang = z);
    widget.zugangGeaendert(z);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Einstellungen')),
      body: ListView(children: [
        _Punkt(
          icon: _tempo.icon,
          titel: 'Profile',
          unter: '${_tempo.anzeige} · ${tempoText(_tempo.kmh)}',
          onTap: _tempoAendern,
        ),
        ListenableBuilder(
          listenable: Darstellung.instanz,
          builder: (context, _) => _Punkt(
            icon: Icons.contrast,
            titel: 'Darstellung',
            unter: Darstellung.instanz.text,
            onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DarstellungSeite())),
          ),
        ),
        if (!aufIos) ListenableBuilder(
          listenable: Losgehen.instanz,
          builder: (context, _) => _Punkt(
            icon: Icons.alarm,
            titel: 'Losgeh-Wecker',
            unter: Losgehen.instanz.an ? 'an · ${Losgehen.instanz.vorlauf} min vorher' : 'aus',
            onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const LosgehSeite())),
          ),
        ),
        _Punkt(
          icon: Icons.star_outline,
          titel: 'Favoriten',
          unter: 'sortieren, Ordner anlegen',
          onTap: () => favoritenOrdnen(context),
        ),
        _Punkt(
          icon: Icons.map_outlined,
          titel: 'Kartenregionen',
          unter: 'welche Gegenden der Server zeichnen kann',
          onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const RegionenSeite())),
        ),
        _Punkt(
          icon: Icons.key,
          titel: 'Zugang',
          unter: _zugang?.basis.host ?? 'nicht eingerichtet',
          onTap: _zugangAendern,
        ),
        if (!aufIos) ListenableBuilder(
          listenable: Aktualisieren.instanz,
          builder: (context, _) => _Punkt(
            icon: Icons.system_update,
            titel: 'App-Update',
            unter: Aktualisieren.instanz.text,
            onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AktualisierenSeite())),
          ),
        ),
      ]),
    );
  }
}

/// Kartenregionen des Servers (D-58): Status, Fortschritt, Knopf zum Laden. Fragt nur, solange sie offen ist.
class RegionenSeite extends StatefulWidget {
  const RegionenSeite({super.key});

  @override
  State<RegionenSeite> createState() => _RegionenSeiteState();
}

class _RegionenSeiteState extends State<RegionenSeite> {
  bool _beobachtet = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final sichtbar = TickerMode.of(context);
    if (sichtbar != _beobachtet) {
      _beobachtet = sichtbar;
      sichtbar ? Regionen.instanz.beobachten() : Regionen.instanz.loslassen();
    }
  }

  @override
  void dispose() {
    if (_beobachtet) Regionen.instanz.loslassen();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Kartenregionen')),
      body: ListenableBuilder(
        listenable: Regionen.instanz,
        builder: (context, _) {
          final reg = Regionen.instanz;
          final l = [...reg.liste]..sort((a, b) => a.id == 'uebersicht' ? -1 : b.id == 'uebersicht' ? 1 : a.name.compareTo(b.name));
          if (l.isEmpty) {
            return Center(
              child: reg.fehler == null
                  ? const CircularProgressIndicator()
                  : Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(reg.fehler == 'zertifikat' ? 'Zugang abgelehnt' : 'Server nicht erreichbar'),
                      TextButton(onPressed: reg.holen, child: const Text('Erneut versuchen')),
                    ]),
            );
          }
          return RefreshIndicator(
            onRefresh: reg.holen,
            child: ListView(children: [
              const Padding(
                padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Text('Die Karte zeichnet der Server. Fehlt ihm eine Gegend, kannst du sie hier nachladen; '
                    'auf dem Handy wird dafür nichts gespeichert.'),
              ),
              for (final r in l)
                ListTile(
                  leading: Icon(switch (r.status) {
                    'da' => Icons.check_circle_outline,
                    'fehler' => Icons.error_outline,
                    'laedt' || 'wartet' => Icons.cloud_download_outlined,
                    _ => Icons.cloud_off_outlined,
                  }),
                  title: Text(r.name),
                  subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(regionText(r)),
                    if (r.status == 'laedt')
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: LinearProgressIndicator(value: r.fortschritt),
                      ),
                  ]),
                  trailing: r.status == 'fehlt' || r.status == 'fehler'
                      ? TextButton(onPressed: () => reg.laden(r.id), child: const Text('Laden'))
                      : null,
                ),
            ]),
          );
        },
      ),
    );
  }
}

class _Punkt extends StatelessWidget {
  final IconData icon;
  final String titel, unter;
  final VoidCallback onTap;
  const _Punkt({required this.icon, required this.titel, required this.unter, required this.onTap});

  @override
  Widget build(BuildContext context) => ListTile(
        leading: Icon(icon),
        title: Text(titel),
        subtitle: Text(unter),
        trailing: const Icon(Icons.chevron_right),
        onTap: onTap,
      );
}
