#!/usr/bin/env bash
# Befehl bis zu viermal versuchen (Maven Central antwortet CI-Läufern zeitweise mit 429), Pause 1, 2, 4 Minuten.
for versuch in 1 2 3; do
  "$@" && exit 0
  echo "::warning::Versuch $versuch gescheitert, neuer in $((60 << (versuch - 1))) s"
  sleep $((60 << (versuch - 1)))
done
"$@"
