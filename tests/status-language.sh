#!/usr/bin/env bash
# Use a private runtime directory and the test process as a live worker.
# shellcheck disable=SC2034
set -euo pipefail
cd "$(dirname -- "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
export HOME="$work/home" XDG_CONFIG_HOME="$work/config" XDG_STATE_HOME="$work/state"
export XDG_CACHE_HOME="$work/cache" XDG_RUNTIME_DIR="$work/runtime"
export CHECK_UPDATES=no INHIBIT_SLEEP=no TERM=dumb LOG_FILE="$work/log"
mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
# shellcheck disable=SC1090
source <(sed '/^# -------------------- Main --------------------/,$d' borgbase_manager.sh)
trap - ERR

fail() { printf 'FAIL %s\n' "$*" >&2; exit 1; }
check_pair() {
    [[ "$(UI_LANG=en localize_status_text "$1")" == "$2" ]] || fail "DE -> EN: $1"
    [[ "$(UI_LANG=de localize_status_text "$2")" == "$1" ]] || fail "EN -> DE: $2"
}

for key in "${!STATUS_DE[@]}"; do
    check_pair "${STATUS_DE[$key]}" "${STATUS_EN[$key]}"
done
check_pair 'JOB gestartet (PID: 456)' 'Job started (PID: 456)'
check_pair 'UPLOAD: Warte auf Neuversuch 3/12...' 'UPLOAD: Waiting for retry 3/12...'
check_pair 'UPLOAD: test läuft...' 'UPLOAD: test running...'
check_pair 'DOWNLOAD: läuft & running\test läuft...' 'DOWNLOAD: läuft & running\test running...'
check_pair '✗ UPLOAD: UNTERBROCHEN (rc=143) – mit 1 fortsetzen' '✗ UPLOAD: INTERRUPTED (rc=143) – resume with 1'
check_pair '✗ DOWNLOAD: UNTERBROCHEN (Neustart/Abbruch) – bitte erneut starten' '✗ DOWNLOAD: INTERRUPTED (reboot/abort) – please start again'
check_pair 'External status: running...' 'External status: running...'
echo 'PASS translated job, repository, retry and interruption messages in both directions'

write_pid_record "$$"
echo "$(( $(date +%s) - 115 ))" > "$START_FILE"
archive='panzerbackup-test-2026-12-29-170900'
job_de="UPLOAD: $archive läuft (Versuch 1/6)..."
job_en="UPLOAD: $archive running (attempt 1/6)..."
repo_de='OK: Verbindung erfolgreich hergestellt.'
repo_en='OK: Connection established successfully.'
check_menu() {
    local saved="$1" choice="$2" job="$3" repo="$4" expected_job="$5" expected_repo="$6" output
    printf 'UI_LANG=%s\nSRC_DIR="%s"\n' "$saved" "$HOME" > "$ENV_FILE"
    set_job_status "$job"
    set_conn_status "$repo"
    # Select the opposite language, open live progress, return, then quit.
    output="$(printf '%s\n9\nqq\n' "$choice" | timeout 10 script -qec 'bash ./borgbase_manager.sh' /dev/null | strip_ansi)"
    [[ "$output" == *"Job:   $expected_job ("* && "$output" == *"Repo:  $expected_repo"* ]] || fail 'main menu'
    [[ "$output" == *"Job: $expected_job ("* && "$output" == *"Repo: $expected_repo"* ]] || fail 'live view'
    [[ "$output" != *"$job"* && "$output" != *"$repo"* ]] || fail 'mixed languages'
    [[ "$output" =~ \([0-9]+m\ [0-9]+s\) ]] || fail 'elapsed time'
    [[ "$(<"$JOB_STATUS_FILE")" == "$job" && "$(<"$CONN_STATUS_FILE")" == "$repo" ]] || fail 'viewer rewrote status'
}
check_menu de 2 "$job_de" "$repo_de" "$job_en" "$repo_en"
check_menu en 1 "$job_en" "$repo_en" "$job_de" "$repo_de"
rm -f "$START_FILE"
[[ "$(UI_LANG=de get_job_status_formatted | strip_ansi)" == "$job_de (läuft)" ]] || fail 'German duration fallback'
set_job_status "$job_de"
[[ "$(bash ./borgbase_manager.sh status)" == "$job_en (running)" ]] || fail 'CLI saved language'
echo 'PASS interactive language selection, live view, elapsed time and CLI fallback'

(
    R=red G=green Y=yellow NC=""
    set_job_status 'DOWNLOAD: ERROR test läuft...'
    set_conn_status 'WARNUNG: Repo gesperrt (Lock-Timeout).'
    [[ "$(UI_LANG=en get_job_status_formatted)" == 'yellowDOWNLOAD: ERROR test running... (running)' ]] || fail 'archive name affected colour'
    [[ "$(UI_LANG=en get_conn_status_formatted)" == 'yellowWARNING: Repo locked (timeout).' ]] || fail 'lock warning'
    rm -f "$PID_FILE"
    atomic_write "$STOP_REQUEST_FILE" manual
    set_job_status "$(UI_LANG=en stopped_job_status DOWNLOAD)"
    [[ "$(UI_LANG=de get_job_status_formatted)" == 'red✗ DOWNLOAD: GESTOPPT (manuell) – mit 2 neu starten' ]] || fail 'manual stop'
    atomic_write "$STOP_REQUEST_FILE" 'lock_broken'
    set_job_status "$(UI_LANG=de stopped_job_status UPLOAD)"
    [[ "$(UI_LANG=en get_job_status_formatted)" == 'red✗ UPLOAD: ABORTED – repo lock broken by another program – resume with 1' ]] || fail 'broken lock'
    set_job_status '✓ UPLOAD: Finished'
    [[ "$(UI_LANG=de get_job_status_formatted)" == 'green✓ UPLOAD: Abgeschlossen' ]] || fail 'upload success'
)
echo 'PASS status colours, manual stop and broken repository lock'

set_job_status "$job_de"
rm -f "$PID_FILE" "$STOP_REQUEST_FILE"
[[ "$(UI_LANG=en get_job_status)" == '✗ UPLOAD: INTERRUPTED (reboot/abort) – resume with 1' ]] || fail 'missing worker'
[[ "$(UI_LANG=de get_job_status)" == '✗ UPLOAD: UNTERBROCHEN (Neustart/Abbruch) – mit 1 fortsetzen' ]] || fail 'interruption in German'
set_job_status 'UPLOAD: Prune/Compact (nachher)...'
[[ "$(UI_LANG=en get_job_status)" == '✓ UPLOAD: Finished (only cleanup interrupted)' && -e "$PRUNE_NEEDED_FLAG" ]] || fail 'post-upload cleanup'
[[ "$(UI_LANG=de show_next_step_hint)" == *'vollständig gesichert'* ]] || fail 'cleanup hint'

# A missing image fails before any SSH or Borg setup. Check the actual worker
# output on disk to ensure the saved language did not override the menu.
if BORGBASE_WORKER_LANG=de bash ./borgbase_manager.sh --worker upload --image "$work/missing.pzb" 2>/dev/null; then
    fail 'worker accepted missing file'
fi
[[ "$(<"$JOB_STATUS_FILE")" == '✗ UPLOAD: Image fehlt – Backup-Platte prüfen' ]] || fail 'worker language'
[[ "$(UI_LANG=en get_job_status)" == '✗ UPLOAD: Image missing – check backup drive' ]] || fail 'worker result'
echo 'PASS worker language, interruption recovery and cleanup hints'
