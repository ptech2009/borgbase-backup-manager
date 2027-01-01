#!/usr/bin/env bash
# BorgBase Backup Manager v1.8.29
#
# Features / Fixes:
# - SECURITY FIX: Uses BORG_PASSCOMMAND to prevent environment leak
# - PANZERBACKUP: Never clean up before a verified image upload.
# - SMART PRUNE: Different retention policies for Panzerbackup vs. Data backups
# - INTERACTIVE CLEANUP: Manual selection with immediate deletion
# - AUTO-DETECT: Automatically finds newest mounted Panzerbackup
# - FIXED: Detects any mount whose name contains "panzerbackup" (any spelling),
#          e.g. /mnt/Panzerbackup-OAI - not just /media/* and /run/media/*
# - FAULT TOLERANT: Detects jobs interrupted by reboot/crash/kill (PID + boot_id
#        + start time) instead of showing a stale "running" status forever
# - RESUME: Remembers an unfinished upload across reboots; the menu explains
#        what to do and option 1 resumes it with the same file
# - PZB: Recognizes the single-file .pzb container of Panzerbackup 3.x
#        (Proxmox disaster recovery) in addition to the RAW *.img.zst images
# - INTERACTIVE PRUNE: Shows archives before deletion for safety
# - UI: Always handles DE/EN selection, better progress output.
# - ROBUSTNESS: Better error handling and connection testing.
# - BUGFIX: Fixed crash on missing .env file.
# - BUGFIX: Fixed crash on connection test failure
# - BUGFIX: Fixed confusing confirmation when no archives selected
# - BUGFIX: Upload now continues when user skips manual deletion
# - BUGFIX: Fixed placeholder replacement in archive names
# - BUGFIX: Fixed {hostname}/{date} substitution using sed (bash brace issue)
# - IMPROVED: Clear log messages after upload/download
# - IMPROVED: AUTO_ACCEPT_HOSTKEY=yes by default (ssh-keyscan on first connect)
# - IMPROVED: SSH keepalive defaults for long BorgBase uploads
# - IMPROVED: Desktop sleep inhibition for long uploads on Linux workstations
# - FIXED: Passphrase file is stored in plaintext but protected via chmod 600;
#          wizard text now correctly states this instead of claiming encryption.
#
# Requirements:
# bash >= 4, borg >= 1.2, ssh, findmnt(optional), ssh-keygen(optional), ssh-keyscan(optional)
set -euo pipefail
umask 077
set -E
trap 'rc=$?; echo "ERROR at line $LINENO: $BASH_COMMAND (rc=$rc)" >&2; exit $rc' ERR
[[ "${DEBUG:-0}" == "1" ]] && set -x

# -------------------- Colors --------------------
if [[ -t 1 ]]; then
    R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[34m'; C=$'\e[36m'; NC=$'\e[0m'
    BOLD=$'\e[1m'
else
    R=""; G=""; Y=""; B=""; C=""; NC=""
    BOLD=""
fi

# -------------------- UI constants --------------------
APP_NAME="BorgBase Backup Manager"
APP_VERSION="v1.8.30"

strip_ansi() { sed -r 's/\x1B\[[0-9;]*[mK]//g'; }

pad_to_width() {
    local width="$1"
    local s="$2"
    local plain len pad
    plain="$(printf '%s' "$s" | strip_ansi)"
    len="${#plain}"
    if (( len >= width )); then
        printf '%s' "$s"
        return 0
    fi
    pad=$((width - len))
    printf '%s%*s' "$s" "$pad" ""
}

format_duration() {
    local sec="${1:-0}"
    local h m s
    h=$((sec/3600))
    m=$(((sec%3600)/60))
    s=$((sec%60))
    if (( h > 0 )); then
        printf "%dh %02dm %02ds" "$h" "$m" "$s"
    else
        printf "%dm %02ds" "$m" "$s"
    fi
}

# -------------------- Paths (per-user) --------------------
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/borgbase-backup-manager"
ENV_FILE="${CONFIG_DIR}/borgbase-manager.env"
DEFAULT_PASSPHRASE_FILE="${CONFIG_DIR}/borg_passphrase"
DEFAULT_SSHKEY_PASSPHRASE_FILE="${CONFIG_DIR}/sshkey_passphrase"
DEFAULT_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/borgbase-backup-manager"
mkdir -p "$CONFIG_DIR" "$DEFAULT_STATE_DIR" 2>/dev/null || true

# Runtime dir for PID/STATUS
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
if [[ ! -d "$RUNTIME_DIR" || ! -w "$RUNTIME_DIR" ]]; then
    RUNTIME_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/borgbase-backup-manager"
    mkdir -p "$RUNTIME_DIR" 2>/dev/null || RUNTIME_DIR="/tmp"
fi

# Separate status channels:
JOB_STATUS_FILE="${RUNTIME_DIR}/borgbase-job-status"
CONN_STATUS_FILE="${RUNTIME_DIR}/borgbase-conn-status"
PID_FILE="${RUNTIME_DIR}/borgbase-worker.pid"
START_FILE="${RUNTIME_DIR}/borgbase-worker.start"
PRUNE_NEEDED_FLAG="${RUNTIME_DIR}/borgbase-prune-needed"
# Written by "stop" (menu s / CLI) or the lock watchdog; the worker reads the
# reason from it and ends with "stopped" instead of "error"/"interrupted".
STOP_REQUEST_FILE="${RUNTIME_DIR}/borgbase-stop-request"
# Lives in the persistent state dir: $XDG_RUNTIME_DIR is wiped on reboot, but
# an unfinished upload must still be known afterwards.
UPLOAD_MARKER_FILE="${DEFAULT_STATE_DIR}/upload-in-progress"
UPLOAD_IMAGE=""
# Interactive workers may only clean up the exact Panzerbackup plan confirmed
# in the menu. The foreground upload command uses its configured policy.
PANZER_PLAN_HASH=""

# -------------------- Defaults --------------------
UI_LANG="${UI_LANG:-}"
REPO="${REPO:-ssh://user@user.repo.borgbase.com/./repo}"
SRC_DIR="${SRC_DIR:-}"
SSH_KEY="${SSH_KEY:-}"
PREFERRED_KEY_HINT="${PREFERRED_KEY_HINT:-vorta}"
SSH_KNOWN_HOSTS="${SSH_KNOWN_HOSTS:-$HOME/.ssh/known_hosts}"
LOG_FILE="${LOG_FILE:-$DEFAULT_STATE_DIR/borgbase-manager.log}"
PASSPHRASE_FILE="${PASSPHRASE_FILE:-$DEFAULT_PASSPHRASE_FILE}"
SSH_KEY_PASSPHRASE_FILE="${SSH_KEY_PASSPHRASE_FILE:-$DEFAULT_SSHKEY_PASSPHRASE_FILE}"
PRUNE="${PRUNE:-yes}"
KEEP_LAST="${KEEP_LAST:-14}"
KEEP_LAST_PANZERBACKUP="${KEEP_LAST_PANZERBACKUP:-1}"
DEFAULT_TEMPLATE='panzerbackup-{hostname}-{date}'
PANZERBACKUP_ARCHIVE_NAME="${PANZERBACKUP_ARCHIVE_NAME:-$DEFAULT_TEMPLATE}"
SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-10}"
SSH_SERVER_ALIVE_INTERVAL="${SSH_SERVER_ALIVE_INTERVAL:-20}"
SSH_SERVER_ALIVE_COUNT_MAX="${SSH_SERVER_ALIVE_COUNT_MAX:-30}"
SSH_TCP_KEEPALIVE="${SSH_TCP_KEEPALIVE:-yes}"
SSH_IPQOS="${SSH_IPQOS:-none}"
BORG_LOCK_WAIT="${BORG_LOCK_WAIT:-60}"
BORG_TEST_LOCK_WAIT="${BORG_TEST_LOCK_WAIT:-1}"
# CHANGED: default is now "yes" so first-time connections work automatically
AUTO_ACCEPT_HOSTKEY="${AUTO_ACCEPT_HOSTKEY:-yes}"
AUTO_TEST_SSH="${AUTO_TEST_SSH:-yes}"
AUTO_TEST_REPO="${AUTO_TEST_REPO:-yes}"
INHIBIT_SLEEP="${INHIBIT_SLEEP:-yes}"          # prevents sleep/idle while worker runs (systemd-inhibit)
INHIBIT_WHAT="${INHIBIT_WHAT:-sleep:idle:handle-lid-switch}"
INHIBIT_FALLBACK_WHAT="${INHIBIT_FALLBACK_WHAT:-sleep:idle}"
INHIBIT_MODE="${INHIBIT_MODE:-block}"
INHIBIT_WHY="${INHIBIT_WHY:-BorgBase Backup Manager}"

BORG_CHECKPOINT_INTERVAL="${BORG_CHECKPOINT_INTERVAL:-300}"   # seconds (helps survive interruptions)
PRUNE_AFTER_CREATE="${PRUNE_AFTER_CREATE:-yes}"
PRUNE_BEFORE_CREATE="${PRUNE_BEFORE_CREATE:-yes}"             # data directories only
AUTO_RETRY_ON_SSH_DISCONNECT="${AUTO_RETRY_ON_SSH_DISCONNECT:-yes}"  # auto-retry on Broken Pipe
UPLOAD_MAX_RETRIES="${UPLOAD_MAX_RETRIES:-5}"                 # max retry attempts on SSH disconnect
UPLOAD_RETRY_DELAY="${UPLOAD_RETRY_DELAY:-30}"                # seconds to wait before each retry
# Borg 1.x notices a broken repo lock only at the very end. Another client on
# this PC (e.g. Vorta) running "borg break-lock" lets it write into the repo at
# the same time as our job - the watchdog stops our job as soon as it sees that.
LOCK_WATCHDOG="${LOCK_WATCHDOG:-yes}"
STOP_GRACE_SECONDS="${STOP_GRACE_SECONDS:-60}"                # wait for borg's checkpoint before killing

# Desktop-Schonung: Borg mit niedriger CPU-/IO-Priorität ausführen, damit der
# Rechner während des Uploads bedienbar bleibt (kein ruckelnder Mauszeiger).
# Die Idle-IO-Klasse (ionice -c3) ist hier der wirksamste Hebel gegen UI-Hänger.
LIMIT_RESOURCES="${LIMIT_RESOURCES:-yes}"     # yes = Borg via nice/ionice einbremsen
NICE_LEVEL="${NICE_LEVEL:-19}"                # CPU-Niceness 0..19 (19 = maximal rücksichtsvoll)
IONICE_CLASS="${IONICE_CLASS:-3}"             # IO-Klasse: 1=realtime 2=best-effort 3=idle
IONICE_LEVEL="${IONICE_LEVEL:-7}"             # Priorität 0..7 innerhalb best-effort (bei idle ignoriert)

# -------------------- Load config --------------------
# Parse the manager file as data. Never execute files in the caller's directory.
load_env() {
    local line key value
    [[ -e "$ENV_FILE" ]] || return 0
    [[ -r "$ENV_FILE" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ ! "$line" =~ ^[[:space:]]*([A-Z_][A-Z_0-9]*)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
            echo "Invalid configuration line in $ENV_FILE" >&2
            return 1
        fi
        key="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
        if [[ "$value" =~ ^\"(.*)\"[[:space:]]*(#.*)?$ || "$value" =~ ^\'(.*)\'[[:space:]]*(#.*)?$ ]]; then
            value="${BASH_REMATCH[1]}"
        else
            value="${value%%[[:space:]]*}"
        fi
        case "$key" in
            REPO|SRC_DIR|SSH_KEY|PREFERRED_KEY_HINT|SSH_KNOWN_HOSTS|LOG_FILE|PASSPHRASE_FILE|SSH_KEY_PASSPHRASE_FILE|\
            PRUNE|PRUNE_BEFORE_CREATE|PRUNE_AFTER_CREATE|KEEP_LAST|KEEP_LAST_PANZERBACKUP|PANZERBACKUP_ARCHIVE_NAME|\
            SSH_CONNECT_TIMEOUT|SSH_SERVER_ALIVE_INTERVAL|SSH_SERVER_ALIVE_COUNT_MAX|SSH_TCP_KEEPALIVE|SSH_IPQOS|\
            BORG_LOCK_WAIT|BORG_TEST_LOCK_WAIT|AUTO_ACCEPT_HOSTKEY|AUTO_TEST_SSH|AUTO_TEST_REPO|UI_LANG|DOWNLOAD_DEST_DIR|\
            INHIBIT_SLEEP|INHIBIT_WHAT|INHIBIT_FALLBACK_WHAT|INHIBIT_MODE|INHIBIT_WHY|BORG_CHECKPOINT_INTERVAL|\
            AUTO_RETRY_ON_SSH_DISCONNECT|UPLOAD_MAX_RETRIES|UPLOAD_RETRY_DELAY|LOCK_WATCHDOG|STOP_GRACE_SECONDS|\
            LIMIT_RESOURCES|NICE_LEVEL|IONICE_CLASS|IONICE_LEVEL)
                case "$key" in
                    SRC_DIR|SSH_KEY|SSH_KNOWN_HOSTS|LOG_FILE|*PASSPHRASE_FILE|DOWNLOAD_DEST_DIR)
                        value="${value/#\$HOME\//$HOME/}"
                        value="$(expand_path "$value")" ;;
                esac
                printf -v "$key" '%s' "$value" ;;
            *) echo "Ignoring unknown configuration key $key" >&2 ;;
        esac
    done < "$ENV_FILE"
}

# -------------------- Resource limiting (desktop responsiveness) --------------------
# Baut ein Präfix-Array (nice/ionice), das den borg-Aufrufen vorangestellt wird.
# Die gespawnte ssh-Verbindung erbt die Prioritäten automatisch.
BORG_NICE=()
build_resource_prefix() {
    BORG_NICE=()
    [[ "${LIMIT_RESOURCES:-yes}" == "yes" ]] || return 0
    if command -v nice >/dev/null 2>&1; then
        BORG_NICE+=(nice -n "${NICE_LEVEL:-19}")
    fi
    if command -v ionice >/dev/null 2>&1; then
        case "${IONICE_CLASS:-3}" in
            3)   BORG_NICE+=(ionice -c 3) ;;                                  # idle: nur freie IO-Slots
            1|2) BORG_NICE+=(ionice -c "${IONICE_CLASS}" -n "${IONICE_LEVEL:-7}") ;;
            *)   : ;;                                                         # ungültig -> kein ionice
        esac
    fi
}

# -------------------- i18n --------------------
say() { local de="$1" en="$2"; [[ "${UI_LANG:-de}" == "en" ]] && echo -e "$en" || echo -e "$de"; }

pause() {
    # Always show a prompt: a bare read looks like a hang after long jobs.
    local msg; msg="$(say '\nWeiter mit Enter... ' '\nPress Enter to continue... ')"
    read -r -p "$(echo -e "$msg")" _ || true
}

# -------------------- Status (JOB + CONN) --------------------
# Atomic write (tmp + rename) so readers never see a half-written file.
atomic_write() {
    local file="$1" content="$2" tmp
    tmp="${file}.tmp.$$"
    if printf '%s\n' "$content" > "$tmp" 2>/dev/null && mv -f "$tmp" "$file" 2>/dev/null; then
        return 0
    fi
    rm -f "$tmp" 2>/dev/null || true
    printf '%s\n' "$content" > "$file" 2>/dev/null || true
}

set_job_status() { atomic_write "$JOB_STATUS_FILE" "$1"; }
set_conn_status() { atomic_write "$CONN_STATUS_FILE" "$1"; }

# Keep the single-line status format readable by older workers. The same
# translations are used to write a status and to display it in another session.
declare -A STATUS_DE=() STATUS_EN=()
status_pair() { STATUS_DE[$1]="$2"; STATUS_EN[$1]="$3"; }
status_pair passphrase_missing 'FEHLER: Repo-Passphrase fehlt.' 'ERROR: Missing repo passphrase.'
status_pair hostkey_error 'FEHLER: SSH Hostkey Problem. Bitte known_hosts prüfen.' 'ERROR: SSH hostkey problem. Please check known_hosts.'
status_pair ssh_auth_failed 'FEHLER: SSH Auth fehlgeschlagen.' 'ERROR: SSH auth failed.'
status_pair ssh_test_failed 'FEHLER: SSH Test fehlgeschlagen.' 'ERROR: SSH test failed.'
status_pair repo_busy 'OK: Repo erreichbar (BUSY).' 'OK: Repo reachable (BUSY).'
status_pair repo_locked 'WARNUNG: Repo gesperrt (Lock-Timeout).' 'WARNING: Repo locked (timeout).'
status_pair repo_damaged 'FEHLER: Repo beschädigt – borg check --repair nötig.' 'ERROR: Repo damaged – borg check --repair needed.'
status_pair connected 'OK: Verbindung erfolgreich hergestellt.' 'OK: Connection established successfully.'
status_pair connection_failed 'FEHLER: Repo-Verbindung fehlgeschlagen.' 'ERROR: Repo connection failed.'

status_pair image_missing '✗ UPLOAD: Image fehlt – Backup-Platte prüfen' '✗ UPLOAD: Image missing – check backup drive'
status_pair upload_preparing 'UPLOAD: Wird vorbereitet...' 'UPLOAD: Preparing...'
status_pair upload_setup_failed 'UPLOAD: FEHLER – Borg-Setup fehlgeschlagen' 'UPLOAD: ERROR – Borg setup failed'
status_pair source_missing 'UPLOAD: FEHLER – Quelle nicht gefunden' 'UPLOAD: ERROR – source not found'
status_pair no_image 'UPLOAD: FEHLER – Kein Panzerbackup-Image (*.img.zst[.gpg] / *.pzb) gefunden' 'UPLOAD: ERROR – No Panzerbackup image (*.img.zst[.gpg] / *.pzb) found'
status_pair check_image '✗ UPLOAD: Image prüfen – siehe Log' '✗ UPLOAD: Check image – see log'
status_pair pre_cleanup 'UPLOAD: Prune/Compact (vorher)...' 'UPLOAD: Prune/Compact (pre)...'
status_pair pre_cleanup_failed '✗ UPLOAD: Bereinigung vor Upload fehlgeschlagen' '✗ UPLOAD: Pre-upload cleanup failed'
status_pair verify_image 'UPLOAD: Prüfe Image im Archiv...' 'UPLOAD: Checking archived image...'
status_pair upload_done '✓ UPLOAD: Abgeschlossen' '✓ UPLOAD: Finished'
status_pair post_cleanup 'UPLOAD: Prune/Compact (nachher)...' 'UPLOAD: Prune/Compact (post)...'
status_pair cleanup_failed '✓ UPLOAD: Gespeichert – FEHLER bei Bereinigung' '✓ UPLOAD: Stored – cleanup ERROR'
status_pair upload_failed '✗ UPLOAD: FEHLER – siehe Log' '✗ UPLOAD: ERROR – see log'

status_pair download_preparing 'DOWNLOAD: Wird vorbereitet...' 'DOWNLOAD: Preparing...'
status_pair download_setup_failed 'DOWNLOAD: FEHLER – Borg-Setup fehlgeschlagen' 'DOWNLOAD: ERROR – Borg setup failed'
status_pair destination_missing 'DOWNLOAD: FEHLER – Zielverzeichnis nicht erreichbar' 'DOWNLOAD: ERROR – destination not accessible'
status_pair download_done '✓ DOWNLOAD: Abgeschlossen' '✓ DOWNLOAD: Finished'
status_pair download_failed '✗ DOWNLOAD: FEHLER – siehe Log' '✗ DOWNLOAD: ERROR – see log'

status_pair repair_repo 'REPARATUR: Repository läuft...' 'REPAIR: repository running...'
status_pair repair_repo_failed 'FEHLER: Repo-Reparatur fehlgeschlagen.' 'ERROR: Repo repair failed.'
status_pair repair_archives 'REPARATUR: Archive laufen...' 'REPAIR: archives running...'
status_pair repair_archives_failed 'FEHLER: Archiv-Reparatur fehlgeschlagen.' 'ERROR: Archive repair failed.'

status_pair invalid_retention '✗ UPLOAD: FEHLER – Ungültige Aufbewahrungseinstellung oder ungültiger Archivname' '✗ UPLOAD: ERROR – invalid retention or archive name'
status_pair cleanup_interrupted '✓ UPLOAD: Abgeschlossen (nur Aufräumen unterbrochen)' '✓ UPLOAD: Finished (only cleanup interrupted)'
status_pair upload_lock_broken '✗ UPLOAD: ABGEBROCHEN – Repo-Lock von anderem Programm gebrochen – mit 1 fortsetzen' '✗ UPLOAD: ABORTED – repo lock broken by another program – resume with 1'
status_pair upload_stopped '✗ UPLOAD: GESTOPPT (manuell) – mit 1 fortsetzen' '✗ UPLOAD: STOPPED (manually) – resume with 1'
status_pair download_lock_broken '✗ DOWNLOAD: ABGEBROCHEN – Repo-Lock von anderem Programm gebrochen – mit 2 neu starten' '✗ DOWNLOAD: ABORTED – repo lock broken by another program – start again with 2'
status_pair download_stopped '✗ DOWNLOAD: GESTOPPT (manuell) – mit 2 neu starten' '✗ DOWNLOAD: STOPPED (manually) – start again with 2'

status_text() {
    local de en
    case "$1" in
        started) de="JOB gestartet (PID: $2)"; en="Job started (PID: $2)" ;;
        retry)   de="UPLOAD: Warte auf Neuversuch $2..."; en="UPLOAD: Waiting for retry $2..." ;;
        attempt) de="UPLOAD: $2 läuft (Versuch $3)..."; en="UPLOAD: $2 running (attempt $3)..." ;;
        running) de="$2: $3 läuft..."; en="$2: $3 running..." ;;
        *) de="${STATUS_DE[$1]}"; en="${STATUS_EN[$1]}" ;;
    esac
    if [[ "$UI_LANG" == en ]]; then printf '%s\n' "$en"; else printf '%s\n' "$de"; fi
}

# Match entire messages. Never substitute words inside archive names or
# rewrite the worker's files just because a viewer chose another language.
localize_status_text() {
    local s="$1" key
    local started='^(JOB gestartet|Job started) \(PID: ([0-9]+)\)$'
    local retry='^UPLOAD: (Warte auf Neuversuch|Waiting for retry) ([0-9]+/[0-9]+)\.\.\.$'
    local attempt='^UPLOAD: (.*) (läuft \(Versuch|running \(attempt) ([0-9]+/[0-9]+)\)\.\.\.$'
    local running='^(UPLOAD|DOWNLOAD): (.*) (läuft|running)\.\.\.$'
    local interrupted='^✗ (UPLOAD|DOWNLOAD|JOB): (UNTERBROCHEN|INTERRUPTED) \((Neustart/Abbruch|reboot/abort|rc=[0-9]+)\) – (mit 1 fortsetzen|resume with 1|bitte erneut starten|please start again)$'
    if [[ "$s" =~ $attempt ]]; then
        status_text attempt "${BASH_REMATCH[1]}" "${BASH_REMATCH[3]}"
    elif [[ "$s" =~ $running ]]; then
        status_text running "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    elif [[ "$s" =~ $retry ]]; then
        status_text retry "${BASH_REMATCH[2]}"
    elif [[ "$s" =~ $started ]]; then
        status_text started "${BASH_REMATCH[2]}"
    elif [[ "$s" =~ $interrupted ]]; then
        local kind="${BASH_REMATCH[1]}" reason="${BASH_REMATCH[3]}"
        if [[ "$reason" == rc=* ]]; then
            interrupted_job_status "$kind" "$reason" "$reason"
        else
            interrupted_job_status "$kind" "Neustart/Abbruch" "reboot/abort"
        fi
    else
        for key in "${!STATUS_DE[@]}"; do
            if [[ "$s" == "${STATUS_DE[$key]}" || "$s" == "${STATUS_EN[$key]}" ]]; then
                status_text "$key"
                return
            fi
        done
        printf '%s\n' "$s"
    fi
}

# A status that claims a job is in progress (not finished, not failed).
job_status_is_active() {
    local s="$1"
    [[ "$s" == "✓"* || "$s" == "✗"* ]] && return 1
    [[ "$s" == *"FEHLER"* || "$s" == *"ERROR"* || "$s" == *"UNTERBROCHEN"* || "$s" == *"INTERRUPTED"* ]] && return 1
    [[ "$s" == UPLOAD* || "$s" == DOWNLOAD* || "$s" == JOB* || "$s" == Job* ]]
}

# The status that replaces an active one when its worker is gone. Once the
# post-upload prune/compact runs, the archive is already committed - only the
# cleanup was cut short, and the next upload redoes it.
interrupted_job_status() {
    local s="$1" why_de="$2" why_en="$3" kind="JOB"
    [[ "$s" == UPLOAD* ]] && kind="UPLOAD"
    [[ "$s" == DOWNLOAD* ]] && kind="DOWNLOAD"
    if [[ "$s" == *"(nachher)"* || "$s" == *"(post)"* ]]; then
        upload_done_cleanup_cut_status
    elif [[ "$kind" == "UPLOAD" ]]; then
        say "✗ UPLOAD: UNTERBROCHEN (${why_de}) – mit 1 fortsetzen" \
            "✗ UPLOAD: INTERRUPTED (${why_en}) – resume with 1"
    else
        say "✗ ${kind}: UNTERBROCHEN (${why_de}) – bitte erneut starten" \
            "✗ ${kind}: INTERRUPTED (${why_en}) – please start again"
    fi
}

upload_done_cleanup_cut_status() {
    touch "$PRUNE_NEEDED_FLAG" 2>/dev/null || true
    status_text cleanup_interrupted
}

# Did the most recent upload in the log reach "UPLOAD SUCCESSFUL"? Reads the
# log backwards and stops at the last start line; unknown counts as no.
log_last_upload_succeeded() {
    [[ -r "$LOG_FILE" ]] || return 1
    tac -- "$LOG_FILE" 2>/dev/null | awk '
        /UPLOAD (ERFOLGREICH|SUCCESSFUL)/ { ok = 1 }
        /^(UPLOAD GESTARTET|UPLOAD STARTED):/ { found = 1; exit }
        END { exit !(found && ok) }'
}

# If the status says "running" but no worker is alive (reboot, crash, kill -9,
# power loss), replace it with a clear "interrupted" status instead of lying.
reconcile_job_status() {
    [[ -s "$JOB_STATUS_FILE" ]] || return 0
    local s; s="$(tail -n1 "$JOB_STATUS_FILE" 2>/dev/null || true)"
    is_running && return 0
    if job_status_is_active "$s"; then
        rm -f "$START_FILE" 2>/dev/null || true
        s="$(interrupted_job_status "$s" "Neustart/Abbruch" "reboot/abort")"
        set_job_status "$s"
    fi
    # An "interrupted" upload whose log ends with success only lost its
    # cleanup. This also fixes statuses written by versions before v1.8.18,
    # which kept no unfinished-upload marker.
    if [[ "$s" == "✗ UPLOAD: "* && ( "$s" == *"UNTERBROCHEN"* || "$s" == *"INTERRUPTED"* ) ]] \
            && [[ ! -f "$UPLOAD_MARKER_FILE" ]] && log_last_upload_succeeded; then
        set_job_status "$(upload_done_cleanup_cut_status)"
    fi
}

# -------------------- Unfinished upload marker --------------------
# Written when borg create starts, removed after successful verification.
upload_marker_write() {
    atomic_write "$UPLOAD_MARKER_FILE" "$(printf 'started=%s\nsrc_dir=%s\nimage=%s\narchive=%s\nimage_stat=%s' \
        "$(date +%s)" "$1" "$2" "$3" "${4:-}")"
}
upload_marker_get() { sed -n "s/^$1=//p" "$UPLOAD_MARKER_FILE" 2>/dev/null | head -n1; }
upload_marker_clear() { rm -f "$UPLOAD_MARKER_FILE" 2>/dev/null || true; }
upload_unfinished() { [[ -f "$UPLOAD_MARKER_FILE" ]] && ! is_running; }

# Preserve the intended image even if the backup disk is temporarily missing.
upload_marker_image() {
    upload_marker_get image || true
}

panzer_image_stat() {
    local img="$1"
    [[ -f "$img" && ! -L "$img" && -s "$img" && -r "$img" && "$img" != *$'\n'* ]] || return 1
    TZ=UTC stat -c '%s:%y' -- "$img"
}

check_panzer_source() {
    local img="$1" previous current
    if ! current="$(panzer_image_stat "$img")"; then
        say "Image fehlt, ist leer oder nicht lesbar. Backup-Platte prüfen: $img" \
            "Image missing, empty or unreadable. Check the backup drive: $img" >&2
        return 1
    fi
    if [[ "$img" == "$(upload_marker_image)" ]]; then
        # Markers from v1.8.25 and earlier only have a path.
        previous="$(upload_marker_get image_stat || true)"
        if [[ -n "$previous" && "$previous" != "$current" ]]; then
            say 'Das Image hat sich seit dem Abbruch geändert. Datei prüfen oder mit 7 den alten Status löschen.' \
                'The image changed since the interruption. Check it or clear the previous status with 7.' >&2
            return 1
        fi
    fi
    printf '%s\n' "$current"
}

get_job_status() {
    reconcile_job_status
    if [[ -s "$JOB_STATUS_FILE" ]]; then
        localize_status_text "$(tail -n1 "$JOB_STATUS_FILE")"
    else
        say "Kein Job aktiv." "No job active."
    fi
}

get_conn_status() {
    if [[ -s "$CONN_STATUS_FILE" ]]; then
        localize_status_text "$(tail -n1 "$CONN_STATUS_FILE")"
    else
        say "Repo/Verbindung: nicht getestet." "Repo/connection: not tested."
    fi
}

get_job_status_formatted() {
    local s; s="$(get_job_status)"
    if is_running; then
        if [[ -s "$START_FILE" ]]; then
            local start now dur
            start="$(cat "$START_FILE" 2>/dev/null || echo 0)"
            now="$(date +%s)"
            dur=$((now - start))
            s="${s} ($(format_duration "$dur"))"
        else
            s="${s} ($(say 'läuft' 'running'))"
        fi
    fi
    # Only the status prefix determines the colour. Archive names can
    # contain words such as "ERROR" or "Finished".
    case "$s" in
        ✗*|"UPLOAD: FEHLER – "*|"DOWNLOAD: FEHLER – "*|"UPLOAD: ERROR – "*|"DOWNLOAD: ERROR – "*|\
        "✓ UPLOAD: Gespeichert – FEHLER"*|"✓ UPLOAD: Stored – cleanup ERROR"*) printf '%s\n' "${R}${s}${NC}" ;;
        ✓*) printf '%s\n' "${G}${s}${NC}" ;;
        UPLOAD:*|DOWNLOAD:*) printf '%s\n' "${Y}${s}${NC}" ;;
        *) printf '%s\n' "$s" ;;
    esac
}

get_conn_status_formatted() {
    local s; s="$(get_conn_status)"
    case "$s" in
        FEHLER:*|ERROR:*) printf '%s\n' "${R}${s}${NC}" ;;
        WARN*|*"(BUSY)"*) printf '%s\n' "${Y}${s}${NC}" ;;
        OK:*) printf '%s\n' "${G}${s}${NC}" ;;
        *) printf '%s\n' "$s" ;;
    esac
}

# -------------------- Process tracking --------------------
# The PID file stores "<pid> <boot_id> <starttime>". A bare PID is not enough:
# the status dir may survive a reboot (e.g. /root/.cache under sudo) and the
# PID can be reused by an unrelated process afterwards.
current_boot_id() { cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo "-"; }

# Field 22 of /proc/<pid>/stat (start time in clock ticks since boot).
proc_starttime() {
    local stat
    stat="$(cat "/proc/${1}/stat" 2>/dev/null)" || return 1
    stat="${stat##*) }"
    local -a f
    read -r -a f <<< "$stat" || true
    [[ -n "${f[19]:-}" ]] || return 1
    echo "${f[19]}"
}

write_pid_record() {
    local pid="$1" st
    st="$(proc_starttime "$pid" || echo "-")"
    atomic_write "$PID_FILE" "${pid} $(current_boot_id) ${st}"
}

read_pid() {
    local pid=""
    if [[ -s "$PID_FILE" ]]; then read -r pid _ < "$PID_FILE" 2>/dev/null || true; fi
    echo "${pid:--}"
}

drop_stale_pid() { rm -f "$PID_FILE" "$START_FILE" 2>/dev/null || true; }

is_running() {
    [[ -s "$PID_FILE" ]] || return 1
    local pid="" boot="" st=""
    read -r pid boot st < "$PID_FILE" 2>/dev/null || true
    [[ "$pid" =~ ^[0-9]+$ ]] || { drop_stale_pid; return 1; }

    # Different boot -> the worker cannot be alive anymore.
    if [[ -n "$boot" && "$boot" != "-" && "$boot" != "$(current_boot_id)" ]]; then
        drop_stale_pid; return 1
    fi
    if [[ ! -d "/proc/${pid}" ]] && ! ps -p "$pid" >/dev/null 2>&1; then
        drop_stale_pid; return 1
    fi
    # PID reused by another process?
    if [[ -n "$st" && "$st" != "-" ]]; then
        local cur; cur="$(proc_starttime "$pid" || true)"
        if [[ -n "$cur" && "$cur" != "$st" ]]; then
            drop_stale_pid; return 1
        fi
    elif [[ -r "/proc/${pid}/cmdline" ]]; then
        # Legacy record (PID only): require that it still is our worker.
        if ! tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null | grep -qE -- '--worker|systemd-inhibit'; then
            drop_stale_pid; return 1
        fi
    fi
    return 0
}

clear_status() {
    if is_running; then
        return 1
    fi
    rm -f "$JOB_STATUS_FILE" "$CONN_STATUS_FILE" "$START_FILE" "$PID_FILE" "$PRUNE_NEEDED_FLAG" "$STOP_REQUEST_FILE" 2>/dev/null || true
    upload_marker_clear
}

# Worker bookkeeping: register this process, and on any exit (error, SIGTERM,
# SIGHUP, Ctrl+C) remove our PID file and never leave a "running" status behind.
worker_register() {
    rm -f "$STOP_REQUEST_FILE" 2>/dev/null || true
    write_pid_record "$$"
    date +%s > "$START_FILE" 2>/dev/null || true
    trap worker_on_exit EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

worker_on_exit() {
    local rc=$?
    if [[ -n "${LOCK_WATCHDOG_PID:-}" ]]; then kill "$LOCK_WATCHDOG_PID" 2>/dev/null || true; fi
    local pid; pid="$(read_pid)"
    if [[ "$pid" == "$$" ]]; then
        rm -f "$PID_FILE" "$START_FILE" 2>/dev/null || true
    fi
    local s; s="$(tail -n1 "$JOB_STATUS_FILE" 2>/dev/null || true)"
    if job_status_is_active "$s" && stop_requested && [[ "$s" != *"(nachher)"* && "$s" != *"(post)"* ]]; then
        local kind="UPLOAD"
        [[ "$s" == DOWNLOAD* ]] && kind="DOWNLOAD"
        set_job_status "$(stopped_job_status "$kind")"
    elif job_status_is_active "$s"; then
        set_job_status "$(interrupted_job_status "$s" "rc=${rc}" "rc=${rc}")"
        echo "$(say "Worker beendet (rc=${rc}), Job war noch aktiv: $(date)" "Worker exited (rc=${rc}) while job was active: $(date)")" >> "$LOG_FILE" 2>/dev/null || true
    fi
}

# -------------------- Stopping a job --------------------
# start_detached_worker runs the worker under setsid: borg, ssh and
# systemd-inhibit share its session, and nothing outside of it does.
worker_sid() { ps -o sid= -p "${1:?pid}" 2>/dev/null | tr -d ' ' || true; }

stop_requested() { [[ -s "$STOP_REQUEST_FILE" ]]; }
stop_reason() { local r; read -r r _ < "$STOP_REQUEST_FILE" 2>/dev/null || true; echo "${r:-}"; }

# All running borg processes as "<pid> <sid> <subcommand> <args...>". Borg is
# often a Python script ("/usr/bin/python3 /usr/bin/borg create ..."), so the
# executable is looked up in the first argv words; a shell whose command line
# merely mentions "borg break-lock" is not a borg process.
borg_processes() {
    ps -eo pid=,sid=,args= 2>/dev/null | awk '{
        b = 0
        for (i = 3; i <= 5 && i <= NF; i++) if ($i ~ /(^|\/)borg$/) { b = i; break }
        if (!b) next
        for (j = b + 1; j <= NF && $j ~ /^-/; j++) ;
        if (j > NF) next
        line = $0; sub(/^ *[0-9]+ +[0-9]+ +/, "", line)
        print $1, $2, $j, line }'
}

# Signal only the borg processes of a worker session. SIGINT makes borg create
# write a checkpoint and exit cleanly. SIGTERM ends it without committing - used
# when another client holds the lock, so that we write nothing more.
signal_session_borg() {
    local sig="$1" sid="$2" p
    [[ "$sid" =~ ^[0-9]+$ ]] || return 1
    for p in $(borg_processes | awk -v s="$sid" '$2 == s { print $1 }'); do
        kill -"$sig" "$p" 2>/dev/null || true
    done
}

# reason: manual | lock_broken
request_job_stop() {
    local reason="$1" sid="$2" detail="${3:-}"
    stop_requested || atomic_write "$STOP_REQUEST_FILE" "${reason} $(date +%s) ${detail}"
    if [[ "$reason" == "lock_broken" ]]; then
        signal_session_borg TERM "$sid"
    else
        signal_session_borg INT "$sid"
    fi
}

stopped_job_status() {
    if [[ "$(stop_reason)" == "lock_broken" ]]; then
        status_text "${1,,}_lock_broken"
    else
        status_text "${1,,}_stopped"
    fi
}

# Worker side: log and set the final status once borg has exited after a stop.
finish_stopped_job() {
    local kind="$1"
    echo "" | tee -a "$LOG_FILE"
    if [[ "$(stop_reason)" == "lock_broken" ]]; then
        echo "$(say "✗ ${kind} ABGEBROCHEN: Ein anderes Programm hat den Repo-Lock gebrochen ($(date))." \
                    "✗ ${kind} ABORTED: another program broke the repo lock ($(date)).")" | tee -a "$LOG_FILE"
        echo "$(say '  Vor dem nächsten Upload das Repo prüfen: borg check --repository-only' \
                    '  Check the repo before the next upload: borg check --repository-only')" | tee -a "$LOG_FILE"
    else
        echo "$(say "■ ${kind} MANUELL GESTOPPT: $(date)" "■ ${kind} STOPPED MANUALLY: $(date)")" | tee -a "$LOG_FILE"
    fi
    set_job_status "$(stopped_job_status "$kind")"
}

# Wait between upload retries, but give up at once when a stop was requested.
retry_wait() {
    local i
    for (( i = 0; i < $1; i++ )); do
        stop_requested && return 1
        sleep 1
    done
    ! stop_requested
}

# Flush Borg's carriage-return progress as soon as it arrives, even into pipes.
borg_progress_lines() {
    if command -v stdbuf >/dev/null 2>&1; then
        stdbuf -oL tr '\r' '\n'
    else
        tr '\r' '\n'
    fi
}

upload_connection_failed() {
    grep -qiE 'broken pipe|connection (closed|reset|timed out|refused)|connectionclosed|connectionreseterror|timeout, server .* not responding|server .* not responding|client_loop: send disconnect|remote: .*no route to host|network is unreachable|no route to host|temporary failure in name resolution|could not resolve hostname' "$1"
}

# Shared by image and directory uploads: retain Borg's rc and also fail if a
# log/progress pipe fails. Only transport errors are eligible for a retry.
# rc and upload_error_hint are outputs in worker_upload's local scope.
run_upload_create() {
    local src_dir="$1" archive_name="$2" include_file="${3:-}"
    local attempt=0 max=$(( UPLOAD_MAX_RETRIES + 1 )) started elapsed create_out
    local -a pipe_rc create_args
    create_args=(create --lock-wait "$BORG_LOCK_WAIT" --checkpoint-interval "$BORG_CHECKPOINT_INTERVAL"
                 --stats --progress --compression lz4 "${REPO}::${archive_name}")
    if [[ -n "$include_file" ]]; then
        create_args+=(--paths-from-stdin)
    else
        create_args+=("$src_dir")
    fi
    while (( ++attempt <= max )); do
        stop_requested && return 130
        if (( attempt > 1 )); then
            set_job_status "$(status_text retry "$attempt/$max")"
            echo "$(say "Netzwerkfehler – Neuversuch ${attempt}/${max} in ${UPLOAD_RETRY_DELAY}s; vorhandene Chunks werden wiederverwendet." \
                        "Network error – retry ${attempt}/${max} in ${UPLOAD_RETRY_DELAY}s; existing chunks will be reused.")" | tee -a "$LOG_FILE"
            retry_wait "$UPLOAD_RETRY_DELAY" || return 130
        fi
        set_job_status "$(status_text attempt "$archive_name" "$attempt/$max")"
        started="$(date +%s)"
        echo "$(say "Upload-Versuch ${attempt}/${max} gestartet" "Upload attempt ${attempt}/${max} started"): $(date -Is)" | tee -a "$LOG_FILE"
        create_out="$(mktemp)"
        if (
            if [[ -n "$include_file" ]]; then
                cd "$src_dir" || exit 1
                exec < "$include_file"
            fi
            "${BORG_NICE[@]}" borg "${create_args[@]}"
        ) 2>&1 | borg_progress_lines | tee -a "$LOG_FILE" | tee "$create_out"; then
            pipe_rc=(0 0 0 0)
        else
            pipe_rc=("${PIPESTATUS[@]}")
        fi
        rc="${pipe_rc[0]}"
        upload_error_hint=""
        if upload_connection_failed "$create_out"; then upload_error_hint="ssh_disconnect"; fi
        rm -f "$create_out"
        # A logging failure must never be reported as a successful backup or
        # retried as a network error, even when Borg itself returned zero.
        if (( pipe_rc[1] != 0 || pipe_rc[2] != 0 || pipe_rc[3] != 0 )); then
            (( rc != 0 )) || rc=2
            upload_error_hint=""
        fi
        elapsed=$(( $(date +%s) - started ))
        echo "$(say "Upload-Versuch ${attempt}/${max} beendet" "Upload attempt ${attempt}/${max} ended"): $(date -Is), rc=${rc}, $(format_duration "$elapsed")" | tee -a "$LOG_FILE"
        stop_requested && return 130
        (( rc == 0 )) && return 0
        [[ "$upload_error_hint" == "ssh_disconnect" && "$AUTO_RETRY_ON_SSH_DISCONNECT" == "yes" ]] || return "$rc"
    done
    return "$rc"
}

# Borg 1.x notices a broken lock only when it releases it at the very end. Until
# then another client - here: Vorta after "borg break-lock" - writes into the
# repo at the same time. Watch for a break-lock on our repo from any other
# session and stop our job at once. Only processes on this PC are visible.
start_lock_watchdog() {
    [[ "${LOCK_WATCHDOG:-yes}" == "yes" ]] || return 0
    local me=$$ sid authority
    sid="$(worker_sid "$$")"
    authority="$(_repo_authority "$REPO")"
    authority="${authority%%:*}"
    [[ "$sid" =~ ^[0-9]+$ && -n "$authority" ]] || return 0
    (
        trap - EXIT HUP INT TERM
        while kill -0 "$me" 2>/dev/null; do
            hit="$(borg_processes | awk -v s="$sid" -v a="$authority" '
                $2 != s && $3 == "break-lock" && index($0, a) { $2 = ""; $3 = ""; print substr($0, 1, 200); exit }')" || true
            if [[ -n "$hit" ]]; then
                {
                    echo ""
                    echo "$(say "⚠ Fremdes 'borg break-lock' auf dieses Repo erkannt (PID ${hit})" \
                                "⚠ Foreign 'borg break-lock' on this repo detected (PID ${hit})")"
                    echo "$(say '  Unser Repo-Lock ist damit weg. Job wird sofort beendet, damit nicht zwei Programme gleichzeitig ins Repo schreiben.' \
                                '  Our repo lock is gone. Stopping the job now so that two programs do not write into the repo at once.')"
                } >> "$LOG_FILE" 2>/dev/null
                request_job_stop lock_broken "$sid" "$hit"
                exit 0
            fi
            sleep 1
        done
    ) </dev/null >/dev/null 2>&1 &
    LOCK_WATCHDOG_PID=$!
}

# Menu/CLI side: stop the running job. Borg gets SIGINT first and writes a
# checkpoint; only if the worker is still alive after STOP_GRACE_SECONDS the
# whole session is terminated.
stop_running_job() {
    if ! is_running; then
        echo -e "${Y}$(say 'Es läuft kein Job.' 'No job is running.')${NC}"
        return 1
    fi
    local pid sid i
    pid="$(read_pid)"
    sid="$(worker_sid "$pid")"
    if [[ ! "$sid" =~ ^[0-9]+$ ]]; then
        echo -e "${R}$(say "✗ Prozess ${pid} nicht gefunden." "✗ Process ${pid} not found.")${NC}"
        return 1
    fi
    if ! kill -0 "$pid" 2>/dev/null; then
        echo -e "${R}$(say "✗ Keine Berechtigung, Job ${pid} zu stoppen (mit sudo gestartet? Dann auch mit sudo stoppen)." \
                         "✗ Not allowed to stop job ${pid} (started with sudo? Then stop it with sudo too).")${NC}"
        return 1
    fi
    request_job_stop manual "$sid"
    echo "$(say 'Stoppe Job – Borg schreibt noch einen Checkpoint, das kann bis zu einer Minute dauern...' \
                'Stopping job – Borg writes a checkpoint first, this can take up to a minute...')"
    for (( i = 0; i < STOP_GRACE_SECONDS; i++ )); do
        is_running || break
        sleep 1
    done
    if is_running; then
        echo -e "${Y}$(say 'Job reagiert nicht – wird hart beendet.' 'Job does not respond – terminating it.')${NC}"
        kill -TERM -- "-${sid}" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
        for (( i = 0; i < 10; i++ )); do
            is_running || break
            sleep 1
        done
        is_running && { kill -KILL -- "-${sid}" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true; }
        sleep 1
    fi
    if is_running; then
        echo -e "${R}$(say '✗ Job läuft noch.' '✗ Job is still running.')${NC}"
        return 1
    fi
    # After a hard kill no trap ran: the status still says "running".
    local s; s="$(tail -n1 "$JOB_STATUS_FILE" 2>/dev/null || true)"
    if job_status_is_active "$s"; then
        local kind="UPLOAD"
        [[ "$s" == DOWNLOAD* ]] && kind="DOWNLOAD"
        set_job_status "$(stopped_job_status "$kind")"
    fi
    echo -e "$(say 'Status:' 'Status:') $(get_job_status_formatted)"
}

# -------------------- Log file --------------------
ensure_logfile_writable() {
    local dir
    dir="$(dirname -- "$LOG_FILE")"
    mkdir -p "$dir" 2>/dev/null || true
    if touch "$LOG_FILE" 2>/dev/null; then
        return 0
    fi
    LOG_FILE="/tmp/borgbase-manager.log"
    touch "$LOG_FILE" 2>/dev/null || true
}

# -------------------- Helpers --------------------
expand_path() {
    local p="${1:-}"
    [[ -z "$p" ]] && { echo ""; return 0; }
    if [[ "$p" == \~/* ]]; then echo "$HOME/${p#\~/}"; return 0; fi
    if [[ "$p" == "~" ]]; then echo "$HOME"; return 0; fi
    echo "$p"
}

human_bytes() {
    local b="${1:-0}"
    awk -v b="$b" 'function human(x){s="B KiB MiB GiB TiB PiB";split(s,a," ");i=1;while(x>=1024&&i<6){x/=1024;i++}return sprintf("%.2f %s",x,a[i])} BEGIN{print human(b)}'
}

# -------------------- Template placeholder replacement --------------------
replace_placeholder() {
    local template="$1"
    local placeholder="$2"
    local value="$3"
    printf '%s' "$template" | sed -E "s|\{${placeholder}[-_]?\}|${value}|g"
}

# -------------------- Archive name generation (robust) --------------------
sanitize_for_archive_component() {
    local s="${1:-}"
    s="${s// /_}"
    s="$(printf '%s' "$s" | tr -cs 'A-Za-z0-9._+-' '_' | sed -E 's/^_+//; s/_+$//')"
    [[ -n "$s" ]] || s="unknown"
    echo "$s"
}

sanitize_archive_name() {
    local name="${1:-}"
    name="${name//::/_}"
    name="${name//\//_}"
    name="${name//\\/__}"
    name="${name//\{/_}"
    name="${name//\}/_}"
    name="$(printf '%s' "$name" | tr -cs 'A-Za-z0-9._+-' '_' | sed -E 's/^_+//; s/_+$//')"
    [[ -n "$name" ]] || name="backup-unknown-$(date +%Y-%m-%d-%H%M%S)"
    echo "$name"
}

normalize_panzer_template() {
    local t="${1:-}"
    t="$(printf '%s' "$t" | sed -E 's/\{hostname[-_ ]*\{date\}\}/\{hostname\}-\{date\}/g')"
    echo "$t"
}

build_panzer_archive_name() {
    local src_dir="$1"
    local host ts template name
    host="$(extract_hostname_from_panzerbackup "$src_dir" "${2:-}" 2>/dev/null || hostname -s 2>/dev/null || hostname 2>/dev/null || echo "unknown")"
    host="$(sanitize_for_archive_component "$host")"
    ts="${3:-$(date +%Y-%m-%d-%H%M%S)}"

    template="$(normalize_panzer_template "${PANZERBACKUP_ARCHIVE_NAME:-$DEFAULT_TEMPLATE}")"
    name="$template"

    if [[ "$name" =~ \{hostname[-_]?\} ]]; then
        name="$(replace_placeholder "$name" "hostname" "$host")"
    else
        name="${name}-${host}"
    fi

    if [[ "$name" =~ \{date[-_]?\} ]]; then
        name="$(replace_placeholder "$name" "date" "$ts")"
    else
        name="${name}-${ts}"
    fi

    if [[ "$name" == *"{"* || "$name" == *"}"* ]]; then
        name="panzerbackup-${host}-${ts}"
    fi

    echo "$(sanitize_archive_name "$name")"
}

build_data_archive_name() {
    local host ts
    host="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "unknown")"
    host="$(sanitize_for_archive_component "$host")"
    ts="${1:-$(date +%Y-%m-%d-%H%M%S)}"
    echo "$(sanitize_archive_name "${host}-${ts}")"
}

# -------------------- Repo parsing --------------------
_repo_authority() { local r="$1"; r="${r#ssh://}"; r="${r%%/*}"; echo "$r"; }
_repo_path() { local r="$1"; r="${r#ssh://}"; r="${r#*@}"; r="${r#*/}"; echo "/$r"; }
_user_from_repo() { local a; a="$(_repo_authority "$1")"; echo "${a%%@*}"; }
_host_from_repo() { local a hostport; a="$(_repo_authority "$1")"; hostport="${a#*@}"; echo "${hostport%%:*}"; }
_port_from_repo() { local a hostport; a="$(_repo_authority "$1")"; hostport="${a#*@}"; if [[ "$hostport" == *:* ]]; then echo "${hostport##*:}"; else echo ""; fi; }
_knownhosts_host_from_repo() { local h p; h="$(_host_from_repo "$1")"; p="$(_port_from_repo "$1")"; if [[ -n "$p" ]]; then echo "[${h}]:${p}"; else echo "$h"; fi; }
_ssh_port_opt_from_repo() { local p; p="$(_port_from_repo "$1")"; if [[ -n "$p" ]]; then echo "-p $p"; else echo ""; fi; }

# -------------------- SSH Agent Management --------------------
start_ssh_agent_if_needed() {
    if [[ -n "${SSH_AGENT_PID:-}" ]] && ps -p "$SSH_AGENT_PID" >/dev/null 2>&1; then
        return 0
    fi
    eval "$(ssh-agent -s)" >/dev/null 2>&1
    return 0
}

load_ssh_key_to_agent() {
    [[ -z "${SSH_KEY:-}" ]] && return 0
    [[ ! -r "$SSH_KEY" ]] && return 0
    
    if ssh-add -l 2>/dev/null | grep -q "$SSH_KEY"; then
        return 0
    fi
    
    if [[ -f "$SSH_KEY_PASSPHRASE_FILE" && -r "$SSH_KEY_PASSPHRASE_FILE" ]]; then
        SSH_ASKPASS_REQUIRE=never ssh-add "$SSH_KEY" < "$SSH_KEY_PASSPHRASE_FILE" 2>/dev/null || {
            DISPLAY=:0 SSH_ASKPASS="$(which ssh-askpass 2>/dev/null || echo /bin/false)" \
                ssh-add "$SSH_KEY" < "$SSH_KEY_PASSPHRASE_FILE" 2>/dev/null || return 1
        }
    else
        ssh-add "$SSH_KEY" 2>/dev/null || {
            echo -e "${Y}$(say 'SSH-Key hat eine Passphrase.' 'SSH key has a passphrase.')${NC}"
            echo "$(say 'Geben Sie die SSH-Key-Passphrase ein:' 'Enter SSH key passphrase:')"
            ssh-add "$SSH_KEY" || return 1
        }
    fi
    return 0
}

# -------------------- Passphrase handling --------------------
# NOTE: The passphrase file is stored as PLAINTEXT, protected only by
# file permissions (chmod 600). It is NOT encrypted. Access requires
# knowing the filesystem path and having the user's/root's credentials.
load_repo_passphrase() {
    if [[ -n "${PASSPHRASE_FILE:-}" && -f "$PASSPHRASE_FILE" ]]; then
        # Ensure permissions are tight every time we read it
        chmod 600 "$PASSPHRASE_FILE" 2>/dev/null || true
        unset BORG_PASSPHRASE
        BORG_PASSCOMMAND="cat $(printf '%q' "$PASSPHRASE_FILE")"
        export BORG_PASSCOMMAND
        return 0
    fi
    if [[ -n "${BORG_PASSPHRASE:-}" ]]; then
        export BORG_PASSPHRASE
        return 0
    fi
    return 1
}

# -------------------- Borg env setup --------------------
setup_borg_env() {
    ensure_logfile_writable
    SSH_KNOWN_HOSTS="$(expand_path "$SSH_KNOWN_HOSTS")"
    mkdir -p "$(dirname -- "$SSH_KNOWN_HOSTS")" 2>/dev/null || true
    touch "$SSH_KNOWN_HOSTS" 2>/dev/null || true
    
    resolve_ssh_key || true
    # Always run ensure_known_hosts so new hosts are added automatically
    ensure_known_hosts
    
    if [[ -n "${SSH_KEY:-}" && -r "${SSH_KEY}" ]]; then
        start_ssh_agent_if_needed
        if ! load_ssh_key_to_agent; then
            echo -e "${R}$(say 'FEHLER: SSH-Key konnte nicht geladen werden.' 'ERROR: Could not load SSH key.')${NC}"
            return 1
        fi
    fi
    
    local port_opt
    port_opt="$(_ssh_port_opt_from_repo "${REPO}")"
    local ssh_base
    ssh_base="ssh -T -o RequestTTY=no -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=${SSH_KNOWN_HOSTS} -o ConnectTimeout=${SSH_CONNECT_TIMEOUT} -o ServerAliveInterval=${SSH_SERVER_ALIVE_INTERVAL} -o ServerAliveCountMax=${SSH_SERVER_ALIVE_COUNT_MAX} -o TCPKeepAlive=${SSH_TCP_KEEPALIVE} -o IPQoS=${SSH_IPQOS} ${port_opt}"
    
    if [[ -n "${SSH_KEY:-}" && -r "${SSH_KEY}" ]]; then
        export BORG_RSH="${ssh_base} -i ${SSH_KEY} -o IdentitiesOnly=yes"
    else
        export BORG_RSH="${ssh_base}"
    fi
    
    if ! load_repo_passphrase; then
        set_conn_status "$(status_text passphrase_missing)"
        return 1
    fi
    
    return 0
}

# -------------------- SSH Key detection --------------------
detect_ssh_key_from_ssh_config() {
    local cfg="$HOME/.ssh/config"
    [[ -r "$cfg" ]] || return 1
    local ids=()
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*IdentityFile[[:space:]]+(.+)$ ]] || continue
        local p="${BASH_REMATCH[1]}"
        p="${p%\"}"; p="${p#\"}"; p="$(expand_path "$p")"
        ids+=( "$p" )
    done < "$cfg"
    (( ${#ids[@]} )) || return 1
    
    local p
    for p in "${ids[@]}"; do
        [[ -n "${PREFERRED_KEY_HINT:-}" ]] || continue
        [[ "$p" == *"$PREFERRED_KEY_HINT"* ]] && [[ -r "$p" ]] && { echo "$p"; return 0; }
    done
    for p in "${ids[@]}"; do
        [[ "$p" == *"ed25519"* ]] && [[ -r "$p" ]] && { echo "$p"; return 0; }
    done
    for p in "${ids[@]}"; do
        [[ -r "$p" ]] && { echo "$p"; return 0; }
    done
    return 1
}

detect_ssh_key_standard() {
    local keys=()
    local d="$HOME/.ssh"
    [[ -d "$d" ]] || return 1
    
    if [[ -n "${PREFERRED_KEY_HINT:-}" ]]; then
        while IFS= read -r -d '' f; do keys+=( "$f" ); done < <(find "$d" -maxdepth 1 -type f -name "*${PREFERRED_KEY_HINT}*" -print0 2>/dev/null || true)
    fi
    
    local common=(id_ed25519 id_ed25519_* id_rsa id_ecdsa id_dsa)
    local c
    for c in "${common[@]}"; do
        while IFS= read -r -d '' f; do keys+=( "$f" ); done < <(find "$d" -maxdepth 1 -type f -name "$c" -print0 2>/dev/null || true)
    done
    
    (( ${#keys[@]} )) || return 1
    mapfile -t keys < <(printf "%s\n" "${keys[@]}" | awk '!seen[$0]++')
    
    local f
    for f in "${keys[@]}"; do
        [[ "$f" == *.pub ]] && continue
        [[ -r "$f" ]] || continue
        [[ "$f" == *"ed25519"* ]] && { echo "$f"; return 0; }
    done
    for f in "${keys[@]}"; do
        [[ "$f" == *.pub ]] && continue
        [[ -r "$f" ]] && { echo "$f"; return 0; }
    done
    return 1
}

resolve_ssh_key() {
    if [[ -n "${SSH_KEY:-}" ]]; then
        local k; k="$(expand_path "$SSH_KEY")"
        [[ -r "$k" ]] && { SSH_KEY="$k"; return 0; }
        return 1
    fi
    
    local k=""
    k="$(detect_ssh_key_from_ssh_config 2>/dev/null || true)"
    if [[ -n "$k" && -r "$k" ]]; then SSH_KEY="$k"; return 0; fi
    
    k="$(detect_ssh_key_standard 2>/dev/null || true)"
    if [[ -n "$k" && -r "$k" ]]; then SSH_KEY="$k"; return 0; fi
    
    SSH_KEY=""
    return 0
}

# -------------------- known_hosts helper --------------------
# CHANGED: AUTO_ACCEPT_HOSTKEY defaults to "yes".
# On first connection to a new host, ssh-keyscan fetches and stores the
# host key automatically. After that, StrictHostKeyChecking=yes verifies it.
# This means: first connection = trust on first use (TOFU).
# Subsequent connections = strict verification (no MITM possible after first use).
ensure_known_hosts() {
    [[ "${AUTO_ACCEPT_HOSTKEY}" == "yes" ]] || return 0
    command -v ssh-keygen >/dev/null 2>&1 || return 0
    command -v ssh-keyscan >/dev/null 2>&1 || return 0
    
    local plain_host port host_for_kh
    plain_host="$(_host_from_repo "${REPO}")"
    port="$(_port_from_repo "${REPO}")"
    host_for_kh="$(_knownhosts_host_from_repo "${REPO}")"
    
    mkdir -p "$(dirname -- "$SSH_KNOWN_HOSTS")" 2>/dev/null || true
    touch "$SSH_KNOWN_HOSTS" 2>/dev/null || true
    
    # Already known? Nothing to do.
    if ssh-keygen -F "$host_for_kh" -f "$SSH_KNOWN_HOSTS" >/dev/null 2>&1; then
        return 0
    fi
    
    say "SSH: Hostkey für ${host_for_kh} fehlt – wird automatisch eingetragen (TOFU)..." \
        "SSH: Missing hostkey for ${host_for_kh} – adding automatically (TOFU)..."
    
    local keyscan_out=""
    if [[ -n "$port" ]]; then
        keyscan_out="$(timeout "${SSH_CONNECT_TIMEOUT}" ssh-keyscan -H -p "$port" -t ed25519,ecdsa,rsa "$plain_host" 2>/dev/null || true)"
    else
        keyscan_out="$(timeout "${SSH_CONNECT_TIMEOUT}" ssh-keyscan -H -t ed25519,ecdsa,rsa "$plain_host" 2>/dev/null || true)"
    fi
    
    if [[ -z "$keyscan_out" ]]; then
        echo -e "${R}$(say "FEHLER: ssh-keyscan für ${plain_host} fehlgeschlagen. Hostkey konnte nicht abgerufen werden." \
            "ERROR: ssh-keyscan for ${plain_host} failed. Could not retrieve host key.")${NC}"
        return 1
    fi
    
    echo "$keyscan_out" >> "$SSH_KNOWN_HOSTS"
    echo -e "${G}$(say "✓ Hostkey für ${host_for_kh} eingetragen." "✓ Host key for ${host_for_kh} added.")${NC}"
    return 0
}

# -------------------- Panzerbackup Auto-Detection --------------------
# A directory counts as a Panzerbackup target as soon as the word "panzerbackup"
# appears anywhere in its name, in any spelling (Panzerbackup, PANZERBACKUP,
# Panzerbackup-OAI, my_panzerbackup_2, ...).
PANZER_NAME_RE='[Pp][Aa][Nn][Zz][Ee][Rr][Bb][Aa][Cc][Kk][Uu][Pp]'

# find(1) expressions: backup files, and foreign trees that are never entered
# (Timeshift snapshots hold millions of files, trash holds deleted images).
PANZER_IMAGE_MATCH=(
    \( -iname "panzer_*.img.zst.gpg" -o -iname "panzer_*.img.zst" -o -iname "panzer_*.pzb"
       -o -iname "*panzerbackup*.img.zst.gpg" -o -iname "*panzerbackup*.img.zst"
       -o -iname "*panzerbackup*.pzb" \)
)
PANZER_SKIP_DIRS=(
    \( -iname "timeshift" -o -iname "timeshift-btrfs" -o -name ".snapshots" -o -name "lost+found"
       -o -name ".Trash*" -o -iname "\$RECYCLE.BIN" -o -iname "System Volume Information" \)
)

# Emits all Panzerbackup backup files of a directory (NUL separated).
# Two artifact shapes exist: the RAW image (*.img.zst, optionally GPG-wrapped)
# and the single-file container of the Proxmox disaster recovery mode
# (panzer_<name>_<date>.pzb, Panzerbackup >= 3.0.0), which carries its GPG
# envelope inside the same file name.
panzer_image_files() {
    local dir="${1:-}"
    [[ -n "$dir" && -d "$dir" ]] || return 0
    find "$dir" -maxdepth 1 -type f "${PANZER_IMAGE_MATCH[@]}" -print0 2>/dev/null || true
}

# Prints the newest Panzerbackup backup file of a directory.
panzer_newest_image() {
    local dir="${1:-}"
    local f newest="" newest_time=0 mtime
    while IFS= read -r -d '' f; do
        mtime=$(stat -c %Y "$f" 2>/dev/null || echo 0)
        if (( mtime > newest_time )); then
            newest_time=$mtime
            newest="$f"
        fi
    done < <(panzer_image_files "$dir")
    [[ -n "$newest" ]] || return 1
    echo "$newest"
}

# Size of what is really uploaded: the image plus its small sidecar files.
# Never walks the directory, so other backups on the disk cost no time.
panzer_upload_size() {
    local img="$1" base f size total=0
    base="${img%.gpg}"; base="${base%.img.zst}"
    for f in "$img" "$img.sha256" "$base.sfdisk" "$(dirname -- "$img")/panzerbackup.log"; do
        [[ -f "$f" ]] || continue
        size="$(stat -c %s "$f" 2>/dev/null || echo 0)"
        total=$((total + size))
    done
    echo "$total"
}

# Directories that are scanned for Panzerbackup folders.
panzer_search_bases() {
    local base
    for base in /media /run/media /mnt /srv /data; do
        [[ -d "$base" ]] && echo "$base"
    done
    # Every currently mounted filesystem whose mountpoint carries the name,
    # no matter where it is mounted (e.g. /mnt/Panzerbackup-OAI).
    while IFS= read -r base; do
        [[ -n "$base" && -d "$base" ]] && echo "$base"
    done < <(awk '{ gsub(/\\040/, " ", $2); print $2 }' /proc/mounts 2>/dev/null | grep -i 'panzerbackup' || true)
}

# Prints the directory holding the newest Panzerbackup image.
#   name    (default) only directories with "panzerbackup" in their name
#   content any directory that contains Panzerbackup images
# Directories without an image never match: an empty leftover mountpoint such
# as /mnt/Panzerbackup must not hide the real source.
detect_newest_panzerbackup() {
    local mode="${1:-name}"
    local bases=() dirs=() unique_dirs=()
    local base dir img mtime newest_time=0 newest_dir=""
    local -a match=( -type d -iname "*panzerbackup*" -print0 )
    [[ "$mode" == content ]] && match=( -type f "${PANZER_IMAGE_MATCH[@]}" -printf '%h\0' )

    mapfile -t bases < <(panzer_search_bases | awk 'NF && !seen[$0]++')
    for base in "${bases[@]}"; do
        # The mountpoint itself may already be the Panzerbackup directory.
        [[ "$(basename -- "$base")" =~ $PANZER_NAME_RE ]] && dirs+=( "$base" )
        while IFS= read -r -d '' dir; do
            dirs+=( "$dir" )
        done < <(find "$base" -mindepth 1 -maxdepth 3 -type d "${PANZER_SKIP_DIRS[@]}" -prune -o "${match[@]}" 2>/dev/null || true)
    done
    [[ ${#dirs[@]} -eq 0 ]] && return 1

    mapfile -t unique_dirs < <(printf '%s\n' "${dirs[@]}" | awk 'NF && !seen[$0]++')
    for dir in "${unique_dirs[@]}"; do
        img="$(panzer_newest_image "$dir")" || continue
        mtime=$(stat -c %Y "$img" 2>/dev/null || echo 0)
        if (( mtime > newest_time )); then
            newest_time=$mtime
            newest_dir="$dir"
        fi
    done

    [[ -n "$newest_dir" ]] || return 1
    echo "$newest_dir"
}

# -------------------- Extract hostname from Panzerbackup files --------------------
extract_hostname_from_panzerbackup() {
    local dir="$1"
    [[ ! -d "$dir" ]] && return 1
    
    local newest_file="${2:-}"
    [[ -n "$newest_file" ]] || newest_file="$(panzer_newest_image "$dir")" || return 1
    [[ -z "$newest_file" ]] && return 1
    
    local basename
    basename="$(basename -- "$newest_file")"
    
    if [[ "$basename" =~ ^[Pp][Aa][Nn][Zz][Ee][Rr]_(.+)-${PANZER_NAME_RE} ]]; then
        echo "${BASH_REMATCH[1]}"; return 0
    elif [[ "$basename" =~ ^[Pp][Aa][Nn][Zz][Ee][Rr]_(.+)_${PANZER_NAME_RE} ]]; then
        echo "${BASH_REMATCH[1]}"; return 0
    elif [[ "$basename" =~ ^[Pp][Aa][Nn][Zz][Ee][Rr]_(.+)_[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2}\. ]]; then
        echo "${BASH_REMATCH[1]}"; return 0
    elif [[ "$basename" =~ ^[Pp][Aa][Nn][Zz][Ee][Rr]_([^_]+) ]]; then
        echo "${BASH_REMATCH[1]}"; return 0
    fi
    
    hostname 2>/dev/null || echo "unknown"
    return 0
}

# -------------------- Backup type detection --------------------
is_panzerbackup_source() {
    local dir="$1"
    [[ "$dir" =~ $PANZER_NAME_RE ]] && return 0
    panzer_image_files "$dir" | grep -qz . && return 0
    return 1
}

detect_src_dir() {
    local detected_dir
    detected_dir="$(detect_newest_panzerbackup 2>/dev/null || true)"
    
    if [[ -n "$detected_dir" && -d "$detected_dir" ]]; then
        echo -e "${G}$(say '✓ Gemountetes Panzerbackup gefunden!' '✓ Mounted Panzerbackup found!')${NC}"
        echo "  → $detected_dir"
        SRC_DIR="$detected_dir"
        return 0
    fi
    
    if [[ -n "$SRC_DIR" ]]; then
        SRC_DIR="$(expand_path "$SRC_DIR")"
        [[ -d "$SRC_DIR" ]] && return 0
    fi

    # Images on a disk or in a folder with any other name.
    detected_dir="$(detect_newest_panzerbackup content 2>/dev/null || true)"
    if [[ -n "$detected_dir" && -d "$detected_dir" ]]; then
        echo -e "${G}$(say '✓ Panzerbackup-Image gefunden!' '✓ Panzerbackup image found!')${NC}"
        echo "  → $detected_dir"
        SRC_DIR="$detected_dir"
        return 0
    fi

    if [[ -n "$SRC_DIR" ]]; then
        echo -e "${R}$(say "Konfiguriertes SRC_DIR existiert nicht: $SRC_DIR" "Configured SRC_DIR does not exist: $SRC_DIR")${NC}"
        echo "$(say 'Ist die Backup-Platte angeschlossen und eingehängt?' 'Is the backup disk connected and mounted?')"
        return 1
    fi
    
    local d
    while IFS= read -r -d '' d; do
        panzer_newest_image "$d" >/dev/null || continue
        SRC_DIR="$d"
        return 0
    done < <(find "$HOME" -mindepth 1 -maxdepth 2 -type d -iname "*panzerbackup*" -print0 2>/dev/null || true)
    
    echo -e "${R}$(say 'FEHLER: Kein Panzerbackup-Verzeichnis gefunden!' 'ERROR: No Panzerbackup directory found!')${NC}"
    echo ""
    echo "$(say 'Bitte stellen Sie sicher, dass:' 'Please ensure that:')"
    echo "  $(say '1) Ein Datenträger mit "panzerbackup" im Namen gemountet ist (z. B. /media/<Benutzer>/..., /run/media/<Benutzer>/... oder /mnt/Panzerbackup-XYZ)' '1) A volume with "panzerbackup" in its name is mounted (for example /media/<user>/..., /run/media/<user>/... or /mnt/Panzerbackup-XYZ)')"
    echo "  $(say '2) Oder konfigurieren Sie SRC_DIR manuell' '2) Or configure SRC_DIR manually')"
    echo ""
    return 1
}

# -------------------- Borg version compatibility --------------------
BORG_VERSION_CACHE=""

detect_borg_version() {
    if [[ -n "$BORG_VERSION_CACHE" ]]; then echo "$BORG_VERSION_CACHE"; return 0; fi
    local version_output
    version_output="$(borg --version 2>&1 || true)"
    if [[ "$version_output" =~ borg[[:space:]]([0-9]+)\.([0-9]+) ]]; then
        local major="${BASH_REMATCH[1]}"
        BORG_VERSION_CACHE="$major"
        echo "$major"
        return 0
    fi
    BORG_VERSION_CACHE="1"
    echo "1"
}

borg_list_cmd() {
    local version
    version="$(detect_borg_version)"
    if [[ "$version" == "2" ]]; then echo "rlist"; else echo "list"; fi
}

borg_with_ssh() { setup_borg_env || return 1; borg "$@"; }

# -------------------- Connection test --------------------
test_ssh_auth() {
    [[ "${AUTO_TEST_SSH}" == "yes" ]] || return 0
    local host user out port
    local -a ssh_options=()
    host="$(_host_from_repo "${REPO}")"
    user="$(_user_from_repo "${REPO}")"
    port="$(_port_from_repo "${REPO}")"
    [[ -z "$port" ]] || ssh_options+=(-p "$port")
    [[ -z "$SSH_KEY" ]] || ssh_options+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
    
    out="$(ssh -T -o RequestTTY=no -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile="${SSH_KNOWN_HOSTS}" -o ConnectTimeout="${SSH_CONNECT_TIMEOUT}" -o ServerAliveInterval="${SSH_SERVER_ALIVE_INTERVAL}" -o ServerAliveCountMax="${SSH_SERVER_ALIVE_COUNT_MAX}" -o TCPKeepAlive="${SSH_TCP_KEEPALIVE}" -o IPQoS="${SSH_IPQOS}" "${ssh_options[@]}" "${user}@${host}" -- borg --version 2>&1 || true)"
    echo "$out" >> "$LOG_FILE" 2>/dev/null || true
    
    if echo "$out" | grep -qiE 'host key verification failed|remote host identification has changed'; then
        set_conn_status "$(status_text hostkey_error)"
        echo -e "${R}$(say 'FEHLER: SSH Hostkey-Verifikation fehlgeschlagen!' 'ERROR: SSH host key verification failed!')${NC}"
        echo -e "${Y}$(say "  → Tipp: Führe manuell aus: ssh-keyscan -t ed25519 ${host} >> ${SSH_KNOWN_HOSTS}" \
            "  → Hint: Run manually: ssh-keyscan -t ed25519 ${host} >> ${SSH_KNOWN_HOSTS}")${NC}"
        return 1
    fi
    if echo "$out" | grep -qiE 'permission denied|no supported authentication methods'; then
        set_conn_status "$(status_text ssh_auth_failed)"; return 1
    fi
    echo "$out" | grep -qiE '^borg ' || { set_conn_status "$(status_text ssh_test_failed)"; return 1; }
    return 0
}

test_borg_repo() {
    [[ "${AUTO_TEST_REPO}" == "yes" ]] || return 0
    local out rc=0
    out="$(borg info --lock-wait "${BORG_TEST_LOCK_WAIT}" "${REPO}" 2>&1)" || rc=$?
    echo "$out" >> "$LOG_FILE" 2>/dev/null || true
    
    if (( rc == 0 )); then return 0; fi
    
    if echo "$out" | grep -qiE 'Failed to create/acquire the lock|lock\.exclusive|timeout'; then
        if is_running; then
            set_conn_status "$(status_text repo_busy)"
            return 0
        fi
        set_conn_status "$(status_text repo_locked)"
        return 2
    fi
    # Show borg's own error instead of a bare "connection failed".
    echo -e "${R}borg info (rc=${rc}):${NC}"
    # Borg appends a debug block (platform, versions, argv) after the actual
    # error - drop it, otherwise it hides the one line that matters.
    printf '%s\n' "$out" | grep -v '^[[:space:]]*$' \
        | grep -vE '^(Borg server: )?(Platform|Linux|Borg|PID|sys\.argv|SSH_ORIGINAL_COMMAND):' \
        | tail -n 8 | sed 's/^/  /'
    # Index points to a segment that is gone: the repo is damaged (typically
    # two clients writing at once after a "borg break-lock"), not the link.
    if echo "$out" | grep -qE "FileNotFoundError.*/data/[0-9]+/[0-9]+|IntegrityError|Index object count mismatch"; then
        set_conn_status "$(status_text repo_damaged)"
        echo -e "${Y}$(say '  → Verbindung steht, aber das Repo ist beschädigt (Index verweist auf fehlende Daten).' \
                           '  → Connection works, but the repo is damaged (index points to missing data).')${NC}"
        echo -e "${Y}$(say '  → Andere Clients (Vorta) pausieren, dann Menüpunkt 12 (Repo reparieren).' \
                           '  → Pause other clients (Vorta), then menu item 12 (repair repo).')${NC}"
        return 3
    fi
    return 1
}

test_connection() {
    local conn_rc=0
    
    if ! setup_borg_env; then
        echo -e "${R}$(say 'Borg-Setup fehlgeschlagen.' 'Borg setup failed.')${NC}"
        return 1
    fi
    
    if ! test_ssh_auth; then
        echo -e "${R}$(say 'SSH-Authentifizierung fehlgeschlagen.' 'SSH authentication failed.')${NC}"
        return 1
    fi
    
    test_borg_repo || conn_rc=$?
    
    if (( conn_rc == 0 )); then
        set_conn_status "$(status_text connected)"
        echo -e "${G}$(say '✓ Verbindung erfolgreich hergestellt.' '✓ Connection established successfully.')${NC}"
        [[ -n "${SSH_KEY:-}" ]] && echo "  SSH_KEY: $SSH_KEY"
        echo "  REPO: $REPO"
        return 0
    elif (( conn_rc == 2 )); then
        echo -e "${Y}$(say 'Repo ist derzeit gesperrt (Lock), aber erreichbar.' 'Repo is currently locked but reachable.')${NC}"
        return 0
    elif (( conn_rc == 3 )); then
        echo -e "${R}$(say 'Repo beschädigt.' 'Repo damaged.')${NC}"
        return 1
    else
        set_conn_status "$(status_text connection_failed)"
        echo -e "${R}$(say 'Repo-Verbindung fehlgeschlagen.' 'Repo connection failed.')${NC}"
        return 1
    fi
}

# -------------------- Smart Prune Logic --------------------
# Generate the filter through the same template as create. A trailing * would
# merge web, web-dev and unrelated archives. Only the timestamp may vary.
archive_pattern() {
    local src="$1" img="${2:-}" name token='BORGDATEPLACEHOLDER'
    local d='[0-9]' stamp
    stamp="$d$d$d$d-$d$d-$d$d-$d$d$d$d$d$d"
    if [[ -n "$img" ]] || is_panzerbackup_source "$src"; then
        name="$(build_panzer_archive_name "$src" "$img" "$token")" || return 1
    else
        name="$(build_data_archive_name "$token")" || return 1
    fi
    [[ "$name" == *"$token"* && "$name" != *"$token"*"$token"* ]] || return 1
    printf '%s\n' "${name/$token/$stamp}"
}

run_retention() {
    local pattern="$1" keep="$2"
    "${BORG_NICE[@]}" borg prune --lock-wait "$BORG_LOCK_WAIT" --list \
        --glob-archives "$pattern" --keep-last "$keep" "$REPO" 2>&1 | tee -a "$LOG_FILE" || return 1
    stop_requested && return 130
    "${BORG_NICE[@]}" borg compact --lock-wait "$BORG_LOCK_WAIT" "$REPO" 2>&1 | tee -a "$LOG_FILE"
}

# A read error can leave a regular archive name containing only .borg_part_*
# records. Borg hides those records unless --consider-part-files is requested.
# Listing metadata does not require downloading the image.
panzer_files() {
    borg list --lock-wait "$BORG_LOCK_WAIT" --format '{type} {health} {size} {path}{NL}' "${REPO}::$1"
}

verify_panzer_archive() {
    local archive="$1" img="$2" signature="$3" listing expected
    shift 3
    listing="$(panzer_files "$archive")" || return 1
    [[ "$(panzer_image_stat "$img")" == "$signature" ]] || return 1
    for expected in "${signature%%:*} ${img##*/}" "$@"; do
        grep -Fxq -- "- healthy $expected" <<< "$listing" || return 1
    done
}

# Keep one slot for the new, verified image. Count only normal image entries
# towards the remaining slots. Include the same series' checkpoints explicitly.
# Each output line contains the archive ID and its name, newest first.
panzer_cleanup_plan() {
    local pattern="$1" keep="$2" new="${3:-}" listing entry name base files i
    local -a series=()
    listing="$(borg list --lock-wait "$BORG_LOCK_WAIT" --consider-checkpoints --sort-by timestamp \
        --format '{id} {archive}{NL}' --glob-archives "${pattern}*" "$REPO")" || return 1
    while IFS= read -r entry; do
        [[ -n "$entry" ]] || continue
        [[ "$entry" =~ ^[0-9a-f]{64}\ [a-zA-Z0-9._+-]+$ ]] || return 1
        name="${entry#* }"
        base="$name"
        if [[ "$name" =~ ^(.+)\.checkpoint(\.[0-9]+)?$ ]]; then base="${BASH_REMATCH[1]}"; fi
        # shellcheck disable=SC2053
        [[ "$base" == $pattern ]] && series+=("$entry")
    done <<< "$listing"
    i=$((${#series[@]} - 1))
    if [[ -n "$new" ]]; then
        # A concurrent upload, a missing archive or unexpected timestamps
        # must never cause us to remove a newer backup.
        (( i >= 0 )) && [[ "${series[i]#* }" == "$new" ]] || return 1
        i=$((i-1))
    fi
    for (( ; i>=0; i-- )); do
        name="${series[i]#* }"
        if (( keep > 1 )) && [[ ! "$name" =~ \.checkpoint(\.[0-9]+)?$ ]]; then
            files="$(panzer_files "$name")" || return 1
            if grep -Eq '^- healthy [1-9][0-9]* .+\.(img\.zst(\.gpg)?|pzb)$' <<< "$files"; then
                keep=$((keep-1))
                continue
            fi
        fi
        printf '%s\n' "${series[i]}"
    done
}

panzer_plan_hash() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

preview_panzer_cleanup() {
    local pattern="$1" keep="$2" plan entry interrupted
    local -a entries=()
    PANZER_PLAN_HASH=""
    echo "$(say 'Löschen vor dem Upload: 0' 'Delete before upload: 0')"
    [[ "$PRUNE_AFTER_CREATE" == yes ]] || return 0
    plan="$(panzer_cleanup_plan "$pattern" "$keep")" || return 1
    [[ -n "$plan" ]] || return 0
    PANZER_PLAN_HASH="$(panzer_plan_hash "$plan")" || return 1
    mapfile -t entries <<< "$plan"
    interrupted="$(upload_marker_get archive || true)"
    printf '%s %d\n' "$(say 'Optional nach Upload und Größenprüfung löschen:' 'Optional deletion after upload and size check:')" "${#entries[@]}"
    for entry in "${entries[@]}"; do
        if [[ "${entry#* }" == "$interrupted" ]]; then
            printf '  - %s (%s)\n' "$interrupted" "$(say 'unterbrochener Versuch' 'interrupted attempt')"
        else
            printf '  - %s\n' "${entry#* }"
        fi
    done
    return 2
}

run_panzer_cleanup() {
    local plan hash entry name approved=""
    local -a names=()
    [[ -n "$PANZER_PLAN_HASH" ]] || return 0
    plan="$(panzer_cleanup_plan "$1" "$2" "$3")" || return 1
    [[ -n "$plan" ]] || return 0
    # A retry after a network error leaves checkpoints of the archive that has
    # just been verified. They cannot be in the approved list, so delete them
    # without treating them as a change. Any other difference still aborts.
    while IFS= read -r entry; do
        name="${entry#* }"
        names+=("$name")
        if [[ "$name" =~ ^(.+)\.checkpoint(\.[0-9]+)?$ && "${BASH_REMATCH[1]}" == "$3" ]]; then continue; fi
        approved+="${approved:+$'\n'}$entry"
    done <<< "$plan"
    hash="$(panzer_plan_hash "$approved")" || return 1
    if [[ "$PANZER_PLAN_HASH" != auto && "$PANZER_PLAN_HASH" != "$hash" ]]; then
        say 'Archivliste geändert. Keine Archive gelöscht.' 'Archive list changed. No archives deleted.' | tee -a "$LOG_FILE"
        return 1
    fi
    stop_requested && return 130
    # Always qualify the first archive with :: so this cannot target the repo.
    "${BORG_NICE[@]}" borg delete --list --lock-wait "$BORG_LOCK_WAIT" -- \
        "${REPO}::${names[0]:?}" "${names[@]:1}" 2>&1 | tee -a "$LOG_FILE" || return 1
    stop_requested && return 130
    "${BORG_NICE[@]}" borg compact --lock-wait "$BORG_LOCK_WAIT" "$REPO" 2>&1 | tee -a "$LOG_FILE"
}

# Name of the archive written by the most recent upload, according to the log.
last_logged_archive() {
    [[ -r "$LOG_FILE" ]] || return 1
    tac -- "$LOG_FILE" 2>/dev/null | awk '
        sub(/^│ (Archiv-Name|Archive name): /, "") { print; found = 1; exit }
        END { exit !found }'
}

# The job line keeps the result of the last run. If only its cleanup failed,
# the leftovers may since have been removed elsewhere (e.g. in Vorta). Compare
# with the repository and clear the error only when nothing is left. Read-only.
REFRESH_LEFTOVERS=""
refresh_cleanup_status() {
    REFRESH_LEFTOVERS=""
    local s archive pattern data_pattern listing leftovers="" keep count
    local d='[0-9]' stamp='[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}'
    # Do not block the menu for the long upload lock timeout.
    local BORG_LOCK_WAIT="$BORG_TEST_LOCK_WAIT"
    is_running && return 0
    s="$(tail -n1 "$JOB_STATUS_FILE" 2>/dev/null || true)"
    case "$s" in
        "${STATUS_DE[cleanup_failed]}"|"${STATUS_EN[cleanup_failed]}"|\
        "${STATUS_DE[cleanup_interrupted]}"|"${STATUS_EN[cleanup_interrupted]}") ;;
        *) return 0 ;;
    esac
    echo ""
    say 'Gleiche Job-Status mit dem Repo ab...' 'Comparing job status with the repository...'
    archive="$(last_logged_archive || true)"
    if [[ ! "$archive" =~ ^[a-zA-Z0-9._+-]+$ || ! "$archive" =~ $stamp ]]; then
        say 'Letztes Archiv im Log nicht gefunden. Status bleibt; mit 7 löschen.' \
            'Last archive not found in the log. Status kept; clear it with 7.'
        return 1
    fi
    pattern="${archive/"${BASH_REMATCH[0]}"/$d$d$d$d-$d$d-$d$d-$d$d$d$d$d$d}"
    data_pattern="$(build_data_archive_name BORGDATEPLACEHOLDER)"
    if [[ "$archive" =~ ^"${data_pattern%BORGDATEPLACEHOLDER}"${stamp}$ ]]; then
        keep="$KEEP_LAST"
        listing="$(borg list --lock-wait "$BORG_LOCK_WAIT" --consider-checkpoints --sort-by timestamp \
            --format '{archive}{NL}' --glob-archives "${pattern}" "$REPO" 2>> "$LOG_FILE")" || listing=""
        if ! grep -Fxq -- "$archive" <<< "$listing"; then listing=""; fi
        if [[ -n "$listing" ]]; then
            count="$(wc -l <<< "$listing")"
            if (( count > keep )); then leftovers="$(head -n "$((count - keep))" <<< "$listing")"; fi
        fi
    else
        keep="$KEEP_LAST_PANZERBACKUP"
        listing="$(panzer_files "$archive" 2>> "$LOG_FILE")" || listing=""
        if ! grep -Eq '^- healthy [1-9][0-9]* .+\.(img\.zst(\.gpg)?|pzb)$' <<< "$listing" \
                || ! leftovers="$(panzer_cleanup_plan "$pattern" "$keep" "$archive" 2>> "$LOG_FILE")"; then
            listing=""
        fi
        leftovers="$(cut -d' ' -f2- <<< "$leftovers")"
    fi
    if [[ -z "$listing" ]]; then
        say "Nicht bestätigt: ${archive} fehlt, ist nicht das neueste Archiv oder das Repo ist nicht lesbar. Status bleibt." \
            "Not confirmed: ${archive} is missing, is not the newest archive, or the repo is unreadable. Status kept."
        return 1
    fi
    if [[ -n "$leftovers" ]]; then
        say 'Backup vorhanden, aber diese alten Archive sind noch da:' 'Backup present, but these old archives remain:'
        printf '%s\n' "$leftovers" | sed 's/^/  - /'
        if [[ "$leftovers" == *.checkpoint* ]]; then
            say '  (.checkpoint = Zwischenstand eines unterbrochenen Uploads, in Vorta nicht sichtbar)' \
                '  (.checkpoint = partial state of an interrupted upload, not shown in Vorta)'
        fi
        say 'Status bleibt. Löschen geht im Menü mit 4.' 'Status kept. Delete them with 4 in the menu.'
        REFRESH_LEFTOVERS="$leftovers"
        return 1
    fi
    is_running && return 0
    set_job_status "$(status_text upload_done)"
    rm -f "$PRUNE_NEEDED_FLAG" 2>/dev/null || true
    echo -e "${G}$(say "✓ ${archive} vorhanden, keine alten Archive übrig. Status aktualisiert." \
        "✓ ${archive} present, no old archives left. Status updated.")${NC}"
    [[ "${1:-}" == compacted ]] || say '  Hinweis: Gelöschte Archive geben den Platz erst nach „borg compact“ frei (in Vorta: Komprimieren/Compact).' \
        '  Note: deleted archives only free space after "borg compact" (in Vorta: Compact).'
}

refresh_repo_status() {
    REFRESH_LEFTOVERS=""
    test_connection || return 1
    refresh_cleanup_status
}

# Menu only: delete exactly the leftovers that were just listed.
offer_leftover_cleanup() {
    local shown="$REFRESH_LEFTOVERS" confirm
    local -a names=()
    [[ -n "$shown" ]] || return 0
    echo ""
    read -r -p "$(say 'Diese Archive endgültig löschen? JA zum Bestätigen, Enter zum Behalten: ' 'Permanently delete these archives? YES to confirm, Enter to keep: ')" confirm || return 1
    if [[ "$confirm" != "JA" && "$confirm" != "YES" ]]; then
        say 'Nichts gelöscht.' 'Nothing deleted.'
        return 0
    fi
    # The repository may have changed while the prompt was open.
    refresh_cleanup_status >/dev/null || true
    if is_running || [[ "$REFRESH_LEFTOVERS" != "$shown" ]]; then
        say 'Archivliste geändert. Keine Archive gelöscht.' 'Archive list changed. No archives deleted.'
        return 1
    fi
    mapfile -t names <<< "$shown"
    say 'Lösche und gebe Speicherplatz frei. Das kann einige Minuten dauern...' \
        'Deleting and freeing space. This can take several minutes...'
    # Always qualify the first archive with :: so this cannot target the repo.
    if ! "${BORG_NICE[@]}" borg delete --list --lock-wait "$BORG_LOCK_WAIT" -- \
            "${REPO}::${names[0]:?}" "${names[@]:1}" 2>&1 | tee -a "$LOG_FILE" \
        || ! "${BORG_NICE[@]}" borg compact --lock-wait "$BORG_LOCK_WAIT" "$REPO" 2>&1 | tee -a "$LOG_FILE"; then
        echo -e "${R}$(say '✗ Bereinigung fehlgeschlagen – siehe oben bzw. Log (5). Status bleibt.' '✗ Cleanup failed – see above or the log (5). Status kept.')${NC}"
        return 1
    fi
    refresh_cleanup_status compacted
}

# -------------------- Interactive manual archive selection with IMMEDIATE deletion --------------------
interactive_archive_selection() {
    echo ""
    echo -e "${C}$(say '═══════════════════════════════════════════════════════════' '═══════════════════════════════════════════════════════════')${NC}"
    echo -e "${C}$(say '  MANUELLE ARCHIV-AUSWAHL FÜR LÖSCHUNG' '  MANUAL ARCHIVE SELECTION FOR DELETION')${NC}"
    echo -e "${C}$(say '═══════════════════════════════════════════════════════════' '═══════════════════════════════════════════════════════════')${NC}"
    echo ""
    
    local list_cmd
    list_cmd="$(borg_list_cmd)"
    local all_archives=()
    mapfile -t all_archives < <(borg_with_ssh "$list_cmd" --short "$REPO" 2>/dev/null | sort -r)
    
    if (( ${#all_archives[@]} == 0 )); then
        echo -e "${G}$(say '✓ Keine Archive im Repository vorhanden' '✓ No archives in repository')${NC}"
        echo ""
        return 0
    fi
    
    echo "$(say 'Alle Archive im Repository:' 'All archives in repository:')"
    echo ""
    
    local i
    for i in "${!all_archives[@]}"; do
        local num=$((i+1))
        printf "  %2d) %s\n" "$num" "${all_archives[$i]}"
    done
    
    echo ""
    echo -e "${Y}$(say 'Geben Sie die Nummern der zu löschenden Archive ein (z.B. 1 3 5 oder 1-3)' 'Enter numbers of archives to delete (e.g. 1 3 5 or 1-3)')${NC}"
    echo "$(say 'Oder drücken Sie Enter um ohne Löschen fortzufahren' 'Or press Enter to continue without deleting')"
    echo ""
    
    local selection
    read -r -p "$(say 'Archive zum Löschen: ' 'Archives to delete: ')" selection
    
    if [[ -z "$selection" ]]; then
        echo "$(say 'Keine Archive zum Löschen ausgewählt. Upload wird fortgesetzt.' 'No archives selected for deletion. Upload will continue.')"
        return 0
    fi
    
    local to_delete=()
    local -a ranges
    read -r -a ranges <<< "$selection"
    
    for range in "${ranges[@]}"; do
        if [[ "$range" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            local start="${BASH_REMATCH[1]}"
            local end="${BASH_REMATCH[2]}"
            for ((n=start; n<=end; n++)); do
                if (( n >= 1 && n <= ${#all_archives[@]} )); then
                    to_delete+=( "${all_archives[$((n-1))]}" )
                fi
            done
        elif [[ "$range" =~ ^[0-9]+$ ]]; then
            local n="$range"
            if (( n >= 1 && n <= ${#all_archives[@]} )); then
                to_delete+=( "${all_archives[$((n-1))]}" )
            fi
        fi
    done
    
    mapfile -t to_delete < <(printf "%s\n" "${to_delete[@]}" | sort -u)
    
    if (( ${#to_delete[@]} == 0 )); then
        echo -e "${Y}$(say 'Keine gültigen Archive ausgewählt.' 'No valid archives selected.')${NC}"
        return 0
    fi
    
    echo ""
    echo -e "${R}$(say 'Diese Archive werden GELÖSCHT:' 'These archives will be DELETED:')${NC}"
    for archive in "${to_delete[@]}"; do
        echo -e "  ${R}✗ $archive${NC}"
    done
    
    echo ""
    echo -e "${Y}$(say 'WARNUNG: Diese Aktion kann nicht rückgängig gemacht werden!' 'WARNING: This action cannot be undone!')${NC}"
    echo ""
    
    read -r -p "$(say 'Wirklich löschen? (JA zum Bestätigen): ' 'Really delete? (type YES to confirm): ')" confirm
    
    if [[ "$confirm" != "JA" && "$confirm" != "YES" ]]; then
        echo "$(say 'Löschvorgang abgebrochen.' 'Deletion cancelled.')"
        return 1
    fi
    
    echo ""
    echo "$(say '┌─ Lösche ausgewählte Archive... ───────────────────────┐' '┌─ Deleting selected archives... ────────────────────────┐')"
    echo ""
    
    local deleted_count=0
    local failed_count=0
    
    for archive in "${to_delete[@]}"; do
        echo -n "$(say "Lösche: $archive ... " "Deleting: $archive ... ")"
        if borg delete "${REPO}::${archive}" 2>&1 | tee -a "$LOG_FILE" >/dev/null; then
            echo -e "${G}✓ OK${NC}"
            deleted_count=$((deleted_count + 1))
        else
            echo -e "${R}✗ FEHLER${NC}"
            failed_count=$((failed_count + 1))
        fi
    done
    
    echo ""
    echo "$(say '└─────────────────────────────────────────────────────────┘' '└─────────────────────────────────────────────────────────┘')"
    echo ""
    
    if (( deleted_count > 0 )); then
        echo -e "${G}$(say "✓ $deleted_count Archive erfolgreich gelöscht" "✓ $deleted_count archives successfully deleted")${NC}"
    fi
    if (( failed_count > 0 )); then
        echo -e "${R}$(say "✗ $failed_count Archive konnten nicht gelöscht werden" "✗ $failed_count archives could not be deleted")${NC}"
    fi
    
    echo ""
    echo "$(say 'Gebe Speicherplatz frei (Compact)...' 'Freeing up space (Compact)...')"
    if borg compact "$REPO" 2>&1 | tee -a "$LOG_FILE"; then
        echo -e "${G}$(say '✓ Compact erfolgreich' '✓ Compact successful')${NC}"
    else
        echo -e "${Y}$(say '⚠ Compact fehlgeschlagen' '⚠ Compact failed')${NC}"
    fi
    
    echo ""
    return 0
}

show_prune_preview() {
    local src="$1" img="${2:-}" pattern listing keep="$KEEP_LAST" pre=0 post=0 total i
    local -a archives=()
    local panzer=no
    if [[ -n "$img" ]] || is_panzerbackup_source "$src"; then
        panzer=yes
        keep="$KEEP_LAST_PANZERBACKUP"
    fi
    [[ "$keep" =~ ^[1-9][0-9]{0,8}$ ]] || { echo "Invalid retention: $keep" >&2; return 1; }
    pattern="$(archive_pattern "$src" "$img")" || return 1
    if [[ "$panzer" == yes ]]; then
        preview_panzer_cleanup "$pattern" "$keep"
        return $?
    fi
    listing="$(borg_with_ssh "$(borg_list_cmd)" --short --sort-by timestamp --glob-archives "$pattern" "$REPO")" || return 1
    if [[ -n "$listing" ]]; then mapfile -t archives <<< "$listing"; fi
    total=${#archives[@]}
    if (( total == 0 )); then
        echo "$(say 'Keine passenden Archive.' 'No matching archives.')"
        local manual_select
        read -r -p "$(say 'Archive manuell auswählen? (j/n): ' 'Select archives manually? (y/n): ')" manual_select || return 1
        if [[ "$manual_select" =~ ^[jJyY] ]]; then interactive_archive_selection || return 1; fi
        return 0
    fi
    if [[ "$PRUNE_BEFORE_CREATE" == yes ]] && (( total > keep )); then pre=$((total-keep)); fi
    if [[ "$PRUNE_AFTER_CREATE" == yes ]] && (( total-pre >= keep )); then post=$((total-pre+1-keep)); fi
    printf '%s %d\n' "$(say 'Löschen vor dem Upload:' 'Delete before upload:')" "$pre"
    for ((i=0; i<pre; i++)); do printf '  - %s\n' "${archives[i]}"; done
    printf '%s %d\n' "$(say 'Löschen nach erfolgreichem Upload:' 'Delete after successful upload:')" "$post"
    for ((i=pre; i<pre+post; i++)); do printf '  - %s\n' "${archives[i]}"; done
    if (( pre+post > 0 )); then return 2; fi
    return 0
}

# -------------------- Upload/Download logic --------------------
show_upload_selection() {
    echo ""
    echo "$(say '═══════════════════════════════════════════════════════════' '═══════════════════════════════════════════════════════════')"
    echo -e "${B}$(say 'Backup hochladen (Upload) - SMART PRUNE MODE' 'Upload Backup - SMART PRUNE MODE')${NC}"
    echo "$(say '═══════════════════════════════════════════════════════════' '═══════════════════════════════════════════════════════════')"
    echo ""
    
    local saved_img
    saved_img="$(upload_marker_image)"
    if [[ -n "$saved_img" ]]; then
        check_panzer_source "$saved_img" >/dev/null || return 1
        SRC_DIR="$(dirname -- "$saved_img")"
    elif ! detect_src_dir; then
        return 1
    fi
    
    echo ""
    echo "$(say "Quellverzeichnis: $SRC_DIR" "Source directory: $SRC_DIR")"
    echo "$(say "Ziel-Repo: $REPO" "Target repo: $REPO")"
    
    local is_panzer=0
    if [[ -n "$saved_img" ]] || is_panzerbackup_source "$SRC_DIR"; then is_panzer=1; fi
    
    if (( is_panzer )); then
        echo -e "${B}$(say "Backup-Typ: PANZERBACKUP (behalte ${KEEP_LAST_PANZERBACKUP} Archive)" "Backup type: PANZERBACKUP (keep ${KEEP_LAST_PANZERBACKUP} archives)")${NC}"
    else
        echo -e "${B}$(say "Backup-Typ: DATENBACKUP (behalte ${KEEP_LAST} Archive)" "Backup type: DATA BACKUP (keep ${KEEP_LAST} archives)")${NC}"
    fi
    
    echo ""
    if (( is_panzer )); then
        echo "$(say 'Vor dem Image-Upload wird nichts gelöscht.' 'Nothing is deleted before the image upload.')"
        echo ""
    elif [[ "$PRUNE" == yes && "$PRUNE_BEFORE_CREATE" == yes ]]; then
        echo -e "${Y}$(say 'Alte Archive können schon vor dem Upload gelöscht werden.' 'Old archives may be deleted before the upload.')${NC}"
        echo ""
    fi

    if [[ ! -d "$SRC_DIR" ]]; then
        echo -e "${R}$(say 'FEHLER: Quellverzeichnis existiert nicht!' 'ERROR: Source directory does not exist!')${NC}"
        return 1
    fi
    
    local size img
    if (( is_panzer )); then
        img="$saved_img"
        [[ -n "$img" ]] || img="$(panzer_newest_image "$SRC_DIR" || true)"
        if [[ -z "$img" ]]; then
            echo -e "${R}$(say '✗ Kein Panzerbackup-Image (*.img.zst[.gpg] / *.pzb) in diesem Verzeichnis. Ist die Backup-Platte eingehängt?' '✗ No Panzerbackup image (*.img.zst[.gpg] / *.pzb) in this directory. Is the backup disk mounted?')${NC}"
            return 1
        fi
        echo "$(say 'Datei:' 'File:') $(basename -- "$img")"
        size="$(panzer_upload_size "$img")"
    else
        size="$(timeout 15 du -sb "$SRC_DIR" 2>/dev/null | awk '{print $1}' || true)"
    fi
    if [[ -n "$size" ]]; then
        echo "$(say "Größe: $(human_bytes "$size")" "Size: $(human_bytes "$size")")"
    else
        echo "$(say 'Größe: unbekannt (sehr viele Dateien)' 'Size: unknown (very many files)')"
    fi
    echo ""
    
    read -r -p "$(say 'Dieses Verzeichnis für Upload verwenden? (j/n): ' 'Use this directory for upload? (y/n): ')" confirm
    if [[ ! "$confirm" =~ ^[jJyY] ]]; then
        echo "$(say 'Upload abgebrochen.' 'Upload cancelled.')"
        return 1
    fi
    
    return 0
}

do_upload_background() {
    if is_running; then
        echo -e "${Y}$(say '⚠ Es läuft bereits ein Job.' '⚠ A job is already running.')${NC}"
        return 1
    fi

    ensure_logfile_writable

    if [[ ! -d "$SRC_DIR" ]]; then
        echo -e "${R}$(say '✗ Kein gültiges Backup-Verzeichnis gefunden.' '✗ No valid backup directory found.')${NC}"
        return 1
    fi

    echo -e "${G}$(say 'Starte Upload im Hintergrund (detached)...' 'Starting upload in background (detached)...')${NC}"
    if [[ -n "$UPLOAD_IMAGE" ]]; then
        start_detached_worker upload --src-dir "$SRC_DIR" --image "$UPLOAD_IMAGE" --panzer-plan "$PANZER_PLAN_HASH"
    else
        start_detached_worker upload --src-dir "$SRC_DIR"
    fi
}

# -------------------- Detached worker launcher --------------------
start_detached_worker() {
    local mode="${1:?mode}"
    shift || true

    ensure_logfile_writable

    # Run through bash explicitly: the script may lack the executable bit
    # (started as "bash borgbase_manager.sh").
    BORGBASE_WORKER_LANG="${UI_LANG:-de}" nohup setsid "$BASH" "$0" --worker "$mode" "$@" </dev/null >/dev/null 2>&1 &
    local pid=$!

    write_pid_record "$pid"
    date +%s > "$START_FILE" 2>/dev/null || true
    set_job_status "$(status_text started "$pid")"
}

# -------------------- Worker: Upload (foreground implementation) --------------------
worker_upload() {
    local src_dir="${1:-$SRC_DIR}"
    [[ -n "$UPLOAD_IMAGE" ]] || UPLOAD_IMAGE="$(upload_marker_image)"
    if [[ -n "$UPLOAD_IMAGE" ]]; then
        if [[ ! -f "$UPLOAD_IMAGE" ]]; then
            set_job_status "$(status_text image_missing)"
            return 1
        fi
        src_dir="$(dirname -- "$UPLOAD_IMAGE")"
    fi

    ensure_logfile_writable
    worker_register

    set_job_status "$(status_text upload_preparing)"

    {
        echo ""
        echo "==================================================="
        echo "$(say 'UPLOAD GESTARTET' 'UPLOAD STARTED'): $(date)"
        echo "==================================================="
        echo "$(say "Quelle: ${src_dir}" "Source: ${src_dir}")"
        echo ""
    } | tee -a "$LOG_FILE"

    if ! setup_borg_env; then
        set_job_status "$(status_text upload_setup_failed)"
        echo -e "${R}$(say '✗ FEHLER: Borg-Setup fehlgeschlagen' '✗ ERROR: Borg setup failed')${NC}" | tee -a "$LOG_FILE"
        return 1
    fi
    start_lock_watchdog

    if [[ -z "$src_dir" ]]; then
        if detect_src_dir >/dev/null 2>&1; then
            src_dir="$SRC_DIR"
        fi
    fi
    if [[ -z "$src_dir" || ! -d "$src_dir" ]]; then
        set_job_status "$(status_text source_missing)"
        echo -e "${R}$(say '✗ FEHLER: Quellverzeichnis nicht gefunden' '✗ ERROR: Source directory not found')${NC}" | tee -a "$LOG_FILE"
        return 1
    fi

    local is_panzer="no"
    if [[ -n "$UPLOAD_IMAGE" ]] || is_panzerbackup_source "$src_dir"; then
        is_panzer="yes"
    fi

    # Look for the image before pruning: without one nothing may be deleted.
    local latest_img="" image_stat=""
    local -a sidecars=()
    if [[ "$is_panzer" == "yes" ]]; then
        if [[ -n "$UPLOAD_IMAGE" ]]; then
            latest_img="$UPLOAD_IMAGE"
        else
            latest_img="$(panzer_newest_image "$src_dir" || true)"
        fi
        if [[ -z "$latest_img" || ! -f "$latest_img" ]]; then
            set_job_status "$(status_text no_image)"
            echo -e "${R}$(say '✗ FEHLER: Kein Panzerbackup-Image (*.img.zst[.gpg] / *.pzb) gefunden' '✗ ERROR: No Panzerbackup image (*.img.zst[.gpg] / *.pzb) found')${NC}" | tee -a "$LOG_FILE"
            return 1
        fi
        if ! image_stat="$(check_panzer_source "$latest_img" 2>> "$LOG_FILE")"; then
            set_job_status "$(status_text check_image)"
            return 1
        fi
    fi

    local keep_setting="$KEEP_LAST" prune_pattern archive_name
    if [[ "$is_panzer" == yes ]]; then
        keep_setting="$KEEP_LAST_PANZERBACKUP"
        archive_name="$(build_panzer_archive_name "$src_dir" "$latest_img")"
    else
        archive_name="$(build_data_archive_name)"
    fi
    prune_pattern="$(archive_pattern "$src_dir" "$latest_img")" || return 1
    # Intentional glob match against the same filter passed to Borg.
    # shellcheck disable=SC2053
    [[ "$keep_setting" =~ ^[1-9][0-9]{0,8}$ && "$archive_name" == $prune_pattern ]] || {
        set_job_status "$(status_text invalid_retention)"
        return 1
    }

    if [[ "$is_panzer" == no && "$PRUNE" == yes && "$PRUNE_BEFORE_CREATE" == yes ]]; then
        rm -f "$PRUNE_NEEDED_FLAG" 2>/dev/null || true
        set_job_status "$(status_text pre_cleanup)"
        echo "$(say '┌─ SMART-PRUNE (vor Upload) ────────────────────────────┐' '┌─ SMART PRUNE (before upload) ────────────────────────┐')" | tee -a "$LOG_FILE"
        echo "$(say "│ Pattern: ${prune_pattern}" "│ Pattern: ${prune_pattern}")" | tee -a "$LOG_FILE"
        echo "$(say "│ Keep last: ${keep_setting}" "│ Keep last: ${keep_setting}")" | tee -a "$LOG_FILE"
        echo "$(say '└───────────────────────────────────────────────────────┘' '└───────────────────────────────────────────────────────┘')" | tee -a "$LOG_FILE"

        if ! run_retention "$prune_pattern" "$keep_setting" && ! stop_requested; then
            set_job_status "$(status_text pre_cleanup_failed)"
            return 1
        fi
        echo "" | tee -a "$LOG_FILE"
        if stop_requested; then
            finish_stopped_job UPLOAD
            return 130
        fi
    fi

    set_job_status "$(status_text running UPLOAD "$archive_name")"

    echo "$(say '┌─ Erstelle neues Archiv ─────────────────────────────────┐' '┌─ Creating new archive ──────────────────────────────────┐')" | tee -a "$LOG_FILE"
    echo "$(say "│ Archiv-Name: ${archive_name}" "│ Archive name: ${archive_name}")" | tee -a "$LOG_FILE"
    echo "$(say "│ Quelle: ${src_dir}" "│ Source: ${src_dir}")" | tee -a "$LOG_FILE"
    echo "$(say '└─────────────────────────────────────────────────────────┘' '└─────────────────────────────────────────────────────────┘')" | tee -a "$LOG_FILE"

    local rc=0 upload_error_hint=""

    if [[ "$is_panzer" == "yes" ]]; then
        local base img sha sfd side size
        img="$latest_img"
        if [[ "$(upload_marker_image)" == "$img" ]]; then
            echo "$(say 'Setze Upload fort. Borg liest das Image erneut und verwendet gespeicherte Blöcke wieder.' \
                        'Resuming upload. Borg rereads the image and reuses stored chunks.')" | tee -a "$LOG_FILE"
        fi
        upload_marker_write "$src_dir" "$img" "$archive_name" "$image_stat"
        if [[ "$img" == *.pzb ]]; then
            base="${img%.pzb}"
        elif [[ "$img" == *.img.zst.gpg ]]; then
            base="${img%.img.zst.gpg}"
        else
            base="${img%.img.zst}"
        fi
        sha="${img}.sha256"
        # A .pzb carries its partition table inside the container, so no
        # .sfdisk sidecar exists - it is added only when it is really there.
        sfd="${base}.sfdisk"
        for side in "$sha" "$sfd"; do
            [[ -f "$side" ]] || continue
            size="$(stat -c %s -- "$side")" || return 1
            sidecars+=("$size ${side##*/}")
        done

        local include_file
        include_file="$(mktemp)"

        {
            basename -- "$img"
            for side in "${sidecars[@]}"; do printf '%s\n' "${side#* }"; done
            [[ -f "${src_dir}/LATEST_OK" ]] && echo "LATEST_OK"
            [[ -f "${src_dir}/LATEST_OK.sha256" ]] && echo "LATEST_OK.sha256"
            [[ -f "${src_dir}/LATEST_OK.sfdisk" ]] && echo "LATEST_OK.sfdisk"
            [[ -f "${src_dir}/panzerbackup.log" ]] && echo "panzerbackup.log"
            true
        } > "$include_file"

        echo "" | tee -a "$LOG_FILE"
        echo "$(say 'Dateien (Panzerbackup):' 'Files (Panzerbackup):')" | tee -a "$LOG_FILE"
        sed 's/^/  - /' "$include_file" | tee -a "$LOG_FILE"
        echo "" | tee -a "$LOG_FILE"

        run_upload_create "$src_dir" "$archive_name" "$include_file" || rc=$?
        rm -f "$include_file" 2>/dev/null || true
        if (( rc == 0 )); then
            set_job_status "$(status_text verify_image)"
            if ! verify_panzer_archive "$archive_name" "$img" "$image_stat" "${sidecars[@]}" 2>> "$LOG_FILE"; then
                say 'Image oder Begleitdateien nicht bestätigt. Alte Archive und Upload-Status bleiben erhalten.' \
                    'Could not verify image or sidecars. Keeping previous archives and resume state.' | tee -a "$LOG_FILE"
                rc=1
            else
                say 'Image und vorhandene Begleitdateien im Archiv nach Name und Größe geprüft.' \
                    'Verified image and available sidecar names and sizes in the archive.' | tee -a "$LOG_FILE"
            fi
        fi
    else
        upload_marker_write "$src_dir" "" "$archive_name"
        run_upload_create "$src_dir" "$archive_name" || rc=$?
    fi

    if [[ "$rc" -ne 0 ]] && stop_requested; then
        finish_stopped_job UPLOAD
        return 130
    fi

    if [[ "$rc" -eq 0 ]]; then
        echo ""
        echo "$(say '┏━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┓' '┏━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┓')" | tee -a "$LOG_FILE"
        echo "$(say '┃ ✓ UPLOAD ERFOLGREICH ┃' '┃ ✓ UPLOAD SUCCESSFUL ┃')" | tee -a "$LOG_FILE"
        echo "$(say '┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┛' '┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┛')" | tee -a "$LOG_FILE"
        echo "" | tee -a "$LOG_FILE"
        set_job_status "$(status_text upload_done)"
        upload_marker_clear

        if [[ "$PRUNE_AFTER_CREATE" == yes && "$PRUNE" == yes && ( "$is_panzer" == no || -n "$PANZER_PLAN_HASH" ) ]]; then
            set_job_status "$(status_text post_cleanup)"
            local cleanup_rc=0
            if [[ "$is_panzer" == yes ]]; then
                run_panzer_cleanup "$prune_pattern" "$keep_setting" "$archive_name" 2>> "$LOG_FILE" || cleanup_rc=$?
            else
                run_retention "$prune_pattern" "$keep_setting" || cleanup_rc=$?
            fi
            if (( cleanup_rc != 0 )) && ! stop_requested; then
                set_job_status "$(status_text cleanup_failed)"
                return 1
            fi
            if stop_requested; then
                # The archive is committed; only the cleanup was cut short.
                set_job_status "$(upload_done_cleanup_cut_status)"
                return 0
            fi
            set_job_status "$(status_text upload_done)"
        fi

        return 0
    fi

    echo ""
    echo "$(say '┏━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┓' '┏━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┓')" | tee -a "$LOG_FILE"
    echo "$(say '┃ ✗ UPLOAD FEHLGESCHLAGEN ┃' '┃ ✗ UPLOAD FAILED ┃')" | tee -a "$LOG_FILE"
    echo "$(say '┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┛' '┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┛')" | tee -a "$LOG_FILE"
    echo "" | tee -a "$LOG_FILE"
    if [[ "$upload_error_hint" == "ssh_disconnect" ]]; then
        echo "$(say "Hinweis: Upload wegen eines Netzwerkfehlers beendet. Tatsächliche Versuche und Dauer stehen oben im Log." \
                    "Hint: Upload ended after a network error. Actual attempts and durations are logged above.")" | tee -a "$LOG_FILE"
        echo "$(say 'Aktive SSH-Keepalive-Werte:' 'Active SSH keepalive values:') ServerAliveInterval=${SSH_SERVER_ALIVE_INTERVAL}, ServerAliveCountMax=${SSH_SERVER_ALIVE_COUNT_MAX}, TCPKeepAlive=${SSH_TCP_KEEPALIVE}, IPQoS=${SSH_IPQOS}" | tee -a "$LOG_FILE"
        echo "" | tee -a "$LOG_FILE"
    fi
    echo "$(say ' Siehe Log für Details: '"$LOG_FILE" ' See log for details: '"$LOG_FILE")" | tee -a "$LOG_FILE"
    echo "" | tee -a "$LOG_FILE"

    set_job_status "$(status_text upload_failed)"
    return "$rc"
}

select_archive() {
    echo "$(say 'Lade Archive...' 'Loading archives...')"
    local list_cmd
    list_cmd="$(borg_list_cmd)"
    local archives=()
    mapfile -t archives < <(borg_with_ssh "$list_cmd" --short "$REPO" 2>/dev/null | sort -r)
    
    if (( ${#archives[@]} == 0 )); then
        echo -e "${R}$(say 'Keine Archive im Repo gefunden.' 'No archives found in repo.')${NC}"
        return 1
    fi
    
    echo ""
    echo "$(say 'Verfügbare Archive:' 'Available archives:')"
    local i=1
    for a in "${archives[@]}"; do
        echo "  $i) $a"
        i=$((i + 1))
    done
    echo ""
    
    local choice=""
    read -r -p "$(say 'Wähle Archiv (Nummer): ' 'Select archive (number): ')" choice
    
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#archives[@]} )); then
        echo -e "${R}$(say 'Ungültige Auswahl.' 'Invalid selection.')${NC}"
        return 1
    fi
    
    echo "${archives[$((choice-1))]}"
}

do_download_background() {
    local archive="${1:-}"
    if [[ -z "$archive" ]]; then
        echo -e "${R}$(say '✗ Kein Archiv angegeben.' '✗ No archive specified.')${NC}"
        return 1
    fi

    if is_running; then
        echo -e "${Y}$(say '⚠ Es läuft bereits ein Job.' '⚠ A job is already running.')${NC}"
        return 1
    fi

    ensure_logfile_writable

    local dest_dir="${DOWNLOAD_DEST_DIR:-$PWD}"
    echo -e "${G}$(say 'Starte Download im Hintergrund (detached)...' 'Starting download in background (detached)...')${NC}"
    start_detached_worker download --archive "$archive" --dest-dir "$dest_dir"
}

# -------------------- Worker: Download (foreground implementation) --------------------
worker_download() {
    local archive="${1:-}"
    local dest_dir="${2:-${DOWNLOAD_DEST_DIR:-$PWD}}"

    if [[ -z "$archive" ]]; then
        echo "worker_download: missing archive" | tee -a "$LOG_FILE"
        return 2
    fi

    ensure_logfile_writable
    worker_register

    set_job_status "$(status_text download_preparing)"

    {
        echo ""
        echo "==================================================="
        echo "$(say 'DOWNLOAD GESTARTET' 'DOWNLOAD STARTED'): $(date)"
        echo "==================================================="
        echo "$(say "Archiv: ${archive}" "Archive: ${archive}")"
        echo "$(say "Ziel: ${dest_dir}" "Destination: ${dest_dir}")"
        echo ""
    } | tee -a "$LOG_FILE"

    if ! setup_borg_env; then
        set_job_status "$(status_text download_setup_failed)"
        echo -e "${R}$(say '✗ FEHLER: Borg-Setup fehlgeschlagen' '✗ ERROR: Borg setup failed')${NC}" | tee -a "$LOG_FILE"
        return 1
    fi
    start_lock_watchdog

    mkdir -p "$dest_dir" 2>/dev/null || true
    if ! cd "$dest_dir" 2>/dev/null; then
        set_job_status "$(status_text destination_missing)"
        echo -e "${R}$(say '✗ FEHLER: Zielverzeichnis nicht erreichbar' '✗ ERROR: destination not accessible')${NC}" | tee -a "$LOG_FILE"
        return 1
    fi

    set_job_status "$(status_text running DOWNLOAD "$archive")"

    echo "$(say '┌─ Extract Archiv ────────────────────────────────────────┐' '┌─ Extract archive ───────────────────────────────────────┐')" | tee -a "$LOG_FILE"
    echo "$(say "│ Archiv: ${archive}" "│ Archive: ${archive}")" | tee -a "$LOG_FILE"
    echo "$(say "│ Ziel: $(pwd)" "│ Destination: $(pwd)")" | tee -a "$LOG_FILE"
    echo "$(say '└─────────────────────────────────────────────────────────┘' '└─────────────────────────────────────────────────────────┘')" | tee -a "$LOG_FILE"

    local rc=0
    if borg extract --lock-wait "$BORG_LOCK_WAIT" --progress "${REPO}::${archive}" 2>&1 | borg_progress_lines | tee -a "$LOG_FILE"; then
        rc=0
    else
        rc="${PIPESTATUS[0]:-1}"
    fi

    if [[ "$rc" -ne 0 ]] && stop_requested; then
        finish_stopped_job DOWNLOAD
        return 130
    fi

    if [[ "$rc" -eq 0 ]]; then
        set_job_status "$(status_text download_done)"
        echo -e "${G}$(say '✓ Download abgeschlossen.' '✓ Download finished.')${NC}" | tee -a "$LOG_FILE"
        return 0
    fi

    set_job_status "$(status_text download_failed)"
    echo -e "${R}$(say '✗ Download fehlgeschlagen – siehe Log.' '✗ Download failed – see log.')${NC}" | tee -a "$LOG_FILE"
    return "$rc"
}

# -------------------- Wizard --------------------
run_wizard() {
    echo ""
    echo "=========================================="
    echo " CONFIGURATION WIZARD"
    echo "=========================================="
    echo ""
    echo "$(say 'Drücke Enter für Standardwerte in Klammern.' 'Press Enter for defaults in brackets.')"
    echo ""
    
    local new_repo new_src new_keep new_keep_panzer new_archive_template
    read -r -p "BorgBase Repo URL [${REPO}]: " new_repo
    [[ -n "$new_repo" ]] && REPO="$new_repo"
    
    read -r -p "Source Directory [${SRC_DIR}]: " new_src
    [[ -n "$new_src" ]] && SRC_DIR="$new_src"
    
    echo ""
    echo "$(say '─── Aufbewahrungsrichtlinien / Retention Policies ───' '─── Retention Policies ───')"
    read -r -p "$(say 'Behalte Datenbackups (KEEP_LAST) ['"${KEEP_LAST}"']: ' 'Keep data backups (KEEP_LAST) ['"${KEEP_LAST}"']: ')" new_keep
    [[ -n "$new_keep" ]] && KEEP_LAST="$new_keep"
    
    read -r -p "$(say 'Behalte Panzerbackups (KEEP_LAST_PANZERBACKUP) ['"${KEEP_LAST_PANZERBACKUP}"']: ' 'Keep Panzerbackups (KEEP_LAST_PANZERBACKUP) ['"${KEEP_LAST_PANZERBACKUP}"']: ')" new_keep_panzer
    [[ -n "$new_keep_panzer" ]] && KEEP_LAST_PANZERBACKUP="$new_keep_panzer"
    
    echo ""
    echo "$(say '─── Panzerbackup Archiv-Name Template ───' '─── Panzerbackup Archive Name Template ───')"
    echo "$(say 'Platzhalter: {hostname} = System-Name, {date} = Zeitstempel' 'Placeholders: {hostname} = system name, {date} = timestamp')"
    echo "$(say 'WICHTIG: Muss "panzerbackup" enthalten (Groß-/Kleinschreibung egal)' 'IMPORTANT: Must contain "panzerbackup" (case-insensitive)')"
    echo "$(say 'Beispiele:' 'Examples:')"
    echo "  - panzerbackup-{hostname}-{date}"
    echo "  - {hostname}-panzerbackup-{date}"
    
    while true; do
        read -r -p "Template [${PANZERBACKUP_ARCHIVE_NAME}]: " new_archive_template
        [[ -z "$new_archive_template" ]] && new_archive_template="${PANZERBACKUP_ARCHIVE_NAME}"
        
        if [[ "$new_archive_template" =~ [Pp][Aa][Nn][Zz][Ee][Rr][Bb][Aa][Cc][Kk][Uu][Pp] ]]; then
            PANZERBACKUP_ARCHIVE_NAME="$new_archive_template"
            echo -e "${G}$(say '✓ Template akzeptiert' '✓ Template accepted')${NC}"
            break
        else
            echo -e "${R}$(say '✗ FEHLER: Template muss "panzerbackup" enthalten!' '✗ ERROR: Template must contain "panzerbackup"!')${NC}"
        fi
    done
    
    echo ""
    echo "$(say '─── SSH-Key ───' '─── SSH Key ───')"
    echo "$(say 'Geben Sie den Pfad zum SSH-Key ein (oder Enter für Auto-Erkennung):' 'Enter the path to the SSH key (or Enter for auto-detection):')"
    read -r -p "SSH Key Path [${SSH_KEY:-}]: " new_key
    if [[ -n "$new_key" ]]; then
        SSH_KEY="$(expand_path "$new_key")"
        if [[ -r "$SSH_KEY" ]]; then
            echo -e "${G}$(say '✓ SSH-Key gesetzt:' '✓ SSH key set:') $SSH_KEY${NC}"
        else
            echo -e "${R}$(say '✗ WARNUNG: SSH-Key nicht lesbar!' '✗ WARNING: SSH key not readable!')${NC}"
        fi
    else
        resolve_ssh_key
        if [[ -n "$SSH_KEY" ]]; then
            echo -e "${G}$(say '✓ Auto-erkannter SSH-Key:' '✓ Auto-detected SSH key:') $SSH_KEY${NC}"
        else
            echo -e "${Y}$(say '⚠ Kein SSH-Key auto-erkannt.' '⚠ No SSH key auto-detected.')${NC}"
        fi
    fi
    
    echo ""
    echo "$(say '─── Repository Passphrase ───' '─── Repository Passphrase ───')"
    # FIXED: Honest description - plaintext file, protected by file permissions only
    echo -e "${Y}$(say 'HINWEIS: Die Passphrase wird als Klartext in einer Datei gespeichert,' \
        'NOTE: The passphrase is stored as plaintext in a file,')${NC}"
    echo -e "${Y}$(say '         die nur für diesen Benutzer lesbar ist (chmod 600).' \
        '         readable only by this user (chmod 600).')${NC}"
    echo -e "${Y}$(say '         Das Borg-Repository selbst ist verschlüsselt.' \
        '         The Borg repository itself is encrypted.')${NC}"
    read -r -s -p "$(say 'Repo Passphrase: ' 'Repo Passphrase: ')" pass
    echo ""
    if [[ -n "$pass" ]]; then
        echo -n "$pass" > "$PASSPHRASE_FILE"
        chmod 600 "$PASSPHRASE_FILE"
        echo -e "${G}$(say '✓ Repository-Passphrase gespeichert (chmod 600).' '✓ Repository passphrase saved (chmod 600).')${NC}"
    fi
    
    echo ""
    echo "$(say '─── SSH-Key Passphrase (optional) ───' '─── SSH Key Passphrase (optional) ───')"
    if [[ -f "$SSH_KEY" ]] && ! ssh-keygen -y -P "" -f "$SSH_KEY" >/dev/null 2>&1; then
        echo -e "${Y}$(say '⚠ Der gewählte SSH-Key ist verschlüsselt und benötigt eine Passphrase.' '⚠ The selected SSH key is encrypted and requires a passphrase.')${NC}"
    else
        echo "$(say 'Falls Ihr SSH-Key eine Passphrase hat, geben Sie diese hier ein.' 'If your SSH key has a passphrase, enter it here.')"
    fi
    echo -e "${Y}$(say 'HINWEIS: Auch diese wird als Klartext (chmod 600) gespeichert.' \
        'NOTE: This is also stored as plaintext (chmod 600).')${NC}"
    echo "$(say 'Leer lassen, wenn der Key keine Passphrase hat.' 'Leave empty if key has no passphrase.')"
    read -r -s -p "SSH Key Passphrase (optional): " sshpass
    echo ""
    if [[ -n "$sshpass" ]]; then
        echo -n "$sshpass" > "$SSH_KEY_PASSPHRASE_FILE"
        chmod 600 "$SSH_KEY_PASSPHRASE_FILE"
        echo -e "${G}$(say '✓ SSH-Key-Passphrase gespeichert (chmod 600).' '✓ SSH key passphrase saved (chmod 600).')${NC}"
    else
        rm -f "$SSH_KEY_PASSPHRASE_FILE" 2>/dev/null || true
        echo "$(say 'Keine SSH-Key-Passphrase gespeichert.' 'No SSH key passphrase saved.')"
    fi
    
    echo ""
    echo "$(say 'Spracheinstellung / Language Setting:' 'Language Setting:')"
    local lang_choice
    read -r -p "de/en [${UI_LANG:-de}]: " lang_choice
    [[ -n "$lang_choice" ]] && UI_LANG="$lang_choice"
    
    cat <<EOF > "$ENV_FILE"
REPO="${REPO}"
SRC_DIR="${SRC_DIR}"
SSH_KEY="${SSH_KEY}"
KEEP_LAST="${KEEP_LAST}"
KEEP_LAST_PANZERBACKUP="${KEEP_LAST_PANZERBACKUP}"
PANZERBACKUP_ARCHIVE_NAME="${PANZERBACKUP_ARCHIVE_NAME}"
UI_LANG="${UI_LANG}"
AUTO_ACCEPT_HOSTKEY="${AUTO_ACCEPT_HOSTKEY}"
PRUNE="${PRUNE}"
PRUNE_BEFORE_CREATE="${PRUNE_BEFORE_CREATE}"
PRUNE_AFTER_CREATE="${PRUNE_AFTER_CREATE}"
SSH_SERVER_ALIVE_INTERVAL="${SSH_SERVER_ALIVE_INTERVAL}"
SSH_SERVER_ALIVE_COUNT_MAX="${SSH_SERVER_ALIVE_COUNT_MAX}"
SSH_TCP_KEEPALIVE="${SSH_TCP_KEEPALIVE}"
SSH_IPQOS="${SSH_IPQOS}"
INHIBIT_SLEEP="${INHIBIT_SLEEP}"
INHIBIT_WHAT="${INHIBIT_WHAT}"
INHIBIT_FALLBACK_WHAT="${INHIBIT_FALLBACK_WHAT}"
LIMIT_RESOURCES="${LIMIT_RESOURCES}"
NICE_LEVEL="${NICE_LEVEL}"
IONICE_CLASS="${IONICE_CLASS}"
IONICE_LEVEL="${IONICE_LEVEL}"
EOF
    
    echo ""
    echo "$(say '✓ Konfiguration gespeichert in: '"$ENV_FILE" '✓ Configuration saved to: '"$ENV_FILE")"
    echo ""
    
    echo "$(say 'Teste Verbindung...' 'Testing connection...')"
    if test_connection; then
        echo -e "${G}$(say '✓ Setup erfolgreich!' '✓ Setup successful!')${NC}"
    else
        echo -e "${Y}$(say '⚠ Verbindungstest fehlgeschlagen. Bitte Einstellungen prüfen.' '⚠ Connection test failed. Please check settings.')${NC}"
    fi
    sleep 2
}

# -------------------- Sleep inhibition (systemd-inhibit) --------------------
supported_inhibit_what() {
    local requested="${1:-sleep:idle}"
    local fallback="${2:-sleep:idle}"

    if systemd-inhibit --what="${requested}" --mode="${INHIBIT_MODE}" --why="${INHIBIT_WHY} probe" true >/dev/null 2>&1; then
        echo "$requested"
        return 0
    fi

    echo "$fallback"
}

maybe_inhibit_exec() {
    if [[ "${INHIBIT_SLEEP:-yes}" != "yes" ]]; then return 0; fi
    if [[ -n "${_INHIBITED:-}" ]]; then return 0; fi
    if ! command -v systemd-inhibit >/dev/null 2>&1; then return 0; fi
    export _INHIBITED=1
    local inhibit_what
    inhibit_what="$(supported_inhibit_what "${INHIBIT_WHAT}" "${INHIBIT_FALLBACK_WHAT}")"
    exec systemd-inhibit --what="${inhibit_what}" --mode="${INHIBIT_MODE}" --why="${INHIBIT_WHY}" "$BASH" "$0" "$@"
}

maybe_inhibit_reexec_worker() {
    local mode="${1:-worker}"
    shift || true
    if [[ "${INHIBIT_SLEEP:-yes}" != "yes" ]]; then return 0; fi
    if [[ -n "${_INHIBITED:-}" ]]; then return 0; fi
    if ! command -v systemd-inhibit >/dev/null 2>&1; then return 0; fi
    export _INHIBITED=1
    local inhibit_what
    inhibit_what="$(supported_inhibit_what "${INHIBIT_WHAT}" "${INHIBIT_FALLBACK_WHAT}")"
    echo "$(say 'Aktiviere Schutz gegen Energiesparmodus:' 'Enabling sleep/idle inhibition:') ${inhibit_what}" >> "$LOG_FILE" 2>/dev/null || true
    exec systemd-inhibit --what="${inhibit_what}" --mode="${INHIBIT_MODE}" --why="${INHIBIT_WHY} (${mode})" "$BASH" "$0" --worker "$mode" "$@"
}

# -------------------- systemd user units --------------------
install_systemd_user_units() {
    local script_path unit_dir service_file timer_file
    script_path="$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || echo "$0")"
    unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
    service_file="${unit_dir}/borgbase-backup-manager.service"
    timer_file="${unit_dir}/borgbase-backup-manager.timer"

    mkdir -p "$unit_dir"

    cat > "$service_file" <<EOF
[Unit]
Description=BorgBase Backup Manager (Upload)
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
EnvironmentFile=-${CONFIG_DIR}/borgbase-manager.env
Environment=INHIBIT_SLEEP=yes
ExecStart=/usr/bin/env bash ${script_path} upload
EOF

    cat > "$timer_file" <<EOF
[Unit]
Description=Run BorgBase Backup Manager daily

[Timer]
OnCalendar=*-*-* 02:30:00
Persistent=true

[Install]
WantedBy=timers.target
EOF

    if command -v systemctl >/dev/null 2>&1; then
        systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi

    echo -e "${G}$(say '✓ systemd User-Units geschrieben:' '✓ systemd user units written:')${NC}"
    echo "  - ${service_file}"
    echo "  - ${timer_file}"
    echo ""
    echo "$(say 'Aktivieren (optional):' 'Enable (optional):')"
    echo "  systemctl --user enable --now borgbase-backup-manager.service"
    echo "  systemctl --user enable --now borgbase-backup-manager.timer"
    echo ""
    echo "$(say 'Manuell starten:' 'Manual start:')"
    echo "  systemctl --user start borgbase-backup-manager.service"
}

# -------------------- Repo lock helper --------------------
break_lock_repo() {
    if is_running; then
        echo -e "${Y}$(say '⚠ Job läuft – break-lock jetzt ist riskant.' '⚠ Job running – break-lock is risky now.')${NC}"
        return 1
    fi

    echo -e "${Y}$(say 'WARNUNG: borg break-lock kann laufende Prozesse stören.' 'WARNING: borg break-lock can disrupt running processes.')${NC}"
    echo "$(say 'Tippe BREAK-LOCK zur Bestätigung:' 'Type BREAK-LOCK to confirm:')"
    read -r confirm
    if [[ "$confirm" != "BREAK-LOCK" ]]; then
        echo "$(say 'Abgebrochen.' 'Cancelled.')"
        return 1
    fi

    ensure_logfile_writable
    setup_borg_env || return 1
    borg break-lock "$REPO" 2>&1 | tee -a "$LOG_FILE"
}

# -------------------- Repo repair (borg check --repair) --------------------
# For a damaged repo, e.g. an index that points to segments which are gone
# after two clients wrote at once. Runs in the foreground: it needs a
# confirmation, and on a large repo it takes hours (the server reads every
# segment). An interrupted repair can simply be started again.
run_borg_check() {
    local label="$1"; shift
    local rc=0 inhibit=()
    if [[ "${INHIBIT_SLEEP:-yes}" == "yes" ]] && command -v systemd-inhibit >/dev/null 2>&1 \
        && systemd-inhibit --what=sleep:idle --mode="${INHIBIT_MODE}" --why=probe true >/dev/null 2>&1; then
        inhibit=(systemd-inhibit --what=sleep:idle --mode="${INHIBIT_MODE}" --why="${APP_NAME}: borg check")
    fi
    {
        echo ""
        echo "=== ${label}: $(date) ==="
        echo "borg check $*"
    } >> "$LOG_FILE" 2>/dev/null || true
    # Our own confirmation replaces borg's interactive "Type YES" prompt.
    # pipefail + set -e: read borg's rc inside the group, before "|| true".
    { BORG_CHECK_I_KNOW_WHAT_I_AM_DOING=YES "${inhibit[@]}" "${BORG_NICE[@]}" \
        borg check --lock-wait "$BORG_LOCK_WAIT" --progress --verbose "$@" "$REPO" 2>&1 \
        | tee -a "$LOG_FILE"; rc="${PIPESTATUS[0]:-1}"; } || true
    echo "=== ${label} rc=${rc}: $(date) ===" >> "$LOG_FILE" 2>/dev/null || true
    return "$rc"
}

repair_repo() {
    if is_running; then
        echo -e "${Y}$(say '⚠ Ein Job läuft – erst stoppen (s), dann reparieren.' '⚠ A job is running – stop it first (s), then repair.')${NC}"
        return 1
    fi
    if [[ ! -t 0 ]]; then
        echo "$(say 'Reparatur nur interaktiv (Bestätigung nötig).' 'Repair is interactive only (confirmation required).')" >&2
        return 2
    fi

    local authority
    authority="$(_repo_authority "$REPO")"; authority="${authority%%:*}"
    local others=""
    if [[ -n "$authority" ]]; then
        others="$(borg_processes | awk -v a="$authority" 'index($0, a) { print "  PID " $1 ": " $3 }')" || true
    fi
    if [[ -n "$others" ]]; then
        echo -e "${R}$(say '✗ Andere Borg-Prozesse arbeiten gerade mit diesem Repo:' '✗ Other borg processes are using this repo right now:')${NC}"
        echo "$others"
        echo "$(say '  Erst beenden lassen (bei Vorta: Backup abbrechen), dann erneut versuchen.' '  Let them finish first (Vorta: cancel the backup), then try again.')"
        return 1
    fi

    echo ""
    echo -e "${Y}$(say 'REPO REPARIEREN (borg check --repair)' 'REPAIR REPO (borg check --repair)')${NC}"
    echo "$(say '  Repo: ' '  Repo: ')${REPO}"
    echo "$(say '  • Baut den Repo-Index aus den vorhandenen Daten neu auf. Verweise auf' '  • Rebuilds the repo index from the data that exists. References to')"
    echo "$(say '    fehlende Daten werden entfernt – das ist endgültig.' '    missing data are removed – this cannot be undone.')"
    echo "$(say '  • Dauert bei großen Repos Stunden. Terminal offen lassen; ein Abbruch' '  • Takes hours on a large repo. Keep the terminal open; an interrupted')"
    echo "$(say '    schadet nicht, die Reparatur kann neu gestartet werden.' '    repair does no harm, it can be started again.')"
    if pgrep -x vorta >/dev/null 2>&1 || pgrep -f '/vorta' >/dev/null 2>&1; then
        echo -e "${Y}$(say '  • Vorta läuft: geplante Backups vorher pausieren, sonst schreibt Vorta' '  • Vorta is running: pause scheduled backups first, or Vorta may write')${NC}"
        echo -e "${Y}$(say '    mitten in die Reparatur.' '    in the middle of the repair.')${NC}"
    fi
    echo -e "${R}$(say '  Niemals borg break-lock während der Reparatur!' '  Never run borg break-lock during the repair!')${NC}"
    echo ""
    echo "$(say 'Tippe REPAIR zur Bestätigung:' 'Type REPAIR to confirm:')"
    local confirm
    read -r confirm
    if [[ "$confirm" != "REPAIR" ]]; then
        echo "$(say 'Abgebrochen.' 'Cancelled.')"
        return 1
    fi

    ensure_logfile_writable
    setup_borg_env || return 1

    echo ""
    echo -e "${C}$(say 'Schritt 1/2: Repository reparieren (Index, Segmente)...' 'Step 1/2: repairing repository (index, segments)...')${NC}"
    set_conn_status "$(status_text repair_repo)"
    if ! run_borg_check "REPAIR repository" --repository-only --repair; then
        set_conn_status "$(status_text repair_repo_failed)"
        echo -e "${R}$(say '✗ Repository-Reparatur fehlgeschlagen – Details oben bzw. im Log (5).' '✗ Repository repair failed – see above or the log (5).')${NC}"
        return 1
    fi
    echo -e "${G}$(say '✓ Repository repariert.' '✓ Repository repaired.')${NC}"

    echo ""
    echo "$(say 'Schritt 2/2 prüft alle Archive und markiert Dateien mit fehlenden Daten' 'Step 2/2 checks all archives and marks files with missing data')"
    echo "$(say '(braucht die Passphrase, dauert ebenfalls lange). Empfohlen.' '(needs the passphrase, also takes long). Recommended.')"
    local yn
    read -r -p "$(say 'Archive jetzt prüfen und reparieren? (j/n): ' 'Check and repair archives now? (y/n): ')" yn
    if [[ "$yn" =~ ^[jJyY] ]]; then
        set_conn_status "$(status_text repair_archives)"
        if ! run_borg_check "REPAIR archives" --archives-only --repair; then
            set_conn_status "$(status_text repair_archives_failed)"
            echo -e "${R}$(say '✗ Archiv-Reparatur fehlgeschlagen – Details oben bzw. im Log (5).' '✗ Archive repair failed – see above or the log (5).')${NC}"
            return 1
        fi
        echo -e "${G}$(say '✓ Archive geprüft. Meldungen zu „missing“/„replaced“ zeigen betroffene Dateien.' '✓ Archives checked. "missing"/"replaced" messages name affected files.')${NC}"
    fi

    echo ""
    echo "$(say 'Teste Verbindung...' 'Testing connection...')"
    test_connection
}

# -------------------- Live progress --------------------
# Bound reads by bytes first: old logs may contain hours of CR-only progress
# on one physical line. tail -n alone would print that entire line.
recent_log_lines() {
    tail -c 32768 "$LOG_FILE" 2>/dev/null | tr '\r' '\n' | tail -n "${1:-20}"
}

worker_ssh_pids() {
    local host
    host="$(_host_from_repo "$REPO")"
    [[ "$1" =~ ^[0-9]+$ && -n "$host" ]] || return 1
    ps -eo pid=,ppid=,comm=,args= | awk -v worker="$1" -v h="$host" '
        { parent[$1] = $2; if ($3 == "ssh" && index($0, h)) ssh[$1] = 1 }
        END {
            for (pid in ssh)
                for (p = pid; p in parent && p > 1; p = parent[p])
                    if (parent[p] == worker) { print pid; break }
        }'
}

# Only sockets belonging to this worker's SSH processes; another backup or an
# unrelated SSH session must not count as evidence that this job progresses.
worker_tcp_counters() {
    local pids="$1"
    ss -tinp 2>/dev/null | awk -v pids="$pids" '
        BEGIN { n = split(pids, ids, /[[:space:]]+/) }
        /^[^[:space:]]/ {
            active = 0
            for (i = 1; i <= n; i++)
                if (ids[i] != "" && index($0, "pid=" ids[i] ",")) active = 1
            next
        }
        active {
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^bytes_acked:/) { split($i, a, ":"); acked += a[2]; count++ }
                if ($i ~ /^bytes_retrans:/) { split($i, a, ":"); retrans += a[2] }
            }
            active = 0
        }
        END { if (count) printf "%.0f %.0f %d\n", acked, retrans, count; else exit 1 }'
}

diagnose_job() {
    echo "$(say 'Job-Diagnose (nur lesend)' 'Job diagnostics (read only)')"
    echo "$(get_job_status_formatted)"
    echo "Log: $LOG_FILE"
    if [[ -r "$LOG_FILE" ]]; then
        local modified
        modified="$(stat -c %Y "$LOG_FILE" 2>/dev/null || date +%s)"
        echo "$(say 'Letztes Log-Update vor' 'Last log update'): $(( $(date +%s) - modified ))s"
        recent_log_lines 8
    fi
    if ! is_running; then
        echo "$(say 'Aktuell läuft kein Job.' 'No job is currently running.')"
        return 0
    fi
    local pid pids before after ack1 ret1 count1 ack2 ret2 count2 started elapsed
    pid="$(read_pid)"
    echo "PID: $pid"
    if ! command -v ss >/dev/null 2>&1; then
        echo "$(say 'TCP-Diagnose benötigt ss (iproute2).' 'TCP diagnostics require ss (iproute2).')"
        return 0
    fi
    pids="$(worker_ssh_pids "$pid")" || pids=""
    if [[ -z "$pids" ]] || ! before="$(worker_tcp_counters "$pids")"; then
        echo "$(say 'Keine sichtbare SSH-Verbindung für diesen Job. Bei einem sudo-Job auch die Diagnose mit sudo starten.' \
                    'No visible SSH connection for this job. For a sudo job, run diagnostics with sudo too.')"
        return 0
    fi
    read -r ack1 ret1 count1 <<< "$before"
    echo "$(say 'Messe bestätigte SSH-Daten für 3 Sekunden...' 'Measuring acknowledged SSH data for 3 seconds...')"
    started=$SECONDS
    sleep 3
    elapsed=$(( SECONDS - started ))
    (( elapsed > 0 )) || elapsed=1
    if ! after="$(worker_tcp_counters "$pids")"; then
        echo "$(say 'SSH-Verbindung inzwischen beendet; Status/Log erneut prüfen.' 'SSH connection ended; check status/log again.')"
        return 0
    fi
    read -r ack2 ret2 count2 <<< "$after"
    if (( ack2 < ack1 || ret2 < ret1 || count1 != count2 )); then
        echo "$(say 'SSH-Verbindung hat gewechselt; Diagnose erneut starten.' 'SSH connection changed; run diagnostics again.')"
        return 0
    fi
    echo "$(say 'In diesen SSH-Verbindungen bestätigt' 'Acknowledged in these SSH connections'): $(human_bytes "$ack2")"
    local rate
    rate=$(( (ack2 - ack1) / elapsed ))
    echo "$(say 'Aktuelle Übertragungsrate' 'Current transfer rate'): $(human_bytes "$rate")/s"
    echo "$(say 'Erneut gesendete TCP-Daten im Messfenster' 'TCP data retransmitted during sample'): $(human_bytes "$(( ret2 - ret1 ))")"
    if (( ack2 > ack1 )); then
        echo "$(say 'Daten werden übertragen. Eine lange Laufzeit allein bedeutet keinen Stillstand.' \
                    'Data is being transferred. A long runtime alone does not mean the job is stuck.')"
        if (( rate < 1048576 )); then
            echo "$(say 'Verbindung langsam: WLAN/LAN und Internet-Uplink prüfen; große Images können so Tage benötigen.' \
                        'Connection is slow: check Wi-Fi/Ethernet and the internet uplink; large images can take days at this rate.')"
        fi
    else
        echo "$(say 'Im Messfenster keine Daten bestätigt. Borg kann lokal lesen oder Caches verarbeiten; später erneut messen.' \
                    'No data acknowledged during the sample. Borg may be reading locally or processing caches; measure again later.')"
    fi
}

live_progress_view() {
    local key=""
    local was_running=0
    is_running && was_running=1
    trap 'key="q"' INT

    while true; do
        clear 2>/dev/null || true
        echo "============================================================"
        echo "  $(say 'Live Progress – Log folgen' 'Live progress – follow log')"
        echo "  PID: $(read_pid)"
        printf '  Job: %s\n' "$(get_job_status_formatted)"
        printf '  Repo: %s\n' "$(get_conn_status_formatted)"
        if [[ -f "$LOG_FILE" ]]; then
            local last_ts now_ts age
            last_ts="$(stat -c %Y "$LOG_FILE" 2>/dev/null || echo 0)"
            now_ts="$(date +%s)"
            age=$((now_ts - last_ts))
            echo "  $(say "Log-Update vor: ${age}s" "Log updated: ${age}s ago")"
        fi
        echo "============================================================"
        echo "$(say 'q = zurück ins Menü · s = Job stoppen' 'q = back to menu · s = stop job')"
        echo ""

        if [[ -f "$LOG_FILE" ]]; then
            recent_log_lines 60
        else
            echo "$(say 'Noch kein Log vorhanden.' 'No log yet.')"
        fi

        if [[ "$key" == "q" ]]; then break; fi
        read -r -n 1 -t 2 key || true
        if [[ "$key" == "q" ]]; then break; fi
        if [[ "$key" == "s" || "$key" == "S" ]] && is_running; then
            echo ""
            read -r -p "$(say 'Laufenden Job wirklich stoppen? (j/n): ' 'Really stop the running job? (y/n): ')" key
            if [[ "$key" =~ ^[jJyY] ]]; then
                stop_running_job || true
            fi
            key=""
        fi

        if ! is_running; then
            echo ""
            if (( was_running )); then
                echo -e "${Y}$(say 'Job ist beendet.' 'Job has finished.')${NC}"
            else
                echo -e "${Y}$(say 'Aktuell läuft kein Job.' 'No job is currently running.')${NC}"
            fi
            echo -e "$(say 'Letzter Status:' 'Last status:') $(get_job_status_formatted)"
            echo "$(say 'Drücke eine Taste...' 'Press any key...')"
            read -r -n 1 -s || true
            break
        fi
    done

    trap - INT
}

# -------------------- Menu --------------------
# GitHub release notice and signed updates (interactive menu only).
RELEASES_URL="https://github.com/ptech2009/borgbase-backup-manager/releases"
RELEASE_ASSET="borgbase_manager.sh"
RELEASE_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILQyM7YCGoBidE3VYDhXJf0hgLd3enyvhlT6BufeORyJ"
UPDATE_TAG=""
UPDATE_PENDING=no
UPDATE_PATH=""
UPDATE_FILE_ID=""

github_latest_tag() {
    local target tag
    target="$(curl -q --silent --fail --head --proto '=https' --connect-timeout 2 --max-time 3 \
        --output /dev/null --write-out '%{redirect_url}' "$RELEASES_URL/latest")" || return 1
    [[ "$target" == "$RELEASES_URL/tag/"* ]] || return 1
    tag="${target#"$RELEASES_URL/tag/"}"
    [[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || return 1
    printf '%s\n' "$tag"
}

newer_release() {
    local newest
    newest="$(printf '%s\n' "$1" "$2" | LC_ALL=C sort -V | tail -n 1)" || return 1
    [[ "$1" == "$newest" && "$1" != "$2" ]]
}

update_file_id() { stat -c '%d:%i:%s:%y:%z' -- "$UPDATE_PATH"; }

start_update_check() {
    [[ -t 0 && -t 1 ]] || return 0
    UPDATE_PATH="$(readlink -f -- "$0")" || return 0
    UPDATE_FILE_ID="$(update_file_id 2>/dev/null)" || return 0
    [[ "${CHECK_UPDATES:-yes}" == yes ]] || return 0
    command -v curl >/dev/null 2>&1 || return 0
    exec 9< <(github_latest_tag </dev/null 2>/dev/null || true)
    UPDATE_PENDING=yes
}

# Poll the result pipe without consuming a partial menu choice. If input is
# ready first, handle it and collect the result on the next visit.
read_menu_choice() {
    local prompt="$1" tag="" prompted=no
    while [[ "$UPDATE_PENDING" == yes ]]; do
        if IFS= read -r -u 9 -t 0.05 tag; then
            if newer_release "$tag" "$APP_VERSION"; then UPDATE_TAG="$tag"; fi
        elif (( $? > 128 )); then
            if [[ "$prompted" == no ]]; then printf '%s' "$prompt" >&2; prompted=yes; fi
            if read -r -t 0; then break; fi
            continue
        fi
        exec 9<&-
        UPDATE_PENDING=no
    done
    if [[ -n "$UPDATE_TAG" ]]; then
        if [[ "$prompted" == yes ]]; then printf '\n'; prompted=no; fi
        printf '%s%s %s  (U)%s\n  %s/tag/%s\n' "$Y" "$(say 'GitHub-Update verfügbar' 'GitHub update available')" \
            "$UPDATE_TAG" "$NC" "$RELEASES_URL" "$UPDATE_TAG"
    fi
    if [[ "$prompted" == yes ]]; then prompt=""; fi
    read -r -p "$prompt" choice
}

update_busy() { is_running; }

# Only replace the same regular file that was selected when the menu opened.
update_target_unchanged() {
    [[ -n "$UPDATE_FILE_ID" && -f "$UPDATE_PATH" && ! -L "$UPDATE_PATH" &&
       "$(update_file_id)" == "$UPDATE_FILE_ID" ]]
}

install_signed_update() (
    local tag="$1" dir stage backup asset url
    umask 077
    dir="${UPDATE_PATH%/*}"
    stage="$(mktemp -d -- "$dir/.script-update.XXXXXXXX")" || return 1
    cd -P -- "$stage" || return 1
    trap 'rm -f -- candidate signature signers previous; rmdir -- "$stage" 2>/dev/null || true' EXIT
    url="$RELEASES_URL/download/$tag/$RELEASE_ASSET"
    for asset in candidate signature; do
        if [[ "$asset" == signature ]]; then url+=".sig"; fi
        curl -q --fail --silent --show-error --location --max-redirs 4 --proto '=https' \
            --connect-timeout 5 --max-time 45 --max-filesize 2097152 --output "$asset" "$url" || return 1
    done
    # The embedded public key signs the exact bytes in a project- and
    # version-specific namespace. Never run or source downloaded shell code.
    printf 'release %s\n' "$RELEASE_KEY" > signers || return 1
    if ! ssh-keygen -Y verify -f signers -I release -n "$RELEASES_URL/tag/$tag" \
            -s signature < candidate >/dev/null 2>&1; then
        say 'Signaturprüfung fehlgeschlagen.' 'Signature verification failed.'
        return 1
    fi
    [[ "$(grep -m1 '^APP_VERSION=' candidate)" == "APP_VERSION=\"$tag\"" ]] || return 1
    env -i PATH=/usr/bin:/bin bash -n -- candidate || return 1

    # Serialize installers and recheck the job and file after the downloads.
    exec 8<"$UPDATE_PATH" || return 1
    flock -xn 8 || return 1
    if update_busy || ! update_target_unchanged; then return 1; fi
    cp -p -- "$UPDATE_PATH" previous || return 1
    cmp -s -- previous "$UPDATE_PATH" || return 1
    cp --attributes-only --preserve=mode,ownership -- "$UPDATE_PATH" candidate || return 1
    backup="$UPDATE_PATH.bak-$APP_VERSION-$(date +%Y%m%d-%H%M%S)"
    ln -T -- previous "$backup" || return 1
    printf '%s  %s\n' "$(say 'Sicherungskopie' 'Backup copy')" "$backup"
    if update_busy || ! update_target_unchanged; then return 1; fi
    mv -T -- candidate "$UPDATE_PATH" || return 1
)

# A successful installation closes the old menu. All other outcomes keep it open.
menu_update() {
    local tag answer cmd
    if [[ ! -t 0 || ! -t 1 ]] || ! update_target_unchanged; then
        say 'Bitte das Skript im Terminal neu starten.' 'Restart the script in a terminal.'
        return 1
    fi
    if update_busy; then
        say 'Ein Vorgang läuft. Bitte erst danach aktualisieren.' 'A job is running. Please update when it finishes.'
        return 1
    fi
    if [[ "$UPDATE_PENDING" == yes ]]; then exec 9<&-; UPDATE_PENDING=no; fi
    if ! tag="$(github_latest_tag 2>/dev/null)"; then
        say 'Update-Prüfung fehlgeschlagen. Bitte curl und GitHub-Verbindung prüfen.' \
            'Update check failed. Check curl and connectivity to GitHub.'
        return 1
    fi
    printf '%s  %s   GitHub  %s\n' "$(say 'Installiert' 'Installed')" "$APP_VERSION" "$tag"
    UPDATE_TAG=""
    if ! newer_release "$tag" "$APP_VERSION"; then
        say 'Kein neueres Release verfügbar.' 'No newer release available.'
        return 1
    fi
    UPDATE_TAG="$tag"
    for cmd in ssh-keygen flock; do
        command -v "$cmd" >/dev/null 2>&1 || { say "Benötigt wird $cmd." "$cmd is required."; return 1; }
    done
    printf '%s/tag/%s\n%s\n' "$RELEASES_URL" "$tag" "$UPDATE_PATH"
    say 'Nach der Signaturprüfung wird die bisherige Datei als .bak-Kopie gesichert.' \
        'After signature verification the current file will be saved as a .bak copy.'
    read -r -p "$(say 'Update installieren? [j/N] ' 'Install update? [y/N] ')" answer || return 1
    if [[ ! "$answer" =~ ^[jJyY]$ ]]; then return 1; fi
    if ! install_signed_update "$tag"; then
        say 'Update abgebrochen. Die Skriptdatei wurde nicht ersetzt.' 'Update stopped. The script file was not replaced.'
        return 1
    fi
    say "$tag installiert. Bitte das Skript neu starten." "$tag installed. Please restart the script."
    return 0
}
# End of signed updates

# Plain-language "what now?" box under the status lines, so nobody has to
# interpret a status after a reboot, crash or failed upload.
show_next_step_hint() {
    local job; job="$(get_job_status)"
    local lines=()
    if is_running; then
        if [[ "$job" == UPLOAD* ]]; then
            lines+=("$(say '⏳ Upload läuft im Hintergrund.' '⏳ Upload is running in the background.')")
            lines+=("$(say '   Den PC möglichst nicht neu starten oder ausschalten.' '   Avoid rebooting or shutting down the PC.')")
            lines+=("$(say '   Falls doch: kein Problem – danach mit 1 fortsetzen.' '   If you must: no problem – resume with 1 afterwards.')")
            lines+=("$(say '   Fortschritt ansehen: 9 · Upload stoppen: s' '   Watch progress: 9 · Stop upload: s')")
        elif [[ "$job" == DOWNLOAD* ]]; then
            lines+=("$(say '⏳ Download läuft im Hintergrund. Stoppen: s' '⏳ Download is running in the background. Stop: s')")
        fi
    elif upload_unfinished; then
        local started img started_txt
        started="$(upload_marker_get started)"
        img="$(upload_marker_get image)"
        started_txt="$(date -d "@${started:-0}" '+%d.%m.%Y %H:%M' 2>/dev/null || echo '?')"
        lines+=("$(say "⚠ Der letzte Upload ist nicht als abgeschlossen bestätigt (Start ${started_txt})." "⚠ The last upload is unconfirmed (started ${started_txt}).")")
        if [[ "$job" == *"Repo-Lock"* || "$job" == *"repo lock"* ]]; then
            lines+=("$(say '   Ein anderes Programm (z. B. Vorta) hat den Repo-Lock gebrochen und' '   Another program (e.g. Vorta) broke the repo lock and may have')")
            lines+=("$(say '   evtl. gleichzeitig ins Repo geschrieben. Vor dem Fortsetzen prüfen:' '   written into the repo at the same time. Before resuming, check:')")
            lines+=("$(say '   borg check --repository-only (Details im Log: 5)' '   borg check --repository-only (details in the log: 5)')")
        fi
        [[ -n "$img" ]] && lines+=("$(say "   Datei: $(basename -- "$img")" "   File: $(basename -- "$img")")")
        if [[ -n "$img" && ! -f "$img" ]]; then
            lines+=("$(say '→ Die Datei ist gerade nicht erreichbar: Backup-Platte' '→ The file is not reachable right now: connect and')")
            lines+=("$(say '  anschließen bzw. einhängen, dann 1 wählen.' '  mount the backup disk, then choose 1.')")
        else
            lines+=("$(say '→ Mit 1 fortsetzen. Borg verwendet gespeicherte Blöcke wieder.' '→ Resume with 1. Borg reuses stored chunks.')")
        fi
        if [[ "$job" == *"FEHLER"* || "$job" == *"ERROR"* ]]; then
            lines+=("$(say '  Ursache des Abbruchs steht im Log: 5' '  The cause is in the log: 5')")
        fi
        lines+=("$(say '  Nicht fortsetzen, nur Hinweis entfernen: 7' '  Do not resume, just remove this hint: 7')")
    elif [[ "$job" == *"Aufräumen unterbrochen"* || "$job" == *"cleanup interrupted"* ]]; then
        lines+=("$(say '✓ Dein Backup ist vollständig gesichert.' '✓ Your backup is completely stored.')")
        lines+=("$(say '  Nur das Aufräumen danach (alte Archive löschen,' '  Only the cleanup afterwards (deleting old archives,')")
        lines+=("$(say '  Platz freigeben) wurde unterbrochen. Das holt der' '  freeing space) was interrupted. The next upload')")
        lines+=("$(say '  nächste Upload automatisch nach – nichts zu tun.' '  redoes it automatically – nothing to do.')")
    elif [[ "$job" == *"UPLOAD"* && ( "$job" == *"UNTERBROCHEN"* || "$job" == *"INTERRUPTED"* ) ]]; then
        lines+=("$(say '⚠ Der letzte Upload wurde nicht fertig.' '⚠ The last upload did not finish.')")
        lines+=("$(say '→ Wähle 1, um ihn erneut zu starten. Bereits hochgeladene' '→ Choose 1 to start it again. Parts already uploaded')")
        lines+=("$(say '  Teile werden nicht noch einmal übertragen.' '  are not transferred again.')")
        lines+=("$(say '  Nicht erneut starten, nur Hinweis entfernen: 7' '  Do not start again, just remove this hint: 7')")
    elif [[ "$job" == "${STATUS_DE[cleanup_failed]}" || "$job" == "${STATUS_EN[cleanup_failed]}" ]]; then
        lines+=("$(say '✓ Dein Backup ist gespeichert, nur das Aufräumen schlug fehl.' '✓ Your backup is stored, only the cleanup failed.')")
        lines+=("$(say '→ Alte Archive schon gelöscht? Mit 4 neu einlesen. Details: 5 (Log).' '→ Old archives already deleted? Re-read with 4. Details: 5 (log).')")
    elif [[ "$job" == *"FEHLER"* || "$job" == *"ERROR"* ]]; then
        lines+=("$(say '✗ Der letzte Job ist mit einem Fehler beendet worden.' '✗ The last job ended with an error.')")
        lines+=("$(say '→ Details: 5 (Log). Verbindung prüfen: 4.' '→ Details: 5 (log). Check connection: 4.')")
    elif [[ "$job" == *"DOWNLOAD"*"UNTERBROCHEN"* || "$job" == *"DOWNLOAD"*"INTERRUPTED"* ]]; then
        lines+=("$(say '⚠ Der Download wurde unterbrochen.' '⚠ The download was interrupted.')")
        lines+=("$(say '→ Mit 2 einfach neu starten.' '→ Simply start it again with 2.')")
    fi
    (( ${#lines[@]} )) || return 0
    echo -e "  ${BOLD}$(say 'Was ist zu tun?' 'What now?')${NC}"
    local l
    for l in "${lines[@]}"; do
        echo -e "  ${l}"
    done
    echo ""
}

show_menu() {
    clear 2>/dev/null || true
    echo -e "${B}${BOLD}============================================================${NC}"
    echo -e "${B}${BOLD}  ${APP_NAME}${NC}"
    echo -e "${B}${BOLD}============================================================${NC}"
    echo ""
    local job_line; job_line="$(get_job_status_formatted)"
    local conn_line; conn_line="$(get_conn_status_formatted)"
    printf '  Job:   %s\n  Repo:  %s\n' "$job_line" "$conn_line"
    echo ""
    show_next_step_hint
    if upload_unfinished; then
        echo -e "${C}1)  $(say 'Unterbrochenen Upload fortsetzen' 'Resume interrupted upload')${NC}"
    else
        echo -e "${C}1)  $(say 'Backup zu BorgBase hochladen' 'Upload backup to BorgBase')${NC}"
    fi
    echo -e "${C}2)  $(say 'Backup von BorgBase herunterladen' 'Download backup from BorgBase')${NC}"
    echo -e "${C}3)  $(say 'Alle Archive auflisten' 'List all archives')${NC}"
    echo -e "${C}4)  $(say 'Repo neu einlesen (Verbindung & Status prüfen)' 'Re-read repo (check connection & status)')${NC}"
    echo -e "${C}5)  $(say 'Log-Datei anzeigen' 'Show log file')${NC}"
    echo -e "${C}6)  $(say 'Einstellungen anzeigen' 'Show settings')${NC}"
    echo -e "${C}7)  $(say 'Status löschen' 'Clear status')${NC}"
    echo -e "${C}8)  $(say 'Konfiguration neu (Wizard)' 'Reconfigure (wizard)')${NC}"
    echo -e "${C}9)  $(say 'Live Progress (Log folgen)' 'Live progress (follow log)')${NC}"
    echo -e "${C}10) $(say 'systemd User-Service/Timer installieren' 'Install systemd user service/timer')${NC}"
    echo -e "${C}11) $(say 'Repo-Lock brechen (borg break-lock)' 'Break repo lock (borg break-lock)')${NC}"
    echo -e "${C}12) $(say 'Repo prüfen & reparieren (borg check --repair)' 'Check & repair repo (borg check --repair)')${NC}"
    echo -e "${C}d)  $(say 'Laufzeit/Übertragung diagnostizieren' 'Diagnose runtime/transfer')${NC}"
    echo -e "${C}U)  $(say 'Update prüfen und installieren' 'Check for and install updates')${NC}"
    if is_running; then
        echo -e "${Y}s)  $(say 'Laufenden Job stoppen' 'Stop running job')${NC}"
    fi
    echo -e "${C}q)  $(say 'Beenden' 'Quit')${NC}"
    echo ""
    printf '%s%s %s%s\n' "$BOLD" "$(say 'Skriptversion' 'Script version')" "$APP_VERSION" "$NC"
}

# -------------------- Main --------------------
load_env
build_resource_prefix

# -------------------- CLI / Worker entrypoints --------------------
if [[ "${1:-}" == "--worker" ]]; then
    shift || true
    worker_mode="${1:-}"
    shift || true

    # The menu selection takes precedence over the worker's freshly loaded config.
    UI_LANG="${BORGBASE_WORKER_LANG:-${UI_LANG:-de}}"
    maybe_inhibit_reexec_worker "$worker_mode" "$@"

    worker_src_dir=""
    worker_archive=""
    worker_dest_dir=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --src-dir)   worker_src_dir="${2:-}"; shift 2 || true ;;
            --archive)   worker_archive="${2:-}"; shift 2 || true ;;
            --dest-dir)  worker_dest_dir="${2:-}"; shift 2 || true ;;
            --image)     UPLOAD_IMAGE="${2:-}"; shift 2 || true ;;
            --panzer-plan) PANZER_PLAN_HASH="${2:-}"; shift 2 || true ;;
            *) shift || true ;;
        esac
    done

    [[ -n "${worker_src_dir}" ]] && SRC_DIR="${worker_src_dir}"

    case "$worker_mode" in
        upload)
            worker_upload "$SRC_DIR"
            exit $?
            ;;
        download)
            if [[ -z "${worker_archive}" ]]; then
                echo "worker: missing --archive" | tee -a "$LOG_FILE"
                exit 2
            fi
            worker_download "${worker_archive}" "${worker_dest_dir}"
            exit $?
            ;;
        *)
            echo "worker: unknown mode '${worker_mode}'" | tee -a "$LOG_FILE"
            exit 2
            ;;
    esac
fi

# Non-interactive CLI mode
if [[ $# -gt 0 ]]; then
    if [[ "$1" != "diagnose" && "$1" != "refresh" ]]; then maybe_inhibit_exec "$@"; fi

    [[ -z "${UI_LANG:-}" ]] && UI_LANG="de"

    cmd="$1"
    shift || true

    case "$cmd" in
        upload)
            PANZER_PLAN_HASH=auto
            UPLOAD_IMAGE="$(upload_marker_image)"
            [[ -n "$UPLOAD_IMAGE" ]] || detect_src_dir >/dev/null 2>&1 || true
            worker_upload "$SRC_DIR"
            exit $?
            ;;
        download)
            if [[ -z "${1:-}" ]]; then
                echo "Usage: $0 download <archive>" >&2
                exit 2
            fi
            worker_download "$1" "${DOWNLOAD_DEST_DIR:-$PWD}"
            exit $?
            ;;
        break-lock)
            break_lock_repo
            exit $?
            ;;
        repair)
            rc=0; repair_repo || rc=$?
            exit "$rc"
            ;;
        install-service)
            install_systemd_user_units
            exit $?
            ;;
        status)
            echo "$(get_job_status_formatted)"
            exit 0
            ;;
        refresh)
            rc=0; refresh_repo_status || rc=$?
            exit "$rc"
            ;;
        diagnose)
            diagnose_job
            exit 0
            ;;
        stop)
            stop_running_job || exit 1
            exit 0
            ;;
        *)
            echo "Usage:"
            echo "  $0 upload"
            echo "  $0 download <archive>"
            echo "  $0 break-lock"
            echo "  $0 repair"
            echo "  $0 install-service"
            echo "  $0 status"
            echo "  $0 refresh"
            echo "  $0 diagnose"
            echo "  $0 stop"
            exit 2
            ;;
    esac
fi

# Initial language prompt if interactive
start_update_check
if [[ -t 0 ]]; then
    echo "Select Language / Sprache wählen:"
    echo "1) Deutsch (Standard)"
    echo "2) English"
    read -r -p "1-2: " l
    if [[ "$l" == "2" ]]; then UI_LANG="en"; else UI_LANG="de"; fi
fi

if [[ -z "$SRC_DIR" ]]; then
    detect_src_dir >/dev/null || true
fi

while true; do
    show_menu
    read_menu_choice "$(say 'Ihre Wahl: ' 'Your choice: ')" || exit 0
    
    case "$choice" in
        1)
            if is_running; then
                echo -e "${R}$(say 'Ein Job läuft bereits!' 'A job is already running!')${NC}"
                pause
            else
                if ! show_upload_selection; then
                    pause
                    continue
                fi
                
                UPLOAD_IMAGE=""
                PANZER_PLAN_HASH=""
                resume_img="$(upload_marker_image)"
                if [[ -n "$resume_img" ]] || is_panzerbackup_source "$SRC_DIR"; then
                    latest_img_preview="$(panzer_newest_image "$SRC_DIR" || true)"
                    if [[ -n "$resume_img" ]]; then
                        if [[ -n "$latest_img_preview" && "$latest_img_preview" != "$resume_img" ]]; then
                            echo -e "${Y}$(say 'Der unterbrochene Upload betraf eine ältere Datei. Inzwischen gibt es eine neuere:' 'The interrupted upload was for an older file. A newer one exists now:')${NC}"
                            echo "  1) $(say 'Unterbrochenen Upload fortsetzen (schneller):' 'Resume interrupted upload (faster):') $(basename -- "$resume_img")"
                            echo "  2) $(say 'Neuere Datei hochladen (beginnt von vorn):' 'Upload newer file (starts over):') $(basename -- "$latest_img_preview")"
                            read -r -p "$(say 'Auswahl (1/2) [1]: ' 'Choice (1/2) [1]: ')" resume_choice
                            if [[ "$resume_choice" == "2" ]]; then
                                resume_img=""
                            fi
                        fi
                    fi
                    if [[ -n "$resume_img" ]]; then
                        UPLOAD_IMAGE="$resume_img"
                        latest_img_preview="$resume_img"
                        echo -e "${G}$(say '↻ Zum Fortsetzen ausgewählt.' '↻ Selected for resume.')${NC}"
                        echo "$(say '  Borg liest das Image erneut von Anfang an und verwendet gespeicherte Blöcke wieder.' '  Borg rereads the image from the start and reuses stored chunks.')"
                        echo ""
                    fi
                    UPLOAD_IMAGE="$latest_img_preview"
                    if [[ -n "$latest_img_preview" && -f "$latest_img_preview" ]]; then
                        SRC_DIR="$(dirname -- "$latest_img_preview")"
                        echo -e "${C}$(say 'Lokale Datei für Upload:' 'Local file for upload:')${NC} $(basename -- "$latest_img_preview")"
                    else
                        echo -e "${Y}$(say '⚠ Kein Panzerbackup-Image (*.img.zst[.gpg] / *.pzb) im Quellverzeichnis gefunden' '⚠ No Panzerbackup image (*.img.zst[.gpg] / *.pzb) found in source directory')${NC}"
                        pause
                        continue
                    fi
                    echo ""
                fi

                rm -f "$PRUNE_NEEDED_FLAG" 2>/dev/null || true

                if [[ "${PRUNE:-yes}" == "yes" ]]; then
                    if ! test_connection; then
                        pause
                        continue
                    fi

                    # show_prune_preview returns 2 on purpose ("archives to delete").
                    # Under set -e + ERR trap a bare call would end the script.
                    prune_rc=0
                    show_prune_preview "$SRC_DIR" "$UPLOAD_IMAGE" || prune_rc=$?

                    if (( prune_rc == 1 )); then
                        echo "$(say 'Upload abgebrochen.' 'Upload cancelled.')"
                        pause
                        continue
                    elif (( prune_rc == 2 )) && [[ -n "$UPLOAD_IMAGE" ]]; then
                        read -r -p "$(say 'Erst nach Prüfung löschen? JA zum Bestätigen, Enter zum Behalten: ' 'Delete only after verification? YES to confirm, Enter to keep all: ')" prune_confirm
                        if [[ "$prune_confirm" != "JA" && "$prune_confirm" != "YES" ]]; then
                            PANZER_PLAN_HASH=""
                            echo "$(say 'Alle bisherigen Archive bleiben erhalten.' 'Keeping all existing archives.')"
                        fi
                    elif (( prune_rc == 2 )); then
                        read -r -p "$(say 'Alte Backups wie gezeigt löschen? (JA zum Bestätigen): ' 'Delete old backups as shown? (type YES to confirm): ')" prune_confirm
                        if [[ "$prune_confirm" != "JA" && "$prune_confirm" != "YES" ]]; then
                            echo "$(say 'Löschvorgang abgebrochen. Upload wird nicht gestartet.' 'Deletion cancelled. Upload will not start.')"
                            pause
                            continue
                        fi
                    fi
                fi

                echo ""

                read -r -p "$(say 'Jetzt Upload starten? (j/n): ' 'Start upload now? (y/n): ')" yn
                if [[ "$yn" =~ ^[jJyY] ]]; then
                    do_upload_background
                    echo "$(say 'Job im Hintergrund gestartet.' 'Job started in background.')"
                    sleep 1
                else
                    rm -f "$PRUNE_NEEDED_FLAG" 2>/dev/null || true
                fi
            fi
            ;;
        2)
            if is_running; then
                echo -e "${R}$(say 'Ein Job läuft bereits!' 'A job is already running!')${NC}"
                pause
            else
                test_connection || { pause; continue; }
                arch="$(select_archive)"
                if [[ -n "$arch" ]]; then
                    do_download_background "$arch"
                    echo "$(say 'Job im Hintergrund gestartet.' 'Job started in background.')"
                    sleep 1
                fi
            fi
            ;;
        3)
            test_connection || { pause; continue; }
            borg_with_ssh "$(borg_list_cmd)" "$REPO"
            pause
            ;;
        4)
            echo "$(say 'Teste Verbindung...' 'Testing connection...')"
            refresh_repo_status || true
            offer_leftover_cleanup || true
            pause
            ;;
        5)
            if [[ -f "$LOG_FILE" ]]; then
                less +G "$LOG_FILE"
            else
                say 'Keine Log-Datei gefunden.' 'No log file found.'
                pause
            fi
            ;;
        6)
            echo "════════════════════════════════════════════════════════════"
            echo "$(say ' AKTUELLE EINSTELLUNGEN' ' CURRENT SETTINGS')"
            echo "════════════════════════════════════════════════════════════"
            echo ""
            echo "$(say 'Repository:' 'Repository:') $REPO"
            echo "$(say 'Quellverzeichnis:' 'Source Directory:') $SRC_DIR"
            echo "$(say 'SSH-Key:' 'SSH Key:') $SSH_KEY"
            echo "$(say 'Auto-Accept Hostkey:' 'Auto-Accept Hostkey:') ${AUTO_ACCEPT_HOSTKEY}"
            echo "$(say 'SSH Keepalive:' 'SSH Keepalive:') ServerAliveInterval=${SSH_SERVER_ALIVE_INTERVAL}, ServerAliveCountMax=${SSH_SERVER_ALIVE_COUNT_MAX}, TCPKeepAlive=${SSH_TCP_KEEPALIVE}, IPQoS=${SSH_IPQOS}"
            echo "$(say 'Energiesparschutz:' 'Sleep inhibition:') INHIBIT_SLEEP=${INHIBIT_SLEEP}, INHIBIT_WHAT=${INHIBIT_WHAT}"
            echo ""
            echo "$(say '─── Aufbewahrungsrichtlinien ───' '─── Retention Policies ───')"
            echo "$(say 'Datenbackups behalten:' 'Keep data backups:') $KEEP_LAST $(say 'Stück' 'archives')"
            echo "$(say 'Panzerbackups behalten:' 'Keep Panzerbackups:') $KEEP_LAST_PANZERBACKUP $(say 'Stück' 'archives')"
            echo ""
            echo "$(say 'Panzerbackup Archiv-Template:' 'Panzerbackup archive template:')"
            echo "  $PANZERBACKUP_ARCHIVE_NAME"
            echo ""
            echo "$(say 'Passphrasen-Status:' 'Passphrase Status:')"
            if [[ -f "$PASSPHRASE_FILE" ]]; then
                perm="$(stat -c '%a' "$PASSPHRASE_FILE" 2>/dev/null || echo '???')"
                echo -e "  ${G}$(say '✓ Repository-Passphrase: gespeichert' '✓ Repository passphrase: saved')${NC} $(say "(Klartext, chmod ${perm})" "(plaintext, chmod ${perm})")"
            else
                echo -e "  ${R}$(say '✗ Repository-Passphrase: FEHLT' '✗ Repository passphrase: MISSING')${NC}"
            fi
            if [[ -f "$SSH_KEY_PASSPHRASE_FILE" ]]; then
                perm2="$(stat -c '%a' "$SSH_KEY_PASSPHRASE_FILE" 2>/dev/null || echo '???')"
                echo -e "  ${G}$(say '✓ SSH-Key-Passphrase: gespeichert' '✓ SSH key passphrase: saved')${NC} $(say "(Klartext, chmod ${perm2})" "(plaintext, chmod ${perm2})")"
            else
                echo "  $(say '○ SSH-Key-Passphrase: nicht gesetzt' '○ SSH key passphrase: not set')"
            fi
            echo ""
            echo "$(say 'Dateien:' 'Files:')"
            echo "  Config: $ENV_FILE"
            echo "  Log: $LOG_FILE"
            echo "  Known Hosts: $SSH_KNOWN_HOSTS"
            echo ""
            pause
            ;;
        7)
            if clear_status; then
                echo "$(say 'Status gelöscht.' 'Status cleared.')"
            else
                echo -e "${Y}$(say 'Job läuft noch – Status bleibt erhalten.' 'Job still running – status kept.')${NC}"
            fi
            sleep 1
            ;;
        8)
            run_wizard
            ;;
        9)
            live_progress_view
            ;;
        10)
            install_systemd_user_units
            pause
            ;;
        11)
            break_lock_repo
            pause
            ;;
        12)
            repair_repo || true
            pause
            ;;
        d|D)
            diagnose_job
            pause
            ;;
        u|U)
            if menu_update; then exit 0; fi
            pause
            ;;
        s|S)
            if is_running; then
                echo "$(say 'Bereits übertragene Teile bleiben im Repo; mit 1 geht es später dort weiter.' \
                            'Parts already transferred stay in the repo; option 1 continues from there later.')"
                read -r -p "$(say 'Laufenden Job wirklich stoppen? (j/n): ' 'Really stop the running job? (y/n): ')" yn
                if [[ "$yn" =~ ^[jJyY] ]]; then
                    stop_running_job || true
                    pause
                fi
            fi
            ;;
        q)
            echo "$(say 'Tschüss!' 'Bye!')"
            exit 0
            ;;
        *)
            ;;
    esac
done
