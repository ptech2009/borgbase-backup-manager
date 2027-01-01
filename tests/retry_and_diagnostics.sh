#!/usr/bin/env bash
# Isolated regression tests: never read the user's config or contact BorgBase.
# Variables and mocks are consumed by the dynamically sourced functions.
# shellcheck disable=SC2034,SC2317,SC2329
set -euo pipefail
repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_dir"' EXIT
export HOME="$test_dir/home" XDG_CONFIG_HOME="$test_dir/config" XDG_STATE_HOME="$test_dir/state"
export XDG_CACHE_HOME="$test_dir/cache" XDG_RUNTIME_DIR="$test_dir/runtime"
mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
# Load definitions only, before the script's CLI/UI and config loading.
# shellcheck disable=SC1090
source <(sed '/^# -------------------- Main --------------------/,$d' "$repo_dir/borgbase_manager.sh")
trap - ERR
UI_LANG=en
LOG_FILE="$test_dir/upload.log"
BORG_NICE=()
UPLOAD_RETRY_DELAY=0
UPLOAD_MAX_RETRIES=2
REPO="$test_dir/repo"
rc=0 upload_error_hint=""

fail() { echo "FAIL: $*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "expected '$2', got '$1' ($3)"; }
reset_case() {
    rm -f "$STOP_REQUEST_FILE" "$test_dir/calls"
    : > "$LOG_FILE"
    AUTO_RETRY_ON_SSH_DISCONNECT=yes
    UPLOAD_MAX_RETRIES=2
    rc=0 upload_error_hint=""
}
# Files retain mock state across Borg's pipeline subshells.
borg() {
    echo x >> "$test_dir/calls"
    if [[ "$mock_mode" == success ]] || { [[ "$mock_mode" == recover ]] && [[ $(wc -l < "$test_dir/calls") -gt 1 ]]; }; then
        printf '10 MB O 10 MB C 5 MB D 1 N file\r'
        return 0
    fi
    printf '%s\n' "$mock_error" >&2
    return 2
}
mkdir -p "$test_dir/source"
printf 'file\n' > "$test_dir/includes"
for mode in directory image; do
    for mock_error in 'client_loop: send disconnect: Broken pipe' 'Connection reset by peer' 'Timeout, server backup.example not responding.' 'ssh: connect to host backup.example port 22: Connection timed out' 'Temporary failure in name resolution' 'Connection closed by remote host' 'Network is unreachable' 'No route to host' 'Connection refused' 'Could not resolve hostname backup.example'; do
        reset_case
        mock_mode=recover
        if [[ "$mode" == image ]]; then
            run_upload_create "$test_dir/source" archive "$test_dir/includes" > /dev/null || fail "$mode reconnect"
        else
            run_upload_create "$test_dir/source" archive > /dev/null || fail "$mode reconnect"
        fi
        assert_eq "$(wc -l < "$test_dir/calls")" 2 "$mode retry count"
    done
done
echo 'PASS: image and directory uploads recover from ten network errors'
reset_case
mock_mode=fail mock_error='Connection reset by peer'
run_upload_create "$test_dir/source" archive > /dev/null && fail 'expected exhausted retries' || result=$?
assert_eq "$result" 2 'Borg exit status'
assert_eq "$(wc -l < "$test_dir/calls")" 3 'bounded retries'
echo 'PASS: exhausted retries preserve Borg failure'
for mock_error in 'Permission denied (publickey).' 'Repository is corrupted' 'No space left on device'; do
    reset_case
    run_upload_create "$test_dir/source" archive > /dev/null && fail 'expected permanent failure' || result=$?
    assert_eq "$result" 2 'permanent failure'
    assert_eq "$(wc -l < "$test_dir/calls")" 1 'no retry for permanent error'
done
echo 'PASS: auth, corruption and disk errors do not retry'
reset_case
AUTO_RETRY_ON_SSH_DISCONNECT=no
mock_error='Connection reset by peer'
run_upload_create "$test_dir/source" archive > /dev/null && fail 'retry disabled' || result=$?
assert_eq "$(wc -l < "$test_dir/calls")" 1 'retry disabled'
reset_case
retry_wait() { atomic_write "$STOP_REQUEST_FILE" 'manual'; return 1; }
run_upload_create "$test_dir/source" archive > /dev/null && fail 'expected stop' || result=$?
assert_eq "$result" 130 'stop during retry wait'
assert_eq "$(wc -l < "$test_dir/calls")" 1 'no retry after stop'
echo 'PASS: retry disabling and manual stop'
reset_case
mock_mode=success
# Fail only the progress filter; other log pipes must remain usable.
borg_progress_lines() { cat; return 7; }
run_upload_create "$test_dir/source" archive > /dev/null && fail 'log pipeline failure reported success' || result=$?
assert_eq "$result" 2 'pipeline failure'
unset -f borg_progress_lines
# Restore the real definitions for stream and local Borg checks.
# shellcheck disable=SC1090
source <(sed '/^# -------------------- Main --------------------/,$d' "$repo_dir/borgbase_manager.sh")
trap - ERR
UI_LANG=en
BORG_NICE=()
echo 'PASS: progress pipeline errors are not reported as success'
# A CR-only log must produce only its last records, not a multi-MB line.
LOG_FILE="$test_dir/cr.log"
awk 'BEGIN { for (i=1;i<=10000;i++) printf "progress %d\r", i }' > "$LOG_FILE"
assert_eq "$(recent_log_lines 2)" $'progress 9999\nprogress 10000' 'bounded CR log'
# Socket selection must ignore other jobs, including PIDs sharing a prefix.
ss() {
    cat <<'SOCKETS'
State Recv-Q Send-Q Local Address:Port Peer Address:Port Process
ESTAB 0 0 127.0.0.1:123 127.0.0.2:22 users:(("ssh",pid=123,fd=3))
     cubic bytes_acked:123456 bytes_retrans:789
ESTAB 0 0 127.0.0.1:124 127.0.0.3:22 users:(("ssh",pid=1234,fd=3))
     cubic bytes_acked:999999 bytes_retrans:888
ESTAB 0 0 127.0.0.1:125 127.0.0.4:22 users:(("ssh",pid=456,fd=3))
     cubic bytes_acked:100 bytes_retrans:20
SOCKETS
}
assert_eq "$(worker_tcp_counters 123)" '123456 789 1' 'socket owner'
assert_eq "$(worker_tcp_counters $'123\n456')" '123556 809 2' 'multiple sockets'
worker_tcp_counters 999 >/dev/null && fail 'unrelated SSH counted as progress'
unset -f ss
REPO='ssh://user@backup.example/./repo'
ps() {
    cat <<'PROCESSES'
42 1 bash bash manager --worker upload
43 42 bash bash upload-pipeline
100 43 ssh ssh user@backup.example borg serve
101 1 ssh ssh user@backup.example borg serve
102 42 ssh ssh user@other.example borg serve
PROCESSES
}
assert_eq "$(worker_ssh_pids 42)" 100 'only SSH descendants on matching host'
unset -f ps
echo 'PASS: bounded logs and TCP counters scoped to worker SSH'
cli_output="$(cd "$test_dir" && UI_LANG=en bash "$repo_dir/borgbase_manager.sh" diagnose)"
[[ "$cli_output" == *'No job is currently running.'* ]] || fail 'diagnose CLI without active job'
echo 'PASS: diagnose CLI runs without credentials or sleep inhibition'
# Verify line buffering before the producer finishes; a tiny single update used
# to remain in tr output buffers until thousands of bytes had accumulated.
export -f borg_progress_lines
python3 - <<'PY'
import os, select, subprocess
p = subprocess.Popen(['bash', '-c', "{ printf 'first\\r'; sleep 5; } | borg_progress_lines"], stdout=subprocess.PIPE, start_new_session=True)
try:
    assert select.select([p.stdout], [], [], 2)[0], 'first progress update was buffered'
    assert p.stdout.readline() == b'first\n'
finally:
    import signal
    os.killpg(p.pid, signal.SIGTERM)
    p.wait()
PY
echo 'PASS: live progress is flushed before process exit'
unset -f borg
if command -v borg >/dev/null 2>&1; then
    LOG_FILE="$test_dir/real.log"
    REPO="$test_dir/real-repo"
    rc=0 upload_error_hint=""
    rm -f "$STOP_REQUEST_FILE"
    borg init --encryption=none "$REPO"
    printf 'real backup data\n' > "$test_dir/source/file"
    run_upload_create "$test_dir/source" real-directory > /dev/null || fail 'real directory create'
    run_upload_create "$test_dir/source" real-image "$test_dir/includes" > /dev/null || fail 'real paths-from-stdin create'
    assert_eq "$(borg list --short "$REPO" | wc -l)" 2 'real archives'
    assert_eq "$(borg extract --stdout "$REPO::real-image" file)" 'real backup data' 'restored contents'
    borg check "$REPO"
    echo 'PASS: real Borg directory/image create, restore and repository check'
fi
# Regression v1.8.23: show_prune_preview returns 2 ("archives to delete") on
# purpose. The menu must capture that rc instead of letting set -e + ERR trap
# end the whole script (Mint 27: "ERROR at line 2691: return 2").
if grep -nE '^[[:space:]]*show_prune_preview[[:space:]]+[^|]*$' "$repo_dir/borgbase_manager.sh"; then
    fail 'bare show_prune_preview call aborts under set -e'
fi
prune_case_rc="$(
    set -eE
    trap 'echo "ERR trap: $BASH_COMMAND" >&2; exit 99' ERR
    is_panzerbackup_source() { return 1; }
    borg_list_cmd() { echo list; }
    borg_with_ssh() { printf '%s\n' panzerbackup-test-2026-12-11 panzerbackup-test-2026-12-20; }
    prune_rc=0
    KEEP_LAST=1 show_prune_preview "$test_dir/source" > /dev/null || prune_rc=$?
    echo "$prune_rc"
)" || fail 'prune preview with pending deletions ended the shell'
assert_eq "$prune_case_rc" 2 'prune preview rc with pending deletions'
echo 'PASS: prune preview with pending deletions does not abort the menu'
# Regression v1.8.24: other backups on the disk must neither hide the images nor
# slow down the search, and an empty leftover mountpoint must not win.
disk="$test_dir/media/user/Panzerbackup"
other="$test_dir/media/user/Disk"
empty="$test_dir/mnt/Panzerbackup"
mkdir -p "$disk/timeshift/Panzerbackup" "$other" "$empty"
printf '12345' > "$disk/panzer_pc-panzerbackup-1_2026-12-20.img.zst.gpg"
printf '123' > "$disk/panzer_pc-panzerbackup-1_2026-12-20.img.zst.gpg.sha256"
printf '12' > "$disk/panzer_pc-panzerbackup-1_2026-12-20.sfdisk"
printf 'stale' > "$disk/timeshift/Panzerbackup/panzer_old.img.zst"
touch -d '+1 hour' "$disk/timeshift/Panzerbackup/panzer_old.img.zst" "$empty"
panzer_search_bases() { printf '%s\n' "$test_dir/media" "$test_dir/mnt"; }
assert_eq "$(detect_newest_panzerbackup)" "$disk" 'image next to Timeshift'
assert_eq "$(panzer_upload_size "$(panzer_newest_image "$disk")")" 10 'size of image and sidecars only'
SRC_DIR=""
(
    # The upload dialog must not measure the whole disk.
    du() { fail 'du called for a Panzerbackup source'; }
    timeout() { fail 'du called for a Panzerbackup source'; }
    show_upload_selection <<< j > "$test_dir/selection"
) || fail 'upload selection with Timeshift on the disk'
grep -q 'panzer_pc-panzerbackup-1_2026-12-20.img.zst.gpg' "$test_dir/selection" || fail 'selected file not shown'
mv "$disk"/panzer_pc* "$other/"
detect_newest_panzerbackup > /dev/null && fail 'directory without image detected'
SRC_DIR=""
detect_src_dir > /dev/null || fail 'image in a folder with another name'
assert_eq "$SRC_DIR" "$other" 'content detection'
SRC_DIR="$test_dir/source"
detect_src_dir > /dev/null || fail 'configured SRC_DIR'
assert_eq "$SRC_DIR" "$test_dir/source" 'configured SRC_DIR beats content detection'
echo 'PASS: Panzerbackup detection next to Timeshift, empty mountpoints and other names'
# Without an image the worker must stop before pruning old archives.
rm -f "$test_dir/calls"
worker_out="$(
    LOG_FILE="$test_dir/worker.log"
    borg() { echo "$*" >> "$test_dir/calls"; }
    setup_borg_env() { :; }
    start_lock_watchdog() { :; }
    worker_register() { :; }
    touch "$PRUNE_NEEDED_FLAG"
    worker_upload "$empty"
)" && fail 'worker without image reported success'
[[ "$worker_out" == *'No Panzerbackup image'* ]] || fail 'missing image not reported'
[[ ! -e "$test_dir/calls" ]] || fail 'borg was called although no image exists'
echo 'PASS: missing image stops the upload before anything is deleted'
(
    cd "$test_dir"
    printf 'touch unexpected\n' > .env
    # shellcheck disable=SC2016
    printf '%s\n' 'KEEP_LAST=3 # note' 'SRC_DIR="$HOME/a b"' 'UI_LANG="$(touch unexpected)"' > "$ENV_FILE"
    load_env
    assert_eq "$KEEP_LAST" 3 'retention parsed'
    assert_eq "$SRC_DIR" "$HOME/a b" 'home path'
    [[ ! -e unexpected ]] || fail 'executed configuration'
)
echo 'PASS configuration is data, working-directory .env ignored'
(
    # A USB disconnect must never redirect a resume to another disk or
    # turn a checkpoint / partial image into the only remaining backup.
    SRC_DIR="$test_dir/Panzerbackup"
    mkdir -p "$SRC_DIR"
    img="$SRC_DIR/panzer_test_2026-01-03_12-00-00.img.zst.gpg"
    printf 'image' > "$img"
    echo checksum > "$img.sha256"
    echo table > "${img%.img.zst.gpg}.sfdisk"
    name="${img##*/}"
    prior=panzerbackup-test-2026-01-01-120000
    partial=panzerbackup-test-2026-01-03-120000
    checkpoint=panzerbackup-test-2026-01-02-120000.checkpoint.1
    LOG_FILE="$test_dir/usb.log"
    REPO="$test_dir/usb-repo"
    setup_borg_env() { :; }
    worker_register() { :; }
    start_lock_watchdog() { :; }
    PANZER_PLAN_HASH=auto
    KEEP_LAST_PANZERBACKUP=1
    printf 'started=123\nsrc_dir=%s\nimage=%s\narchive=%s\n' "$SRC_DIR" "$img" "$partial" > "$UPLOAD_MARKER_FILE"
    mv "$img" "$img.missing"
    echo other > "$SRC_DIR/panzer_other.pzb"
    show_upload_selection <<< y >/dev/null 2>&1 && fail 'resumed with a different disk/image'
    worker_upload "$SRC_DIR" >/dev/null && fail 'missing image accepted'
    assert_eq "$(upload_marker_image)" "$img" 'missing disk kept the original marker'
    mv "$img.missing" "$img"
    borg() {
        echo "$1" >> "$test_dir/usb.calls"
        case "$1" in
            create)
                cat > "$test_dir/usb.files"
                if [[ "$scenario" == unplug ]]; then
                    echo 'Input/output error' >&2
                    return 1
                fi
                ;;
            list)
                if [[ "$*" == *--consider-checkpoints* ]]; then
                    printf '%064d %s\n' 1 "$prior" 2 "$checkpoint" 3 "$partial" 4 "$prior.extra"
                    if [[ "$scenario" == changed_plan ]]; then
                        printf '%064d %s\n' 5 panzerbackup-test-2026-01-04-120000 6 "$new_archive"
                    fi
                    return 0
                fi
                case "$scenario" in
                    empty) return 0 ;;
                    parts) echo "- healthy 5 $name.borg_part_1" ;;
                    short) echo "- healthy 4 $name" ;;
                    broken) echo "- broken 5 $name" ;;
                    wrong) echo "- healthy 5 other.img.zst.gpg" ;;
                    missing_sidecar) echo "- healthy 5 $name" ;;
                    list_error) return 2 ;;
                    *) printf '%s\n' "- healthy 5 $name" "- healthy 9 $name.sha256" "- healthy 6 ${name%.img.zst.gpg}.sfdisk" ;;
                esac
                ;;
            *) return 2 ;;
        esac
    }
    for scenario in unplug empty parts short broken wrong missing_sidecar list_error; do
        : > "$test_dir/usb.calls"
        UPLOAD_IMAGE=""
        worker_upload "$SRC_DIR" >/dev/null && fail "accepted $scenario"
        assert_eq "$(upload_marker_image)" "$img" "lost marker on $scenario"
        assert_eq "$(head -1 "$test_dir/usb.files")" "$name" 'resume selected the wrong file'
        grep -Eq '^(prune|delete|compact)$' "$test_dir/usb.calls" && fail "cleaned up after $scenario"
    done
    printf 'altered' >> "$img"
    check_panzer_source "$img" >/dev/null 2>&1 && fail 'changed local image accepted'
    printf 'image' > "$img"
    upload_marker_write "$SRC_DIR" "$img" "$partial"
    scenario=parts
    prune_rc=0
    show_prune_preview "$SRC_DIR" "$img" > "$test_dir/usb.preview" || prune_rc=$?
    assert_eq "$prune_rc" 2 'panzer preview rc'
    for match in 'Delete before upload: 0' "$prior" "$checkpoint" "$partial (interrupted attempt)"; do
        grep -Fq "$match" "$test_dir/usb.preview" || fail "missing preview text $match"
    done
    grep -Fq "$prior.extra" "$test_dir/usb.preview" && fail 'suffix matched by mistake'
    scenario=changed_plan
    new_archive=panzerbackup-test-2026-01-05-120000
    run_panzer_cleanup "$(archive_pattern "$SRC_DIR" "$img")" 1 "$new_archive" >/dev/null && fail 'changed plan accepted'
    scenario=success
    PANZER_PLAN_HASH=""
    worker_upload "$SRC_DIR" >/dev/null || fail 'upload without deletion approval'
    [[ ! -e "$UPLOAD_MARKER_FILE" ]] || fail 'verified archive still marked unfinished'
    grep -Eq '^(prune|delete|compact)$' "$test_dir/usb.calls" && fail 'deleted without approval or after a change'
    echo 'PASS USB disconnect, missing disk, resume, image verification, checkpoints and optional cleanup'
)
if command -v borg >/dev/null 2>&1; then
    REPO="$test_dir/retention"
    borg init --encryption=none "$REPO"
    SRC_DIR="$test_dir/series"
    mkdir -p "$SRC_DIR"
    UPLOAD_IMAGE="$SRC_DIR/panzer_web_2026-01-01_00-00-00.pzb"
    echo demo > "$UPLOAD_IMAGE"
    touch -d yesterday "$UPLOAD_IMAGE"
    touch "$SRC_DIR/panzer_web-dev_2026-01-02_00-00-00.pzb"
    setup_borg_env() { :; }
    worker_register() { :; }
    start_lock_watchdog() { :; }
    prior=panzerbackup-web-2026-01-01-000000
    neighbor=panzerbackup-web-dev-2026-01-01-000000
    partial=panzerbackup-web-2026-01-02-000000
    checkpoint=panzerbackup-web-2026-01-03-000000.checkpoint
    borg create "$REPO::$prior" "$UPLOAD_IMAGE"
    borg create "$REPO::$neighbor" "$UPLOAD_IMAGE"
    borg create "$REPO::$partial" "$test_dir/source/file"
    borg create "$REPO::$checkpoint" "$test_dir/source/file"
    KEEP_LAST_PANZERBACKUP=2
    prune_rc=0
    show_prune_preview "$SRC_DIR" "$UPLOAD_IMAGE" > "$test_dir/preview" || prune_rc=$?
    assert_eq "$prune_rc" 2 'post cleanup with partial archive'
    grep -Fq "$prior" "$test_dir/preview" && fail 'partial archive displaced complete backup'
    grep -Fq "$partial" "$test_dir/preview" || fail 'partial archive missing from preview'
    grep -Fq "$checkpoint" "$test_dir/preview" || fail 'checkpoint missing from preview'
    KEEP_LAST_PANZERBACKUP=1
    prune_rc=0
    show_prune_preview "$SRC_DIR" "$UPLOAD_IMAGE" > "$test_dir/preview" || prune_rc=$?
    assert_eq "$prune_rc" 2 'confirmation before post-prune'
    grep -Fq "$prior" "$test_dir/preview" || fail 'old archive missing from preview'
    grep -Fq "$neighbor" "$test_dir/preview" && fail 'other host in preview'
    worker_upload "$SRC_DIR" > /dev/null || fail 'resumed upload'
    left="$(borg list --consider-checkpoints --short "$REPO")"
    [[ "$left" != *"$prior"* && "$left" == *"$neighbor"* ]] || fail 'host isolation'
    assert_eq "$(grep -cE '^panzerbackup-web-[0-9]' <<< "$left")" 1 'correct resumed host'
    echo 'PASS post-prune preview, selected image and overlapping host names'

    # A retry leaves checkpoints of the new archive. They must not block the
    # approved cleanup, while any unrelated new entry still must.
    pattern="$(archive_pattern "$SRC_DIR" "$UPLOAD_IMAGE")"
    for case in retry foreign; do
        REPO="$test_dir/cleanup-$case"
        borg init --encryption=none "$REPO"
        borg create --timestamp 2026-01-01T00:00:00 "$REPO::$prior" "$UPLOAD_IMAGE"
        prune_rc=0
        preview_panzer_cleanup "$pattern" 1 >/dev/null || prune_rc=$?
        assert_eq "$prune_rc" 2 "$case preview"
        new=panzerbackup-web-2026-01-05-000000
        borg create --timestamp 2026-01-05T00:00:00 "$REPO::$new.checkpoint" "$test_dir/source/file"
        borg create --timestamp 2026-01-05T00:10:00 "$REPO::$new.checkpoint.1" "$test_dir/source/file"
        if [[ "$case" == foreign ]]; then
            borg create --timestamp 2026-01-04T00:00:00 \
                "$REPO::panzerbackup-web-2026-01-04-000000.checkpoint" "$test_dir/source/file"
        fi
        borg create --timestamp 2026-01-05T00:20:00 "$REPO::$new" "$UPLOAD_IMAGE"
        cleanup_rc=0
        run_panzer_cleanup "$pattern" 1 "$new" >/dev/null || cleanup_rc=$?
        left="$(borg list --consider-checkpoints --short --glob-archives 'panzerbackup-web-2*' "$REPO")"
        if [[ "$case" == retry ]]; then
            assert_eq "$cleanup_rc" 0 'cleanup after retry'
            assert_eq "$left" "$new" 'retry checkpoints and old archive removed'
        else
            assert_eq "$cleanup_rc" 1 'unrelated change stops cleanup'
            assert_eq "$(wc -l <<< "$left")" 5 'nothing deleted after unrelated change'
        fi
    done
    PANZER_PLAN_HASH=""
    echo 'PASS cleanup after network retry and unrelated archive changes'

    # Re-reading the repo clears a cleanup error only if nothing is left over.
    REPO="$test_dir/refresh"
    LOG_FILE="$test_dir/refresh.log"
    AUTO_TEST_SSH=no AUTO_TEST_REPO=yes
    borg init --encryption=none "$REPO"
    printf '│ Archive name: %s\nnoise\r\n│ Archiv-Name: %s\n' "$prior" "$new" > "$LOG_FILE"
    borg create --timestamp 2026-01-01T00:00:00 "$REPO::$prior" "$UPLOAD_IMAGE"
    borg create --timestamp 2026-01-01T00:00:00 "$REPO::$neighbor" "$UPLOAD_IMAGE"
    expect_refresh() {
        local want_rc="$1" want_key="$2" text="$3" out got=0
        set_job_status "${STATUS_DE[cleanup_failed]}"
        out="$(refresh_repo_status)" || got=$?
        assert_eq "$got" "$want_rc" "refresh rc: $text"
        assert_eq "$(get_job_status)" "${STATUS_EN[$want_key]}" "refresh status: $text"
        [[ "$out" == *"$text"* ]] || fail "refresh output lacks: $text"
    }
    expect_refresh 1 cleanup_failed 'Not confirmed'
    borg create --timestamp 2026-01-05T00:10:00 "$REPO::$new.checkpoint" "$test_dir/source/file"
    borg create --timestamp 2026-01-05T00:20:00 "$REPO::$new" "$UPLOAD_IMAGE"
    expect_refresh 1 cleanup_failed "- $prior"
    # Keep by default, refuse a changed list, otherwise delete what was shown.
    refresh_repo_status >/dev/null || true
    offer_leftover_cleanup <<< '' >/dev/null || fail 'declined leftover cleanup'
    assert_eq "$(borg list --consider-checkpoints --short "$REPO" | wc -l)" 4 'Enter keeps leftovers'
    borg delete "$REPO::$prior"
    offer_leftover_cleanup <<< YES >/dev/null && fail 'deleted a changed list'
    assert_eq "$(borg list --consider-checkpoints --short "$REPO" | wc -l)" 3 'changed list deletes nothing'
    expect_refresh 1 cleanup_failed "- $new.checkpoint"
    refresh_repo_status >/dev/null || true
    offer_leftover_cleanup <<< YES >/dev/null || fail 'confirmed leftover cleanup'
    assert_eq "$(get_job_status)" "${STATUS_EN[upload_done]}" 'status after leftover cleanup'
    touch "$PRUNE_NEEDED_FLAG"
    expect_refresh 0 upload_done 'no old archives left'
    [[ ! -e "$PRUNE_NEEDED_FLAG" ]] || fail 'cleanup flag kept'
    assert_eq "$(borg list --short "$REPO" | wc -l)" 2 'refresh deletes nothing'
    # An upload error is not a cleanup error and must survive a re-read.
    set_job_status "${STATUS_EN[upload_failed]}"
    refresh_repo_status >/dev/null || fail 'refresh with upload error'
    assert_eq "$(get_job_status)" "${STATUS_EN[upload_failed]}" 'upload error kept'
    : > "$LOG_FILE"
    expect_refresh 1 cleanup_failed 'not found in the log'
    # Ordinary data archives use their own retention.
    KEEP_LAST=1
    data_old="$(build_data_archive_name 2026-01-01-000000)"
    data_new="$(build_data_archive_name 2026-01-02-000000)"
    borg create --timestamp 2026-01-01T00:00:00 "$REPO::$data_old" "$test_dir/source/file"
    borg create --timestamp 2026-01-02T00:00:00 "$REPO::$data_new" "$test_dir/source/file"
    printf '│ Archive name: %s\n' "$data_new" > "$LOG_FILE"
    expect_refresh 1 cleanup_failed "- $data_old"
    borg delete "$REPO::$data_old"
    expect_refresh 0 upload_done 'no old archives left'
    echo 'PASS re-reading the repository updates only resolved cleanup errors'
fi
