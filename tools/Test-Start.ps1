<#
.SYNOPSIS
    Start test for Watched Status Sync: starts the app with the pretend servers (-Demo) and lets
    tools\Test-StartHook.ps1 drive it, then prints the results.

.DESCRIPTION
    Uses a fresh folder in %TEMP% for the settings (WSS_DATA_DIR, which also puts the app in test mode: only
    servers on 127.0.0.1, a pretend scheduled task, and questions answered "yes"). Your own settings and servers
    are never touched. Screenshots of each page go to -Shots if given.

.EXAMPLE
    .\tools\Test-Start.ps1 -Shots "$env:TEMP\wss-shots" -Look Light

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>

#Requires -Version 5.1
[CmdletBinding()]
param([string]$Shots, [ValidateSet('Light', 'Dark', '')][string]$Look = '', [int]$TimeoutSec = 180)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$data = Join-Path $env:TEMP "wss-start-test-$PID"
if (Test-Path -LiteralPath $data) { Remove-Item -LiteralPath $data -Recurse -Force }
New-Item -ItemType Directory -Path $data | Out-Null
$out = Join-Path $data 'results.txt'
if ($Shots -and -not (Test-Path -LiteralPath $Shots)) { New-Item -ItemType Directory -Path $Shots | Out-Null }

$env:WSS_DATA_DIR = $data
$env:WSS_SELFTEST = Join-Path $root 'tools\Test-StartHook.ps1'
$env:WSS_TEST_OUT = $out
$env:WSS_TEST_SHOTS = $Shots
$env:WSS_AUTO_ANSWER = 'yes'
$env:WSS_LOOK = $Look
try {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $p = Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', "`"$(Join-Path $root 'src\Watched-Status-Sync.ps1')`"", '-Demo') -PassThru
    if (-not $p.WaitForExit($TimeoutSec * 1000)) { $p.Kill(); Write-Output "FAIL  the app didn't finish within $TimeoutSec seconds" }
} finally {
    foreach ($v in 'WSS_DATA_DIR', 'WSS_SELFTEST', 'WSS_TEST_OUT', 'WSS_TEST_SHOTS', 'WSS_AUTO_ANSWER', 'WSS_LOOK') { Remove-Item "env:$v" -ErrorAction SilentlyContinue }
}
$lines = if (Test-Path -LiteralPath $out) { @(Get-Content -LiteralPath $out -Encoding UTF8) } else { @('FAIL  no results were written') }
$lines
$log = Join-Path $data 'Watched Status Sync.log'
$errs = if (Test-Path -LiteralPath $log) { @(Get-Content -LiteralPath $log | Where-Object { $_ -match 'Error:|Failed ' }) } else { @() }
if ($errs) { 'Log errors:'; $errs }
$bad = @($lines | Where-Object { $_ -like 'FAIL*' }).Count + $errs.Count
if ($lines -notcontains 'DONE') { $bad++ }
"$(@($lines | Where-Object { $_ -like 'PASS*' }).Count) passed, $bad failed"
Remove-Item -LiteralPath $data -Recurse -Force -ErrorAction SilentlyContinue
if ($bad) { exit 1 }
