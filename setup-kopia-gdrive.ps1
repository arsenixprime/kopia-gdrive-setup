# Per-user kopia-gdrive backup setup for Windows 10/11 (x64).
#
# Usage: save your OAuth client as Downloads\client.json, then paste
# this into PowerShell (Start menu -> type "powershell" -> Enter):
#   irm https://github.com/arsenixprime/kopia-gdrive-setup/releases/latest/download/setup-kopia-gdrive.ps1 | iex
#
# Sets up: encrypted kopia backup of your user profile to Google Drive,
# daily at 13:00 local time via Task Scheduler (catches up if the PC was
# off), plus a weekly 10% verification on Sundays. Everything lives
# under %LOCALAPPDATA%\kopia-gdrive — no administrator rights needed.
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

Write-Host '== installing scheduled tasks (daily backup, weekly verify) =='
Set-Content -Path (Join-Path $dir 'run-backup.ps1') -Encoding ascii -Value @'
$dir = Join-Path $env:LOCALAPPDATA 'kopia-gdrive'
$log = Join-Path $dir 'backup.log'
if ((Test-Path $log) -and ((Get-Item $log).Length -gt 5MB)) { Move-Item $log "$log.old" -Force }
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

$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -RunOnlyIfNetworkAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Hours 12) -MultipleInstances IgnoreNew
$backupAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$dir\run-backup.ps1`""
$backupTrigger = New-ScheduledTaskTrigger -Daily -At 13:00 -RandomDelay (New-TimeSpan -Minutes 30)
Register-ScheduledTask -TaskName 'kopia-gdrive backup' -Action $backupAction `
    -Trigger $backupTrigger -Settings $settings -Force | Out-Null
$verifyAction = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$dir\run-verify.ps1`""
$verifyTrigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At 14:00 -RandomDelay (New-TimeSpan -Minutes 30)
Register-ScheduledTask -TaskName 'kopia-gdrive verify' -Action $verifyAction `
    -Trigger $verifyTrigger -Settings $settings -Force | Out-Null

Write-Host '== starting your first backup in the background =='
Start-ScheduledTask -TaskName 'kopia-gdrive backup'
Write-Host "   watch it with:  Get-Content `"$dir\backup.log`" -Wait"

Write-Host ''
Write-Host '=================================================================='
Write-Host ' DONE. RECORD THIS PASSWORD SOMEWHERE SAFE - THERE IS NO RESET,'
Write-Host ' AND SEND A COPY TO IT (see the wiki page):'
Write-Host "   $env:KOPIA_PASSWORD"
Write-Host " (also stored in: $pwfile)"
Write-Host '=================================================================='
