# BorgBase Backup Manager

A secure, production-ready backup management tool for uploading and downloading Panzerbackup artifacts to/from BorgBase repositories using BorgBackup.

[![Version](https://img.shields.io/badge/version-1.8.29-blue.svg)](CHANGELOG.md)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)
[![Bash](https://img.shields.io/badge/Bash-4.0%2B-green.svg)](https://www.gnu.org/software/bash/)
[![BorgBackup](https://img.shields.io/badge/BorgBackup-1.2%2B-blue.svg)](https://www.borgbackup.org/)

## 🌟 Features

### Core Features
- **🧙 Interactive Configuration Wizard**: First-run wizard with connection validation and secure credential storage
- **📊 Dual Status Display**: Separate job and repository connection status in menu
- **⏱️ Live Runtime Tracking**: Real-time job duration display while operations are running
- **🌐 Forced Language Selection**: Language prompt on every interactive launch for consistent UX
- **🔒 Security First**: Per-user config, secure passphrase storage via `BORG_PASSCOMMAND`, SSH key authentication
- **🔑 Smart SSH Key Auto-Detection**: Multi-level discovery from SSH config, standard locations, and custom hints
- **🛡️ Hard Preflight Gating**: Upload/Download blocked until repository connection is verified
- **⚠️ Intelligent Lock Handling**: Repository locks treated as warnings (OK if own job running)

### Space Optimization & Smart Cleanup
- Panzerbackup cleanup only after the new image passes the archive checks
- **🎯 Smart Prune Policies**: Different retention rules for Panzerbackup (keep 1) vs. Data backups (keep 14)
- Panzerbackup previews include matching checkpoints and let you upload while keeping all existing archives
- Data directory backups still support pre-upload pruning and manual selection
- **⚙️ Unattended Prune**: Automatic cleanup in non-interactive mode
- **🧹 Compact Operation**: Automatic repository compaction after pruning

### Backup Features
- **📺 Live Progress Viewer**: Real-time log following with readable output formatting
- **🎯 Smart Auto-Detection**: Automatically finds Panzerbackup images across multiple mount points, even next to other backups such as Timeshift
- **🖥️ Interactive TUI**: User-friendly menu-driven interface with color-coded status display
- **⚙️ CLI Support**: Direct command-line operations for automation
- **📝 Comprehensive Logging**: Detailed operation logs with worker boundaries
- **🔄 Automated Workflows**: systemd-friendly for scheduled backups
- **💤 Sleep Inhibit**: Prevents system sleep/idle during backup operations (systemd-inhibit)
- **🔄 Checkpoint Support**: Borg checkpointing for interruption resilience
- **📡 Long Upload Resilience**: SSH keepalive defaults and clear broken-pipe diagnostics for multi-hundred-GB/TB transfers

## 📋 Prerequisites

- **BorgBackup** 1.2 or higher
- **Bash** 4.0 or higher
- **SSH** access to BorgBase repository
- **Panzerbackup** artifacts (`.img.zst[.gpg]` RAW images or `.pzb` containers from Panzerbackup 3.x)
- **Optional**: findmnt, ssh-keygen, ssh-keyscan, stdbuf, systemd-inhibit for enhanced features

## 🚀 Quick Start

### 1. Clone and Setup

```bash
# Clone the repository
git clone https://github.com/ptech2009/borgbase-backup-manager.git
cd borgbase-backup-manager

# Make the script executable
chmod +x borgbase_manager.sh

# Optional: Install to system path
sudo cp borgbase_manager.sh /usr/local/bin/borgbase-manager
sudo chmod +x /usr/local/bin/borgbase-manager
```

### 2. First Run - Configuration Wizard

Simply run the script - the wizard will guide you through setup:

```bash
./borgbase_manager.sh
```

**You will be prompted for:**

1. **Language Selection** (Deutsch/English) - shown on **every** interactive start
2. **BorgBase Repository URL** (format: ssh://user@host[:port]/./repo)
3. **Source Directory** (auto-detection or manual path)
4. **Preferred SSH Key Hint** (optional, e.g., "newvorta" or "borgbase")
5. **SSH Key Path** (auto-detection or manual path)
6. **Known Hosts Path** (default: ~/.ssh/known_hosts)
7. **Repository Passphrase File Path** (will be created securely)
8. **SSH Key Passphrase File Path** (optional for encrypted SSH keys)
9. **Repository Passphrase** (entered twice for confirmation, stored securely)
10. **Connection Test** (validates all settings before saving)

**All credentials are stored securely in per-user config files with proper permissions (chmod 600).**

### 3. Configuration Files

After wizard completion, config is stored in:

```
~/.config/borgbase-backup-manager/
├── borgbase-manager.env        # Main configuration (chmod 600)
├── borg_passphrase             # Repository passphrase (chmod 600)
└── sshkey_passphrase           # Optional SSH key passphrase (chmod 600)

~/.local/state/borgbase-backup-manager/
├── borgbase-manager.log        # Operation log
└── upload-in-progress          # Unfinished upload and selected image

~/.cache/borgbase-backup-manager/  (or /run/user/<uid>/)
├── borgbase-job-status         # Current job status
├── borgbase-conn-status        # Repository connection status
├── borgbase-worker.pid         # Running job PID
├── borgbase-worker.start       # Job start timestamp
└── borgbase-prune-needed       # Prune flag for background jobs
```

### 4. Run

```bash
# Interactive mode (language selector appears first)
./borgbase_manager.sh

# CLI mode (non-interactive, uses saved language)
./borgbase_manager.sh upload
./borgbase_manager.sh download <archive-name>
./borgbase_manager.sh status
./borgbase_manager.sh diagnose        # job/log age and measured SSH transfer rate
./borgbase_manager.sh stop            # stop the running upload/download
./borgbase_manager.sh break-lock
./borgbase_manager.sh repair          # borg check --repair (interactive)
./borgbase_manager.sh install-service
```

## 📖 Usage

### Interactive Menu

Run the script without arguments to access the interactive menu:

```bash
./borgbase_manager.sh
```

**Menu Options:**
1. **Upload** - Upload Panzerbackup with smart prune preview (shown as **Resume interrupted upload** after an unfinished upload)
2. **Download** - Select and download an archive
3. **List Archives** - Show all backups in repository
4. **Re-read Repo** - Verify repository access and clear a cleanup error once the old archives are gone
5. **View Log** - Browse operation logs
6. **Show Settings** - Display current configuration
7. **Clear Status** - Reset status displays
8. **Re-run Wizard** - Reconfigure settings
9. **Live Progress** - Watch current operation in real-time
10. **Install systemd Units** - Set up automatic backups
11. **Break Repository Lock** - Force unlock if needed
12. **Check & Repair Repository** - `borg check --repair` after damage (asks for confirmation)
S. **Stop Running Job** - Only shown while a job runs; also `s` in the live view
D. **Diagnose Runtime/Transfer** - Show recent progress and sample the job's SSH transfer rate
U. **Check for and install updates** - Show the installed and latest release versions, then ask before downloading an update
Q. **Quit**

The **Job** and **Repo** lines in the menu and live view follow the language you choose at startup. You can reopen the manager in another language while a transfer runs. The archive name, attempt counter and elapsed time stay visible. New background jobs use the selected language for their logs. Existing log entries keep their original wording.

### Signed updates

Start with a trusted copy of **v1.8.27** or newer. Older versions require one manual upgrade. The main menu displays the script version above the prompt. On interactive startup, it checks [GitHub Releases](https://github.com/ptech2009/borgbase-backup-manager/releases/latest) in the background using a public HTTPS request. Use `CHECK_UPDATES=no` to skip this check. Command-line jobs and workers never run it.

Press **U** to check manually. Review the version, release link and installation path. Press Enter to cancel or **y** to confirm. The updater needs `curl`, OpenSSH `ssh-keygen` with `-Y verify`, `flock`, and write access to the script directory. It checks the signature of `borgbase_manager.sh` against the embedded public key for this project and tag. It also checks the version and Bash syntax. An active transfer, a changed target or a failed check prevents replacement.

The updater saves a copy named `<script>.bak-<version>-<timestamp>` next to the script and replaces the file atomically, retaining its local name, owner and permissions. Restart the manager to use the new version. To revert, exit the manager and copy the saved file back over the script. Keep custom code changes separately.

Maintainers sign the final script locally with `RELEASE_SIGNING_KEY=/path/to/private-key bash tools/sign-release.sh --sign`. Commit the script and its public `.sig` together. The release workflow checks both against the tag and publishes them. Keep the private key outside the repository and back it up securely.

### Upload Workflow

When you select **Upload** from the menu:

1. Select the source and choose whether to resume an interrupted upload.
2. For Panzerbackup, review the optional cleanup list. Press **Enter** to keep every existing archive for this run. Type **YES** or **JA** to authorize cleanup after the upload and checks. The manager skips cleanup if the deletion list changes. Checkpoints left by network retries of the new upload do not count as a change and are removed with the approved archives. For ordinary data directories, declining a planned deletion still cancels the upload.
3. Confirm the upload separately. Follow the background job with **9**. A failed cleanup is reported separately. If you remove the old archives yourself, for example in Vorta, choose **4** or run `./borgbase_manager.sh refresh` to compare the status with the repository. Leftovers are listed, including checkpoints that Vorta hides. Only the menu offers to delete them, after typing **YES** or **JA**.

The menu shows a **What now?** box under the status lines whenever there is something to do or to know, for example after a reboot during an upload.

### Retention Policies

Configure in `borgbase-manager.env`:

```bash
# Keep last N data backups (non-Panzerbackup archives)
KEEP_LAST=14

# Keep last N Panzerbackup archives  
KEEP_LAST_PANZERBACKUP=1

# Archive name template for Panzerbackups
PANZERBACKUP_ARCHIVE_NAME="panzerbackup-{hostname}-{date}"
```

Each series uses its own retention count. The filter matches the selected image’s host and the configured template with a `YYYY-MM-DD-HHMMSS` timestamp. Other archive names, including older formats, may need manual review.

Panzerbackup keeps all archives and checkpoints until Borg exits successfully and the new archive lists the selected image and any included checksum and partition table as healthy regular files of the expected names and sizes. The local image must still have its original size and modification time. These checks use archive metadata. They do not read back the image or recalculate its checksum.

With `KEEP_LAST_PANZERBACKUP=1`, approved cleanup keeps the new image and removes older entries in the same series. At higher retention counts, checkpoints and archives lacking a healthy, nonempty image do not fill a backup slot. The interactive worker compares archive names and IDs against the preview before deleting the listed archives. The unattended `upload` command follows the configured post-upload policy automatically. Set `PRUNE=no` to disable automatic cleanup.

### Advanced Configuration

Use `~/.config/borgbase-backup-manager/borgbase-manager.env` (or the equivalent path below `XDG_CONFIG_HOME`). The manager reads known keys as literal values. Use absolute paths or `~/` for local paths. A working-directory `.env` is ignored.

```bash
# Space optimization
PRUNE=yes                        # Enable automatic cleanup
PRUNE_BEFORE_CREATE=yes          # Data directories only
PRUNE_AFTER_CREATE=yes           # Required for Panzerbackup cleanup
BORG_CHECKPOINT_INTERVAL=300     # Checkpoint interval in seconds

# Connection settings
SSH_CONNECT_TIMEOUT=10           # SSH connection timeout
SSH_SERVER_ALIVE_INTERVAL=20     # Keep SSH sessions alive during long uploads
SSH_SERVER_ALIVE_COUNT_MAX=30    # Allow up to 30 missed keepalive replies
SSH_TCP_KEEPALIVE=yes            # Enable TCP keepalives
SSH_IPQOS=none                   # Avoid problematic QoS handling on some networks
BORG_LOCK_WAIT=60               # Wait time for repo locks
AUTO_RETRY_ON_SSH_DISCONNECT=yes # Retry interrupted SSH uploads automatically
UPLOAD_MAX_RETRIES=5             # Retry attempts after SSH disconnects
UPLOAD_RETRY_DELAY=30            # Seconds to wait before retrying
LOCK_WATCHDOG=yes                # Stop the job when another program breaks the repo lock
STOP_GRACE_SECONDS=60            # How long "stop" waits for Borg's checkpoint before killing
AUTO_ACCEPT_HOSTKEY=no          # Auto-add SSH host key
AUTO_TEST_SSH=yes               # Test SSH on startup
AUTO_TEST_REPO=yes              # Test repo access on startup

# Sleep prevention
INHIBIT_SLEEP=yes               # Prevent sleep during operations
INHIBIT_WHAT=sleep:idle:handle-lid-switch  # What to inhibit
INHIBIT_FALLBACK_WHAT=sleep:idle           # Fallback for older systemd versions
INHIBIT_MODE=block              # Inhibit mode

# Desktop responsiveness
LIMIT_RESOURCES=yes             # Run Borg with lower CPU/IO priority
NICE_LEVEL=19                   # CPU niceness, 19 = most considerate
IONICE_CLASS=3                  # IO class, 3 = idle
IONICE_LEVEL=7                  # IO priority for best-effort class
```

## 🔄 Systemd Integration

Install user-level systemd units for automatic scheduled backups:

```bash
# Install units
./borgbase_manager.sh install-service

# Enable and start timer
systemctl --user enable --now borgbase-backup-manager.timer

# Check status
systemctl --user status borgbase-backup-manager.timer
systemctl --user list-timers
```

**Installed Units:**
- `borgbase-backup-manager.service` - One-shot upload service
- `borgbase-backup-manager.timer` - Daily upload timer

## 🛡️ Security Features

- **BORG_PASSCOMMAND**: Uses secure command substitution instead of environment variables
- **File Permissions**: All credential files set to mode 600 (owner-only)
- **Per-User Config**: Isolated configuration directories per user
- **SSH Key Authentication**: Supports encrypted SSH keys with passphrase storage
- **Connection Validation**: Pre-flight checks before operations
- **Lock Handling**: Smart detection of own vs. external locks

## 📝 Logging

Logs are stored in `~/.local/state/borgbase-backup-manager/borgbase-manager.log`

**View logs:**
- Interactive: Select option **5** from menu
- Command line: `less +G ~/.local/state/borgbase-backup-manager/borgbase-manager.log`
- Live view: Select option **9** from menu while operation is running

**Log format:**
```
════════════════════════════════════════════════════════════
WORKER START: upload (PID: 12345) @ 2024-01-15 10:30:00
════════════════════════════════════════════════════════════
[Operations...]
════════════════════════════════════════════════════════════
WORKER END: upload @ 2024-01-15 10:45:30
════════════════════════════════════════════════════════════
```

## 🔧 Troubleshooting

### Interrupted upload or disconnected backup drive
The manager requests a Borg checkpoint every 5 minutes (`BORG_CHECKPOINT_INTERVAL=300`). A read failure can also leave an ordinary archive name containing only hidden file parts. Keep these entries until the upload succeeds.

1. Reconnect and mount the backup disk at the same path. Restart the manager as the same user. If you previously used `sudo`, use it again to access the same upload marker.
2. Select **1** to resume. The manager accepts markers from older versions. New markers also record image size and modification time. A missing or changed image blocks the resume until you check the source.
3. If a newer image is available in the directory, choose which image to upload. Unattended uploads resume the recorded image.
4. At the cleanup prompt, press **Enter** to keep all existing archives. Confirm the upload with **y**. [Borg rereads the image from the beginning](https://borgbackup.readthedocs.io/en/stable/faq.html#if-a-backup-stops-mid-way-does-the-already-backed-up-data-stay-there) and reuses chunks already stored in the repository. Data since the last checkpoint may need to be sent again.

If the box says **"Your backup is completely stored"**, the upload finished and only cleanup was interrupted. The next approved cleanup can remove leftover archives.

Do not want to resume? Choose **7** to remove the hint.

### Stopping an Upload
Choose **s** in the menu (only shown while a job runs), press **s** in the live view, or run `./borgbase_manager.sh stop` (with `sudo` if the job was started with `sudo`). Borg first writes a checkpoint, so option **1** later resumes where it stopped. If Borg does not end within `STOP_GRACE_SECONDS`, the job is terminated.

Do not stop a running upload from another program such as Vorta: see the next section.

### Another Program Broke the Repository Lock
If Vorta (or another Borg client on this PC) finds the repository locked by a running upload and you let it break the lock, both programs write into the repository at the same time. Borg 1.x notices the lost lock only at the very end of the upload, and until then the script would keep showing "running".

The script now watches for `borg break-lock` on its repository from any other program on this PC and stops its own job within about a second. The status then reads **"ABORTED – repo lock broken by another program"**. Before resuming with **1**, check the repository:

```bash
borg check --repository-only ssh://user@user.repo.borgbase.com/./repo
```

If option **4** then reports **"Repo damaged"** (for example `FileNotFoundError` on a file under `data/`), see [Repository Damaged](#repository-damaged).

The watchdog only sees processes on this PC. A break-lock from another host is not detected; Borg then fails at the end of the upload.

### Repository Locked
If you see "Repository locked" warnings:
1. Check if another process is using the repository
2. If your own job is running, this is normal (yellow warning)
3. Use menu option **11** to break the lock if needed, but never while an upload from this or another program is running

### Repository Damaged
Option **4** shows "Repo damaged – borg check --repair needed" when the repository index points to data that is gone, typically after two programs wrote into it at the same time.

1. Pause other Borg clients that use the same repository (in Vorta: disable scheduled backups)
2. Choose menu option **12** or run `./borgbase_manager.sh repair` (with `sudo` if you run the script with `sudo`) and type `REPAIR`
3. Step 1 repairs the repository; step 2 checks all archives. An archive whose metadata is missing is removed, all others stay usable
4. Run option **3** to see which archives remain, and upload again what was lost

On a large repository each step can take hours. An interrupted repair can be started again. Never run `borg break-lock` while it runs.

### Connection Failures
1. Test connection: Menu option **4** or `./borgbase_manager.sh status`. Option 4 shows Borg's own error message
2. Verify SSH key is added to BorgBase
3. Check `~/.ssh/known_hosts` contains the BorgBase host
4. Re-run wizard to reconfigure: Menu option **8**

### Broken Pipe During Large Uploads
If the log shows `client_loop: send disconnect: Broken pipe` or `Connection closed by remote host`, the SSH session was closed during or near the end of the upload. Resume it with menu option **1**; Borg reuses existing chunks/checkpoints and does not resend everything.

The default SSH keepalive settings are tuned for long desktop uploads. On Linux desktops, `systemd-inhibit` also blocks automatic sleep/idle and lid-switch suspend while the upload worker is running.

### Upload Takes Much Longer After a Network Outage

Choose **d** in the menu or run `./borgbase_manager.sh diagnose`. If the job was started with `sudo`, run the diagnostic command with `sudo` as well. It shows job runtime, recent log output, and measures acknowledged SSH bytes and TCP retransmissions over three seconds. It needs `ss` from `iproute2` for TCP measurements and does not open or unlock the repository.

A slow connection can keep a large image upload running for days. Check the Wi-Fi/Ethernet connection and internet uplink when the measured rate is low. A three-second sample with no traffic does not prove that Borg is stuck: reading already uploaded chunks, loading caches, and finalizing an archive can happen without continuous network traffic. SSH counters include protocol traffic and are not a percentage of the backup completed.

Network resets, timeouts, unreachable networks and DNS failures now trigger the same bounded retry policy as broken pipes. Each attempt logs its start/end timestamp, duration and return code. The menu shows when it is waiting for a retry. Authentication, repository corruption and disk-full errors are not automatically retried. A slow transfer is not automatically restarted just because it has run a long time.

With `stdbuf` installed, new progress lines reach the log immediately. The live viewer also handles older logs containing carriage-return progress without displaying hours of old updates at once.

### Space Issues
- Allow space for both the previous Panzerbackup and the new upload. If the quota is too small, increase it before retrying.
- For ordinary data directories, `PRUNE_BEFORE_CREATE=yes` can free space before uploads.
- Reduce `KEEP_LAST` and `KEEP_LAST_PANZERBACKUP` retention values

### Debug Mode
Enable detailed logging:
```bash
DEBUG=1 ./borgbase_manager.sh
```

## 📝 Changelog

See [CHANGELOG.md](CHANGELOG.md) for release notes.

## 🙏 Acknowledgments

- [BorgBackup](https://www.borgbackup.org/) - Deduplicating archiver with compression and encryption
- [BorgBase](https://www.borgbase.com/) - Hosting service for Borg repositories
- Panzerbackup community for backup workflows
- XDG Base Directory Specification for proper config management

---

**Made with ❤️ for secure, reliable backups**
