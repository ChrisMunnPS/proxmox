# Proxmox VE LXC Updater (`update-lxcs.sh`) — Changes & Cron Setup

## Overview
Updated the Proxmox VE LXC container updater script to support unattended `cron` execution, fix pipeline exit-code reporting, improve the `whiptail` skip menu (including an `ALL` toggle and clean handling of empty/all selections), and report when a container is already up to date.

## Key Changes

### 1. Non-Interactive & Cron Support
* Added CLI flags:
  * `--cron` / `--non-interactive`: Skips `whiptail` dialogs and suppresses interactive screen clears/sleeps.
  * `--skip-stopped`: Skips LXC containers that are not currently running.
  * `--exclude <ids>`: Excludes specific container IDs (comma- or space-separated).
  * `-h` / `--help`: Prints usage information.

### 2. Fixed `whiptail` Selection & "Select All" Toggle
* Added an `ALL` row to toggle all container skip checkboxes between `OFF` and `ON` before confirming.
* Handled non-zero `whiptail` exit codes (Cancel/ESC) cleanly without falsely exiting on an empty selection (pressing Enter with nothing selected updates all non-excluded containers).
* Stored excluded container IDs in an `EXCLUDED_IDS` array and checked membership via `is_excluded`.

### 3. Accurate Exit Codes (`PIPESTATUS[0]`)
* Because `set -o pipefail` is active and container output is piped through `tee "$UPDATE_OUTPUT"`, captured `rc=${PIPESTATUS[0]}` after each `pct exec` pipeline so `record_failure` receives the real package-manager/command exit status rather than `tee`'s exit status.

### 4. "System up to date" Detection
* Checked for zero upgradable packages (`apt` via `apt list --upgradable`, or package-manager output for Alpine, Arch, RHEL/Fedora/Rocky/Alma, and openSUSE) and printed:
  `[Info] Container <ID> (<name>): System up to date`

### 5. Stopped Container & Cleanup Improvements
* Tracked `was_stopped` per container so stopped containers that are started for updating still run post-update checks (`reboot-required` and `patchmon-agent` if present) before shutting back down.
* Added a `trap cleanup EXIT` handler to remove the temporary `$UPDATE_OUTPUT` file automatically.

---

## Cron Job Setup

1. Save the updated script to `/root/update-lxcs.sh` and make it executable:
   ```bash
   chmod +x /root/update-lxcs.sh
   ```

2. Test non-interactive execution manually first:
   ```bash
   /root/update-lxcs.sh --cron --skip-stopped
   ```

3. Open the `root` crontab on the Proxmox VE host:
   ```bash
   crontab -e
   ```

4. Add a `PATH` line and schedule entry using `/usr/bin/flock -n` so overlapping runs do not collide (example runs every Sunday at 03:00):
   ```cron
   PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
   0 3 * * 0 /usr/bin/flock -n /var/lock/update-lxcs.lock /root/update-lxcs.sh --cron --skip-stopped >> /var/log/update-lxcs-cron.log 2>&1
   ```
   Optional exclusion flag: add `--exclude 101,102` after `--skip-stopped` to skip specific container IDs.

5. Verify the scheduled entry and inspect logs after a run:
   ```bash
   crontab -l
   tail -n 30 /var/log/update-lxcs-cron.log
   ```
