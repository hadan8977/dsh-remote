# =============================================================================
# dsh-remote - Windows host installer (full edition)
#
# Same feature set as the Linux/macOS installers: DSH + security gateway +
# cloudflared tunnel + companion notification plugin + Task Scheduler services
# (auto-restart on failure) + 5-minute heartbeat watchdog + ops CLI.
#
# Usage (elevated PowerShell):
#   Set-ExecutionPolicy -Scope Process Bypass
#   Invoke-WebRequest https://raw.githubusercontent.com/hadan8977/dsh-remote/main/host/windows/install-windows.ps1 -OutFile install-windows.ps1
#   .\install-windows.ps1 -ApiKey sk-...            # optional: configure the key now
#   .\install-windows.ps1 -TunnelToken <token>      # optional: named tunnel
#
# Idempotent: re-run to upgrade or repair.
# =============================================================================
param(
  [string]$ApiKey = $env:DEEPSEEK_API_KEY,
  [string]$TunnelToken = '',
  [string]$PublicUrl = ''
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$DIR = if ($env:DSH_REMOTE_DIR) { $env:DSH_REMOTE_DIR } else { Join-Path $env:USERPROFILE '.dsh-remote' }
$SCRIPT_DIR = Split-Path -Parent $MyInvocation.MyCommand.Path
$ROOT = Split-Path -Parent (Split-Path -Parent $SCRIPT_DIR)
$RAW = 'https://raw.githubusercontent.com/hadan8977/dsh-remote/main'
$PACKAGE = '@deepseek-ai/dsh'

function Say($m) { Write-Host "[dsh-remote] $m" -ForegroundColor Blue }
function Ok($m)  { Write-Host "[dsh-remote] + $m" -ForegroundColor Green }
function Warn($m){ Write-Host "[dsh-remote] ! $m" -ForegroundColor Yellow }
function Die($m) { Write-Host "[dsh-remote] x $m" -ForegroundColor Red; exit 1 }

function Fetch($rel, $dest) {
  $local = Join-Path $ROOT ($rel -replace '/', '\')
  if (Test-Path $local) { Copy-Item $local $dest -Force }
  else { Invoke-WebRequest -Uri "$RAW/$rel" -OutFile $dest -UseBasicParsing }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Die 'Run this script in an elevated PowerShell (Run as Administrator).' }

# ---- 1. Node.js ----
if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
  Say 'Node.js not found - installing via winget ...'
  winget install OpenJS.NodeJS.LTS --silent --accept-package-agreements --accept-source-agreements | Out-Null
  $env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')
}
if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Die 'Node.js still missing - install Node 20+ manually and re-run.' }
Ok "Node.js: $(node --version)"

# ---- 2. DeepSeek Harness + pnpm ----
if (-not (Get-Command dsh -ErrorAction SilentlyContinue)) {
  Say 'Installing DeepSeek Harness ...'
  npm install -g --no-fund --no-audit $PACKAGE | Out-Null
  $env:Path = [Environment]::GetEnvironmentVariable('Path','Machine') + ';' + [Environment]::GetEnvironmentVariable('Path','User')
}
if (-not (Get-Command pnpm -ErrorAction SilentlyContinue)) { npm install -g --no-fund --no-audit pnpm | Out-Null }
Ok 'DeepSeek Harness ready'

# ---- 3. Directories & files ----
New-Item -ItemType Directory -Path "$DIR\codes","$DIR\dsh-home","$DIR\plugin\lib","$DIR\backups" -Force | Out-Null
if (-not (Test-Path "$DIR\session-epoch")) { '1' | Out-File "$DIR\session-epoch" -Encoding ascii }
Fetch 'server/gateway.js'          "$DIR\gateway.js"
Fetch 'plugin/package.json'        "$DIR\plugin\package.json"
Fetch 'plugin/lib/index.js'        "$DIR\plugin\lib\index.js"
Fetch 'host/windows/dsh-remote.ps1' "$DIR\dsh-remote.ps1"
Fetch 'host/windows/dsh-watch.ps1'  "$DIR\dsh-watch.ps1"
# Make the install dir discoverable for the gateway/tasks
[Environment]::SetEnvironmentVariable('DSH_REMOTE_DIR', $DIR, 'User')
$env:DSH_REMOTE_DIR = $DIR
Ok "files staged under $DIR"

# ---- 4. cloudflared ----
if (-not (Test-Path "$DIR\cloudflared.exe")) {
  Say 'Downloading cloudflared ...'
  $zip = Join-Path $env:TEMP 'cloudflared.zip'
  Invoke-WebRequest -Uri 'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.zip' -OutFile $zip -UseBasicParsing
  Expand-Archive -Path $zip -DestinationPath (Join-Path $env:TEMP 'cloudflared') -Force
  Copy-Item (Join-Path $env:TEMP 'cloudflared\cloudflared.exe') "$DIR\cloudflared.exe" -Force
}
Ok 'cloudflared ready'

# ---- 5. Task Scheduler services (start at logon, restart on failure) ----
# cmd wrappers keep env vars and log redirection simple
$webCmd = "@echo off`r`nset DSH_HOME=%~dp0dsh-home`r`ndsh --profile web >> ""%~dp0web.log"" 2>&1`r`n"
$gwCmd  = "@echo off`r`nset DSH_REMOTE_DIR=%~dp0..`r`nnode ""%~dp0gateway.js"" >> ""%~dp0gateway.log"" 2>&1`r`n"
$tunArgs = if ($TunnelToken) { "tunnel --no-autoupdate run --token $TunnelToken" } else { 'tunnel --no-autoupdate --url http://127.0.0.1:8080' }
$tunCmd = "@echo off`r`n`"%~dp0cloudflared.exe`" $tunArgs --logfile `"%~dp0cloudflared.log`" >> ""%~dp0tunnel.log"" 2>&1`r`n"
Set-Content -Path "$DIR\web.cmd"     -Value $webCmd -Encoding ascii
Set-Content -Path "$DIR\gateway.cmd" -Value $gwCmd  -Encoding ascii
Set-Content -Path "$DIR\tunnel.cmd"  -Value $tunCmd -Encoding ascii

function New-DshTask($name, $cmdFile) {
  $action   = New-ScheduledTaskAction -Execute 'cmd.exe' -Argument "/c `"$cmdFile`""
  $trigger  = New-ScheduledTaskTrigger -AtLogOn
  $settings = New-ScheduledTaskSettingsSet -RestartCount 9999 -RestartInterval (New-TimeSpan -Minutes 1) `
                -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
  $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
  Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force | Out-Null
  Start-ScheduledTask -TaskName $name
  Say "task registered and started: $name"
}
New-DshTask 'DSH-remote-web'     "$DIR\web.cmd"
New-DshTask 'DSH-remote-gateway' "$DIR\gateway.cmd"
New-DshTask 'DSH-remote-tunnel'  "$DIR\tunnel.cmd"

# watchdog: every 5 minutes
$watchAction  = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$DIR\dsh-watch.ps1`""
$watchTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 5)
$watchSettings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
$watchPrincipal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName 'DSH-remote-watch' -Action $watchAction -Trigger $watchTrigger -Settings $watchSettings -Principal $watchPrincipal -Force | Out-Null
Start-ScheduledTask -TaskName 'DSH-remote-watch'
Ok 'watchdog task registered (every 5 minutes)'

# ---- 6. Companion notification plugin ----
Say 'Installing the companion notification plugin ...'
$env:DSH_HOME = "$DIR\dsh-home"
try {
  dsh plugin --profile web add "file:$DIR\plugin" 2>&1 | Out-Null
  $patchFile = "$DIR\dsh-home\profiles\web\cordis.patch.yml"
  if ((Test-Path $patchFile) -and -not (Select-String -Path $patchFile -Pattern 'dsh-remote-plugin' -Quiet)) {
    Add-Content -Path $patchFile -Value "`n# dsh-remote companion (auto)`n- id: dsh-remote-plugin`n  name: dsh-remote-plugin`n" -Encoding utf8
  }
  Ok 'companion plugin installed (task done/blocked -> phone push)'
} catch { Warn 'plugin install failed (non-fatal; the core stack works without it)' }
Remove-Item Env:\DSH_HOME -ErrorAction SilentlyContinue

# ---- 7. DeepSeek API Key (zero-config for the phone) ----
if (-not $ApiKey -and [Environment]::UserInteractive) {
  $secure = Read-Host 'DeepSeek API Key (enter to skip; configure later in Settings -> Models)' -AsSecureString
  if ($secure) { $ApiKey = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)) }
}
if ($ApiKey) {
  Say 'Writing and verifying the API Key ...'
  $deadline = (Get-Date).AddSeconds(45)
  $ready = $false
  while ((Get-Date) -lt $deadline -and -not $ready) {
    try { $null = Invoke-WebRequest -Uri 'http://127.0.0.1:3080/' -UseBasicParsing -TimeoutSec 3; $ready = $true } catch { Start-Sleep -Seconds 3 }
  }
  if ($ready) {
    try {
      $body = @{ type = 'client-request'; rpcId = 'dsh-remote-setup'; method = 'credentials.set'; payload = @{ ref = 'DEEPSEEK_API_KEY'; value = $ApiKey } } | ConvertTo-Json -Depth 4
      $resp = Invoke-RestMethod -Uri 'http://127.0.0.1:3080/api/credentials.set' -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 20
      if ($resp.ok) { Ok "API Key stored ($($ApiKey.Substring(0,4))...$($ApiKey.Substring($ApiKey.Length-4))) - scan and chat, zero setup" }
      else { Warn 'API Key write not confirmed - set it later in Settings -> Models.' }
    } catch { Warn 'API Key write failed - set it later in Settings -> Models.' }
  } else { Warn 'DSH not responding yet - set the key later in Settings -> Models.' }
} else {
  Say 'Skipped the API Key; set it later in Settings -> Models.'
}

# ---- 8. Tunnel URL ----
$url = ''
if ($PublicUrl) {
  $url = $PublicUrl
  $url | Out-File "$DIR\url.txt" -Encoding ascii
} elseif (-not $TunnelToken) {
  Say 'Waiting for the tunnel URL (first time ~15-30s) ...'
  for ($i = 0; $i -lt 20 -and -not $url; $i++) {
    if (Test-Path "$DIR\cloudflared.log") {
      $m = Select-String -Path "$DIR\cloudflared.log" -Pattern 'https://[a-z0-9-]*\.trycloudflare\.com' | Select-Object -Last 1
      if ($m) { $url = $m.Matches[0].Value }
    }
    if (-not $url) { Start-Sleep -Seconds 3 }
  }
  if ($url) { $url | Out-File "$DIR\url.txt" -Encoding ascii }
}

Write-Host "`n=============================================================" -ForegroundColor Green
Write-Host '  dsh-remote (Windows host) - ready' -ForegroundColor Green
if ($url) { Write-Host "  URL:        $url" -ForegroundColor Blue }
elseif ($TunnelToken) { Write-Host '  URL:        named tunnel (check the Cloudflare dashboard)' -ForegroundColor Blue }
Write-Host '  Pair a device:  powershell -File dsh-remote.ps1 pair   (in an elevated PowerShell)' -ForegroundColor Yellow
Write-Host '  Ops:            dsh-remote.ps1 doctor | health | logs | update | backup' -ForegroundColor Yellow
Write-Host "  Logs:           $DIR\cloudflared.log / web.log / gateway.log" -ForegroundColor Gray
Write-Host "`n  Clients (iPhone / iPad / Android / Mac / Windows browsers):" -ForegroundColor Gray
Write-Host '    scan -> auto pair -> enter DSH -> Add to Home Screen. Zero installs.' -ForegroundColor Gray
Write-Host '=============================================================' -ForegroundColor Green
