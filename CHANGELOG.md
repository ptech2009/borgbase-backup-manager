# Changelog

All notable changes to this project are documented here.

## v1.8.30 - 2027-01-01

- Option **4** now re-reads the repository and also updates the **Job** line. If an upload was stored but its cleanup failed or was interrupted, and the old archives have since been removed (for example in Vorta), the status changes to "Finished". Remaining archives, including checkpoints that Vorta does not show, are listed. The menu offers to delete exactly these after typing **YES** or **JA**; Enter keeps them.
- Added the command `refresh` for the same check without the menu. It never deletes anything.
- The **What now?** box now says that the backup is stored when only the cleanup failed.

## v1.8.29 - 2027-01-01

- Fixed: after a network interruption and automatic retry, a successful Panzerbackup upload could end with "Stored – cleanup ERROR" and keep the old archives. Checkpoints left by the retry were mistaken for a change to the approved deletion list. They are now removed together with the approved archives once the new image has been verified.
- Any other change to the archive list still stops the cleanup without deleting anything.
- Added a regression test with a disposable Borg repository.

## v1.8.28 - 2026-12-29

- The Job and Repo lines now follow your German or English selection in the menu and live view, including during transfers started in another language. Existing status files work without clearing them.
- New background jobs use the selected language even when the saved setting differs. The command-line status and diagnostics use the configured language.
- Added terminal tests for switching languages during an upload, including retry counts, elapsed time and interrupted jobs.

## v1.8.27 - 2026-12-29

- See the script version directly above the main menu prompt and a link when a newer stable GitHub release is available.
- Choose **U** to check manually. Installation requires confirmation, a valid OpenSSH signature for the project and version, and a successful syntax check. The previous script is saved alongside the new one. Restart the manager after installation.
- The automatic check only runs in the interactive menu. Set `CHECK_UPDATES=no` to disable it. Active transfers block installation.
- Download `borgbase_manager.sh` and `borgbase_manager.sh.sig` from the release. Earlier versions need a one-time manual upgrade to enable **U**.

## v1.8.26 - 2026-12-29

- Protect the previous Panzerbackup when a USB drive disconnects or an upload fails. Image uploads never delete archives before creation, even with `PRUNE_BEFORE_CREATE=yes`.
- Resume the recorded image with option **1**. Borg rereads it and reuses stored chunks. Existing resume markers still work. New markers also detect changes in image size or modification time.
- Press **Enter** at the cleanup prompt to keep all archives and continue to upload confirmation. **YES** or **JA** authorizes cleanup after the checks. The preview includes checkpoints and flags the interrupted attempt.
- Require a successful Borg exit and check the new image and available checksum and partition table entries by name, size and Borg health status. These checks use metadata and do not download the image.
- Skip interactive cleanup if the approved deletion list changes. Checkpoints and archives without a usable image entry no longer count toward the Panzerbackup retention limit. Allow enough space for both backups during the upload.

## v1.8.25 - 2026-12-26

- Show the archives selected for deletion before creation and after a successful upload. With a retention of one, the previous copy now appears in the second list.
- Use the selected image for resume, naming and pruning. Match the exact series and timestamp so that cleaning up `web` leaves `web-dev` alone.
- Stop on missing images and report failed prune or compact operations. Preserve both prune settings in the wizard.
- Read known keys from the manager configuration as data. Move settings from a working-directory `.env` into `~/.config/borgbase-backup-manager/borgbase-manager.env`.
- Check each Bash file in CI and exercise retention against a disposable Borg repository.

## v1.8.24 - 2026-12-22

- Fixed: option 1 (Upload) seemed to hang when other backups, such as Timeshift snapshots, were on the backup disk. The size display measured the whole disk with `du`. It now adds up only the files that are uploaded (image, checksum, partition table, log) and shows the file name. For data backups the measurement is limited to 15 seconds.
- Fixed: an empty folder with "panzerbackup" in its name (for example a leftover `/mnt/Panzerbackup` mountpoint while the disk is not mounted) was used as source and led to "No Panzerbackup image found". Only folders that contain an image are detected now.
- New: Panzerbackup images are also found on disks and in folders with any other name. A configured, existing `SRC_DIR` takes precedence over such matches.
- The search skips Timeshift, snapshot, trash and `lost+found` folders.
- The upload job checks for the image before old archives are pruned. Without an image nothing is deleted.
- Regression tests for all of the above.

## v1.8.23 - 2026-12-21

- Fixed: option 1 (Upload) ended the whole script with `ERROR at line 2691: return 2 (rc=2)` as soon as old archives had to be deleted before the upload (for example a second Panzerbackup with "keep 1"). The deletion preview reports "archives to delete" with return code 2 on purpose; the menu called it without catching that code, so `set -e` and the error trap stopped the script before the `JA`/`YES` confirmation was shown. The code is now captured and the confirmation appears as intended. Nothing was deleted by the aborted runs.
- The same guard now applies when archives are selected manually in the deletion preview.
- The "Deleting old backups" warning box is aligned again.
- Regression test for the deletion preview with pending deletions; tests also pass with newer ShellCheck releases (SC2329).

## v1.8.22 - 2026-10-28

- Network recovery: image and directory uploads now share one bounded retry loop. Connection resets, timeouts, unreachable networks and DNS failures are recognized alongside broken pipes; authentication, disk-full and repository errors are not retried automatically.
- Each upload attempt logs its start/end timestamp, duration and exit code. The job status explicitly shows the wait before a retry, and stopping during that wait cannot start another attempt. Failed progress/log pipelines cannot report a successful upload.
- New menu option **d** and CLI command `borgbase_manager.sh diagnose`: recent log output, log age and a three-second sample of acknowledged SSH bytes, transfer rate and TCP retransmissions. Only SSH descendants of the recorded worker are counted. No repository connection, unlock or restart is performed; slow transfers are left running.
- Progress is flushed through `stdbuf` when available. The live view reads a bounded log tail and splits carriage returns before selecting lines, avoiding stale-looking output and huge dumps from older logs. Opening the live view no longer touches the log timestamp.
- Added isolated regression tests for reconnects, retry limits, permanent failures, manual stop, pipeline failures, log handling and TCP counters, plus real local Borg create/restore/check coverage in CI. Fixed existing ShellCheck findings; the established bilingual output style is documented in `.shellcheckrc`.

## v1.8.21 - 2026-10-05

- New: menu option **12** (Check & repair repo) and `borgbase_manager.sh repair` run `borg check --repair` for a damaged repository, for example after two programs wrote into it at the same time. It refuses while a job runs or while another Borg process on this PC uses the repository, warns if Vorta is running, and asks you to type `REPAIR`. Step 1 repairs the repository (index and segments). Step 2 (optional, needs the passphrase) checks all archives and removes what cannot be recovered. The connection test runs again at the end. Sleep is blocked while it runs.
- Option 4 (Test connection) now shows Borg's own error line, not just "Repo connection failed". Borg's debug block (platform, versions, arguments) is left out because it hid the actual error.
- A damaged repository (index points to missing data, integrity errors) is now reported as "Repo damaged – borg check --repair needed" with a pointer to option 12, not as a connection failure.
- After a menu action the script now shows "Press Enter to continue...". Before, it waited without a prompt, which looked like a hang after long operations.

## v1.8.20 - 2026-10-05

- Fixed: when another program on this PC (for example Vorta) ran `borg break-lock` on the repository during an upload, the script kept showing "UPLOAD: running". Borg 1.x notices a broken lock only at the very end, so both programs wrote into the repository at the same time. A watchdog now detects a foreign `borg break-lock` on the same repository and stops the job within about a second. The status reads "✗ UPLOAD: ABORTED – repo lock broken by another program", and the **What now?** box asks to run `borg check --repository-only` before resuming. Disable with `LOCK_WATCHDOG=no`.
- New: stop a running upload or download manually: menu option **s** (only shown while a job runs), **s** in the live view, or `borgbase_manager.sh stop`. Borg gets SIGINT first and writes a checkpoint, so option 1 resumes from there. If Borg does not end within `STOP_GRACE_SECONDS` (default 60), the job is terminated. The status reads "✗ UPLOAD: STOPPED (manually) – resume with 1". Stopping during the cleanup after a successful upload reports the backup as complete.
- A stop request also ends the wait between SSH reconnect attempts and skips the next retry.

## v1.8.19 - 2026-10-01

- An "UPLOAD: INTERRUPTED" status is now checked against the log: if the last upload in the log reached "UPLOAD SUCCESSFUL", the backup is complete and only the cleanup afterwards was cut short. The status then reads "✓ UPLOAD: Finished (only cleanup interrupted)" and the **What now?** box says there is nothing to do.
- This also corrects statuses written by versions before v1.8.18 (for example after updating while an upload was running), which v1.8.18 showed without any hint.
- An interrupted upload without a remembered file now also gets a **What now?** hint: choose 1 to start it again.

## v1.8.18 - 2026-10-01

- Beginner-friendly recovery after a reboot, crash, or failed upload: the menu shows a **What now?** box under the status lines that says in plain words what happened and which option to choose.
- An unfinished upload is remembered in the persistent state directory, so it is still known after a reboot (the status in `$XDG_RUNTIME_DIR` is wiped on reboot). Option 1 then reads **Resume interrupted upload** and uploads the same file again; Borg only transfers what is not in the repository yet.
- If a newer Panzerbackup image appeared in the meantime, option 1 asks whether to resume the old upload (faster) or upload the newer file (starts over). If the file is not reachable, the box asks to connect and mount the backup disk first.
- A reboot during the cleanup after a successful upload says "Your backup is completely stored – nothing to do", also when the worker was stopped by SIGTERM during shutdown.
- Fixed: starting the script with `bash borgbase_manager.sh` without the executable bit started no background job ("Permission denied"). The script now re-runs itself through bash, and the systemd service does the same. The repository now stores the script as executable.
- Option 7 (Clear status) also removes the unfinished-upload hint.
- README: new troubleshooting section "PC Rebooted or Shut Down During an Upload".

## v1.8.17 - 2026-10-01

- A reboot during the cleanup after a successful upload no longer reports "UPLOAD: INTERRUPTED". The archive is already committed at that point, so the status now reads "✓ UPLOAD: Finished (cleanup interrupted – will be redone on next run)", and the next upload runs prune/compact again.
- A really interrupted upload now says that Borg resumes from its last checkpoint when it is started again.

## v1.8.16 - 2026-09-23

- Fault tolerance after reboot, crash, or kill: the worker PID file now stores the boot ID and process start time, so a leftover or reused PID is no longer mistaken for a running job. This matters under `sudo`, where the status lives in `/root/.cache` and survives a reboot.
- A status that still says "running" without a live worker is replaced with "INTERRUPTED (reboot/abort) – please start again". Borg resumes from its last checkpoint on the next upload.
- The worker traps SIGTERM, SIGHUP, and SIGINT and never leaves a "running" status behind. Status files are written atomically.
- Live progress shows the last status and distinguishes "job finished" from "no job running". "Clear status" reports when a job is still running.

## v1.8.15 - 2026-09-05

- Recognizes the single-file `.pzb` container that Panzerbackup 3.x writes in Proxmox disaster recovery mode (`panzer_<name>_<date>.pzb`), so auto-detection, hostname extraction, and upload find it again next to the existing RAW `*.img.zst[.gpg]` images.
- The upload adds the matching `.pzb.sha256` and the `LATEST_OK` links; a `.sfdisk` sidecar is no longer expected for `.pzb`, because the partition table lives inside the container.
- Messages about a missing backup file now name both artifact types.

## v1.8.14 - 2026-08-22

- Auto-detection now accepts any directory whose name contains "panzerbackup" in any spelling, for example `Panzerbackup-OAI` or `PANZERBACKUP_2`.
- Added `/mnt`, `/srv`, and `/data` to the search paths and additionally scans every mounted filesystem whose mountpoint carries the name, so volumes mounted outside `/media` and `/run/media` are found.
- A matching directory without image files is now used as a fallback instead of aborting with "no Panzerbackup directory found".
- Image detection, hostname extraction, and upload file selection now match case-insensitively and also accept unencrypted `*.img.zst` images.
- Checksum and partition-table files are only added to the upload when they exist.

## v1.8.13 - 2026-06-05

- Run Borg create, prune, and compact with optional lower CPU and IO priority to keep Linux desktops responsive during long uploads.
- Lowered the SSH keepalive interval for faster disconnect detection during BorgBase uploads.
- Added automatic retry handling for SSH disconnects so Borg can resume from checkpoints.
- Documented the new upload retry and desktop resource-limiting settings.

## v1.8.12 - 2026-05-26

- Added SSH keepalive defaults for long BorgBase uploads.
- Added broken-pipe diagnostics that identify SSH disconnects as connection issues rather than root/permission failures.
- Extended Linux desktop sleep inhibition to block sleep, idle, and lid-switch suspend during worker operations, with fallback for older systemd versions.
- Documented long-upload and sleep-inhibition settings in the README.

## v1.8.10 - 2026-05-24

- Added a dedicated changelog for release tracking.
- Documented the current project version in the README.
- Kept the script header and runtime version in sync.

## v1.8.9

- Uses `BORG_PASSCOMMAND` to avoid passphrase exposure through environment variables.
- Runs prune and compact before archive creation to free repository space first.
- Adds separate retention for Panzerbackup and data archives.
- Improves SSH key detection, repository preflight checks, and lock handling.
