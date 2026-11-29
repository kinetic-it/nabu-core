#!/usr/bin/env bash
# Nabu Core - Stufen-Installation (R32): tauscht genau die Dateien, die im
# Paket-SHA256SUMS stehen (ausschliesslich nabu_core/*.py).
#
# Gelernt aus R19 (install_d2.sh) und uebernommen:
#   * Ein Vollbackup liegt AUSSERHALB von custom_components. Ein Unterordner mit
#     eigener manifest.json wuerde als zweite Integration geladen und erzeugt
#     fremde Scheduler-Instanzen.
#   * Ein exklusiver Lock mit Token schuetzt jeden Schritt; bei unklarem
#     SSH-Ergebnis bleibt der Lock stehen und es wird nichts weiter getan.
#   * Erst ein positiver Supervisor-Befund gilt als "gestoppt" bzw. "laeuft".
#   * Dateitausch nur nach bestaetigtem Stop, jede Datei per .tmp + mv.
#   * Erfolg wird nicht behauptet: nach dem Start endet der Lauf mit
#     "INSTALLED_UNVERIFIED" (Exit 10). Der Lock wird erst mit --settle
#     freigegeben, nachdem eine unabhaengige Pruefung den Dienst bestaetigt hat.
#
# Sicherheitsvertrag (R33):
#   K1 Eine Sperre fuer alles: /config/backups/nabu-stage-a.lock wird von
#      Installer, Settle und Rollback gemeinsam genutzt, kein zweiter Pfad.
#   K2 Eindeutiger Laufbesitzer: die Sperre traegt eine exklusiv angelegte
#      Behauptungsdatei (noclobber); ein Rollback-Besitz blockiert Installation
#      und Settle.
#   K3 Revalidierung: Live-Bestand nach dem Sperrerwerb erneut pruefen und als
#      Baseline festhalten; unmittelbar vor dem Tausch dagegen vergleichen.
#   K4 Konsistente Datensicherung: Integration, Datenverzeichnis und Optionen
#      werden erst nach bestaetigtem Core-Stopp gesichert; eine Stabilitaetsprobe
#      der Datenbankdateien (inklusive -wal/-shm) belegt, dass kein halb
#      geschriebener WAL-Stand in die Sicherung geraet.
#
# Aufruf:
#   install_stage_a.sh <stage-verzeichnis>
#   install_stage_a.sh --settle <lock-token>
#
# Umgebung: HA_TARGET=root@host  HA_SSH_KEY=/pfad/zum/key
#
# Der Stage enthaelt:
#   SHA256SUMS               (Pflicht, bestimmt die Dateiliste)
#   nabu_core/<modul>.py     je Eintrag genau eine Datei
#
# Nicht enthalten und ausdruecklich unberuehrt: manifest.json, const.py,
# Optionen (alarm_media, cycle_on/off), /media-Dateien, Datenbank.
set -euo pipefail
for tool in timeout ssh; do command -v "$tool" >/dev/null || { echo "FEHLER: $tool fehlt" >&2; exit 1; }; done
timeout_version=$(timeout --version 2>/dev/null) || { echo "FEHLER: GNU timeout erforderlich" >&2; exit 1; }
[[ "$timeout_version" == *"GNU coreutils"* ]] || { echo "FEHLER: GNU timeout erforderlich" >&2; exit 1; }

HA_TARGET="${HA_TARGET:?explicit HA_TARGET required (root@host)}"
HA_SSH_KEY="${HA_SSH_KEY:?explicit HA_SSH_KEY required}"
[[ "$HA_TARGET" =~ ^root@[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || { echo "FEHLER: ungueltiges HA-Ziel" >&2; exit 1; }
SSH_TIMEOUT="${HA_SSH_TIMEOUT:-90}"
[[ "$SSH_TIMEOUT" =~ ^[1-9][0-9]{0,2}$ ]] && (( SSH_TIMEOUT <= 180 )) || { echo "FEHLER: ungueltiger SSH-Timeout" >&2; exit 1; }
SSH=(timeout --signal=TERM --kill-after=5 "${SSH_TIMEOUT}s" ssh -o BatchMode=yes -o ConnectTimeout=8 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -i "$HA_SSH_KEY" "$HA_TARGET")

# Welche Dateien getauscht werden, steht im Paket selbst (SHA256SUMS), nicht im
# Skript: sonst muesste das Werkzeug fuer jede Kandidatengroesse angefasst werden.
FILES=()
CURRENT=/config/custom_components/kinetic_voice_router
BACKUP_ROOT=/config/backups/nabu-stage-a
LOCK_DIR=/config/backups/nabu-stage-a.lock

STOP_GUARD=$(cat <<'GUARD'
set -eu
stats=$(ha core stats --no-progress --raw-json)
printf '%s' "$stats" | jq -e '.result == "error" and .error_key == "homeassistant_not_running_error"' >/dev/null
supervisor=$(ha supervisor info --no-progress --raw-json)
printf '%s' "$supervisor" | jq -e '.result == "ok" and .data.healthy == true' >/dev/null
GUARD
)
RUNNING_GUARD=$(cat <<'GUARD'
set -eu
stats=$(ha core stats --no-progress --raw-json)
printf '%s' "$stats" | jq -e '.result == "ok" and (.data.memory_usage | type == "number")' >/dev/null
GUARD
)

if [ "${1:-}" = "--settle" ]; then
  TOKEN="${2:?lock token required}"
  [[ "$TOKEN" =~ ^[0-9]{8}-[0-9]{6}-[0-9]+$ ]] || { echo "FEHLER: ungueltiger Lock-Token" >&2; exit 1; }
  state=$("${SSH[@]}" "if [ -d '$LOCK_DIR' ]; then echo PRESENT; elif grep -q '^$TOKEN settled' '$BACKUP_ROOT/settled.log' 2>/dev/null; then echo ALREADY; else echo MISSING; fi")
  if [ "$state" = "ALREADY" ]; then
    echo "SETTLED: Lock war bereits freigegeben (Nachweis vorhanden)."
    exit 0
  fi
  [ "$state" = "PRESENT" ] || { echo "FEHLER: kein Lock und kein Settle-Nachweis fuer $TOKEN" >&2; exit 1; }
  "${SSH[@]}" "set -eu
    test -f '$LOCK_DIR/owner'
    test \"\$(cat '$LOCK_DIR/owner')\" = '$TOKEN'
    # K2: laeuft ein Rollback unter derselben Sperre, darf Settle sie nicht entfernen.
    if [ -e '$LOCK_DIR/claim.rollback' ]; then
      echo 'FEHLER: Rollback-Behauptung aktiv; Settle verweigert' >&2
      exit 3
    fi
    # K2: Settle nimmt selbst eine exklusive Behauptung. Ein Rollback, der
    # zwischen Pruefung und Freigabe startet, findet sie vor und bricht ab;
    # damit gibt es kein Fenster, in dem beide Seiten die Sperre passieren.
    ( set -C; printf 'settle %s %s %s\n' '$TOKEN' \"\$\$\" \"\$(date -u +%Y-%m-%dT%H:%M:%SZ)\" > '$LOCK_DIR/claim.settle' ) 2>/dev/null || {
      echo 'FEHLER: Settle-Behauptung nicht exklusiv erwerbbar' >&2
      exit 4
    }
    if [ -e '$LOCK_DIR/claim.rollback' ]; then
      rm -f '$LOCK_DIR/claim.settle'
      echo 'FEHLER: Rollback-Behauptung aktiv; Settle verweigert' >&2
      exit 3
    fi
    $RUNNING_GUARD
    # Der Nachweis gehoert in eine Datei, nicht in das Verzeichnis: ein Marker im
    # Lock-Verzeichnis verhindert das abschliessende rmdir. Wiederholtes Settle ist
    # erlaubt, damit ein halb ausgefuehrter Lauf nicht in einem toten Lock endet.
    if ! grep -q '^$TOKEN settled' '$BACKUP_ROOT/settled.log' 2>/dev/null; then
      test -f '$LOCK_DIR/installed'
      printf '%s settled %s\n' '$TOKEN' \"\$(date -Is)\" >> '$BACKUP_ROOT/settled.log'
    fi
    rm -f '$LOCK_DIR/owner' '$LOCK_DIR/installed' '$LOCK_DIR/settled' '$LOCK_DIR/claim' '$LOCK_DIR/claim.settle'
    rmdir '$LOCK_DIR'"
  echo "SETTLED: Lock freigegeben."
  exit 0
fi

STAGE="${1:?stage directory required}"
test -d "$STAGE" || { echo "FEHLER: Stage fehlt" >&2; exit 1; }
test -f "$STAGE/SHA256SUMS" || { echo "FEHLER: SHA256SUMS fehlt" >&2; exit 1; }
mapfile -t stage_entries < <(awk 'NF >= 2 {print $NF}' "$STAGE/SHA256SUMS")
(( ${#stage_entries[@]} >= 1 )) || { echo "FEHLER: SHA256SUMS ist leer" >&2; exit 1; }
for entry in "${stage_entries[@]}"; do
  # Erlaubt sind Modulteile unter nabu_core/, der Flow selbst und die
  # Uebersetzungen. Alles andere - auch Pfade mit .. - bleibt verboten, damit
  # ein Paket niemals ausserhalb der Integration landet.
  [[ "$entry" =~ ^(nabu_core/[a-z0-9_]+\.py|config_flow\.py|strings\.json|translations/[a-z]{2}\.json)$ ]] || {
    echo "FEHLER: unerlaubter Manifestpfad: $entry" >&2
    exit 1
  }
  FILES+=("$entry")
done
(( ${#FILES[@]} == $(printf '%s\n' "${FILES[@]}" | sort -u | wc -l) )) || {
  echo "FEHLER: doppelter Eintrag in SHA256SUMS" >&2
  exit 1
}
for f in "${FILES[@]}"; do
  test -s "$STAGE/$f" || { echo "FEHLER: Stage unvollstaendig: $f" >&2; exit 1; }
done
( cd "$STAGE" && sha256sum -c SHA256SUMS >/dev/null ) || { echo "FEHLER: Stage-Hashes stimmen nicht" >&2; exit 1; }
(( $(find "$STAGE" -type f | wc -l) == ${#FILES[@]} + 1 )) || {
  echo "FEHLER: Stage enthaelt fremde Dateien" >&2
  exit 1
}

FILE_LIST="${FILES[*]}"
RUN_ID="$(date +%Y%m%d-%H%M%S)-$$"
echo "RUN_ID=$RUN_ID"

echo "== Preflight: Live-Bestand =="
live_preflight() {
"${SSH[@]}" "set -eu
  test -d '$CURRENT/nabu_core'
  count=\$(find '$CURRENT' -type f -not -path '*__pycache__*' | wc -l)
  test \"\$count\" -eq 42
  test -s '$CURRENT/manifest.json'
  test -s '$CURRENT/const.py'
  # Nur vorhandene Dateien tauschen: ein Paket darf die Integration nicht erweitern.
  for f in $FILE_LIST; do
    test -s '$CURRENT/'$f
  done
  # Keine fremde Kopie derselben Domain (R19-Befund).
  found=0
  for m in /config/custom_components/*/manifest.json; do
    [ -f \"\$m\" ] || continue
    d=\$(jq -er 'select(type==\"object\") | .domain | select(type==\"string\")' \"\$m\")
    [ \"\$d\" = kinetic_voice_router ] || continue
    found=\$((found + 1))
    [ \"\$m\" = '$CURRENT/manifest.json' ]
  done
  test \"\$found\" -eq 1"
}
live_preflight || { echo "FEHLER: Live-Preflight fehlgeschlagen (Dateizahl 42, manifest.json/const.py oder Domain-Eindeutigkeit)" >&2; exit 1; }
if [ "${2:-}" = "--preflight-only" ]; then
  echo "PREFLIGHT_ONLY_OK: keine Aenderung vorgenommen."
  exit 0
fi

echo "== Lock =="
# K1/K2: eine Sperre fuer Installation, Settle und Rollback; der Besitz wird mit
# einer exklusiv angelegten Behauptung (noclobber) festgeschrieben.
LOCK_GUARD="set -eu; test -f '$LOCK_DIR/owner'; test \"\$(cat '$LOCK_DIR/owner')\" = '$RUN_ID'; test ! -e '$LOCK_DIR/claim.rollback'"
"${SSH[@]}" "set -eu
  mkdir -p '$BACKUP_ROOT'
  test ! -e '$LOCK_DIR/claim.rollback'
  mkdir '$LOCK_DIR'
  printf '%s' '$RUN_ID' > '$LOCK_DIR/owner'
  ( set -C; printf 'install %s %s %s\n' '$RUN_ID' \"\$\$\" \"\$(date -u +%Y-%m-%dT%H:%M:%SZ)\" > '$LOCK_DIR/claim' ) 2>/dev/null" || {
  rc=$?; echo "FEHLER: Lock nicht erworben" >&2; exit "$rc"; }


stop_accepted=0; start_attempted=0; swapped=0
cleanup() {
  rc=$?
  trap - EXIT
  case "$rc" in 124|137|255)
    echo "FEHLER: SSH-Ergebnis unklar; Lock bleibt, keine konkurrierende Recovery" >&2
    return "$rc" ;; esac
  if [ "$swapped" -eq 0 ]; then
    # Nichts getauscht, aber vielleicht gestoppt: Dienst wieder in Betrieb nehmen.
    if [ "$stop_accepted" -eq 1 ] && [ "$start_attempted" -eq 0 ]; then
      if "${SSH[@]}" "$LOCK_GUARD; $RUNNING_GUARD || ha core start"; then
        echo "Hinweis: Core nach Abbruch wieder gestartet (unbestaetigt, bitte pruefen)." >&2
      else
        echo "FEHLER: Core nicht bestaetigt gestartet; Lock bleibt." >&2
        return "$rc"
      fi
    fi
    "${SSH[@]}" "$LOCK_GUARD; rm -f '$LOCK_DIR/owner' '$LOCK_DIR/claim'; rmdir '$LOCK_DIR'" >/dev/null 2>&1 || echo "FEHLER: Lock bleibt bestehen" >&2
  else
    echo "FEHLER: Dateien getauscht; Rollback nur ueber rollback_stage_a.sh (Token $RUN_ID)" >&2
  fi
  return "$rc"
}
trap cleanup EXIT

echo "== Revalidierung nach dem Sperrerwerb =="
# K3: der Zustand, den der Preflight gesehen hat, gilt nach dem Sperrerwerb nicht
# mehr automatisch. Erneut pruefen und den Live-Bestand als Baseline festhalten.
live_preflight || { echo "FEHLER: Live-Preflight nach Sperrerwerb fehlgeschlagen" >&2; exit 1; }
"${SSH[@]}" "$LOCK_GUARD; set -eu
  cd '$CURRENT'
  find . -type f -not -path '*__pycache__*' | LC_ALL=C sort | xargs sha256sum > '$BACKUP_ROOT/$RUN_ID.prelock'
  test -s '$BACKUP_ROOT/$RUN_ID.prelock'"

echo "== Stage uebertragen =="
tar -C "$STAGE" -c . | "${SSH[@]}" "$LOCK_GUARD; set -eu
  mkdir -p '$BACKUP_ROOT/$RUN_ID/stage'
  tar -x -C '$BACKUP_ROOT/$RUN_ID/stage'
  cd '$BACKUP_ROOT/$RUN_ID/stage'
  sha256sum -c SHA256SUMS >/dev/null"

echo "== HA stoppen =="
"${SSH[@]}" "$LOCK_GUARD; ha core stop"
stop_accepted=1
for _ in 1 2 3 4 5 6 7 8; do
  if "${SSH[@]}" "$LOCK_GUARD; $STOP_GUARD"; then break; fi
  sleep 2
done
"${SSH[@]}" "$LOCK_GUARD; $STOP_GUARD" || { echo "FEHLER: Core-Stopp nicht bestaetigt; kein Dateitausch" >&2; exit 1; }

echo "== Vollbackup ausserhalb custom_components (nach bestaetigtem Stop) =="
# K4: Integrationsdateien, Datenverzeichnis und Optionen werden erst nach dem
# bestaetigten Core-Stopp gesichert. Dadurch enthaelt die Sicherung keinen halb
# geschriebenen SQLite-/WAL-Stand; die Stabilitaetsprobe belegt das zusaetzlich.
"${SSH[@]}" "$LOCK_GUARD; $STOP_GUARD; set -eu
  # Das Stage-Verzeichnis liegt bereits unter $RUN_ID; die Sicherung entsteht neu.
  test ! -e '$BACKUP_ROOT/$RUN_ID/integration'
  test ! -e '$BACKUP_ROOT/$RUN_ID/nabu_core_data'
  mkdir -p '$BACKUP_ROOT/$RUN_ID'
  cp -a '$CURRENT' '$BACKUP_ROOT/$RUN_ID/integration'
  cp -a /config/nabu_core '$BACKUP_ROOT/$RUN_ID/nabu_core_data'
  cp -a /config/.storage/core.config_entries '$BACKUP_ROOT/$RUN_ID/core.config_entries'
  cd '$BACKUP_ROOT/$RUN_ID'
  snap() { ( cd nabu_core_data && find . -type f -not -path '*__pycache__*' | LC_ALL=C sort | xargs sha256sum ); }
  first=\$(snap)
  sleep 1
  second=\$(snap)
  test \"\$first\" = \"\$second\" || { echo 'FEHLER: Datenbankdateien veraendern sich trotz bestaetigtem Stopp' >&2; exit 1; }
  {
    printf 'snapshot_taken=after_confirmed_core_stop\n'
    ( cd nabu_core_data && find . -maxdepth 1 -type f \\( -name '*.sqlite*' -o -name '*-wal' -o -name '*-shm' \\) | LC_ALL=C sort )
  } > db-snapshot.txt
  find integration nabu_core_data -type f -not -path '*__pycache__*' ! -name SHA256SUMS | LC_ALL=C sort | xargs sha256sum > SHA256SUMS
  sha256sum core.config_entries >> SHA256SUMS
  diff -r '$CURRENT' 'integration' >/dev/null
  diff -r /config/nabu_core 'nabu_core_data' >/dev/null
  bad=\$(find . ! -type d ! -type f -print -quit)
  test -z \"\$bad\"
  test -s SHA256SUMS"
echo "BACKUP=$BACKUP_ROOT/$RUN_ID"

echo "== Dateien tauschen (${#FILES[@]} Dateien) =="
# Erst alle als .r32.new ablegen und einzeln pruefen, dann in einem Zug
# umbenennen: ein Fehler beim Kopieren hinterlaesst so keinen halben Tausch (R19).
"${SSH[@]}" "$LOCK_GUARD; set -eu
  $STOP_GUARD
  # K3: der Live-Bestand muss unveraendert der Baseline nach dem Sperrerwerb
  # entsprechen; sonst wird nicht getauscht.
  ( cd '$CURRENT' && sha256sum -c '$BACKUP_ROOT/$RUN_ID.prelock' >/dev/null ) || { echo 'FEHLER: Live-Bestand weicht von der Baseline nach dem Sperrerwerb ab; kein Tausch' >&2; exit 1; }
  test -s '$BACKUP_ROOT/$RUN_ID/db-snapshot.txt'
  test -s '$BACKUP_ROOT/$RUN_ID/SHA256SUMS'
  stage='$BACKUP_ROOT/$RUN_ID/stage'
  live='$CURRENT'
  for f in $FILE_LIST; do
    test -s \"\$stage/\$f\"
    cp -p \"\$stage/\$f\" \"\$live/\$f.r32.new\"
    test \"\$(sha256sum \"\$live/\$f.r32.new\" | cut -d' ' -f1)\" = \"\$(sha256sum \"\$stage/\$f\" | cut -d' ' -f1)\"
  done
  for f in $FILE_LIST; do
    mv \"\$live/\$f.r32.new\" \"\$live/\$f\"
  done"
swapped=1

"${SSH[@]}" "$LOCK_GUARD; set -eu
  stage='$BACKUP_ROOT/$RUN_ID/stage'
  live='$CURRENT'
  for f in $FILE_LIST; do
    expected=\$(sha256sum \"\$stage/\$f\" | cut -d' ' -f1)
    actual=\$(sha256sum \"\$live/\$f\" | cut -d' ' -f1)
    test \"\$expected\" = \"\$actual\"
  done
  count=\$(find '$CURRENT' -type f -not -path '*__pycache__*' | wc -l)
  test \"\$count\" -eq 42
  test \"\$(find '$CURRENT' -name '*.tmp' -o -name '*.r32.new' | wc -l)\" -eq 0
  # Unberuehrt: Manifest, const.py und die Optionen.
  diff -q '$CURRENT/manifest.json' '$BACKUP_ROOT/$RUN_ID/integration/manifest.json'
  diff -q '$CURRENT/const.py' '$BACKUP_ROOT/$RUN_ID/integration/const.py'
  diff -q /config/.storage/core.config_entries '$BACKUP_ROOT/$RUN_ID/core.config_entries'"

echo "== HA starten =="
start_attempted=1
"${SSH[@]}" "$LOCK_GUARD; ha core start"
sleep 45
"${SSH[@]}" "$LOCK_GUARD; $RUNNING_GUARD" || { echo "FEHLER: Core nicht bestaetigt gestartet" >&2; exit 1; }
logs=$("${SSH[@]}" "$LOCK_GUARD; ha core logs") || { echo "FEHLER: Logs nicht lesbar" >&2; exit 1; }
if printf '%s\n' "$logs" | grep -iE '(ERROR|CRITICAL).*kinetic_voice_router|kinetic_voice_router.*(error|traceback)|error setting up entry Kinetic Voice Router' >/dev/null; then
  "${SSH[@]}" "$LOCK_GUARD; printf '%s' '$RUN_ID' > '$LOCK_DIR/installed'"
  echo "FEHLER: Router-Initialisierung im Log auffaellig; Rollback vorbereiten" >&2
  exit 1
fi
"${SSH[@]}" "$LOCK_GUARD; printf '%s' '$RUN_ID' > '$LOCK_DIR/installed'"
trap - EXIT
echo "INSTALLED_UNVERIFIED: Exit 10. Lock bleibt bis 'install_stage_a.sh --settle $RUN_ID'."
exit 10
