param(
    [string]$DataDirectory = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$bundleRoot = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($DataDirectory)) {
    $DataDirectory = Join-Path ([Environment]::GetFolderPath("LocalApplicationData")) "Yingce/data"
}
$pidFile = Join-Path (Join-Path $DataDirectory "run") "portable-processes.json"

if (-not (Test-Path -LiteralPath $pidFile)) {
    Write-Host "Yingce is not running (no process record found)."
    return
}

$state = Get-Content -LiteralPath $pidFile -Raw | ConvertFrom-Json
foreach ($name in @("caddyPid", "backendPid")) {
    $processId = [int]$state.$name
    if ($processId -le 0) {
        continue
    }
    $process = Get-CimInstance Win32_Process -Filter "ProcessId = $processId" -ErrorAction SilentlyContinue
    if (-not $process) {
        continue
    }
    $commandLine = [string]$process.CommandLine
    if ($commandLine.IndexOf($bundleRoot, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        Write-Warning "Skipping PID $processId because it no longer points to this Yingce folder."
        continue
    }
    & "$env:SystemRoot/System32/taskkill.exe" /PID $processId /T /F 2>$null | Out-Null
}

Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
Write-Host "Yingce processes stopped. Persistent data was kept at $DataDirectory."
