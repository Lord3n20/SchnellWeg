import 'package:flutter/material.dart';

import 'darstellung.dart';
import 'losgehen.dart' as losgehen;
import 'start.dart';
import 'widget_daten.dart';
import 'widget_seite.dart' as widget_seite;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Darstellung.instanz.laden();
  runApp(const SchnellWeg());
}

/// Hintergrund-Einstieg des Losgeh-Weckers (muss in der Hauptbibliothek liegen, damit die Engine ihn findet).
@pragma('vm:entry-point')
Future<void> losgehNachrechnen() => losgehen.losgehNachrechnen();

/// Homescreen-Widgets im Hintergrund neu rechnen (SchnellWidget.kt).
@pragma('vm:entry-point')
Future<void> widgetNachrechnen() async {
  WidgetsFlutterBinding.ensureInitialized();
  await widgetsAktualisieren();
  await widgetKanal.invokeMethod('fertig');
}

/// Einstellseite eines Widgets (WidgetEinstellen).
@pragma('vm:entry-point')
Future<void> widgetKonfig() => widget_seite.widgetKonfig();

class SchnellWeg extends StatelessWidget {
  const SchnellWeg({super.key});

  @override
  Widget build(BuildContext context) {
    const saat = Color(0xFF00549F); // RWTH-Blau
    final d = Darstellung.instanz;
    return ListenableBuilder(
      listenable: d,
      builder: (context, _) => MaterialApp(
        title: 'SchnellWeg',
        theme: ThemeData(colorSchemeSeed: saat),
        darkTheme: d.custom ? customThema(d.farben) : dunklesThema(saat, oled: d.oled),
        themeMode: d.themenModus,
        navigatorObservers: [seitenBeobachter],
        home: const Start(),
      ),
    );
  }
}
