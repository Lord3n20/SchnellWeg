// Anzeigenamen aus den Rohnamen der Feeds. AVV-Halte tragen Richtung und Bahnsteig im Namen
// („Würselen Kaninsberg lw -> Haaren“, „Aachen Westbahnhof lw (Li.33) H2“): lw/sw = land-/stadtwärts,
// „-> X“ bzw. „(Li.33)“ = Richtung, H1…H15 bzw. ein Großbuchstabe = Bahnsteig. Die Abfahrten zeigen das Ziel
// ohnehin, also fällt das für die Anzeige weg; die Server-Daten bleiben roh.

final _richtungKlammer = RegExp(r'\s*\((?:\s*Li\.\s*\d+[a-zA-Z]?)?\s*->[^)]*\)'); // auch „(Li.13 -> TURM)“
final _richtung = RegExp(r'\s*->.*$');
final _linie = RegExp(r'\s*\((Li\.\s*)?\d+[a-zA-Z]?\)');
final _lwsw = RegExp(r'\s+(lw|sw)\b');
final _bahnsteig = RegExp(r'\s+(H\d{1,2}|[A-Z])$');
final _leer = RegExp(r'\s{2,}');

String _grund(String s) => s
    .replaceAll(_richtungKlammer, '')
    .replaceAll(_richtung, '')
    .replaceAll(_linie, '')
    .replaceAll(_lwsw, '')
    .replaceAll(_leer, ' ')
    .trim();

/// Haltestellenname ohne Richtung und Bahnsteig.
String haltName(String roh) => _grund(roh).replaceAll(_bahnsteig, '').trim();

final _hBahnsteig = RegExp(r'\s+H\d{1,2}$');

/// Fahrtziel ohne Richtungskürzel, Liniennummer und Bahnsteig (nur „H4“, ein Großbuchstabe kann Teil des Ziels sein).
String zielName(String roh) => _grund(roh).replaceAll(_hBahnsteig, '');

/// Schlüssel zum Zusammenfassen: „Aachen Hbf“ (Bahn) und „Aachen Hauptbahnhof H1“ (Bus) sind derselbe Ort.
String haltSchluessel(String roh) => haltName(roh).toLowerCase().replaceAll(RegExp(r'\bhauptbahnhof\b'), 'hbf');

final _steig = RegExp(r'\s+H(\d{1,2})$|\s+([A-Z])$');

/// Bahnsteig aus dem Rohnamen („… H2“ → „2“, „… B“ → „B“), null wenn keiner drinsteht.
String? bahnsteig(String roh) {
  final m = _steig.firstMatch(_grund(roh));
  return m == null ? null : (m.group(1) ?? m.group(2));
}

const _faltung = {'ä': 'a', 'ö': 'o', 'ü': 'u', 'à': 'a', 'á': 'a', 'â': 'a', 'è': 'e', 'é': 'e', 'ê': 'e',
  'ë': 'e', 'î': 'i', 'ï': 'i', 'ò': 'o', 'ó': 'o', 'ô': 'o', 'ù': 'u', 'ú': 'u', 'û': 'u', 'ß': 'ss'};
final _nichtAscii = RegExp(r'[^\x00-\x7f]');
final _zeichen = RegExp(r'[\s.,;/()\-]+');
final _umschrift = RegExp(r'([aou])e');

/// Vergleichsform für die Suche: klein, ohne Umlaute und Satzzeichen, „ae/oe/ue“ wie „ä/ö/ü“, „hauptbahnhof“ wie
/// „hbf“. Gilt für Namen und Eingabe gleich. SQLite kann das nicht selbst (LIKE kennt Groß/klein nur bei ASCII).
String suchForm(String s) => s
    .toLowerCase()
    .replaceAllMapped(_nichtAscii, (m) => _faltung[m[0]] ?? m[0]!)
    .replaceAllMapped(_umschrift, (m) => m[1]!)
    .replaceAll(_zeichen, ' ')
    .trim()
    .replaceAll('hauptbahnhof', 'hbf');
