// Einstellungen als Menü mit Unterpunkten: Tempo-Profile, Darstellung,
// Losgeh-Wecker, Favoriten, Zugang, App-Update.
import 'package:flutter/material.dart';

import 'aktualisieren.dart';
import 'api.dart';
import 'darstellung.dart';
import 'einstellungen.dart';
import 'favoriten.dart';
import 'losgehen.dart';
import 'plattform.dart';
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

class _Ueberschrift extends StatelessWidget {
  final String text;
  final String? rechts;
  const _Ueberschrift(this.text, {this.rechts});

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Row(children: [
        Expanded(child: Text(text, style: t.textTheme.labelLarge?.copyWith(color: t.colorScheme.primary))),
        if (rechts != null) Text(rechts!, style: t.textTheme.bodySmall),
      ]),
    );
  }
}

String _datum(DateTime d) {
  final l = d.toLocal();
  return '${l.day}.${l.month}.${l.year}';
}
