# kopia-gdrive-setup

Turnkey encrypted daily backups of a Linux machine to **Google Drive**,
using [kopia](https://kopia.io) with a rewritten native Google Drive
backend. One script sets up everything: repository creation in Drive,
sensible exclude policies, a daily systemd snapshot timer, and a weekly
integrity verification.

Your data is end-to-end encrypted by kopia before upload — Google only
ever sees ciphertext. The default OAuth scope (`drive.file`) means the
backup token can only access files the app itself created, never the
rest of your Drive.

## Status

This uses a **pre-release build** of kopia's Google Drive backend
(a ground-up rewrite currently being prepared for upstream submission —
structured error handling, adaptive rate limiting, persistent file-ID
caching, resumable uploads). Source:
[`arsenixprime/kopia`, branch `gdrive-native-upstream`](https://github.com/arsenixprime/kopia/tree/gdrive-native-upstream).
Binaries are published under [Releases](../../releases) with SHA-256
checksums; you can also build from source (below). The on-Drive format
is standard kopia — repositories created today remain readable by
stock kopia once the backend merges upstream.

## Requirements

- Linux with systemd (x86_64/arm64, root access), Windows 10/11 x64,
  or macOS (Apple Silicon or Intel) — see per-OS sections below
- A Google account
- A one-time Google Cloud setup (~5 minutes, free, no billing):
  your own OAuth client

## 1. One-time Google setup

1. Go to the [Google Cloud console](https://console.cloud.google.com/),
   create a project (any name).
2. **APIs & Services → Library → Google Drive API → Enable.**
3. **APIs & Services → OAuth consent screen:** User type *External*,
   fill in the app name and your email.
4. **Publish the app** (switch from *Testing* to *In production*).
   This matters: tokens issued by apps left in *Testing* mode expire
   after 7 days, which silently kills your backups. The `drive.file`
   scope used here is non-sensitive, so production status does not
   require Google's verification review.
5. **APIs & Services → Credentials → Create credentials → OAuth client
   ID → Desktop app.** Download the JSON.

Save the downloaded file as `client.json`. One OAuth client serves all
your machines.

## 2. Install on a machine

```sh
git clone https://github.com/arsenixprime/kopia-gdrive-setup
cd kopia-gdrive-setup

# binary for your arch from the release page (or build from source):
curl -LO https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download/kopia-gdrive-amd64
curl -LO https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS

cp /path/to/client.json .
sudo ./setup-kopia-gdrive.sh
```

A browser opens for the Google consent (on a headless machine use
`sudo DEVICE_FLOW=1 ./setup-kopia-gdrive.sh` and enter the shown code
on any other device). The script then creates the repository, runs a
~1-minute provider validation against your Drive, installs the timers,
and starts the first backup in the background.

**Record the repository password it prints at the end. There is no
reset.** It is also stored root-only in `/etc/kopia-gdrive/env`, but if
the disk dies, that password is what stands between you and your
backups — keep a copy elsewhere.

Additional machines: repeat on each machine with the same `client.json`
(each gets its own repository folder, named `kopia-backup-<hostname>`),
or copy an existing machine's token as `gdrive-token.json` instead of
`client.json` to skip the browser consent.

### Arch Linux

Install the `kopia-gdrive-bin` package, then run the setup from the
directory holding your `client.json`:

```sh
# prebuilt package from the release page (also available for aarch64):
sudo pacman -U https://github.com/arsenixprime/kopia-gdrive-setup/releases/download/v0.4.0/kopia-gdrive-bin-0.4.0-1-x86_64.pkg.tar.zst

# or build it yourself from the PKGBUILD:
git clone https://github.com/arsenixprime/kopia-gdrive-setup
cd kopia-gdrive-setup/aur && makepkg -si

cd ~/Downloads                 # wherever client.json is
sudo kopia-gdrive-setup
```

The package installs the checksum-pinned release binary as
`/usr/bin/kopia-gdrive` and the setup script as `kopia-gdrive-setup`.
All overrides (including roaming mode) and day-2 operations work the
same as above. The PKGBUILD source lives in [`aur/`](aur/); the
package will also be published to the AUR as
[`kopia-gdrive-bin`](https://aur.archlinux.org/packages/kopia-gdrive-bin)
once AUR account registration reopens.

## What it sets up

- Repository in an app-owned Drive folder `kopia-backup-<hostname>`
- Daily snapshot of `/` at 03:00 plus a per-machine stable offset of up
  to 30 min (`FixedRandomDelay`: each host hashes its own offset from
  its machine-id, so several machines on one network naturally avoid
  backing up at the same instant, every night). Catch-up after
  downtime; runs at low CPU/IO priority. For guaranteed separation,
  give each machine its own slot with `BACKUP_ONCALENDAR` (below).
- Weekly 10% snapshot verification (Sundays)
- Retention: 3 latest / 30 daily / 8 weekly / 6 monthly; zstd compression
- Excludes: `/proc /sys /dev /run /tmp /var/tmp /var/log /var/cache`,
  coredumps, `/lost+found /media /mnt`, swapfiles, Trash, and `.cache/`
  + `.thumbnails/` directories at any depth

### Overrides

Environment variables before the `sudo` command:

```sh
SNAPSHOT_PATHS="/home /etc"              # back up these instead of /
FOLDER_NAME="kopia-backup-mybox"         # Drive folder name
BACKUP_ONCALENDAR="*-*-* 01:30:00"       # systemd OnCalendar syntax
VERIFY_ONCALENDAR="Mon *-*-* 06:00:00"
```

## Laptops and roaming machines

A machine that sleeps at night, leaves the house, or sits on hotel
wifi should not use the fixed 03:00 schedule. Install with:

```sh
sudo ALLOWED_SSIDS="HomeWifi,OfficeWifi" ./setup-kopia-gdrive.sh
```

This switches the backup to roaming mode:

- Backups run **only while connected to one of the listed wifi
  networks** (exact SSID match; edit `/etc/kopia-gdrive/allowed-ssids`
  any time, one SSID per line — works with NetworkManager, iwd, or
  anything else, via `nmcli` with an `iw` fallback).
- The timer checks **hourly**, but a backup only actually runs once
  per day: at the first allowed opportunity after 03:00 (override with
  `ANCHOR_HOUR=HH`). Asleep at 03:00 and opened at 09:00 at home →
  backs up within the hour. Away all day → backs up within an hour of
  coming home. Already done today → every other check is a silent
  skip ("condition not met", not a failure, so logs stay clean).
- The weekly verification also only runs on allowed networks.

Verify the gating any time with
`systemctl status kopia-gdrive-backup.service` — skipped runs show
the SSID decision from the condition check.

## Windows and macOS

Per-user installers (no admin rights needed): nightly backup of the
user's profile/home folder, weekly 10% verification, same retention
and encryption as the Linux setup. Both expect `client.json` in the
user's Downloads folder and print the repository password at the end —
**record it; there is no reset.**

**Schedule.** At install, each machine picks a random nightly time in
the **01:00–05:00** window and keeps it (saved as `schedule.txt` /
`schedule` in the install folder; re-runs reuse it, so a fleet stays
spread out — machines installed before this existed get a time on
their next re-run). The weekly verify runs Sundays two hours after the
backup time. Override the window with `BACKUP_WINDOW="start-end"`
(whole hours 0–23; may wrap past midnight, e.g. `22-2`; start == end
means any time of day) — setting it picks a fresh random time:

```powershell
$env:BACKUP_WINDOW='22-2'; irm https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download/setup-kopia-gdrive.ps1 | iex
```

```sh
curl -fsSL https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download/setup-kopia-gdrive-mac.sh | BACKUP_WINDOW=22-2 bash
```

**Catch-up.** A machine that was off or asleep at its scheduled time
backs up as soon as it can: Windows via `StartWhenAvailable`, macOS
when the Mac wakes. A run starting more than an hour late first waits
a random 0–30 minutes, so a fleet switched on together at 9:00 doesn't
upload in unison.

**Waking.** On Windows, desktops (no battery detected) set `WakeToRun`
so the PC wakes from sleep for the backup; laptops don't. Override
with `BACKUP_WAKE=1` or `0`. A per-user macOS launchd agent cannot
wake the machine: a sleeping Mac backs up when it wakes, and a Mac
that was shut down overnight skips that night.

**Windows** (PowerShell):

```powershell
irm https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download/setup-kopia-gdrive.ps1 | iex
```

Installs under `%LOCALAPPDATA%\kopia-gdrive` with two Task Scheduler
jobs (`kopia-gdrive backup` / `kopia-gdrive verify`); excludes
`AppData`. Log: `%LOCALAPPDATA%\kopia-gdrive\backup.log`.

**macOS** (Terminal):

```sh
curl -fsSL https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download/setup-kopia-gdrive-mac.sh | bash
```

Installs under `~/Library/Application Support/kopia-gdrive` with two
launchd agents (`com.kopia-gdrive.backup` / `.verify`); excludes
Trash, `Library/Caches`, `Library/CloudStorage` (cloud-sync
placeholders), `Library/Developer`, and app container data. The script
walks the user through granting the binary **Full Disk Access**
(required on modern macOS to read Documents/Desktop). Log:
`~/Library/Logs/kopia-gdrive.log`.

## Day-2 operations

```sh
alias kg='sudo kopia-gdrive --config-file /etc/kopia-gdrive/repository.config'

systemctl list-timers 'kopia-gdrive-*'        # schedules; stale LAST = trouble
journalctl -u kopia-gdrive-backup.service -p warning --since -7d
sudo systemctl start kopia-gdrive-backup.service   # run a backup right now

kg snapshot list                              # what exists
kg restore <snapshot-id> /tmp/restore-test    # restore (do a test one early!)
kg repository status                          # folder ID, repo health
```

## Build from source

```sh
git clone -b gdrive-native-upstream https://github.com/arsenixprime/kopia
cd kopia && CGO_ENABLED=0 go build -o kopia-gdrive-amd64 .
```

## Uninstall

```sh
sudo systemctl disable --now kopia-gdrive-backup.timer kopia-gdrive-verify.timer
sudo rm /etc/systemd/system/kopia-gdrive-* /usr/local/bin/kopia-gdrive
sudo rm -r /etc/kopia-gdrive    # contains the repo password — record it first!
```

The backup data in Drive is untouched: it remains a valid kopia
repository you can reconnect to later.

## Caveats

- Google Drive caps uploads at **750 GB/day per account**. A larger
  first backup stops at the cap with a clear error and resumes on the
  next daily run — multi-terabyte seeding takes a few days, by design.
- The Linux installer is full-host (runs as root, backs up `/`); the
  Windows/macOS installers are per-user (back up the user's
  profile/home). Launchd runs a missed backup when the Mac wakes, but
  not across reboots — Macs that get shut down daily back up less often.
- Never commit `client.json` or any `*token*.json` to a fork of this
  repo — `.gitignore` guards them, but they are secrets: `client.json`
  loosely (it identifies your OAuth app), tokens absolutely.

## License

Apache-2.0, same as kopia. The binaries are unmodified builds of the
fork branch linked above.
