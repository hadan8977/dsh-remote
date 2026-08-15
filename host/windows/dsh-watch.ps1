# dsh-remote - heartbeat watchdog (Windows host)
# Runs every 5 minutes via the DSH-remote-watch scheduled task.
# Task Scheduler already restarts a task whose process exits; this watchdog
# catches services that are alive but no longer answering, and restarts the
# task, with a 5-minute anti-restart-storm guard.
$ErrorActionPreference = 'SilentlyContinue'
$DIR = if ($env:DSH_REMOTE_DIR) { $env:DSH_REMOTE_DIR } else { Join-Path $env:USERPROFILE '.dsh-remote' }
$GUARD = Join-Path $env:TEMP 'dsh-watch.last-restart'
$WATCH_LOG = Join-Path $DIR 'watch.log'
$MIN_INTERVAL = 300

function Log($m) { "[$(Get-Date -Format s)] $m" | Out-File $WATCH_LOG -Append -Encoding utf8 }

$okDsh = $false; $okGw = $false
try { $null = Invoke-WebRequest -Uri 'http://127.0.0.1:3080/' -UseBasicParsing -TimeoutSec 10; $okDsh = $true } catch {}
try { $null = Invoke-WebRequest -Uri 'http://127.0.0.1:8080/__health' -UseBasicParsing -TimeoutSec 10; $okGw = $true } catch {}

function Restart-TaskGuarded($name) {
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  $last = 0
  if (Test-Path $GUARD) { try { $last = [long]((Get-Content $GUARD -Raw).Trim()) } catch {} }
  if (($now - $last) -lt $MIN_INTERVAL) {
    Log "$name is down but the guard interval has not elapsed; skipping (Task Scheduler restart settings may still recover it)"
    return
  }
  $now | Out-File $GUARD -Encoding ascii -NoNewline
  Log "$name is down; restarting"
  try { Restart-ScheduledTask -TaskName $name | Out-Null } catch { Log "restart failed: $($_.Exception.Message)" }
}

if ($okDsh -and $okGw) { exit 0 }
if (-not $okDsh) { Restart-TaskGuarded 'DSH-remote-web' }
if (-not $okGw) { Restart-TaskGuarded 'DSH-remote-gateway' }
exit 1
