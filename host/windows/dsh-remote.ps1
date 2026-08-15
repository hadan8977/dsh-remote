# dsh-remote - DeepSeek Harness remote-access ops CLI (Windows host)
# Same operations as the Linux/macOS CLI, backed by Task Scheduler.
#
# Usage (elevated PowerShell):
#   powershell -File dsh-remote.ps1 <command> [args]
#   pair | devices | devices revoke <id|name|all> | revoke | url
#   status | health | doctor | logs | logs-tunnel
#   notify-config set/show | notify test | update | rollback | backup
#   kit-version | dsh-reload | restart | start | stop | uninstall
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

$DIR = if ($env:DSH_REMOTE_DIR) { $env:DSH_REMOTE_DIR } else { Join-Path $env:USERPROFILE '.dsh-remote' }
$URL_FILE     = Join-Path $DIR 'url.txt'
$CODES_DIR    = Join-Path $DIR 'codes'
$EPOCH_FILE   = Join-Path $DIR 'session-epoch'
$CF_LOG       = Join-Path $DIR 'cloudflared.log'
$WEB_LOG      = Join-Path $DIR 'web.log'
$DEVICES_FILE = Join-Path $DIR 'devices.json'
$AUDIT_FILE   = Join-Path $DIR 'audit.log'
$NOTIFY_FILE  = Join-Path $DIR 'notify.json'
$PREV_VER     = Join-Path $DIR 'prev-version'
$PACKAGE      = '@deepseek-ai/dsh'

function Say($m) { Write-Host "[dsh-remote] $m" -ForegroundColor Blue }
function Die($m) { Write-Host "[dsh-remote] x $m" -ForegroundColor Red; exit 1 }
function IsAdmin {
  ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function NeedRoot { if (-not (IsAdmin)) { Die 'Run this in an elevated PowerShell.' } }
function TaskExists($name) { [bool](Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) }
function TaskRestart($name) {
  if (TaskExists $name) { Restart-ScheduledTask -TaskName $name | Out-Null }
  else { Die "task $name not found - re-run the installer." }
}
function TaskStart($name) {
  if (TaskExists $name) { Start-ScheduledTask -TaskName $name | Out-Null }
}

function Get-CurrentUrl {
  if (Test-Path $CF_LOG) {
    $m = Select-String -Path $CF_LOG -Pattern 'https://[a-z0-9-]*\.trycloudflare\.com' | Select-Object -Last 1
    if ($m) { $m.Matches[0].Value | Out-File $URL_FILE -Encoding ascii }
  }
  if (Test-Path $URL_FILE) { return (Get-Content $URL_FILE -Raw).Trim() }
  return ''
}

# --------------------------------------------------------------- QR code ------
# Byte mode, ECC level L, mask 0, versions 1-6 (up to 134 bytes). Self-contained.
$script:QR_EXP = New-Object int[] 512
$script:QR_LOG = New-Object int[] 256
$script:QR_EXP[0] = 1
for ($i = 1; $i -lt 256; $i++) {
  $v = $script:QR_EXP[$i-1] * 2
  if ($v -ge 256) { $v = $v -bxor 0x11D }
  $script:QR_EXP[$i] = $v
  $script:QR_LOG[$v] = $i
}
for ($i = 256; $i -lt 512; $i++) { $script:QR_EXP[$i] = $script:QR_EXP[$i-255] }
function GfMul($a, $b) { if ($a -eq 0 -or $b -eq 0) { return 0 } else { return $script:QR_EXP[$script:QR_LOG[$a] + $script:QR_LOG[$b]] } }

function Get-QrGenerator([int]$degree) {
  $g = New-Object 'System.Collections.Generic.List[int]'
  $g.Add(1)
  for ($i = 0; $i -lt $degree; $i++) {
    $ng = New-Object 'System.Collections.Generic.List[int]'
    for ($j = 0; $j -le $g.Count; $j++) { $ng.Add(0) }
    for ($j = 0; $j -lt $g.Count; $j++) {
      $ng[$j]     = $ng[$j] -bxor $g[$j]
      $ng[$j + 1] = $ng[$j + 1] -bxor (GfMul $g[$j] $script:QR_EXP[$i])
    }
    $g = $ng
  }
  return ,$g.ToArray()
}

function Get-QrEcc([byte[]]$data, [int]$degree, [int[]]$gen) {
  $msg = New-Object int[] ($data.Count + $degree)
  for ($i = 0; $i -lt $data.Count; $i++) { $msg[$i] = $data[$i] }
  for ($i = 0; $i -lt $data.Count; $i++) {
    $f = $msg[$i]
    if ($f -ne 0) {
      for ($j = 0; $j -le $degree; $j++) { $msg[$i + $j] = $msg[$i + $j] -bxor (GfMul $gen[$j] $f) }
    }
  }
  $ecc = New-Object byte[] $degree
  for ($i = 0; $i -lt $degree; $i++) { $ecc[$i] = [byte]$msg[$data.Count + $i] }
  return ,$ecc
}

function Get-QrCodewords([byte[]]$data, [int]$version) {
  $dataCw  = @(19,34,55,80,108,136)[$version-1]
  $eccPer  = @(7,10,15,20,26,18)[$version-1]
  $nBlocks = @(1,1,1,1,1,2)[$version-1]
  $bits = New-Object 'System.Collections.Generic.List[bool]'
  foreach ($m in @($false,$true,$false,$false)) { $bits.Add($m) }   # mode 0100
  $len = $data.Count
  for ($i = 7; $i -ge 0; $i--) { $bits.Add((($len -shr $i) -band 1) -eq 1) }
  foreach ($b in $data) { for ($i = 7; $i -ge 0; $i--) { $bits.Add((($b -shr $i) -band 1) -eq 1) } }
  $capBits = $dataCw * 8
  $t = [Math]::Min(4, $capBits - $bits.Count)
  for ($i = 0; $i -lt $t; $i++) { $bits.Add($false) }
  while (($bits.Count % 8) -ne 0) { $bits.Add($false) }
  $padLow = $true   # 0xEC then 0x11
  while ($bits.Count -lt $capBits) {
    $pv = if ($padLow) { 0xEC } else { 0x11 }
    for ($i = 7; $i -ge 0; $i--) { $bits.Add((($pv -shr $i) -band 1) -eq 1) }
    $padLow = -not $padLow
  }
  $full = New-Object byte[] $dataCw
  for ($i = 0; $i -lt $dataCw; $i++) {
    $b = 0
    for ($j = 0; $j -lt 8; $j++) { if ($bits[$i * 8 + $j]) { $b = $b -bor (1 -shl (7 - $j)) } }
    $full[$i] = [byte]$b
  }
  $perBlock = [int]($dataCw / $nBlocks)
  $gen = Get-QrGenerator $eccPer
  $dataBlocks = New-Object 'System.Collections.Generic.List[byte[]]'
  $eccBlocks  = New-Object 'System.Collections.Generic.List[byte[]]'
  for ($b = 0; $b -lt $nBlocks; $b++) {
    $chunk = New-Object byte[] $perBlock
    [Array]::Copy($full, $b * $perBlock, $chunk, 0, $perBlock)
    $dataBlocks.Add($chunk)
    $eccBlocks.Add((Get-QrEcc $chunk $eccPer $gen))
  }
  $out = New-Object 'System.Collections.Generic.List[byte]'
  for ($i = 0; $i -lt $perBlock; $i++) { for ($b = 0; $b -lt $nBlocks; $b++) { $out.Add($dataBlocks[$b][$i]) } }
  for ($i = 0; $i -lt $eccPer; $i++)   { for ($b = 0; $b -lt $nBlocks; $b++) { $out.Add($eccBlocks[$b][$i]) } }
  return ,$out.ToArray()
}

function New-QrMatrix([string]$text) {
  $data = [System.Text.Encoding]::UTF8.GetBytes($text)
  $caps = @(17,32,53,78,106,134)
  $version = 0
  for ($v = 1; $v -le 6; $v++) { if ($data.Count -le $caps[$v-1]) { $version = $v; break } }
  if ($version -eq 0) { throw 'QR text too long (max 134 bytes)' }
  $size = 17 + 4 * $version
  $mod = New-Object 'bool[,]' $size, $size
  $res = New-Object 'bool[,]' $size, $size
  # finder patterns + separators
  foreach ($c0 in @(0, ($size - 7))) {
    foreach ($r0 in @(0, ($size - 7))) {
      for ($r = -1; $r -le 7; $r++) {
        for ($c = -1; $c -le 7; $c++) {
          $rr = $r0 + $r; $cc = $c0 + $c
          if ($rr -lt 0 -or $cc -lt 0 -or $rr -ge $size -or $cc -ge $size) { continue }
          $mod[$rr,$cc] = ($r -ge 0 -and $r -le 6 -and $c -ge 0 -and $c -le 6 -and ($r -eq 0 -or $r -eq 6 -or $c -eq 0 -or $c -eq 6 -or ($r -ge 2 -and $r -le 4 -and $c -ge 2 -and $c -le 4)))
          $res[$rr,$cc] = $true
        }
      }
    }
  }
  # timing patterns
  for ($i = 8; $i -le $size - 9; $i++) {
    $mod[6,$i] = ($i % 2) -eq 0; $res[6,$i] = $true
    $mod[$i,6] = ($i % 2) -eq 0; $res[$i,6] = $true
  }
  # alignment pattern (single, bottom-right - versions 2..6)
  if ($version -ge 2) {
    $ac = $size - 7
    for ($dr = 0; $dr -le 4; $dr++) {
      for ($dc = 0; $dc -le 4; $dc++) {
        $mod[($ac + $dr - 2), ($ac + $dc - 2)] = ($dr -eq 0 -or $dr -eq 4 -or $dc -eq 0 -or $dc -eq 4 -or ($dr -eq 2 -and $dc -eq 2))
        $res[($ac + $dr - 2), ($ac + $dc - 2)] = $true
      }
    }
  }
  # dark module
  $mod[($size - 8), 8] = $true; $res[($size - 8), 8] = $true
  # format info: ECC L + mask 0 => 0b111011111000100 (0x77C4)
  $fmt = 0x77C4
  $fb = New-Object bool[] 15
  for ($i = 0; $i -lt 15; $i++) { $fb[$i] = (($fmt -shr $i) -band 1) -eq 1 }
  $pos1 = @(@(8,0),@(8,1),@(8,2),@(8,3),@(8,4),@(8,5),@(8,7),@(8,8),@(7,8),@(5,8),@(4,8),@(3,8),@(2,8),@(1,8),@(0,8))
  for ($i = 0; $i -lt 15; $i++) { $mod[$pos1[$i][0], $pos1[$i][1]] = $fb[$i]; $res[$pos1[$i][0], $pos1[$i][1]] = $true }
  for ($i = 0; $i -lt 8; $i++)  { $mod[($size - 1 - $i), 8] = $fb[$i]; $res[($size - 1 - $i), 8] = $true }
  for ($i = 8; $i -lt 15; $i++) { $mod[8, ($size - 15 + $i)] = $fb[$i]; $res[8, ($size - 15 + $i)] = $true }
  # data placement (zigzag, mask 0)
  $cw = Get-QrCodewords $data $version
  $bits = New-Object 'System.Collections.Generic.List[bool]'
  foreach ($b in $cw) { for ($i = 7; $i -ge 0; $i--) { $bits.Add((($b -shr $i) -band 1) -eq 1) } }
  $bi = 0
  $up = $true
  for ($col = $size - 1; $col -gt 0; $col -= 2) {
    if ($col -eq 6) { $col = 5 }
    $r = if ($up) { $size - 1 } else { 0 }
    $step = if ($up) { -1 } else { 1 }
    for ($k = 0; $k -lt $size; $k++) {
      foreach ($c in @($col, ($col - 1))) {
        if ($res[$r, $c]) { continue }
        $bit = $false
        if ($bi -lt $bits.Count) { $bit = $bits[$bi]; $bi++ }
        if ((($r + $c) % 2) -eq 0) { $bit = -not $bit }
        $mod[$r, $c] = $bit
      }
      $r += $step
    }
    $up = -not $up
  }
  return [pscustomobject]@{ Size = $size; Module = $mod }
}

function Show-Qr([string]$text) {
  # dark cell composed at runtime (keeps this file pure ASCII for Windows PowerShell 5.1)
  $QR_DARK = ([string][char]0x2588) + ([string][char]0x2588)
  $qr = New-QrMatrix $text
  $size = $qr.Size
  $mod = $qr.Module
  $sb = New-Object System.Text.StringBuilder
  [void]$sb.AppendLine('')
  for ($r = 0; $r -lt $size + 4; $r++) {
    for ($c = 0; $c -lt $size + 4; $c++) {
      $dark = $false
      if ($r -ge 2 -and $c -ge 2 -and $r -lt $size + 2 -and $c -lt $size + 2) { $dark = $mod[($r - 2), ($c - 2)] }
      [void]$sb.Append($(if ($dark) { $QR_DARK } else { '  ' }))
    }
    [void]$sb.AppendLine('')
  }
  Write-Host $sb.ToString()
}

# ------------------------------------------------------------- connection ----
function Gen-Code {
  $alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'
  -join (1..8 | ForEach-Object { $alphabet[(Get-Random -Maximum 32)] })
}
function Write-CodeFile([string]$code, [long]$expMs) {
  New-Item -ItemType Directory -Path $CODES_DIR -Force | Out-Null
  $sha = [System.Security.Cryptography.SHA256]::Create()
  $hash = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($code)) | ForEach-Object { $_.ToString('x2') })
  "$expMs" | Out-File (Join-Path $CODES_DIR "$hash.code") -Encoding ascii -NoNewline
}
function Read-JsonFile($path, $default) {
  if (Test-Path $path) { return (Get-Content $path -Raw | ConvertFrom-Json) }
  return $default
}

function Invoke-Pair([string]$label = 'New device') {
  NeedRoot
  $url = Get-CurrentUrl
  if (-not $url) { Die 'no URL yet - check the DSH-remote-tunnel task.' }
  $code = Gen-Code
  $exp = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 600000
  Write-CodeFile $code $exp
  $grouped = $code.Substring(0,4) + '-' + $code.Substring(4,4)
  $full = "$url`?code=$code&label=$label"
  Write-Host "Pairing code: $grouped   (device: $label, valid 10 minutes, single use)" -ForegroundColor Yellow
  Write-Host "URL:          $url" -ForegroundColor Blue
  Show-Qr $full
  Write-Host 'Scan with the phone to auto-pair; computers open the URL and type the code.' -ForegroundColor Gray
}

function Invoke-Devices([string]$op = '', [string]$target = '') {
  NeedRoot
  $list = Read-JsonFile $DEVICES_FILE @()
  if ($op -eq 'revoke') {
    if (-not $target) { Die 'usage: dsh-remote.ps1 devices revoke <id|name|all>' }
    $hit = 0
    foreach ($d in $list) {
      if ($target -eq 'all' -or $d.id -eq $target -or $d.label -eq $target) { $d.active = $false; $hit++ }
    }
    ConvertTo-Json -InputObject @($list) -Depth 4 | Set-Content $DEVICES_FILE -Encoding utf8
    Write-Host "Revoked $hit device(s)" $(if ($hit -eq 0) { '(no match - run dsh-remote.ps1 devices first)' })
    return
  }
  if ($list.Count -eq 0) { Write-Host 'No paired devices yet.'; return }
  foreach ($d in $list) {
    $state = if ($d.active) { 'active' } else { 'revoked' }
    Write-Host "  $state  $($d.label)  (id=$($d.id), last seen $([DateTimeOffset]::FromUnixTimeMilliseconds([long]$d.lastSeen).ToLocalTime()))"
  }
}

function Invoke-Revoke {
  NeedRoot
  [string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds() | Out-File $EPOCH_FILE -Encoding ascii -NoNewline
  $list = Read-JsonFile $DEVICES_FILE @()
  foreach ($d in $list) { $d.active = $false }
  ConvertTo-Json -InputObject @($list) -Depth 4 | Set-Content $DEVICES_FILE -Encoding utf8
  Write-Host 'All device sessions revoked. Re-pair with: dsh-remote.ps1 pair'
}

function Invoke-Url([string]$qrFlag = '') {
  $url = Get-CurrentUrl
  if (-not $url) { Die 'no URL recorded yet - check the DSH-remote-tunnel task.' }
  Write-Host $url
  if ($qrFlag -eq '--qr') { Show-Qr $url }
}

# ------------------------------------------------------------- diagnostics ----
function Invoke-Health {
  $rc = 0
  try { $null = Invoke-WebRequest -Uri 'http://127.0.0.1:3080/' -UseBasicParsing -TimeoutSec 10; Write-Host 'DSH:         ok (127.0.0.1:3080)' }
  catch { Write-Host 'DSH:         down (try: dsh-remote.ps1 logs)' -ForegroundColor Red; $rc = 1 }
  try { $null = Invoke-WebRequest -Uri 'http://127.0.0.1:8080/__health' -UseBasicParsing -TimeoutSec 10; Write-Host 'Gateway:     ok (127.0.0.1:8080)' }
  catch { Write-Host 'Gateway:     down (try: dsh-remote.ps1 restart)' -ForegroundColor Red; $rc = 1 }
  $url = Get-CurrentUrl
  if ($url) {
    try { $null = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 15; Write-Host "Remote URL:  ok ($url)" }
    catch { Write-Host 'Remote URL:  unreachable' -ForegroundColor Red; $rc = 1 }
  }
  if ((IsAdmin) -and $url) {
    $code = Gen-Code
    Write-CodeFile $code ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 60000)
    try {
      $r = Invoke-WebRequest -Uri "http://127.0.0.1:8080/?code=$code" -UseBasicParsing -MaximumRedirection 5 -TimeoutSec 20
      Write-Host 'Pairing:     ok (scan -> gateway -> DSH end to end)'
    } catch { Write-Host 'Pairing:     broken' -ForegroundColor Red; $rc = 1 }
  }
  return $rc
}

function Invoke-Status {
  foreach ($t in 'DSH-remote-web','DSH-remote-gateway','DSH-remote-tunnel','DSH-remote-watch') {
    $state = if (TaskExists $t) { (Get-ScheduledTask -TaskName $t).State } else { 'missing' }
    Write-Host "  $t : $state"
  }
  Write-Host ''
  $null = Invoke-Health
}

function Invoke-Doctor {
  NeedRoot
  $script:docPass = 0; $script:docFail = 0
  function Check($label, [scriptblock]$sb) {
    try { $null = & $sb; Write-Host "  [+] $label"; $script:docPass++ }
    catch { Write-Host "  [x] $label"; $script:docFail++ }
  }
  Write-Host '== Versions =='
  $dshV = if (Get-Command dsh -ErrorAction SilentlyContinue) { (dsh --version) } else { 'missing' }
  Write-Host "  suite: unknown  DSH: $dshV  Node: $(node -v)"
  Write-Host '== Services =='
  Check 'DSH-remote-web task'     { if (-not (TaskExists 'DSH-remote-web')) { throw 'missing' } }
  Check 'DSH-remote-gateway task' { if (-not (TaskExists 'DSH-remote-gateway')) { throw 'missing' } }
  Check 'DSH-remote-tunnel task'  { if (-not (TaskExists 'DSH-remote-tunnel')) { throw 'missing' } }
  Check 'DSH-remote-watch task'   { if (-not (TaskExists 'DSH-remote-watch')) { throw 'missing' } }
  Write-Host '== Ports & path =='
  Check 'DSH on 3080'        { $null = Invoke-WebRequest -Uri 'http://127.0.0.1:3080/' -UseBasicParsing -TimeoutSec 5 }
  Check 'gateway on 8080'    { $null = Invoke-WebRequest -Uri 'http://127.0.0.1:8080/__health' -UseBasicParsing -TimeoutSec 5 }
  $url = Get-CurrentUrl
  if ($url) { Check "remote URL ($url)" { $null = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 15 } }
  else { Write-Host '  [x] remote URL unknown'; $script:docFail++ }
  Write-Host '== Data & safety =='
  Check 'session data dir exists' { if (-not (Test-Path "$DIR\dsh-home")) { throw 'missing' } }
  Check 'device records exist'    { if (-not (Test-Path $DEVICES_FILE)) { throw 'missing' } }
  Check 'audit log exists'        { if (-not (Test-Path $AUDIT_FILE)) { throw 'missing' } }
  Check 'backups dir exists'      { if (-not (Test-Path "$DIR\backups")) { throw 'missing' } }
  Write-Host ''
  Write-Host "Result: $script:docPass passed, $script:docFail failed"
  if ($script:docFail -gt 0) { exit 1 }
}

function Invoke-Logs([string]$n = '200') {
  if ($n -notmatch '^\d+$') { $n = '200' }
  if (Test-Path $WEB_LOG) { Get-Content $WEB_LOG -Tail ([int]$n) } else { Write-Host "No DSH log yet ($WEB_LOG)" }
}
function Invoke-LogsTunnel {
  if (Test-Path $CF_LOG) { Get-Content $CF_LOG -Tail 100 } else { Write-Host 'No tunnel log yet' }
}

# ------------------------------------------------------------- notifications --
function Get-NotifyCfg {
  if (Test-Path $NOTIFY_FILE) { return (Get-Content $NOTIFY_FILE -Raw | ConvertFrom-Json) }
  return [pscustomobject]@{}
}
function Send-Notify([string]$channel, [string]$title, [string]$body) {
  $cfg = Get-NotifyCfg
  try {
    switch ($channel) {
      'bark' {
        if (-not $cfg.bark) { return $false }
        $base = if ($cfg.bark -like 'http*') { $cfg.bark.TrimEnd('/') } else { "https://api.day.app/$($cfg.bark)" }
        $null = Invoke-WebRequest -Uri "$base/$([uri]::EscapeDataString($title))/$([uri]::EscapeDataString($body))" -Method Post -UseBasicParsing -TimeoutSec 10
        return $true
      }
      'serverchan' {
        if (-not $cfg.serverchan) { return $false }
        $null = Invoke-WebRequest -Uri "https://sctapi.ftqq.com/$($cfg.serverchan).send" -Method Post -Body @{ title = $title; desp = $body } -UseBasicParsing -TimeoutSec 10
        return $true
      }
      'telegram' {
        if (-not $cfg.telegram.botToken -or -not $cfg.telegram.chatId) { return $false }
        $null = Invoke-WebRequest -Uri "https://api.telegram.org/bot$($cfg.telegram.botToken)/sendMessage" -Method Post -Body @{ chat_id = $cfg.telegram.chatId; text = "$title`n$body" } -UseBasicParsing -TimeoutSec 10
        return $true
      }
      'webhook' {
        if (-not $cfg.webhook) { return $false }
        $null = Invoke-WebRequest -Uri $cfg.webhook -Method Post -ContentType 'application/json' -Body (@{ title = $title; body = $body; ts = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() } | ConvertTo-Json) -UseBasicParsing -TimeoutSec 10
        return $true
      }
    }
  } catch { return $false }
  return $false
}
function Invoke-NotifyConfig([string]$op = '', [string[]]$rest = @()) {
  NeedRoot
  if ($op -eq 'show') {
    $cfg = Get-NotifyCfg
    $mask = { param($s) if ($s) { $s.Substring(0,[Math]::Min(4,$s.Length)) + '...' + $s.Substring($s.Length-4) } else { '(unset)' } }
    Write-Host "Bark:       $(& $mask $cfg.bark)"
    Write-Host "ServerChan: $(& $mask $cfg.serverchan)"
    Write-Host "Telegram:   $(& $mask $cfg.telegram.botToken)  chat=$($cfg.telegram.chatId)"
    Write-Host "Webhook:    $(& $mask $cfg.webhook)"
    return
  }
  if ($op -ne 'set') { Die 'usage: dsh-remote.ps1 notify-config set --bark <URL> [--serverchan <KEY>] [--telegram-bot <T> --telegram-chat <ID>] [--webhook <URL>]' }
  $cfg = Get-NotifyCfg
  $botTok = $null; $chatId = $null
  for ($i = 0; $i -lt $rest.Count; $i++) {
    switch ($rest[$i]) {
      '--bark'          { $cfg | Add-Member -NotePropertyName bark -NotePropertyValue $rest[$i+1] -Force; $i++ }
      '--serverchan'    { $cfg | Add-Member -NotePropertyName serverchan -NotePropertyValue $rest[$i+1] -Force; $i++ }
      '--telegram-bot'  { $botTok = $rest[$i+1]; $i++ }
      '--telegram-chat' { $chatId = $rest[$i+1]; $i++ }
      '--webhook'       { $cfg | Add-Member -NotePropertyName webhook -NotePropertyValue $rest[$i+1] -Force; $i++ }
    }
  }
  if ($botTok -or $chatId) {
    $tg = [pscustomobject]@{}
    if ($cfg.telegram) { $tg | Add-Member -NotePropertyName botToken -NotePropertyValue $cfg.telegram.botToken -Force; $tg | Add-Member -NotePropertyName chatId -NotePropertyValue $cfg.telegram.chatId -Force }
    if ($botTok) { $tg | Add-Member -NotePropertyName botToken -NotePropertyValue $botTok -Force }
    if ($chatId) { $tg | Add-Member -NotePropertyName chatId -NotePropertyValue $chatId -Force }
    $cfg | Add-Member -NotePropertyName telegram -NotePropertyValue $tg -Force
  }
  $cfg | ConvertTo-Json -Depth 4 | Set-Content $NOTIFY_FILE -Encoding utf8
  Write-Host 'Notification config saved (view masked: dsh-remote.ps1 notify-config show)'
}
function Invoke-NotifyTest([string]$channel = 'all') {
  NeedRoot
  foreach ($ch in 'bark','serverchan','telegram','webhook') {
    if ($channel -eq 'all' -or $channel -eq $ch) {
      if (Send-Notify $ch 'DSH notification test' "If you received this, the $ch channel works.") { Write-Host "  [+] $ch sent" }
      else { Write-Host "  [x] $ch not configured or failed" }
    }
  }
}

# ------------------------------------------------------------- updates --------
function Invoke-Backup([string]$op = '', [string]$src = '') {
  NeedRoot
  $d = Join-Path $DIR 'backups'
  New-Item -ItemType Directory -Path $d -Force | Out-Null
  if ($op -eq '--restore') {
    if (-not $src -or -not (Test-Path $src)) { Die 'usage: dsh-remote.ps1 backup --restore <file>' }
    Expand-Archive -Path $src -DestinationPath $DIR -Force
    TaskRestart 'DSH-remote-web'; TaskRestart 'DSH-remote-gateway'
    Write-Host "Restored from $src and restarted services."
    return
  }
  $f = Join-Path $d ("dsh-backup-" + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.zip')
  $items = 'dsh-home','url.txt','session-epoch','gateway-key','devices.json','notify.json' | ForEach-Object { Join-Path $DIR $_ } | Where-Object { Test-Path $_ }
  if ($items) { Compress-Archive -Path $items -DestinationPath $f -Force }
  Get-ChildItem $d -Filter 'dsh-backup-*.zip' | Sort-Object LastWriteTime -Descending | Select-Object -Skip 5 | Remove-Item -Force -ErrorAction SilentlyContinue
  Write-Host "Backup complete: $f"
}
function Invoke-Update([string]$op = '', [string]$ver = '') {
  NeedRoot
  if ($op -eq '--check') {
    $cur = if (Get-Command dsh -ErrorAction SilentlyContinue) { (dsh --version) } else { 'unknown' }
    $latest = npm view $PACKAGE version 2>$null
    Write-Host "DSH current: $cur"
    Write-Host "DSH latest:  $latest"
    if ($cur -eq $latest) { Write-Host 'Up to date.' } else { Write-Host 'Run: dsh-remote.ps1 update' }
    return
  }
  $target = if ($op -eq '--version' -and $ver) { $ver } else { 'latest' }
  $cur = if (Get-Command dsh -ErrorAction SilentlyContinue) { (dsh --version) } else { 'unknown' }
  Write-Host "Current: $cur -> Target: $target"
  Write-Host 'Backing up first ...'
  Invoke-Backup
  npm install -g --no-fund --no-audit "$PACKAGE@$target"
  if ($LASTEXITCODE -ne 0) { Die 'upgrade failed (backup kept; run dsh-remote.ps1 rollback)' }
  $new = (dsh --version)
  if ($cur -ne $new) { $cur | Out-File $PREV_VER -Encoding ascii }
  TaskRestart 'DSH-remote-web'
  Write-Host "Upgrade complete: $new"
  Write-Host "Rollback: dsh-remote.ps1 rollback (to $cur)"
}
function Invoke-Rollback {
  NeedRoot
  if (-not (Test-Path $PREV_VER)) { Die 'no previous version recorded.' }
  $prev = (Get-Content $PREV_VER -Raw).Trim()
  Write-Host "Rolling back to: $prev"
  Invoke-Backup
  npm install -g --no-fund --no-audit "$PACKAGE@$prev"
  if ($LASTEXITCODE -ne 0) { Die 'rollback failed' }
  TaskRestart 'DSH-remote-web'
  Write-Host "Rolled back to: $(dsh --version)"
}
function Invoke-KitVersion {
  Write-Host "DeepSeek Harness: $(if (Get-Command dsh -ErrorAction SilentlyContinue) { (dsh --version) } else { 'missing' })"
  Write-Host "Node.js:          $(node -v)"
  $cf = Join-Path $DIR 'cloudflared.exe'
  Write-Host "cloudflared:      $(if (Test-Path $cf) { (& $cf --version) } else { 'missing' })"
  try { $gw = (Invoke-WebRequest -Uri 'http://127.0.0.1:8080/__health' -UseBasicParsing -TimeoutSec 5).Content } catch { $gw = '{"error":"gateway down"}' }
  Write-Host "Security gateway: $gw"
}

# ------------------------------------------------------------- services ------
function Invoke-DshReload {
  NeedRoot
  Write-Host 'Restarting only the DSH core (gateway & tunnel untouched; sessions and URL unaffected) ...'
  TaskRestart 'DSH-remote-web'
  $up = $false
  for ($i = 0; $i -lt 6 -and -not $up; $i++) {
    Start-Sleep -Seconds 5
    try { $null = Invoke-WebRequest -Uri 'http://127.0.0.1:3080/' -UseBasicParsing -TimeoutSec 5; $up = $true } catch {}
  }
  if ($up) { Write-Host 'DSH is responding again.' } else { Write-Host 'DSH not responding yet - re-check with dsh-remote.ps1 health' }
  $null = Invoke-Health
}
function Invoke-Restart {
  NeedRoot
  foreach ($t in 'DSH-remote-web','DSH-remote-gateway','DSH-remote-tunnel') { TaskRestart $t }
  Write-Host 'Restarted. Check: dsh-remote.ps1 health'
}
function Invoke-Start {
  NeedRoot
  foreach ($t in 'DSH-remote-web','DSH-remote-gateway','DSH-remote-tunnel') { TaskStart $t }
  Write-Host 'Started.'
}
function Invoke-Stop {
  NeedRoot
  foreach ($t in 'DSH-remote-web','DSH-remote-gateway','DSH-remote-tunnel') { if (TaskExists $t) { Stop-ScheduledTask -TaskName $t } }
  Write-Host 'Stopped.'
}
function Invoke-Uninstall {
  NeedRoot
  foreach ($t in 'DSH-remote-web','DSH-remote-gateway','DSH-remote-tunnel','DSH-remote-watch') { if (TaskExists $t) { Unregister-ScheduledTask -TaskName $t -Confirm:$false } }
  [Environment]::SetEnvironmentVariable('DSH_REMOTE_DIR', $null, 'User')
  Remove-Item -Recurse -Force $DIR -ErrorAction SilentlyContinue
  Write-Host 'Removed tasks and the suite (keeps Node, npm dsh, and cloudflared.exe where copied).'
}

function Show-Usage {
  @"
Usage: dsh-remote.ps1 <command> [args]

  Connection & pairing:
    pair [--label NAME]           Generate a pairing code + QR
    devices | devices revoke <id|name|all>
    revoke                        Revoke every session
    url [--qr]                    Show the tunnel URL

  Status & diagnostics:
    status | health | doctor | logs [-n N] | logs-tunnel

  Notifications:
    notify-config set --bark <URL> [--serverchan <KEY>] [--telegram-bot <T> --telegram-chat <ID>] [--webhook <URL>]
    notify-config show | notify test [channel]

  Updates & services:
    update [--check] | rollback | backup [--restore <file>] | kit-version
    dsh-reload                    Restart only the DSH core + health-check (after installing a plugin)
    restart | start | stop | uninstall
"@
}

switch ($args[0]) {
  'pair'          { Invoke-Pair -label ($args | Where-Object { $_ -ne 'pair' -and $_ -notlike '--*' } | Select-Object -First 1) }
  'devices'       { Invoke-Devices -op $args[1] -target $args[2] }
  'revoke'        { Invoke-Revoke }
  'url'           { Invoke-Url -qrFlag $args[1] }
  'status'        { Invoke-Status }
  'health'        { $null = Invoke-Health }
  'doctor'        { Invoke-Doctor }
  'logs'          { Invoke-Logs -n $args[2] }
  'logs-tunnel'   { Invoke-LogsTunnel }
  'notify-config' { Invoke-NotifyConfig -op $args[1] -rest @($args[2..($args.Count-1)]) }
  'notify'        { Invoke-NotifyTest -channel $args[1] }
  'update'        { Invoke-Update -op $args[1] -ver $args[2] }
  'rollback'      { Invoke-Rollback }
  'backup'        { Invoke-Backup -op $args[1] -src $args[2] }
  'kit-version'   { Invoke-KitVersion }
  'dsh-reload'    { Invoke-DshReload }
  'restart'       { Invoke-Restart }
  'start'         { Invoke-Start }
  'stop'          { Invoke-Stop }
  'uninstall'     { Invoke-Uninstall }
  default         { Show-Usage }
}
