param(
    [switch]$NoBrowser,
    [int]$TimeoutSeconds = 180,
    [string]$DataDirectory = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$bundleRoot = $PSScriptRoot
if (-not [Environment]::Is64BitOperatingSystem) {
    throw "Yingce portable requires 64-bit Windows."
}
if ([string]::IsNullOrWhiteSpace($DataDirectory)) {
    $DataDirectory = Join-Path ([Environment]::GetFolderPath("LocalApplicationData")) "Yingce/data"
}
$DataDirectory = [System.IO.Path]::GetFullPath($DataDirectory)
$logsDirectory = Join-Path $DataDirectory "logs"
$runDirectory = Join-Path $DataDirectory "run"
$pidFile = Join-Path $runDirectory "portable-processes.json"

$backendExe = Join-Path $bundleRoot "yingce.exe"
$caddyExe = Join-Path $bundleRoot "caddy.exe"
$caddyFile = Join-Path $bundleRoot "Caddyfile"
$webDirectory = Join-Path $bundleRoot "web"
$inspirationDirectory = Join-Path $webDirectory ".canvas-inspirations/current"
$nodeDirectory = Join-Path $bundleRoot "runtime/node"
$piRuntimeDirectory = Join-Path $bundleRoot "runtime/pi"
$pluginDirectory = Join-Path $bundleRoot "plugin-packages"
$ffmpegDirectory = Join-Path $bundleRoot "ffmpeg"

function Show-LogTail {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        Write-Host "----- $Path -----"
        Get-Content -LiteralPath $Path -Tail 120 | ForEach-Object { Write-Host $_ }
    }
}

function Test-PortListening {
    param([int]$Port)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $client.Connect("127.0.0.1", $Port)
        return $true
    }
    catch {
        return $false
    }
    finally {
        $client.Dispose()
    }
}

function Test-HttpReady {
    param([string]$Url)
    try {
        $response = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 3
        return ($response.StatusCode -ge 200 -and $response.StatusCode -lt 300)
    }
    catch {
        return $false
    }
}

function Stop-ProcessTree {
    param([int]$ProcessId)
    if ($ProcessId -gt 0) {
        & "$env:SystemRoot/System32/taskkill.exe" /PID $ProcessId /T /F 2>$null | Out-Null
    }
}

$requiredFiles = @(
    $backendExe,
    $caddyExe,
    $caddyFile,
    (Join-Path $webDirectory "index.html"),
    (Join-Path $nodeDirectory "node.exe"),
    (Join-Path $piRuntimeDirectory "agent-runtime.mjs"),
    (Join-Path $piRuntimeDirectory "node_modules"),
    (Join-Path $pluginDirectory "official-payment-wechat-native.yingce-plugin")
)
foreach ($required in $requiredFiles) {
    if (-not (Test-Path -LiteralPath $required)) {
        throw "Portable package is incomplete. Missing: $required"
    }
}

$ffmpegExe = Join-Path $ffmpegDirectory "ffmpeg.exe"
$ffprobeExe = Join-Path $ffmpegDirectory "ffprobe.exe"
if (-not (Test-Path -LiteralPath $ffmpegExe -PathType Leaf) -or -not (Test-Path -LiteralPath $ffprobeExe -PathType Leaf)) {
    $ffmpegCommand = Get-Command "ffmpeg.exe" -ErrorAction SilentlyContinue
    $ffprobeCommand = Get-Command "ffprobe.exe" -ErrorAction SilentlyContinue
    if (-not $ffmpegCommand -or -not $ffprobeCommand) {
        throw "FFmpeg and FFprobe are missing. For Scoop installs, install the ffmpeg-essentials dependency; the standalone portable ZIP bundles both."
    }
    $ffmpegExe = $ffmpegCommand.Source
    $ffprobeExe = $ffprobeCommand.Source
    $ffmpegDirectory = Split-Path -Parent $ffmpegExe
}
if (-not (Test-Path -LiteralPath (Join-Path $inspirationDirectory "inspirations/manifest.json"))) {
    throw "Offline inspiration content is missing from the portable package."
}

New-Item -ItemType Directory -Force -Path $logsDirectory, $runDirectory | Out-Null

# Reuse a healthy instance when start.bat is clicked again.
if (Test-Path -LiteralPath $pidFile) {
    if ((Test-HttpReady "http://127.0.0.1:8080/api/health/ready") -and (Test-HttpReady "http://127.0.0.1:3000/")) {
        Write-Host "Yingce is already running at http://127.0.0.1:3000"
        if (-not $NoBrowser) {
            Start-Process "http://127.0.0.1:3000"
        }
        return
    }
    & (Join-Path $bundleRoot "stop.ps1") -DataDirectory $DataDirectory
}

if (Test-PortListening 8080) {
    throw "Port 8080 is already in use. Stop the other service before starting Yingce."
}
if (Test-PortListening 3000) {
    throw "Port 3000 is already in use. Stop the other service before starting Yingce."
}

# All writable application data is outside the extracted program directory.
$env:CANVAS_BACKEND_ADDR = "127.0.0.1:8080"
$env:CANVAS_BACKEND_DATA_DIR = $DataDirectory
$env:CANVAS_DATABASE_DRIVER = "sqlite"
$env:CANVAS_AUTO_MIGRATE = "true"
$env:DATABASE_URL = ""
$env:REDIS_URL = ""
$env:CANVAS_CORS_ORIGINS = "http://127.0.0.1:3000"
$env:CANVAS_REGISTRATION_ENABLED = "false"
$env:CANVAS_ALLOW_PRIVATE_UPSTREAMS = "false"
$env:CANVAS_ALLOWED_PRIVATE_UPSTREAM_HOSTS = ""
$env:ENABLE_PROVIDER_PLUGINS = "false"
$env:CANVAS_LOG_LEVEL = "info"
$env:CANVAS_LOG_FORMAT = "text"
$env:CANVAS_SHUTDOWN_TIMEOUT = "2m"
$env:GIN_MODE = "release"
$env:YINGCE_AGENT_URL = ""
$env:CANVAS_UPDATER_TOKEN = ""
$env:CANVAS_PI_RUNTIME_DIR = $piRuntimeDirectory
$env:CANVAS_OFFICIAL_PLUGIN_DIR = $pluginDirectory
$env:CANVAS_FFMPEG_PATH = $ffmpegExe
$env:CANVAS_WEB_DIR = $webDirectory.Replace([char]92, [char]47)
$env:CANVAS_INSPIRATION_DIR = $inspirationDirectory.Replace([char]92, [char]47)
$env:CANVAS_LOG_DIR = $logsDirectory.Replace([char]92, [char]47)
$env:PATH = "$nodeDirectory;$ffmpegDirectory;$env:PATH"

foreach ($logName in @("backend.stdout.log", "backend.stderr.log", "caddy.stdout.log", "caddy.stderr.log")) {
    Remove-Item -LiteralPath (Join-Path $logsDirectory $logName) -Force -ErrorAction SilentlyContinue
}

$backendProcess = $null
$caddyProcess = $null
try {
    $backendProcess = Start-Process -FilePath $backendExe -WorkingDirectory $bundleRoot -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $logsDirectory "backend.stdout.log") -RedirectStandardError (Join-Path $logsDirectory "backend.stderr.log")

    $backendReady = $false
    for ($elapsed = 0; $elapsed -lt $TimeoutSeconds; $elapsed += 2) {
        $backendProcess.Refresh()
        if ($backendProcess.HasExited) {
            Show-LogTail (Join-Path $logsDirectory "backend.stderr.log")
            Show-LogTail (Join-Path $logsDirectory "backend.stdout.log")
            throw "Backend exited during startup. Inspect $logsDirectory/backend.stderr.log."
        }
        if (Test-HttpReady "http://127.0.0.1:8080/api/health/ready") {
            $backendReady = $true
            break
        }
        Start-Sleep -Seconds 2
    }
    if (-not $backendReady) {
        Show-LogTail (Join-Path $logsDirectory "backend.stderr.log")
        Show-LogTail (Join-Path $logsDirectory "backend.stdout.log")
        throw "Backend did not become ready within $TimeoutSeconds seconds. Inspect logs in $logsDirectory."
    }

    $caddyArguments = 'run --config "' + $caddyFile + '" --adapter caddyfile'
    $caddyProcess = Start-Process -FilePath $caddyExe -ArgumentList $caddyArguments -WorkingDirectory $bundleRoot -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $logsDirectory "caddy.stdout.log") -RedirectStandardError (Join-Path $logsDirectory "caddy.stderr.log")

    $frontendReady = $false
    for ($elapsed = 0; $elapsed -lt 30; $elapsed += 1) {
        $caddyProcess.Refresh()
        if ($caddyProcess.HasExited) {
            Show-LogTail (Join-Path $logsDirectory "caddy.stderr.log")
            Show-LogTail (Join-Path $logsDirectory "caddy.stdout.log")
            throw "Caddy exited during startup. Inspect $logsDirectory/caddy.stderr.log."
        }
        if (Test-HttpReady "http://127.0.0.1:3000/") {
            $frontendReady = $true
            break
        }
        Start-Sleep -Seconds 1
    }
    if (-not $frontendReady) {
        Show-LogTail (Join-Path $logsDirectory "caddy.stderr.log")
        Show-LogTail (Join-Path $logsDirectory "caddy.stdout.log")

        Write-Host "----- Local web listener diagnostics -----"
        try {
            $listeners = @(Get-NetTCPConnection -LocalPort 3000 -State Listen -ErrorAction Stop)
            if ($listeners.Count -eq 0) {
                Write-Host "No TCP listener is bound to port 3000."
            }
            else {
                $listeners | Select-Object LocalAddress, LocalPort, OwningProcess | Format-Table -AutoSize | Out-String | Write-Host
            }
        }
        catch {
            Write-Host "Could not inspect port 3000: $($_.Exception.Message)"
        }

        try {
            $probe = Invoke-WebRequest -Uri "http://127.0.0.1:3000/" -UseBasicParsing -TimeoutSec 10
            Write-Host "HTTP probe returned status $([int]$probe.StatusCode)."
            Write-Host "Response preview: $($probe.Content.Substring(0, [Math]::Min(500, $probe.Content.Length)))"
        }
        catch {
            Write-Host "HTTP probe failed: $($_.Exception.Message)"
            if ($_.Exception.Response) {
                try {
                    Write-Host "HTTP response status: $([int]$_.Exception.Response.StatusCode)"
                }
                catch {
                    Write-Host "The HTTP response did not expose a status code."
                }
            }
        }

        if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
            Write-Host "----- Direct curl probe -----"
            & curl.exe --noproxy "*" --verbose --max-time 8 "http://127.0.0.1:3000/" 2>&1 | ForEach-Object { Write-Host $_ }
        }

        throw "The local web server did not become ready. Inspect the diagnostics and $logsDirectory/caddy.stderr.log."
    }

    [pscustomobject]@{
        backendPid = $backendProcess.Id
        caddyPid = $caddyProcess.Id
        bundleRoot = $bundleRoot
    } | ConvertTo-Json | Set-Content -LiteralPath $pidFile -Encoding UTF8

    Write-Host "Yingce is ready: http://127.0.0.1:3000"
    Write-Host "Data: $DataDirectory"
    Write-Host "Logs: $logsDirectory"
    if (-not $NoBrowser) {
        Start-Process "http://127.0.0.1:3000"
    }
}
catch {
    if ($caddyProcess) {
        Stop-ProcessTree $caddyProcess.Id
    }
    if ($backendProcess) {
        Stop-ProcessTree $backendProcess.Id
    }
    Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
    throw
}
