#!/usr/bin/env bash
# Laborpruefung des Stufe-A-Installers gegen eine Wegwerf-Wurzel (kein produktives Ziel).
#
#   A  Erfolgspfad              -> vier Dateien getauscht, Exit 10, Lock bleibt
#   B  Fehler NACH dem Tausch   -> Meldung "Dateien getauscht", kein "Abbruch vor Tausch"
#   C  Kopierfehler             -> kein halber Tausch, Live-Dateien unveraendert
#   D  BusyBox-sha256sum        -> Installer laeuft ohne --quiet durch
set -uo pipefail

LAB_BASE="${LAB_BASE:-$HOME/work/r32-lab-installer}"
INSTALLER="${INSTALLER:-/tmp/install_lab.sh}"
STAGE_SRC="${STAGE_SRC:-$HOME/work/r32-stage-a}"
PASS=0
FAIL=0

CURRENT_REL="config/custom_components/kinetic_voice_router"
BACKUP_REL="config/backups/nabu-stage-a"

prepare_root() {
  local root="$1"
  rm -rf "$root"
  mkdir -p "$root/$CURRENT_REL/nabu_core" "$root/config/nabu_core" "$root/config/.storage" "$root/bin"
  (
    cd "$root/$CURRENT_REL"
    for name in __init__.py alarm_bridge.py assist_gate.py config_flow.py const.py conversation.py \
                diagnostics.py hermes_client.py runtime.py speech_store.py status.py texts.py; do
      printf 'original %s\n' "$name" > "$name"
    done
    printf '{"domain":"kinetic_voice_router"}\n' > manifest.json
    printf '{"name":"Kinetic Voice Router"}\n' > strings.json
    mkdir -p translations voice_router
    for i in 1 2; do printf 'tr %s\n' "$i" > "translations/de_$i.json"; done
    printf '{"de":true}\n' > translations/de.json
    printf '{"en":true}\n' > translations/en.json
    for i in 1 2 3 4; do printf 'vr %s\n' "$i" > "voice_router/mod_$i.py"; done
    for name in __init__ alarm_engine alarm_session alarm_store dispatch ha_services player scheduler \
                voice_alarm conversation_router intent_parser slots timeparse; do
      printf 'original %s\n' "$name" > "nabu_core/$name.py"
    done
    printf 'package\n' > nabu_core/__init__.py
    while [ "$(find . -type f | wc -l)" -lt 42 ]; do
      printf 'filler\n' > "nabu_core/filler_$RANDOM.py"
    done
  )
  printf 'fake-db\n' > "$root/config/nabu_core/alarms.sqlite"
  printf '{"version":1,"data":{"entries":[]}}\n' > "$root/config/.storage/core.config_entries"
  cat > "$root/bin/ha" <<'HA'
#!/bin/sh
state="$LAB_HA_STATE"
[ -f "$state" ] || echo running > "$state"
case "$1 $2" in
  "core stats")
    if [ "$(cat "$state")" = running ]; then
      printf '{"result":"ok","data":{"memory_usage":123456}}\n'
    else
      printf '{"result":"error","error_key":"homeassistant_not_running_error"}\n'
    fi ;;
  "core stop") echo stopped > "$state"; printf '{"result":"ok"}\n' ;;
  "core start") echo running > "$state"; printf '{"result":"ok"}\n' ;;
  "core logs") printf '2026-11-25 14:00:00 INFO no errors here\n' ;;
  "core info") printf 'version: 2026.11.2\n' ;;
  "supervisor info") printf '{"result":"ok","data":{"healthy":true}}\n' ;;
  *) printf '{"result":"ok"}\n' ;;
esac
HA
  cat > "$root/bin/sha256sum" <<'SHA'
#!/bin/sh
for arg in "$@"; do
  case "$arg" in
    --quiet|--status|-q) echo "sha256sum: unrecognized option: ${arg#--}" >&2; exit 1 ;;
  esac
done
exec /usr/bin/sha256sum "$@"
SHA
  chmod +x "$root/bin/ha" "$root/bin/sha256sum"
  echo running > "$root/ha-state"
}

run_case() {
  local root="$1" installer="${2:-$INSTALLER}" stage="${3:-$STAGE_SRC}"
  LAB_HA_STATE="$root/ha-state" PATH="$root/bin:$PATH" \
    HA_LAB_ROOT="$root" HA_TARGET=root@localhost HA_SSH_KEY=/dev/null \
    bash "$installer" "$stage" > "$root/install.log" 2>&1
  echo "$?"
}

run_settle() {
  local root="$1" token="$2" installer="${3:-$INSTALLER}"
  LAB_HA_STATE="$root/ha-state" PATH="$root/bin:$PATH" \
    HA_LAB_ROOT="$root" HA_TARGET=root@localhost HA_SSH_KEY=/dev/null \
    bash "$installer" --settle "$token" > "$root/settle.log" 2>&1
  echo "$?"
}

expect() {
  local label="$1" actual="$2" wanted="$3"
  if [ "$actual" = "$wanted" ]; then echo "  PASS  $label ($actual)"; PASS=$((PASS+1));
  else echo "  FAIL  $label: erwartet '$wanted', bekommen '$actual'"; FAIL=$((FAIL+1)); fi
}

check() {
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "  PASS  $label"; PASS=$((PASS+1));
  else echo "  FAIL  $label"; FAIL=$((FAIL+1)); fi
}

echo "== Fall A: Erfolgspfad =="
ROOT="$LAB_BASE/a"; prepare_root "$ROOT"
rc=$(run_case "$ROOT")
expect "Exitcode (10 = installiert, unverifiziert)" "$rc" "10"
check "vier Zieldateien getauscht" cmp -s "$ROOT/$CURRENT_REL/nabu_core/player.py" "$STAGE_SRC/nabu_core/player.py"
check "Dateizahl weiterhin 42" test "$(find "$ROOT/$CURRENT_REL" -type f | wc -l)" -eq 42
check "keine .tmp/.r32.new" test -z "$(find "$ROOT/$CURRENT_REL" -name '*.r32.new' -o -name '*.tmp')"
runid=$(grep -o '[0-9]\{8\}-[0-9]\{6\}-[0-9]*' "$ROOT/install.log" | head -1)
check "manifest unberuehrt" cmp -s "$ROOT/$CURRENT_REL/manifest.json" "$ROOT/$BACKUP_REL/$runid/integration/manifest.json"
check "const.py unberuehrt" cmp -s "$ROOT/$CURRENT_REL/const.py" "$ROOT/$BACKUP_REL/$runid/integration/const.py"
check "Rollback-Backup vorhanden" test -d "$ROOT/$BACKUP_REL/$runid/integration"
check "Backup-Hashes vorhanden" test -s "$ROOT/$BACKUP_REL/$runid/SHA256SUMS"
check "Lock mit installed-Marke" test -f "$ROOT/config/backups/nabu-stage-a.lock/installed"
check "Core laeuft wieder" grep -qx running "$ROOT/ha-state"
check "ein Start, ein Stopp" test "$(grep -c 'Core wieder gestartet' "$ROOT/install.log")" -eq 0

echo "== Fall B: Fehler NACH dem Tausch =="
ROOT="$LAB_BASE/b"; prepare_root "$ROOT"
FAILER="$LAB_BASE/install_failverify.sh"
python3 - "$INSTALLER" "$FAILER" <<'PYFAIL'
import pathlib, sys
src = pathlib.Path(sys.argv[1]).read_text()
# Nadel ist die Manifest-Pruefung der Nachpruefung: eindeutig, nicht im Preflight.
needle = "  diff -q '$CURRENT/manifest.json'"
if needle not in src:
    raise SystemExit("Nadel nicht gefunden")
src = src.replace(needle, "  false\n" + needle, 1)
pathlib.Path(sys.argv[2]).write_text(src)
PYFAIL
bash -n "$FAILER" || echo "  (Variantensyntax)"
rc=$(run_case "$ROOT" "$FAILER")
expect "Exitcode (1 = Fehler)" "$rc" "1"
check "Meldung nennt den Tausch" grep -q "Tausch begonnen oder unklar" "$ROOT/install.log"
check "kein falsches 'Abbruch vor Tausch'" bash -c "! grep -q 'Hinweis: Core nach Abbruch wieder gestartet' '$ROOT/install.log'"
check "Dateien sind getauscht" cmp -s "$ROOT/$CURRENT_REL/nabu_core/scheduler.py" "$STAGE_SRC/nabu_core/scheduler.py"
check "Lock bleibt nach Tausch" test -f "$ROOT/config/backups/nabu-stage-a.lock/owner"

echo "== Fall C: Kopierfehler (kein halber Tausch) =="
ROOT="$LAB_BASE/c"; prepare_root "$ROOT"
chmod 555 "$ROOT/$CURRENT_REL/nabu_core"
rc=$(run_case "$ROOT")
expect "Exitcode (1 = Fehler)" "$rc" "1"
chmod 755 "$ROOT/$CURRENT_REL/nabu_core"
check "Live-Dateien unveraendert" bash -c "grep -qx 'original player' '$ROOT/$CURRENT_REL/nabu_core/player.py'"
check "keine .r32.new-Reste" test -z "$(find "$ROOT/$CURRENT_REL" -name '*.r32.new')"
check "Lock freigegeben" test ! -d "$ROOT/config/backups/nabu-stage-a.lock"
check "Core laeuft wieder" grep -qx running "$ROOT/ha-state"

echo "== Fall D: BusyBox-sha256sum =="
ROOT="$LAB_BASE/d"; prepare_root "$ROOT"
check "Installer nutzt kein --quiet" bash -c "! grep -q 'sha256sum -c --quiet' '$INSTALLER'"
rc=$(run_case "$ROOT")
expect "Exitcode trotz BusyBox-Shim (10)" "$rc" "10"
check "BusyBox-Shim aktiv" test -x "$ROOT/bin/sha256sum"

echo "== Fall E: Paket mit fuenf Dateien =="
ROOT="$LAB_BASE/e"; prepare_root "$ROOT"
STAGE5="$LAB_BASE/stage5"
rm -rf "$STAGE5"; mkdir -p "$STAGE5/nabu_core"
cp "$STAGE_SRC"/nabu_core/*.py "$STAGE5/nabu_core/"
printf 'extra module\n' > "$STAGE5/nabu_core/alarm_session.py"
( cd "$STAGE5" && sha256sum nabu_core/*.py > SHA256SUMS )
rc=$(run_case "$ROOT" "$INSTALLER" "$STAGE5")
expect "Exitcode (10)" "$rc" "10"
check "fuenf Dateien getauscht" cmp -s "$ROOT/$CURRENT_REL/nabu_core/alarm_session.py" "$STAGE5/nabu_core/alarm_session.py"
check "Dateizahl weiterhin 42" test "$(find "$ROOT/$CURRENT_REL" -type f | wc -l)" -eq 42

echo "== Fall F: unerlaubter Manifestpfad =="
ROOT="$LAB_BASE/f"; prepare_root "$ROOT"
STAGEBAD="$LAB_BASE/stagebad"
rm -rf "$STAGEBAD"; mkdir -p "$STAGEBAD"
printf 'x\n' > "$STAGEBAD/passwd"
( cd "$STAGEBAD" && sha256sum passwd > SHA256SUMS )
rc=$(run_case "$ROOT" "$INSTALLER" "$STAGEBAD")
expect "Exitcode (1 = abgelehnt)" "$rc" "1"
check "Meldung nennt den Pfad" grep -q "unerlaubter Manifestpfad" "$ROOT/install.log"
check "nichts getauscht" bash -c "grep -qx 'original player' '$ROOT/$CURRENT_REL/nabu_core/player.py'"

echo "== Fall G: fremde Datei im Paket =="
ROOT="$LAB_BASE/g"; prepare_root "$ROOT"
STAGEEXTRA="$LAB_BASE/stageextra"
rm -rf "$STAGEEXTRA"; mkdir -p "$STAGEEXTRA/nabu_core"
cp "$STAGE_SRC"/nabu_core/*.py "$STAGEEXTRA/nabu_core/"
printf 'stray\n' > "$STAGEEXTRA/notiz.txt"
( cd "$STAGEEXTRA" && sha256sum nabu_core/*.py > SHA256SUMS )
rc=$(run_case "$ROOT" "$INSTALLER" "$STAGEEXTRA")
expect "Exitcode (1 = abgelehnt)" "$rc" "1"
check "Meldung nennt fremde Dateien" grep -q "Stage enthaelt fremde Dateien" "$ROOT/install.log"

echo "== Fall H: Settle nach erfolgreicher Installation =="
ROOT="$LAB_BASE/h"; prepare_root "$ROOT"
rc=$(run_case "$ROOT")
expect "Installation (10)" "$rc" "10"
runid=$(grep -o '[0-9]\{8\}-[0-9]\{6\}-[0-9]*' "$ROOT/install.log" | head -1)
check "Lock haelt nach Installation" test -d "$ROOT/config/backups/nabu-stage-a.lock"
printf '%s' "$runid" > "$ROOT/config/backups/nabu-stage-a.lock/settled"  # Altlast aus dem ersten Settle-Versuch
rc=$(run_settle "$ROOT" "20200101-000000-1")
check "falscher Token wird abgelehnt" test "$rc" != "0"
check "Lock bleibt bei falschem Token" test -d "$ROOT/config/backups/nabu-stage-a.lock"
rc=$(run_settle "$ROOT" "$runid")
expect "Settle mit richtigem Token (0)" "$rc" "0"
check "Lock ist freigegeben" test ! -d "$ROOT/config/backups/nabu-stage-a.lock"
check "Settle-Nachweis protokolliert" grep -q "$runid settled" "$ROOT/config/backups/nabu-stage-a/settled.log"
rc=$(run_settle "$ROOT" "$runid")
expect "wiederholtes Settle (0)" "$rc" "0"
check "Lock bleibt frei" test ! -d "$ROOT/config/backups/nabu-stage-a.lock"

echo
echo "== Fall I: Paket mit config_flow.py, strings.json und Uebersetzung ==="
ROOT="$LAB_BASE/i"; prepare_root "$ROOT"
STAGEFLOW="$LAB_BASE/stageflow"
rm -rf "$STAGEFLOW"; mkdir -p "$STAGEFLOW/translations"
printf 'geaenderter Flow\n' > "$STAGEFLOW/config_flow.py"
printf '{"de":"neu"}\n' > "$STAGEFLOW/translations/de.json"
printf '{"name":"neu"}\n' > "$STAGEFLOW/strings.json"
( cd "$STAGEFLOW" && sha256sum config_flow.py strings.json translations/de.json > SHA256SUMS )
rc=$(run_case "$ROOT" "$INSTALLER" "$STAGEFLOW")
expect "Exitcode (10)" "$rc" "10"
check "config_flow.py getauscht" cmp -s "$ROOT/$CURRENT_REL/config_flow.py" "$STAGEFLOW/config_flow.py"
check "Uebersetzung getauscht" cmp -s "$ROOT/$CURRENT_REL/translations/de.json" "$STAGEFLOW/translations/de.json"
check "strings.json getauscht" cmp -s "$ROOT/$CURRENT_REL/strings.json" "$STAGEFLOW/strings.json"
check "andere Uebersetzung unberuehrt" bash -c "grep -qx 'tr 1' '$ROOT/$CURRENT_REL/translations/de_1.json'"
check "Dateizahl weiterhin 42" test "$(find "$ROOT/$CURRENT_REL" -type f | wc -l)" -eq 42

echo
echo "== Fall J: Pfad ausserhalb der Allowlist (voice_router/) ==="
ROOT="$LAB_BASE/j"; prepare_root "$ROOT"
STAGEDEEP="$LAB_BASE/stagedeep"
rm -rf "$STAGEDEEP"; mkdir -p "$STAGEDEEP/voice_router"
printf 'angriff\n' > "$STAGEDEEP/voice_router/mod_1.py"
( cd "$STAGEDEEP" && sha256sum voice_router/mod_1.py > SHA256SUMS )
rc=$(run_case "$ROOT" "$INSTALLER" "$STAGEDEEP")
expect "Exitcode (1 = abgelehnt)" "$rc" "1"
check "Meldung nennt den Pfad" grep -q "unerlaubter Manifestpfad" "$ROOT/install.log"
check "nichts getauscht" bash -c "grep -qx 'vr 1' '$ROOT/$CURRENT_REL/voice_router/mod_1.py'"

echo
echo "== Fall K: Pfadausbruch mit .. ==="
ROOT="$LAB_BASE/k"; prepare_root "$ROOT"
STAGEESC="$LAB_BASE/stageesc"
rm -rf "$STAGEESC"; mkdir -p "$STAGEESC"
printf 'angriff\n' > "$STAGEESC/evil.py"
( cd "$STAGEESC" && printf '%s  translations/../../evil.py\n' "$(sha256sum evil.py | cut -d' ' -f1)" > SHA256SUMS )
rc=$(run_case "$ROOT" "$INSTALLER" "$STAGEESC")
expect "Exitcode (1 = abgelehnt)" "$rc" "1"
check "Meldung nennt den Pfad" grep -q "unerlaubter Manifestpfad" "$ROOT/install.log"

echo
echo "ERGEBNIS: $PASS bestanden, $FAIL fehlgeschlagen"
[ "$FAIL" -eq 0 ]
