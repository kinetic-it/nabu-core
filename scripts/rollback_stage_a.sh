#!/usr/bin/env bash
# Nabu Core - Rollback einer Stufeninstallation gegen das gepruefte Vollbackup.
#
# Zurueckgestellt werden GENAU die Dateien, die das Paket (SHA256SUMS des Stage)
# benannt hat - bei R33 sind das config_flow.py, strings.json und die beiden
# Uebersetzungen, bei einem nabu_core-Paket entsprechend die Module. Alle anderen
# Integrationsdateien, /config/nabu_core und /config/.storage/core.config_entries
# bleiben unberuehrt.
#
# Aufruf:
#   rollback_stage_a.sh --confirmed-failure /config/backups/nabu-stage-a/<RUN_ID> <TOKEN> <STAGE>
#
# Umgebung: HA_TARGET=root@host  HA_SSH_KEY=/pfad/zum/key
#
# Sicherheitsvertrag (R33):
#   K1 Ein gemeinsamer Sperrvertrag: Installer, Settle und Rollback nutzen
#      ausschliesslich /config/backups/nabu-stage-a.lock. Es gibt keinen zweiten
#      Sperrpfad, der mit dem Installer nicht wechselwirkt.
#   K2 Eindeutiger Laufbesitzer: der Besitz wird mit einer exklusiv angelegten
#      Behauptungsdatei (noclobber) festgeschrieben. Ein zweiter Prozess mit dem
#      selben Token kann die Sperre nicht ebenfalls passieren.
#   K3 Revalidierung: alle Hash- und Zustandspruefungen laufen erneut nach dem
#      Sperrerwerb und ein weiteres Mal unmittelbar vor dem Dateitausch.
#   K5 Options-Gate: weicht core.config_entries vom gesicherten Stand ab, wird
#      nichts getauscht. Optionen werden ausschliesslich ueber den Dialog
#      zurueckgesetzt, niemals durch direktes Schreiben dieser Datei.
#
# Bei unklarem SSH-Ergebnis nicht erneut ausfuehren: die Sperre bleibt stehen.
set -euo pipefail
for tool in timeout ssh sha256sum jq; do command -v "$tool" >/dev/null || { echo "FEHLER: $tool fehlt" >&2; exit 1; }; done
timeout_version=$(timeout --version 2>/dev/null) || { echo "FEHLER: GNU timeout erforderlich" >&2; exit 1; }
[[ "$timeout_version" == *"GNU coreutils"* ]] || { echo "FEHLER: GNU timeout erforderlich" >&2; exit 1; }
MODE=""
# Modus muss ausdruecklich gewaehlt werden; widerspruechliche Angaben werden
# abgelehnt. --attest-standstill existiert nicht mehr: fehlende Evidenz ist
# kein Stillstandsnachweis, sondern ein BLOCKED-Fall fuer den Owner.
POSARGS=()
POSARGS=()
for arg in "$@"; do
  case "$arg" in
    --confirmed-failure)
      [ -z "$MODE" ] || { echo 'FEHLER: widerspruechliche Modusangaben' >&2; exit 1; }
      MODE=rollback ;;
    --recover)
      [ -z "$MODE" ] || { echo 'FEHLER: widerspruechliche Modusangaben' >&2; exit 1; }
      MODE=recover ;;
    --attest-standstill)
      echo 'FEHLER: --attest-standstill ist nicht mehr zulaessig;' >&2
      echo 'ohne belegten Lauf-Abschluss ist die Recovery ein manueller BLOCKED-Fall.' >&2
      exit 1 ;;
    *) POSARGS+=("$arg") ;;
  esac
done
[ -n "$MODE" ] || { echo 'FEHLER: Modus fehlt: --confirmed-failure oder --recover erforderlich' >&2; exit 1; }
BACKUP="${POSARGS[0]:?backup directory required}"
TOKEN="${POSARGS[1]:?lock token required}"
STAGE="${POSARGS[2]:?stage directory required}"
[[ "$BACKUP" =~ ^/config/backups/nabu-stage-a/[0-9]{8}-[0-9]{6}-[0-9]+$ ]] || { echo 'FEHLER: ungueltiger Backup-Pfad' >&2; exit 1; }
[[ "$TOKEN" =~ ^[0-9]{8}-[0-9]{6}-[0-9]+$ ]] || { echo 'FEHLER: ungueltiger Lock-Token' >&2; exit 1; }
[[ "$BACKUP" == "/config/backups/nabu-stage-a/$TOKEN" ]] || { echo 'FEHLER: Backup-Pfad und Token gehoeren nicht zusammen' >&2; exit 1; }
test -d "$STAGE" || { echo 'FEHLER: Stage fehlt' >&2; exit 1; }
test -f "$STAGE/SHA256SUMS" || { echo 'FEHLER: Stage-SHA256SUMS fehlt' >&2; exit 1; }

# Die Dateiliste kommt - wie beim Installer - aus dem Paket selbst und wird
# gegen dieselbe Allowlist geprueft. Ein Rollback kann damit niemals mehr
# Dateien anfassen als die Installation selbst.
mapfile -t stage_entries < <(awk 'NF >= 2 {print $NF}' "$STAGE/SHA256SUMS")
(( ${#stage_entries[@]} >= 1 )) || { echo 'FEHLER: Stage-SHA256SUMS ist leer' >&2; exit 1; }
FILES=()
for entry in "${stage_entries[@]}"; do
  [[ "$entry" =~ ^(nabu_core/[a-z0-9_]+\.py|config_flow\.py|strings\.json|translations/[a-z]{2}\.json)$ ]] || {
    echo "FEHLER: unerlaubter Manifestpfad: $entry" >&2
    exit 1
  }
  FILES+=("$entry")
done
(( ${#FILES[@]} == $(printf '%s\n' "${FILES[@]}" | sort -u | wc -l) )) || { echo 'FEHLER: doppelter Eintrag in SHA256SUMS' >&2; exit 1; }
for f in "${FILES[@]}"; do
  test -s "$STAGE/$f" || { echo "FEHLER: Stage unvollstaendig: $f" >&2; exit 1; }
done
( cd "$STAGE" && sha256sum -c SHA256SUMS >/dev/null ) || { echo 'FEHLER: Stage-Hashes stimmen nicht' >&2; exit 1; }
(( $(find "$STAGE" -type f | wc -l) == ${#FILES[@]} + 1 )) || { echo 'FEHLER: Stage enthaelt fremde Dateien' >&2; exit 1; }
EXPECTED=""
for f in "${FILES[@]}"; do
  h=$(awk -v f="$f" '$2 == f {print $1}' "$STAGE/SHA256SUMS")
  [[ "$h" =~ ^[0-9a-f]{64}$ ]] || { echo "FEHLER: ungueltiger Hash fuer $f" >&2; exit 1; }
  EXPECTED+="$f=$h "
done
FILE_LIST="${FILES[*]}"

HA_TARGET="${HA_TARGET:?explicit HA_TARGET required}"
HA_SSH_KEY="${HA_SSH_KEY:?explicit HA_SSH_KEY required}"
[[ "$HA_TARGET" =~ ^root@[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]] || { echo 'FEHLER: ungueltiges HA-Ziel' >&2; exit 1; }
SSH_TIMEOUT="${HA_SSH_TIMEOUT:-90}"
[[ "$SSH_TIMEOUT" =~ ^[1-9][0-9]{0,2}$ ]] && (( SSH_TIMEOUT <= 180 )) || { echo 'FEHLER: ungueltiger SSH-Timeout' >&2; exit 1; }
ROLLBACK_START_WAIT="${ROLLBACK_START_WAIT:-45}"
[[ "$ROLLBACK_START_WAIT" =~ ^[0-9]{1,2}$ ]] && (( ROLLBACK_START_WAIT <= 90 )) || { echo 'FEHLER: ungueltige Startwartezeit' >&2; exit 1; }
ROLLBACK_LOCK_WAIT="${ROLLBACK_LOCK_WAIT:-1}"
[[ "$ROLLBACK_LOCK_WAIT" =~ ^[0-9]{1,2}$ ]] && (( ROLLBACK_LOCK_WAIT <= 30 )) || { echo 'FEHLER: ungueltige Sperrwartezeit' >&2; exit 1; }
SSH=(timeout --signal=TERM --kill-after=5 "${SSH_TIMEOUT}s" ssh -o BatchMode=yes -o ConnectTimeout=8 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 -i "$HA_SSH_KEY" "$HA_TARGET")

# Labormodus: HA_LAB_ROOT zeigt auf eine Wegwerf-Wurzel. Dann laufen die
# Remote-Bloecke lokal unter sh -c und '/config' wird umgeschrieben. Produktiv
# bleibt dieser Zweig unbenutzt.
ssh_run() {
  if [ -n "${HA_LAB_ROOT:-}" ]; then
    local cmd
    cmd=$(printf '%s' "$1" | sed "s#/config#${HA_LAB_ROOT}/config#g")
    sh -c "$cmd"
  else
    "${SSH[@]}" "$1"
  fi
}

ssh_run "MODE='$MODE' BACKUP='$BACKUP' TOKEN='$TOKEN' EXPECTED='$EXPECTED' FILE_LIST='$FILE_LIST' ROLLBACK_START_WAIT='$ROLLBACK_START_WAIT' ROLLBACK_LOCK_WAIT='$ROLLBACK_LOCK_WAIT' /bin/sh -s" <<'REMOTE'
set -eu
LAB_PREFIX=${HA_LAB_ROOT:-}
CURRENT="${LAB_PREFIX}/config/custom_components/kinetic_voice_router"
# K1: genau eine Sperre fuer Installer, Settle und Rollback.
LOCK="${LAB_PREFIX}/config/backups/nabu-stage-a.lock"
BACKUP_ROOT="${LAB_PREFIX}/config/backups/nabu-stage-a"
ENTRIES="${LAB_PREFIX}/config/.storage/core.config_entries"
DATA="${LAB_PREFIX}/config/nabu_core"

hash_file() { sha256sum "$1" | awk '{print $1}'; }
expected_hash() { printf '%s\n' "$EXPECTED" | tr ' ' '\n' | awk -F= -v f="$1" '$1 == f {print $2}'; }
data_digest() { ( cd "$DATA" && find . -type f -print0 | sort -z | xargs -0 sha256sum ) | sha256sum | awk '{print $1}'; }
other_digest() {
  # Alle Dateien ausser den vom Paket benannten.
  set --
  for f in $FILE_LIST; do set -- "$@" ! -path "./$f"; done
  ( cd "$CURRENT" && find . -type f "$@" -print0 | sort -z | xargs -0 sha256sum ) | sha256sum | awk '{print $1}'
}
stop_guard() {
  stats=$(ha core stats --no-progress --raw-json </dev/null)
  printf '%s' "$stats" | jq -e '.result == "error" and .error_key == "homeassistant_not_running_error"' >/dev/null
  supervisor=$(ha supervisor info --no-progress --raw-json </dev/null)
  printf '%s' "$supervisor" | jq -e '.result == "ok" and .data.healthy == true' >/dev/null
}
running_guard() {
  stats=$(ha core stats --no-progress --raw-json </dev/null)
  printf '%s' "$stats" | jq -e '.result == "ok" and (.data.memory_usage | type == "number")' >/dev/null
}

# --- K3: vollstaendige Pruefung als Funktion, damit sie mehrfach laufen kann ---
verify_all() {
  verify_phase="$1"
  # Jede Vorbedingung nennt sich selbst: ein nacktes test unter set -e beendet
  # die Shell ohne jede Ausgabe und macht den Abbruch unauffindbar.
  test -d "$BACKUP/integration" || { echo "FEHLER[$verify_phase]: Backup unvollstaendig: integration/ fehlt" >&2; return 1; }
  test -s "$BACKUP/SHA256SUMS" || { echo "FEHLER[$verify_phase]: Backup unvollstaendig: SHA256SUMS fehlt" >&2; return 1; }
  test -s "$ENTRIES" || { echo "FEHLER[$verify_phase]: Live-Optionsstand fehlt: $ENTRIES" >&2; return 1; }
  test -d "$DATA" || { echo "FEHLER[$verify_phase]: Datenverzeichnis fehlt: $DATA" >&2; return 1; }
  test -s "$BACKUP/core.config_entries" || { echo "FEHLER[$verify_phase]: gesicherter Optionsstand fehlt" >&2; return 1; }
  ( cd "$BACKUP" && sha256sum -c SHA256SUMS >/dev/null ) || { echo "FEHLER[$verify_phase]: Backup-Hashes stimmen nicht" >&2; return 1; }
  for f in $FILE_LIST; do
    test -s "$CURRENT/$f" || { echo "FEHLER[$verify_phase]: Live-Datei fehlt: $f" >&2; return 1; }
    test -s "$BACKUP/integration/$f" || { echo "FEHLER[$verify_phase]: Backup-Datei fehlt: $f" >&2; return 1; }
  done
  all_backup=1
  all_stage=1
  unknown=0
  for f in $FILE_LIST; do
    live=$(hash_file "$CURRENT/$f")
    old=$(hash_file "$BACKUP/integration/$f")
    expected=$(expected_hash "$f")
    [ "$live" = "$old" ] || all_backup=0
    [ "$live" = "$expected" ] || all_stage=0
    # Nur eindeutig zuordenbare Dateien sind zulaessig - auch im Recovery-Fall.
    if [ "$live" != "$old" ] && [ "$live" != "$expected" ]; then unknown=1; fi
  done
  [ "$unknown" -eq 0 ] || { echo "FEHLER[$verify_phase]: Live-Datei mit unbekanntem Hash; kein Tausch" >&2; return 1; }
  if [ "$all_backup" -eq 1 ]; then verify_state=already; return 0; fi
  if [ "$all_stage" -ne 1 ] && [ "$MIXED_OK" -eq 1 ]; then
    # Teiltausch nach unterbrochenem Installer: jede Datei ist entweder Backup
    # oder Kandidat (oben geprueft), der Zustand ist also eindeutig gemischt.
    [ "$(hash_file "$ENTRIES")" = "$(hash_file "$BACKUP/core.config_entries")" ] || {
      echo "FEHLER[$verify_phase]: Optionen weichen vom gesicherten Stand ab." >&2
      echo "Vor dem Code-Rueckbau die frueheren Optionen im Optionsdialog wiederherstellen; core.config_entries niemals direkt schreiben." >&2
      return 1
    }
    verify_state=recovery
    return 0
  fi
  [ "$all_stage" -eq 1 ] || { echo "FEHLER[$verify_phase]: Live-Hashes sind weder gepruefter Kandidatenstand noch Backup; kein Tausch" >&2; return 1; }
  # K5: Optionen muessen unveraendert dem gesicherten Stand entsprechen. Sonst
  # zuerst ueber den Optionsdialog zuruecksetzen - nie core.config_entries direkt.
  [ "$(hash_file "$ENTRIES")" = "$(hash_file "$BACKUP/core.config_entries")" ] || {
    echo "FEHLER[$verify_phase]: Optionen weichen vom gesicherten Stand ab." >&2
    echo "Vor dem Code-Rueckbau die frueheren Optionen (alarm_media, alarm_cycle_on/off) im Optionsdialog wiederherstellen; core.config_entries niemals direkt schreiben." >&2
    return 1
  }
  verify_state=candidate
  return 0
}

# --- K1/K2: ein gemeinsamer, atomar erworbener Operations-Claim ------------
# Settle (install_stage_a.sh --settle) und Rollback erwerben denselben Claim mit
# mkdir. Der Kernel entscheidet, wer ihn bekommt; es gibt keine Pruefung, die
# zwischen Feststellung und Erzeugung durch ein Fenster passierbar waere.
CLAIM_DIR="$LOCK/claim.d"
MIXED_OK=0
CLAIM_HELD=0
claim_acquire() {
  op="$1"
  mkdir "$CLAIM_DIR" 2>/dev/null || return 1
  if ! printf 'op=%s token=%s gen=%s pid=%s at=%s\n' "$op" "$TOKEN" "$GEN" "$$" \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$CLAIM_DIR/holder"; then
    rmdir "$CLAIM_DIR" 2>/dev/null || true
    return 1
  fi
  CLAIM_HELD=1
  return 0
}
claim_is_ours() {
  op="$1"
  [ -f "$CLAIM_DIR/holder" ] || return 1
  grep -q "^op=$op token=$TOKEN gen=$GEN pid=$$ " "$CLAIM_DIR/holder"
}
claim_release() {
  claim_is_ours rollback || return 0
  rm -f "$CLAIM_DIR/holder"
  rmdir "$CLAIM_DIR" 2>/dev/null || true
  CLAIM_HELD=0
  return 0
}
lock_acquire() {
  GEN=""
  if [ -d "$LOCK" ]; then
    test -f "$LOCK/owner" || { echo 'FEHLER: Sperre ohne Besitzerdatei' >&2; return 1; }
    [ "$(cat "$LOCK/owner")" = "$TOKEN" ] || { echo 'FEHLER: Sperre gehoert einem anderen Lauf' >&2; return 1; }
    GEN=$(cat "$LOCK/gen" 2>/dev/null || echo '')
    claim_acquire rollback || {
      echo 'FEHLER: Operations-Claim belegt (Installation, Settle oder fremder Rollback laeuft)' >&2
      return 1
    }
    # Revalidierung nach dem atomaren Erwerb: Besitzer, Generation und die
    # installed-Marke muessen noch stimmen. Alles andere ist fail-closed.
    if [ "$(cat "$LOCK/owner" 2>/dev/null || echo)" != "$TOKEN" ] \
       || [ "$(cat "$LOCK/gen" 2>/dev/null || echo)" != "$GEN" ] \
       || [ ! -f "$LOCK/installed" ]; then
      claim_release
      echo 'FEHLER: Sperrzustand nach Claim-Erwerb unerwartet; Rollback verweigert' >&2
      return 1
    fi
    claim_is_ours rollback || { echo 'FEHLER: Claim nicht mehr unser; Rollback verweigert' >&2; return 1; }
    LOCK_MODE=takeover
    return 0
  fi
  grep -q "^$TOKEN settled " "$BACKUP_ROOT/settled.log" 2>/dev/null || { echo "FEHLER: weder Sperre noch Settle-Nachweis fuer $TOKEN" >&2; return 1; }
  # Post-Settle-Rollback: die Sperre wurde beim Settle atomar entfernt, hier
  # wird sie neu erzeugt. Scheitert der Claim, bleibt sie stehen - fremde
  # Claims werden nie entfernt.
  mkdir "$LOCK" 2>/dev/null || { echo 'FEHLER: Sperre nicht exklusiv erwerbbar' >&2; return 1; }
  printf '%s' "$TOKEN" > "$LOCK/owner"
  GEN="$TOKEN-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  printf '%s' "$GEN" > "$LOCK/gen"
  claim_acquire rollback || {
    echo 'FEHLER: Operations-Claim nicht erwerbbar; Sperre bleibt stehen' >&2
    return 1
  }
  if [ "$(cat "$LOCK/owner" 2>/dev/null || echo)" != "$TOKEN" ] \
     || [ "$(cat "$LOCK/gen" 2>/dev/null || echo)" != "$GEN" ]; then
    claim_release
    echo 'FEHLER: Sperrzustand nach Claim-Erwerb unerwartet; Rollback verweigert' >&2
    return 1
  fi
  # Regulaerer Post-Settle-Rollback nach --confirmed-failure, nicht --recover.
  LOCK_MODE=post-settle
  return 0
}

# --- Recovery nach unterbrochenem Installer (nur mit --recover) -------------
# Stillstand wird NICHT aus einer Zeitspanne oder dem Ende einer einzelnen
# SSH-Shell gefolgert: der Installer schreibt 'active' beim Sperrerwerb und
# 'finished' auf jedem geordneten Ausstieg. Fehlt 'finished' (Absturz, kill -9,
# abgerissene Verbindung), ist der Zustand unklar und die Uebernahme nur mit
# ausdruecklicher Owner-Attestierung zulaessig.
RECOVERY_STALE_SECONDS="${RECOVERY_STALE_SECONDS:-120}"
holder=""
recovery_preconditions() {
  test -d "$LOCK" || { echo 'FEHLER: keine Sperre vorhanden; Recovery nicht erforderlich' >&2; return 1; }
  test -f "$LOCK/gen" || { echo 'FEHLER: Sperre ohne Generation' >&2; return 1; }
  test -d "$LOCK/claim.d" || { echo 'FEHLER: kein Operations-Claim; Recovery nur nach unterbrochenem Lauf' >&2; return 1; }
  test -f "$LOCK/claim.d/holder" || { echo 'FEHLER: Claim ohne Besitzerdaten' >&2; return 1; }
  holder=$(cat "$LOCK/claim.d/holder")
  holder_gen=$(printf '%s\n' "$holder" | tr ' ' '\n' | sed -n 's/^gen=//p')
  holder_tok=$(printf '%s\n' "$holder" | tr ' ' '\n' | sed -n 's/^token=//p')
  holder_op=$(printf '%s\n' "$holder" | tr ' ' '\n' | sed -n 's/^op=//p')
  # Eigentuemer, Token, Operationsart und Generation muessen eindeutig passen.
  [ "$(cat "$LOCK/gen")" = "$holder_gen" ] || { echo 'FEHLER: Claim-Generation passt nicht zur Sperre' >&2; return 1; }
  [ "$holder_tok" = "$TOKEN" ] || { echo 'FEHLER: Claim gehoert einem anderen Token' >&2; return 1; }
  case "$holder_op" in
    install|settle|rollback) ;;
    *) echo "FEHLER: unbekannte Operationsart im Claim: $holder_op" >&2; return 1 ;;
  esac
  # Lauf-Abschluss statt Zeitheuristik. Gueltig ist nur ein Abschlussmarker,
  # der zur beanspruchten Generation und zum Token gehoert. Fehlt er, ist der
  # Zustand unklar - dann wird nicht uebernommen.
  rs="$BACKUP/run.state"
  runstate=unbekannt
  if [ -f "$rs" ]; then runstate=$(sed -n 1p "$rs" | awk '{print $1}'); fi
  rs_gen=$(sed -n 1p "$rs" 2>/dev/null | tr ' ' '\n' | sed -n 's/^gen=//p')
  rs_tok=$(sed -n 1p "$rs" 2>/dev/null | tr ' ' '\n' | sed -n 's/^token=//p')
  if [ "$runstate" != finished ]; then
    echo "FEHLER: Stillstand nicht belegt (run.state=$runstate); Recovery BLOCKED." >&2
    echo 'Ein Timeout, Verbindungsabbruch oder fehlender Abschlussmarker ist kein' >&2
    echo 'Stillstandsnachweis. Manuell zu klaeren, dann bewusst entscheiden:' >&2
    echo "  1) laeuft der Lauf noch? ps auf $HA_TARGET, Heartbeat '$BACKUP/heartbeat', Log pruefen" >&2
    echo "  2) Dateien gegen '$BACKUP/SHA256SUMS' und gegen das Stage-Manifest pruefen" >&2
    echo "  3) Sperre '$LOCK' und Claim '$LOCK/claim.d/holder' nur nach eigener Entscheidung raeumen" >&2
    return 1
  fi
  [ "$rs_gen" = "$holder_gen" ] || {
    echo "FEHLER: Abschlussmarker gehoert zu einer anderen Generation ($rs_gen)" >&2
    return 1
  }
  [ "$rs_tok" = "$TOKEN" ] || {
    echo "FEHLER: Abschlussmarker gehoert zu einem anderen Token ($rs_tok)" >&2
    return 1
  }
  echo "RECOVERY_LIFECYCLE: Lauf abgeschlossen ($(cat "$rs"))"
  ss="$BACKUP/swap-state"
  if [ -f "$ss" ] && [ "$(cat "$ss")" = complete ]; then
    echo 'FEHLER: Tausch war vollstaendig; dafuer ist der regulaere Rollback zustaendig' >&2
    return 1
  fi
  echo "RECOVERY_PRECONDITIONS_OK: op=$holder_op token=$holder_tok gen=$holder_gen runstate=$runstate"
  return 0
}
recover_lock() {
  GEN=$(cat "$LOCK/gen")
  # Die Uebernahme ist selbst atomar: nur ein Recovery darf sie ausfuehren
  # (takeover.d), und der Claim bleibt durchgehend belegt - der Holder wird
  # ersetzt, das Verzeichnis nie entfernt. Kein Fenster, in dem ein
  # konkurrierender Erwerber mkdir gewinnen koennte.
  mkdir "$LOCK/takeover.d" 2>/dev/null || {
    echo 'FEHLER: andere Recovery laeuft (takeover.d belegt)' >&2
    return 1
  }
  stale="$LOCK/claim.d/holder.stale-$(date -u +%Y%m%dT%H%M%SZ)-$$"
  ( set -C; printf '%s' "$holder" > "$stale" ) 2>/dev/null || {
    rmdir "$LOCK/takeover.d" 2>/dev/null || true
    echo 'FEHLER: alter Claim nicht sicherbar' >&2
    return 1
  }
  # Unmittelbar vor dem Ersetzen erneut lesen: hat sich der Holder geaendert,
  # wird nicht uebernommen.
  if [ "$(cat "$LOCK/claim.d/holder")" != "$holder" ]; then
    rmdir "$LOCK/takeover.d" 2>/dev/null || true
    echo 'FEHLER: Claim hat sich waehrend der Uebernahme geaendert; fail-closed' >&2
    return 1
  fi
  printf 'op=recover token=%s gen=%s pid=%s at=%s\n' "$TOKEN" "$GEN" "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$LOCK/claim.d/holder.new"
  mv "$LOCK/claim.d/holder.new" "$LOCK/claim.d/holder" || {
    rmdir "$LOCK/takeover.d" 2>/dev/null || true
    echo 'FEHLER: Holder nicht atomar ersetzbar' >&2
    return 1
  }
  CLAIM_HELD=1
  claim_is_ours recover || {
    rmdir "$LOCK/takeover.d" 2>/dev/null || true
    echo 'FEHLER: Claim nach Uebernahme nicht unser; fail-closed' >&2
    return 1
  }
  rmdir "$LOCK/takeover.d" 2>/dev/null || true
  LOCK_MODE=recovery
  echo "RECOVERY_LOCK_TAKEN: alter Claim als $(basename "$stale") gesichert"
  return 0
}

# --- Pruefung 1: vor dem Sperrerwerb (rein lesend, ohne HA-Aufruf) ---------
if [ "$MODE" = recover ]; then
  MIXED_OK=1
  # Reihenfolge: erst der Lauf-Lebenszyklus, dann der Backup-Bestand. Ein noch
  # laufender Installer hat sein Vollbackup nachweislich noch nicht geschrieben;
  # er muss deshalb als "nicht abgeschlossen" abgelehnt werden und nicht an
  # einem fehlenden Verzeichnis scheitern.
  have_lock=0
  [ -d "$LOCK" ] && have_lock=1
  if [ "$have_lock" -eq 1 ]; then
    recovery_preconditions || exit 1
  fi
  verify_all pre-lock
  if [ "$verify_state" = already ]; then
    echo "ALREADY_ROLLED_BACK: benannte Dateien entsprechen dem geprueften Backup; keine HA-Aktion."
    exit 0
  fi
  [ "$have_lock" -eq 1 ] || { echo 'FEHLER: keine Sperre vorhanden; Recovery nicht erforderlich' >&2; exit 1; }
  recover_lock || exit 1
else
  verify_all pre-lock
  if [ "$verify_state" = already ]; then
    echo "ALREADY_ROLLED_BACK: benannte Dateien entsprechen dem geprueften Backup; keine HA-Aktion."
    exit 0
  fi
  lock_acquire || exit 1
fi

# --- K3: Pruefung 2 direkt nach dem Sperrerwerb ----------------------------
verify_all post-lock || exit 1
before_entries=$(hash_file "$ENTRIES")
before_data=$(data_digest)
before_other=$(other_digest)
# Erst jetzt, nach Sperrerwerb und Revalidierung, wird der Dienst beobachtet.
was_running=0
if [ "$MODE" = recover ]; then
  core_stats=$(ha core stats --no-progress --raw-json 2>/dev/null || echo '')
  if printf '%s' "$core_stats" | jq -e '.result == "ok"' >/dev/null 2>&1; then
    was_running=1
  elif ! printf '%s' "$core_stats" | jq -e '.result == "error" and .error_key == "homeassistant_not_running_error"' >/dev/null 2>&1; then
    echo 'FEHLER: Core-Zustand unklar; Recovery bricht ab, Sperre bleibt' >&2
    exit 1
  fi
elif running_guard; then was_running=1; fi

stopped_by_us=0
started=0
swap_started=0
cleanup() {
  rc=$?
  trap - EXIT
  for f in $FILE_LIST; do rm -f "$CURRENT/$f.r33.rollback.new"; done
  if [ "$stopped_by_us" -eq 1 ] && [ "$started" -eq 0 ]; then
    if [ "$swap_started" -eq 1 ]; then
      echo 'FEHLER: Tausch hat begonnen; Core bleibt gestoppt, Sperre bleibt erhalten' >&2
    else
      ha core start --no-progress --raw-json </dev/null >/dev/null 2>&1 || true
    fi
  fi
  exit "$rc"
}
trap cleanup EXIT

if [ "$was_running" -eq 1 ]; then
  stop=$(ha core stop --no-progress --raw-json </dev/null)
  printf '%s' "$stop" | jq -e '.result == "ok"' >/dev/null
  stopped_by_us=1
fi
if [ "$ROLLBACK_LOCK_WAIT" != 0 ]; then sleep "$ROLLBACK_LOCK_WAIT"; fi
stopped=0
for _ in 1 2 3 4 5 6 7 8; do
  if stop_guard; then stopped=1; break; fi
  sleep 2
done
[ "$stopped" -eq 1 ] || { echo 'FEHLER: Core-Stopp nicht bestaetigt; kein Tausch' >&2; exit 1; }

# --- K3: Pruefung 3 unmittelbar vor dem Tausch -----------------------------
verify_all pre-swap || exit 1
[ "$(hash_file "$ENTRIES")" = "$before_entries" ] || { echo 'FEHLER: core.config_entries waehrend des Laufs veraendert' >&2; exit 1; }
[ "$(data_digest)" = "$before_data" ] || { echo 'FEHLER: Datenverzeichnis waehrend des Laufs veraendert' >&2; exit 1; }
[ "$(other_digest)" = "$before_other" ] || { echo 'FEHLER: andere Integrationsdateien waehrend des Laufs veraendert' >&2; exit 1; }

# Jede Quelldatei erst separat kopieren und hashen; ausschliesslich die vom
# Paket benannten Dateinamen werden anschliessend atomar ersetzt.
for f in $FILE_LIST; do
  cp -p "$BACKUP/integration/$f" "$CURRENT/$f.r33.rollback.new"
  test "$(hash_file "$CURRENT/$f.r33.rollback.new")" = "$(hash_file "$BACKUP/integration/$f")"
done
swap_started=1
for f in $FILE_LIST; do mv "$CURRENT/$f.r33.rollback.new" "$CURRENT/$f"; done
for f in $FILE_LIST; do test "$(hash_file "$CURRENT/$f")" = "$(hash_file "$BACKUP/integration/$f")"; done
test "$(other_digest)" = "$before_other"
test "$(hash_file "$ENTRIES")" = "$before_entries"
test "$(data_digest)" = "$before_data"
test -z "$(find "$CURRENT" -name '*.r33.rollback.new' -print -quit)"

if [ "$was_running" -eq 1 ]; then
  start=$(ha core start --no-progress --raw-json </dev/null)
  printf '%s' "$start" | jq -e '.result == "ok"' >/dev/null
  started=1
  sleep "$ROLLBACK_START_WAIT"
  running_guard || { echo 'FEHLER: Core nicht bestaetigt gestartet' >&2; exit 1; }
fi
# Das Werkzeug veraendert nie Sperre, core.config_entries oder /config/nabu_core.
echo "ROLLBACK_STAGED_STARTED_UNVERIFIED: Dateien zurueck; Sperre bleibt (Modus $LOCK_MODE)."
exit 10

REMOTE
