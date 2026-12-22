#!/bin/bash
# Veröffentlicht die App fürs Selbstupdate (D-42). Gebaut wird nicht lokal, sondern von GitHub (Workflow app.yml,
# Tag app-v<version>, signiert, mit Tests und APK-Prüfung). Dieses Skript setzt den Tag, wartet auf den Lauf, lässt den
# Server die APK holen und legt sie mit version.json auf den Server. Vorher: in app/pubspec.yaml die Zahl nach dem + erhöhen und in
# app/neu.txt kurz schreiben, was das Update ändert (die App zeigt es vor der Installation), committen und pushen.
# Aufruf: SCHNELLWEG_SSH="ssh -i <schlüssel> <nutzer>@<host>" SCHNELLWEG_APP_DIR=<ordner> scripts/app-release.sh
# Braucht git, gh (angemeldet), jq und curl; auf dem Server curl und python3. Die vorige APK bleibt zum Zurückrollen liegen.
set -euo pipefail
ssh_cmd=${SCHNELLWEG_SSH:?SCHNELLWEG_SSH fehlt}
ziel=${SCHNELLWEG_APP_DIR:?SCHNELLWEG_APP_DIR fehlt}
cd "$(dirname "$0")/.."

zeile=$(sed -n 's/^version: //p' app/pubspec.yaml)
version=${zeile%+*} code=${zeile#*+} tag=app-v${zeile%+*}
hinweis=$(cat app/neu.txt 2>/dev/null || true)
[ -n "$hinweis" ] || { echo "app/neu.txt fehlt oder ist leer: kurz beschreiben, was das Update ändert"; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "Arbeitsbaum nicht sauber: erst committen"; exit 1; }
git fetch -q origin
[ "$(git rev-parse HEAD)" = "$(git rev-parse '@{u}')" ] || { echo "HEAD ist nicht gepusht"; exit 1; }
alt=$($ssh_cmd "sudo cat '$ziel/version.json' 2>/dev/null" | jq -r '.code // empty' 2>/dev/null || true)
if [ -n "$alt" ] && [ "$code" -le "$alt" ]; then
  echo "Code $code ist nicht größer als der auf dem Server ($alt): app/pubspec.yaml erhöhen"; exit 1
fi

if ! git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null; then
  git tag -m "App $version" "$tag" && git push -q origin "$tag"
fi
[ "$(git rev-parse "$tag^{commit}")" = "$(git rev-parse HEAD)" ] || { echo "$tag zeigt nicht auf HEAD"; exit 1; }

echo "Warte auf den Build von $tag auf GitHub …"
lauf=
for _ in $(seq 60); do
  lauf=$(gh run list --workflow app.yml --event push --limit 20 --json databaseId,headBranch \
    --jq ".[] | select(.headBranch == \"$tag\") | .databaseId" | head -1)
  [ -n "$lauf" ] && break
  sleep 5
done
[ -n "$lauf" ] || { echo "Kein Workflow-Lauf für $tag gefunden"; exit 1; }
gh run watch "$lauf" --exit-status --interval 20 >/dev/null || { echo "Build fehlgeschlagen: gh run view $lauf --log-failed"; exit 1; }

# Der Server holt die APK selbst: über die kurzlebige, signierte Adresse des Artefakts (ohne Token dort).
repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
read -r id digest < <(gh api "repos/$repo/actions/runs/$lauf/artifacts" \
  --jq ".artifacts[] | select(.name == \"schnellweg-$tag\") | \"\(.id) \(.digest)\"")
[ -n "${id:-}" ] || { echo "Artefakt schnellweg-$tag fehlt"; exit 1; }
url=$(curl -s -o /dev/null -w '%{redirect_url}' -H @<(echo "Authorization: Bearer $(gh auth token)") \
  "https://api.github.com/repos/$repo/actions/artifacts/$id/zip")
[ -n "$url" ] || { echo "Keine Download-Adresse von GitHub"; exit 1; }

sha=$($ssh_cmd "sudo mkdir -p '$ziel' && t=\$(mktemp -d) && curl -sfL -o \$t/a.zip '$url' &&
  echo '${digest#sha256:}  '\$t/a.zip | sha256sum -c --quiet >&2 &&
  python3 -c 'import sys,zipfile; zipfile.ZipFile(sys.argv[1]).extract(\"app-release.apk\", sys.argv[2])' \$t/a.zip \$t &&
  sudo install -m 644 \$t/app-release.apk '$ziel/schnellweg-$code.apk' && sha256sum \$t/app-release.apk; rm -rf \$t" | cut -d' ' -f1)
[ ${#sha} = 64 ] || { echo "APK nicht auf den Server geholt"; exit 1; }
jq -nc --arg v "$version" --argjson c "$code" --arg s "$sha" --arg h "$hinweis" \
  '{version:$v, code:$c, sha256:$s, hinweis:$h}' |
  $ssh_cmd "sudo tee '$ziel/version.json.neu' >/dev/null && sudo mv '$ziel/version.json.neu' '$ziel/version.json'"
$ssh_cmd "cd '$ziel' && ls -t schnellweg-*.apk | tail -n +3 | sudo xargs -r rm --"
echo "Bereit: $version (Code $code), $sha"
