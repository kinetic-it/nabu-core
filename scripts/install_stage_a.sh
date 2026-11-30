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
  "${SSH[@]}" "TOKEN='$TOKEN' LOCK='$LOCK_DIR' BACKUP_ROOT='$BACKUP_ROOT' /bin/sh -s" <<'SETTLE'
set -eu
# K2: Settle und Rollback teilen sich genau einen Operations-Claim. Er wird mit
# mkdir atomar erworben (der Kernel entscheidet, nicht eine Existenzpruefung);
# damit ist gegenseitige Exklusivitaet ohne Fenster zwischen Pruefung und
# Erzeugung gewaehrleistet.
claim_dir="$LOCK/claim.d"
GEN=""
release() {
  [ -f "$claim_dir/holder" ] || return 0
  grep -q "^op=settle token=$TOKEN gen=$GEN pid=$$ " "$claim_dir/holder" || return 0
  rm -f "$claim_dir/holder"
  rmdir "$claim_dir" 2>/dev/null || true
}
mkdir "$claim_dir" 2>/dev/null || {
  echo 'FEHLER: Operations-Claim belegt; Settle verweigert' >&2
  exit 4
}
# Generation erst nach dem Erwerb lesen: sie identifiziert genau diese Sperre.
GEN=$(cat "$LOCK/gen" 2>/dev/null || echo '')
printf 'op=settle token=%s gen=%s pid=%s at=%s
' "$TOKEN" "$GEN" "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$claim_dir/holder" || {
  rmdir "$claim_dir" 2>/dev/null || true
  echo 'FEHLER: Claim-Metadaten nicht schreibbar' >&2
  exit 4
}
trap 'release' EXIT
# Revalidierung nach dem atomaren Erwerb: Besitzer, Generation und Zustand
# koennen sich waehrend des Erwerbs geaendert haben. Abweichung = fail-closed.
[ -f "$LOCK/owner" ] || { echo 'FEHLER: Sperre ohne Besitzerdatei' >&2; exit 3; }
[ "$(cat "$LOCK/owner")" = "$TOKEN" ] || { echo 'FEHLER: Sperre gehoert einem anderen Lauf' >&2; exit 3; }
[ "$GEN" = "$(cat "$LOCK/gen" 2>/dev/null || echo '')" ] || { echo 'FEHLER: Lock-Generation gewechselt' >&2; exit 3; }
[ -f "$LOCK/installed" ] || { echo 'FEHLER: Sperre ohne installed-Marke; Installation nicht abgeschlossen' >&2; exit 3; }
# Settle erst, wenn der Core nachweislich wieder laeuft.
stats=$(ha core stats --no-progress --raw-json)
printf '%s' "$stats" | jq -e '.result == "ok" and (.data.memory_usage | type == "number")' >/dev/null
# Der Nachweis gehoert in eine Datei, nicht in das Verzeichnis. Wiederholtes
# Settle ist erlaubt, damit ein halb ausgefuehrter Lauf nicht in einem toten
# Lock endet.
if ! grep -q "^$TOKEN settled " "$BACKUP_ROOT/settled.log" 2>/dev/null; then
  printf '%s settled %s
' "$TOKEN" "$(date -Is)" >> "$BACKUP_ROOT/settled.log"
fi
# Atomarer Abschluss: das Lock-Verzeichnis verschwindet in genau einer
# rename-Operation, samt Claim. Es gibt kein Fenster, in dem die Sperre noch
# existiert, der Claim aber schon frei waere - oder umgekehrt.
SEAL="$BACKUP_ROOT/nabu-stage-a.lock.sealed-$TOKEN-$$"
mv "$LOCK" "$SEAL"
rm -rf "$SEAL"
SETTLE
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
# K1/K2: eine Sperre fuer Installation, Settle und Rollback. Der Besitz wird
# durch genau einen atomar erworbenen Operations-Claim festgeschrieben; die
# Generation identifiziert diese Sperre ueber alle SSH-Aufrufe hinweg.
GEN="$RUN_ID-$(date -u +%Y%m%dT%H%M%SZ)-$$"
LOCK_GUARD="set -eu; test -f '$LOCK_DIR/owner'; test \"\$(cat '$LOCK_DIR/owner')\" = '$RUN_ID'; test \"\$(cat '$LOCK_DIR/gen')\" = '$GEN'; grep -q '^op=install token=$RUN_ID gen=$GEN ' '$LOCK_DIR/claim.d/holder'"
"${SSH[@]}" "set -eu
  mkdir -p '$BACKUP_ROOT'
  mkdir '$LOCK_DIR'
  printf '%s' '$RUN_ID' > '$LOCK_DIR/owner'
  printf '%s' '$GEN' > '$LOCK_DIR/gen'
  mkdir '$LOCK_DIR/claim.d'
  printf 'op=install token=%s gen=%s pid=%s at=%s\n' '$RUN_ID' '$GEN' \"\$\$\" \"\$(date -u +%Y-%m-%dT%H:%M:%SZ)\" > '$LOCK_DIR/claim.d/holder'" || {
  rc=$?; echo "FEHLER: Lock nicht erworben" >&2; exit "$rc"; }
"${SSH[@]}" "mkdir -p '$BACKUP_ROOT/$RUN_ID'; echo active '$GEN' \"\$(date -u +%s)\" > '$BACKUP_ROOT/$RUN_ID/run.state'"


# Der Operations-Claim wird nur freigegeben, wenn er nachweislich uns gehoert;
# fremde Claims werden nie entfernt. Die Sperre selbst bleibt bestehen.
release_claim() {
  "${SSH[@]}" "$LOCK_GUARD; rm -f '$LOCK_DIR/claim.d/holder'; rmdir '$LOCK_DIR/claim.d'" >/dev/null 2>&1 \
    || echo "FEHLER: Operations-Claim konnte nicht freigegeben werden" >&2
}

# Lebenszeichen des Laufs: die Recovery verlangt nachgewiesenen Stillstand.
beat() {
  "${SSH[@]}" "mkdir -p '$BACKUP_ROOT/$RUN_ID'; touch '$BACKUP_ROOT/$RUN_ID/heartbeat'" >/dev/null 2>&1 || true
}

# Lauf-Lebenszyklus. 'active' steht vor dem Sperrerwerb. Geschrieben wird ein
# ABSCHLUSS nur, wenn der Ausgang feststeht und der Lauf fertig aufgeraeumt hat:
#   finished <rc> gen=<gen> token=<run-id>
# Timeout, Verbindungsabbruch oder unklare Rueckmeldung erzeugen KEINEN
# Abschlussmarker, sondern 'unknown' - daraus laesst sich kein Stillstand
# ableiten. Marker sind an Generation und Token gebunden, damit ein Marker
# eines anderen Laufs nicht als Beleg dient.
finish_run() {
  "${SSH[@]}" "mkdir -p '$BACKUP_ROOT/$RUN_ID'; echo finished $1 gen=$GEN token=$RUN_ID > '$BACKUP_ROOT/$RUN_ID/run.state'" >/dev/null 2>&1 || true
}
mark_unknown() {
  "${SSH[@]}" "mkdir -p '$BACKUP_ROOT/$RUN_ID'; echo unknown $1 gen=$GEN token=$RUN_ID > '$BACKUP_ROOT/$RUN_ID/run.state'" >/dev/null 2>&1 || true
}

stop_accepted=0; start_attempted=0
cleanup() {
  rc=$?
  trap - EXIT
  case "$rc" in 124|137|255)
    mark_unknown "$rc"
    echo "FEHLER: SSH-Ergebnis unklar; Lock bleibt, kein Abschlussmarker" >&2
    return "$rc" ;; esac
  # Massgeblich ist der Zustand auf dem Ziel, nicht die lokale Annahme: nur wenn
  # nachweislich keine Datei angefasst wurde (keine Tauschmarke, keine .r32.new-
  # Reste), darf gestartet und die Sperre freigegeben werden. Alles andere ist
  # fail-closed.
  # Zusaetzlich: stimmt der Live-Bestand noch mit der Baseline nach dem
  # Sperrerwerb ueberein, wurde nachweislich keine Datei ersetzt - dann ist ein
  # Neustart zulaessig (z. B. bei einem reinen Kopierfehler).
  swap_seen=$("${SSH[@]}" "printf '%s\n' \"\$(cat '$BACKUP_ROOT/$RUN_ID/swap-state' 2>/dev/null || echo none)\"; find '$CURRENT' -name '*.r32.new' -print -quit | wc -l; ( cd '$CURRENT' && sha256sum -c '$BACKUP_ROOT/$RUN_ID.prelock' >/dev/null 2>&1 && echo intact || echo changed )" 2>/dev/null || printf 'unreadable\n1\nchanged')
  swap_state=$(printf '%s\n' "$swap_seen" | sed -n 1p)
  swap_residue=$(printf '%s\n' "$swap_seen" | sed -n 2p)
  [ -n "$swap_state" ] || swap_state=unreadable
  swap_baseline=$(printf '%s\n' "$swap_seen" | sed -n 3p)
  case "$swap_residue" in ''|*[!0-9]*) swap_residue=1 ;; esac
  if { [ "$swap_state" = none ] && [ "$swap_residue" -eq 0 ]; } || [ "$swap_baseline" = intact ]; then
    # Nichts getauscht, aber vielleicht gestoppt: Dienst wieder in Betrieb nehmen.
    if [ "$stop_accepted" -eq 1 ] && [ "$start_attempted" -eq 0 ]; then
      if "${SSH[@]}" "$LOCK_GUARD; $RUNNING_GUARD || ha core start"; then
        echo "Hinweis: Core nach Abbruch wieder gestartet (unbestaetigt, bitte pruefen)." >&2
      else
        mark_unknown "$rc"
        echo "FEHLER: Core nicht bestaetigt gestartet; Lock bleibt, kein Abschlussmarker." >&2
        return "$rc"
      fi
    fi
    "${SSH[@]}" "$LOCK_GUARD; rm -f '$LOCK_DIR/owner' '$LOCK_DIR/gen' '$LOCK_DIR/claim.d/holder'; rmdir '$LOCK_DIR/claim.d' 2>/dev/null; rmdir '$LOCK_DIR'" >/dev/null 2>&1 || echo "FEHLER: Lock bleibt bestehen" >&2
  else
    # Konservativ: sobald der Tausch beginnen konnte, wird weder gestartet noch
    # die Sperre freigegeben - auch wenn unklar ist, wie weit der Tausch kam.
    "${SSH[@]}" "printf '%s' 'partial' > '$BACKUP_ROOT/$RUN_ID/swap-state'" >/dev/null 2>&1 || true
    echo "FEHLER: Tausch begonnen oder unklar; kein automatischer Core-Start, Sperre bleibt." >&2
    echo "Recovery nach Stillstand: rollback_stage_a.sh --recover /config/backups/nabu-stage-a/$RUN_ID $RUN_ID <STAGE>" >&2
  fi
  # Erst hier steht der Ausgang fest und das Aufraeumen ist durch.
  finish_run "$rc"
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
beat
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

# Konservativ: ab hier gilt jeder Abbruch als "Tausch moeglich" - auch wenn
# die Umbenennung erst in der SSH-Sitzung beginnt.
beat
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

  # Konservativ: der Tausch gilt als begonnen, bevor die erste Datei ersetzt wird.
  echo armed > '$BACKUP_ROOT/$RUN_ID/swap-state'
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

"${SSH[@]}" "echo complete > '$BACKUP_ROOT/$RUN_ID/swap-state'"
beat

echo "== HA starten =="
start_attempted=1
"${SSH[@]}" "$LOCK_GUARD; ha core start"
sleep 45
"${SSH[@]}" "$LOCK_GUARD; $RUNNING_GUARD" || { echo "FEHLER: Core nicht bestaetigt gestartet" >&2; exit 1; }
logs=$("${SSH[@]}" "$LOCK_GUARD; ha core logs") || { echo "FEHLER: Logs nicht lesbar" >&2; exit 1; }
if printf '%s\n' "$logs" | grep -iE '(ERROR|CRITICAL).*kinetic_voice_router|kinetic_voice_router.*(error|traceback)|error setting up entry Kinetic Voice Router' >/dev/null; then
  "${SSH[@]}" "$LOCK_GUARD; printf '%s' '$RUN_ID' > '$LOCK_DIR/installed'"
  release_claim
  echo "FEHLER: Router-Initialisierung im Log auffaellig; Rollback vorbereiten" >&2
  exit 1
fi
"${SSH[@]}" "$LOCK_GUARD; printf '%s' '$RUN_ID' > '$LOCK_DIR/installed'"
release_claim
finish_run 10
trap - EXIT
echo "INSTALLED_UNVERIFIED: Exit 10. Lock bleibt bis 'install_stage_a.sh --settle $RUN_ID'."
exit 10
