# Per-user kopia-gdrive backup setup for Windows 10/11 (x64).
#
# Usage: save your OAuth client as Downloads\client.json, then paste
# this into PowerShell (Start menu -> type "powershell" -> Enter):
#   irm https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download/setup-kopia-gdrive.ps1 | iex
#
# Sets up: encrypted kopia backup of your user profile to Google Drive,
# nightly at a random per-machine time in the 01:00-05:00 window
# (chosen once at install and kept across re-runs; stored in
# schedule.txt), plus a weekly 10% verification on Sundays two hours
# after the backup time. A PC that was off or asleep backs up shortly
# after it is next on (runs starting over an hour late add a random
# 0-30 min wait so a fleet switched on together doesn't upload in
# unison). Desktops (no battery detected) wake from sleep for the
# backup; laptops don't. Everything lives under
# %LOCALAPPDATA%\kopia-gdrive — no administrator rights needed.
#
# Optional environment overrides (set before the irm line, e.g.
#   $env:BACKUP_WINDOW='22-2'; irm ... | iex ):
#   BACKUP_WINDOW='start-end'   whole hours 0-23, may wrap past
#                               midnight ('22-2'); start == end means
#                               any time of day. Setting it picks a
#                               fresh random time inside the window.
#   BACKUP_WAKE=1 or 0          force wake-from-sleep on or off
#                               (default: on for desktops, off when a
#                               battery is detected).
#
# Idempotent: safe to re-run; reuses an existing repo/password/config.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

$rel    = 'https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download'
$dir    = Join-Path $env:LOCALAPPDATA 'kopia-gdrive'
$bin    = Join-Path $dir 'kopia-gdrive.exe'
$config = Join-Path $dir 'repository.config'
New-Item -ItemType Directory -Force -Path $dir | Out-Null

function Invoke-Kg {
    & $bin --config-file $config @args
    if ($LASTEXITCODE -ne 0) { throw "backup program failed (step: $($args[0] -join ' ')) - re-run this script or contact IT" }
}

# Pick-BackupTime START END: random HH:MM inside [START:00, END:00).
# Whole hours 0-23; the window may wrap past midnight; START == END
# means the whole day.
function Pick-BackupTime([int]$start, [int]$end) {
    $span = if ($start -eq $end) { 1440 } else { ((($end - $start) + 24) % 24) * 60 }
    $mins = Get-Random -Maximum $span
    $h = ($start + [int][math]::Floor($mins / 60)) % 24
    '{0:d2}:{1:d2}' -f $h, ($mins % 60)
}

# Parse-BackupWindow 'START-END': validate and return @(start, end).
function Parse-BackupWindow([string]$w) {
    if ($w -notmatch '^(\d{1,2})-(\d{1,2})$' -or [int]$Matches[1] -gt 23 -or [int]$Matches[2] -gt 23) {
        throw "invalid BACKUP_WINDOW '$w' - use start-end hours 0-23, e.g. 1-5 or 22-2 (start = end means any time of day)"
    }
    return ,@([int]$Matches[1], [int]$Matches[2])
}

Write-Host '== downloading backup program =='
Invoke-WebRequest "$rel/kopia-gdrive-windows-amd64.exe" -OutFile $bin
Invoke-WebRequest "$rel/SHA256SUMS" -OutFile (Join-Path $dir 'SHA256SUMS')
$expected = ((Get-Content (Join-Path $dir 'SHA256SUMS') | Select-String 'kopia-gdrive-windows-amd64\.exe') -split '\s+')[0]
$actual = (Get-FileHash $bin -Algorithm SHA256).Hash.ToLower()
if ($actual -ne $expected) { throw 'download checksum mismatch - try again or contact IT' }

Write-Host '== credentials =='
$client = Join-Path $dir 'client.json'
if (-not (Test-Path $client)) {
    $dl = Join-Path $env:USERPROFILE 'Downloads\client.json'
    if (-not (Test-Path $dl)) {
        throw "client.json not found in your Downloads folder - download it from the internal link first (see the wiki page), then re-run"
    }
    Copy-Item $dl $client
}

$pwfile = Join-Path $dir 'password.txt'
if (-not (Test-Path $pwfile)) {
    $pw = -join (1..2 | ForEach-Object { [guid]::NewGuid().ToString('N') })
    Set-Content -Path $pwfile -Value $pw -NoNewline -Encoding ascii
} else {
    Write-Host "   (reusing existing password in $pwfile)"
}
$env:KOPIA_PASSWORD = (Get-Content $pwfile -Raw).Trim()
$env:KOPIA_CHECK_FOR_UPDATES = 'false'

if (-not (Test-Path $config)) {
    Write-Host '== connecting to Google Drive (a browser window opens - sign in with your work account) =='
    Invoke-Kg repository create gdrive `
        --create-folder-name "kopia-backup-$env:COMPUTERNAME" `
        --client-credentials-file $client `
        --token-cache-file (Join-Path $dir 'token-cache.json')
} else {
    Write-Host '   (already connected, skipping)'
}

Write-Host '== backup policies: retention, compression, cache excludes =='
Invoke-Kg policy set --global `
    --compression=zstd `
    --keep-latest 3 --keep-daily 30 --keep-weekly 8 --keep-monthly 6 --keep-annual 0 `
    --add-ignore '.cache/' `
    --add-ignore '.thumbnails/'
# Profile snapshot: skip AppData (program caches/settings, churny and
# huge; your files live in Documents/Desktop/Pictures/Downloads etc.).
Invoke-Kg policy set $env:USERPROFILE `
    --ignore-file-errors=true `
    --add-ignore '/AppData/'

Write-Host '== choosing the nightly backup time =='
$schedFile = Join-Path $dir 'schedule.txt'
if ($env:BACKUP_WINDOW) {
    $w = Parse-BackupWindow $env:BACKUP_WINDOW
    $schedule = Pick-BackupTime $w[0] $w[1]
    Set-Content -Path $schedFile -Value $schedule -NoNewline -Encoding ascii
    Write-Host "   (BACKUP_WINDOW=$($env:BACKUP_WINDOW): picked new backup time $schedule)"
} else {
    $schedule = ''
    try { $schedule = (Get-Content $schedFile -Raw -ErrorAction Stop).Trim() } catch {}
    if ($schedule -match '^([01][0-9]|2[0-3]):[0-5][0-9]$') {
        Write-Host "   (keeping this machine's existing backup time $schedule)"
    } else {
        $schedule = Pick-BackupTime 1 5
        Set-Content -Path $schedFile -Value $schedule -NoNewline -Encoding ascii
        Write-Host "   (picked backup time $schedule in the default 01:00-05:00 window)"
    }
}
$bh = [int]$schedule.Substring(0, 2)
$bm = [int]$schedule.Substring(3, 2)
$vh = ($bh + 2) % 24

# Desktops (no battery) wake from sleep for the backup; BACKUP_WAKE=1/0
# overrides the detection.
if ($env:BACKUP_WAKE -eq '1') { $wakeToRun = $true }
elseif ($env:BACKUP_WAKE -eq '0') { $wakeToRun = $false }
else { $wakeToRun = [bool](-not (Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue)) }
if ($wakeToRun) { Write-Host '   (no battery detected: the PC will wake from sleep for the backup)' }
else { Write-Host '   (battery detected: no wake from sleep; the backup catches up when the PC is next awake)' }

Write-Host '== installing scheduled tasks (nightly backup, weekly verify) =='
Set-Content -Path (Join-Path $dir 'run-backup.ps1') -Encoding ascii -Value @'
$dir = Join-Path $env:LOCALAPPDATA 'kopia-gdrive'
$log = Join-Path $dir 'backup.log'
if ((Test-Path $log) -and ((Get-Item $log).Length -gt 5MB)) { Move-Item $log "$log.old" -Force }
$marker = Join-Path $dir 'run-now'
if (Test-Path $marker) {
    # setup started this run deliberately - no wait
    Remove-Item $marker -Force
} else {
    # Starting >60 min past the scheduled time means the PC was off or
    # asleep; wait a random 0-30 min so a fleet switched on together
    # (e.g. 9:00 at the office) doesn't upload in unison.
    $sched = ''
    try { $sched = (Get-Content (Join-Path $dir 'schedule.txt') -Raw -ErrorAction Stop).Trim() } catch {}
    if ($sched -match '^(\d{1,2}):(\d{2})$') {
        $now = Get-Date
        $late = ((($now.Hour * 60 + $now.Minute) - ([int]$Matches[1] * 60 + [int]$Matches[2])) + 1440) % 1440
        if ($late -gt 60) { Start-Sleep -Seconds (Get-Random -Maximum 1800) }
    }
}
$env:KOPIA_PASSWORD = (Get-Content (Join-Path $dir 'password.txt') -Raw).Trim()
$env:KOPIA_CHECK_FOR_UPDATES = 'false'
& (Join-Path $dir 'kopia-gdrive.exe') --config-file (Join-Path $dir 'repository.config') snapshot create $env:USERPROFILE *>> $log
exit $LASTEXITCODE
'@
Set-Content -Path (Join-Path $dir 'run-verify.ps1') -Encoding ascii -Value @'
$dir = Join-Path $env:LOCALAPPDATA 'kopia-gdrive'
$log = Join-Path $dir 'backup.log'
if ((Test-Path $log) -and ((Get-Item $log).Length -gt 5MB)) { Move-Item $log "$log.old" -Force }
$env:KOPIA_PASSWORD = (Get-Content (Join-Path $dir 'password.txt') -Raw).Trim()
$env:KOPIA_CHECK_FOR_UPDATES = 'false'
& (Join-Path $dir 'kopia-gdrive.exe') --config-file (Join-Path $dir 'repository.config') snapshot verify --verify-files-percent=10 *>> $log
exit $LASTEXITCODE
'@

$backupSettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 12) -MultipleInstances IgnoreNew -WakeToRun:$wakeToRun
$verifySettings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 12) -MultipleInstances IgnoreNew
$backupAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$dir\run-backup.ps1`""
$backupTrigger = New-ScheduledTaskTrigger -Daily -At ([datetime]::Today.AddHours($bh).AddMinutes($bm))
Register-ScheduledTask -TaskName 'kopia-gdrive backup' -Action $backupAction `
    -Trigger $backupTrigger -Settings $backupSettings -Force | Out-Null
$verifyAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$dir\run-verify.ps1`""
$verifyTrigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At ([datetime]::Today.AddHours($vh).AddMinutes($bm))
Register-ScheduledTask -TaskName 'kopia-gdrive verify' -Action $verifyAction `
    -Trigger $verifyTrigger -Settings $verifySettings -Force | Out-Null

Write-Host '== starting your first backup in the background =='
New-Item -ItemType File -Force -Path (Join-Path $dir 'run-now') | Out-Null
Start-ScheduledTask -TaskName 'kopia-gdrive backup'
Write-Host "   watch it with:  Get-Content `"$dir\backup.log`" -Wait"

Write-Host ''
Write-Host '=================================================================='
Write-Host (' Backups run nightly at {0} (verify Sundays at {1:d2}:{2:d2}).' -f $schedule, $vh, $bm)
Write-Host ' DONE. RECORD THIS PASSWORD SOMEWHERE SAFE - THERE IS NO RESET,'
Write-Host ' AND SEND A COPY TO IT (see the wiki page):'
Write-Host "   $env:KOPIA_PASSWORD"
Write-Host " (also stored in: $pwfile)"
Write-Host '=================================================================='
