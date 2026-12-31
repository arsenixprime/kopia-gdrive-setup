#!/bin/bash
# Per-user kopia-gdrive backup setup for macOS (Apple Silicon or Intel).
#
# Usage: save your OAuth client as ~/Downloads/client.json, then:
#   curl -fsSL https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download/setup-kopia-gdrive-mac.sh | bash
#
# Sets up: encrypted kopia backup of your home folder to Google Drive,
# nightly at a random per-machine time in the 01:00-05:00 window
# (chosen once at install and kept across re-runs; stored in the
# "schedule" file), plus a weekly 10% verification on Sundays two hours
# after the backup time. A Mac asleep at the scheduled time backs up
# when it wakes (runs starting over an hour late add a random 0-30 min
# wait so a fleet waking together doesn't upload in unison); a Mac that
# was shut down skips that night — a per-user launchd agent cannot wake
# the machine. Everything lives under
# "~/Library/Application Support/kopia-gdrive" — no sudo needed.
#
# Optional environment overrides (prefix the command, e.g.
#   curl -fsSL ... | BACKUP_WINDOW=22-2 bash ):
#   BACKUP_WINDOW="start-end"   whole hours 0-23, may wrap past
#                               midnight ("22-2"); start == end means
#                               any time of day. Setting it picks a
#                               fresh random time inside the window.
#
# Idempotent: safe to re-run; reuses an existing repo/password/config.
set -euo pipefail

REL="https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download"
APPDIR="$HOME/Library/Application Support/kopia-gdrive"
BIN="$APPDIR/kopia-gdrive"
CONFIG="$APPDIR/repository.config"
LOGDIR="$HOME/Library/Logs"
AGENTS="$HOME/Library/LaunchAgents"
UID_N=$(id -u)
export KOPIA_CHECK_FOR_UPDATES=false

# pick_time START END: echo a random HH:MM inside [START:00, END:00).
# Whole hours 0-23; the window may wrap past midnight; START == END
# means the whole day.
pick_time() {
  local start=$1 end=$2 span mins
  if [ "$start" -eq "$end" ]; then
    span=1440
  else
    span=$(( ((end - start + 24) % 24) * 60 ))
  fi
  mins=$(( RANDOM % span ))
  printf '%02d:%02d\n' $(( (start + mins / 60) % 24 )) $(( mins % 60 ))
}

# parse_window "START-END": validate and echo "START END" (decimal).
parse_window() {
  local w=$1 start end
  case "$w" in
    *-*) start=${w%%-*}; end=${w#*-} ;;
    *)   echo "invalid BACKUP_WINDOW '$w' — use start-end hours 0-23, e.g. 1-5 or 22-2" >&2; return 1 ;;
  esac
  case "$start" in ''|*[!0-9]*) echo "invalid BACKUP_WINDOW '$w' — hours must be numbers 0-23" >&2; return 1 ;; esac
  case "$end"   in ''|*[!0-9]*) echo "invalid BACKUP_WINDOW '$w' — hours must be numbers 0-23" >&2; return 1 ;; esac
  start=$((10#$start)); end=$((10#$end))
  if [ "$start" -gt 23 ] || [ "$end" -gt 23 ]; then
    echo "invalid BACKUP_WINDOW '$w' — hours must be 0-23" >&2; return 1
  fi
  echo "$start $end"
}

case "$(uname -m)" in
  arm64)  ASSET=kopia-gdrive-darwin-arm64 ;;
  x86_64) ASSET=kopia-gdrive-darwin-amd64 ;;
  *) echo "unsupported architecture: $(uname -m)"; exit 1 ;;
esac

mkdir -p "$APPDIR" "$LOGDIR" "$AGENTS"
chmod 700 "$APPDIR"

echo "== downloading backup program ($ASSET) =="
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
curl -fL --progress-bar -o "$TMP/$ASSET" "$REL/$ASSET"
curl -fsSL -o "$TMP/SHA256SUMS" "$REL/SHA256SUMS"
(cd "$TMP" && grep " $ASSET\$" SHA256SUMS | shasum -a 256 -c -) \
  || { echo "checksum mismatch — try again or contact IT"; exit 1; }
install -m 0755 "$TMP/$ASSET" "$BIN"
xattr -d com.apple.quarantine "$BIN" 2>/dev/null || true

kg() { "$BIN" --config-file "$CONFIG" "$@"; }

echo "== credentials =="
if [ ! -f "$APPDIR/client.json" ] && [ ! -f "$APPDIR/gdrive-token.json" ]; then
  for c in ./client.json "$HOME/Downloads/client.json"; do
    if [ -f "$c" ]; then cp "$c" "$APPDIR/client.json"; break; fi
  done
fi
if [ -f "$APPDIR/gdrive-token.json" ]; then
  chmod 600 "$APPDIR/gdrive-token.json"
  AUTH_ARGS=(--credentials-file "$APPDIR/gdrive-token.json")
elif [ -f "$APPDIR/client.json" ]; then
  chmod 600 "$APPDIR/client.json"
  AUTH_ARGS=(--client-credentials-file "$APPDIR/client.json" --token-cache-file "$APPDIR/token-cache.json")
else
  echo "client.json not found in ~/Downloads."
  echo "Download it from the internal link first (see the wiki page), then re-run this script."
  exit 1
fi

if [ ! -f "$APPDIR/env" ]; then
  PW=$(openssl rand -base64 32)
  umask 077
  printf 'KOPIA_PASSWORD=%s\n' "$PW" > "$APPDIR/env"
else
  echo "   (reusing existing password in $APPDIR/env)"
fi
set -a; . "$APPDIR/env"; set +a

if [ ! -f "$CONFIG" ]; then
  echo "== connecting to Google Drive (a browser window opens — sign in with your work account) =="
  kg repository create gdrive \
      --create-folder-name "kopia-backup-$(hostname -s)" \
      "${AUTH_ARGS[@]}"
else
  echo "   (already connected, skipping)"
fi

echo "== backup policies: retention, compression, cache excludes =="
kg policy set --global \
    --compression=zstd \
    --keep-latest 3 --keep-daily 30 --keep-weekly 8 --keep-monthly 6 --keep-annual 0 \
    --add-ignore '.cache/' \
    --add-ignore '.thumbnails/'
# Home snapshot: skip Trash, caches, cloud-sync placeholders (reading
# them would re-download your whole Drive), developer junk, and
# app-internal container data (churny; your files live outside it).
kg policy set "$HOME" \
    --ignore-file-errors=true \
    --add-ignore '/.Trash/' \
    --add-ignore '/Library/Caches/' \
    --add-ignore '/Library/CloudStorage/' \
    --add-ignore '/Library/Developer/' \
    --add-ignore '/Library/Biome/' \
    --add-ignore '/Library/Containers/' \
    --add-ignore '/Library/Group Containers/'

echo "== choosing the nightly backup time =="
SCHEDFILE="$APPDIR/schedule"
if [ -n "${BACKUP_WINDOW:-}" ]; then
  WIN=$(parse_window "$BACKUP_WINDOW")
  # shellcheck disable=SC2086
  SCHEDULE=$(pick_time $WIN)
  printf '%s\n' "$SCHEDULE" > "$SCHEDFILE"
  echo "   (BACKUP_WINDOW=$BACKUP_WINDOW: picked new backup time $SCHEDULE)"
elif [ -f "$SCHEDFILE" ] && SCHEDULE=$(grep -m1 -E '^([01][0-9]|2[0-3]):[0-5][0-9]$' "$SCHEDFILE"); then
  echo "   (keeping this machine's existing backup time $SCHEDULE)"
else
  SCHEDULE=$(pick_time 1 5)
  printf '%s\n' "$SCHEDULE" > "$SCHEDFILE"
  echo "   (picked backup time $SCHEDULE in the default 01:00-05:00 window)"
fi
BHOUR=$(( 10#${SCHEDULE%%:*} ))
BMIN=$(( 10#${SCHEDULE##*:} ))
VHOUR=$(( (BHOUR + 2) % 24 ))

echo "== installing scheduled jobs (nightly backup, weekly verify) =="
# NOTE: unquoted heredoc — $APPDIR/$BIN/$CONFIG/$HOME are baked in at
# setup time; everything evaluated when the backup actually runs is
# escaped with a backslash.
cat > "$APPDIR/run-backup.sh" <<EOF
#!/bin/bash
# generated by setup-kopia-gdrive-mac.sh — re-run setup instead of editing
set -a; . "$APPDIR/env"; set +a
export KOPIA_CHECK_FOR_UPDATES=false
if [ -f "$APPDIR/run-now" ]; then
  # setup started this run deliberately — no wait
  rm -f "$APPDIR/run-now"
else
  # Starting >60 min past the scheduled time means the Mac was asleep
  # or off; wait a random 0-30 min so a fleet waking together (e.g.
  # 9:00 at the office) doesn't upload in unison.
  sched=\$(cat "$APPDIR/schedule" 2>/dev/null) || sched=01:00
  echo "\$sched" | grep -qE '^([01][0-9]|2[0-3]):[0-5][0-9]\$' || sched=01:00
  now_min=\$(( 10#\$(date +%H) * 60 + 10#\$(date +%M) ))
  sched_min=\$(( 10#\${sched%%:*} * 60 + 10#\${sched##*:} ))
  late=\$(( (now_min - sched_min + 1440) % 1440 ))
  if [ "\$late" -gt 60 ]; then
    sleep \$(( RANDOM % 1800 ))
  fi
fi
exec "$BIN" --config-file "$CONFIG" snapshot create "$HOME"
EOF
cat > "$APPDIR/run-verify.sh" <<EOF
#!/bin/bash
set -a; . "$APPDIR/env"; set +a
export KOPIA_CHECK_FOR_UPDATES=false
exec "$BIN" --config-file "$CONFIG" snapshot verify --verify-files-percent=10
EOF
chmod 700 "$APPDIR/run-backup.sh" "$APPDIR/run-verify.sh"

cat > "$AGENTS/com.kopia-gdrive.backup.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.kopia-gdrive.backup</string>
  <key>ProgramArguments</key><array>
    <string>$APPDIR/run-backup.sh</string>
  </array>
  <key>StartCalendarInterval</key><dict>
    <key>Hour</key><integer>$BHOUR</integer>
    <key>Minute</key><integer>$BMIN</integer>
  </dict>
  <key>StandardOutPath</key><string>$LOGDIR/kopia-gdrive.log</string>
  <key>StandardErrorPath</key><string>$LOGDIR/kopia-gdrive.log</string>
  <key>ProcessType</key><string>Background</string>
</dict></plist>
EOF
cat > "$AGENTS/com.kopia-gdrive.verify.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.kopia-gdrive.verify</string>
  <key>ProgramArguments</key><array>
    <string>$APPDIR/run-verify.sh</string>
  </array>
  <key>StartCalendarInterval</key><dict>
    <key>Weekday</key><integer>0</integer>
    <key>Hour</key><integer>$VHOUR</integer>
    <key>Minute</key><integer>$BMIN</integer>
  </dict>
  <key>StandardOutPath</key><string>$LOGDIR/kopia-gdrive.log</string>
  <key>StandardErrorPath</key><string>$LOGDIR/kopia-gdrive.log</string>
  <key>ProcessType</key><string>Background</string>
</dict></plist>
EOF

launchctl bootout "gui/$UID_N/com.kopia-gdrive.backup" 2>/dev/null || true
launchctl bootout "gui/$UID_N/com.kopia-gdrive.verify" 2>/dev/null || true
launchctl bootstrap "gui/$UID_N" "$AGENTS/com.kopia-gdrive.backup.plist"
launchctl bootstrap "gui/$UID_N" "$AGENTS/com.kopia-gdrive.verify.plist"

echo
echo "== ONE MANUAL STEP: allow the backup program to read your files =="
echo " 1. Open System Settings -> Privacy & Security -> Full Disk Access"
echo " 2. Click the + button (unlock with your Mac password if asked)"
echo " 3. In the file picker press Cmd+Shift+G, paste the path below,"
echo "    press Return, then click Open:"
echo
echo "      $BIN"
echo
if printf '%s' "$BIN" | pbcopy 2>/dev/null; then
  echo "    (that path is already on your clipboard — just paste it)"
fi
echo " 4. Make sure the kopia-gdrive switch is ON."
echo
if [ -r /dev/tty ]; then
  read -r -p "Press Return here once that's done... " _ < /dev/tty || true
fi

echo "== starting your first backup in the background =="
touch "$APPDIR/run-now"
launchctl kickstart "gui/$UID_N/com.kopia-gdrive.backup"
echo "   watch it with:  tail -f ~/Library/Logs/kopia-gdrive.log"

echo
echo "=================================================================="
printf ' Backups run nightly at %s (verify Sundays at %02d:%02d).\n' "$SCHEDULE" "$VHOUR" "$BMIN"
echo " DONE. RECORD THIS PASSWORD SOMEWHERE SAFE — THERE IS NO RESET,"
echo " AND SEND A COPY TO IT (see the wiki page):"
grep '^KOPIA_PASSWORD=' "$APPDIR/env" | sed 's/^KOPIA_PASSWORD=/   /'
echo " (also stored in: $APPDIR/env)"
echo "=================================================================="
