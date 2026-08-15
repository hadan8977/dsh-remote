# inject.ps1 — 把权威源文件注入 install.sh 的嵌入副本（单一权威源约定）
# 用法（仓库根目录）: pwsh -File tools/inject.ps1
# install.sh 内嵌块顺序: 1=gateway.js 2=watchdog.sh 3=plugin/package.json 4=plugin/lib/index.js
param([string]$Root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path)
$ErrorActionPreference = 'Stop'
function Read-Utf8($p) { [System.IO.File]::ReadAllText($p, [System.Text.UTF8Encoding]::new($false)) }
function Write-Utf8($p, $s) { [System.IO.File]::WriteAllText($p, $s, [System.Text.UTF8Encoding]::new($false)) }

$install = (Read-Utf8 (Join-Path $Root 'server\install.sh')) -replace "`r`n", "`n"
$bodies = @(
  ((Read-Utf8 (Join-Path $Root 'server\gateway.js')) -replace "`r`n", "`n"),
  ((Read-Utf8 (Join-Path $Root 'server\watchdog.sh')) -replace "`r`n", "`n"),
  ((Read-Utf8 (Join-Path $Root 'plugin\package.json')) -replace "`r`n", "`n"),
  ((Read-Utf8 (Join-Path $Root 'plugin\lib\index.js')) -replace "`r`n", "`n")
)
$cli = (Read-Utf8 (Join-Path $Root 'server\dsh-remote')) -replace "`r`n", "`n"

$patternEof = '(?s)(<<''EOF''\n)(?<b>.*?)(\nEOF)'
$patternCli = '(?s)(<<''DSHREMOTE''\n)(?<b>.*?)(\nDSHREMOTE)'

$n = 0
$install = [regex]::Replace($install, $patternEof, {
    param($m) $script:n++
    $body = if ($script:n -le 4) { $bodies[$script:n - 1] } else { $m.Groups[1].Value + $m.Groups[2].Value }
    $m.Groups[1].Value + $body + $m.Groups[2].Value
  })
$install = [regex]::Replace($install, $patternCli, {
    param($m) $m.Groups[1].Value + $cli + $m.Groups[2].Value
  })
Write-Utf8 (Join-Path $Root 'server\install.sh') $install

# 校验
$ms = [regex]::Matches($install, $patternEof)
if ($ms.Count -ne 4) { throw "期望 4 个 EOF 块，实际 $($ms.Count)" }
for ($i = 0; $i -lt 4; $i++) {
  if ($ms[$i].Groups['b'].Value -ne $bodies[$i]) { throw "EOF 块 $($i + 1) 与权威源不一致" }
}
$m2 = [regex]::Match($install, $patternCli)
if ($m2.Groups['b'].Value -ne $cli) { throw 'DSHREMOTE 块与权威源不一致' }
'注入完成：4 个 EOF 块 + CLI 块均与权威源一致。'
