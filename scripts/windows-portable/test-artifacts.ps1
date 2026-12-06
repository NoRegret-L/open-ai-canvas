[CmdletBinding()]
param(
    [string]$ScoopArtifactDirectory = "",
    [string]$PortableArtifactDirectory = "",
    [string]$ManifestUrl = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path
$runnerTemp = $env:RUNNER_TEMP
if ([string]::IsNullOrWhiteSpace($runnerTemp)) {
    throw "RUNNER_TEMP is required."
}

function Install-Scoop {
    if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
        Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force
        $env:CI = "true"
        Invoke-RestMethod -Uri "https://get.scoop.sh" | Invoke-Expression
    }

    $scoopShims = Join-Path $HOME "scoop/shims"
    if (-not (Test-Path -LiteralPath $scoopShims -PathType Container)) {
        throw "Scoop installation did not create its shims directory: $scoopShims"
    }
    $env:PATH = "$scoopShims;$env:PATH"
    if (-not (Get-Command scoop -ErrorAction SilentlyContinue)) {
        throw "Scoop is not available after installation."
    }

    $buckets = (& scoop bucket list | Out-String)
    if ($buckets -notmatch "\bmain\b") {
        & scoop bucket add main
        if (-not $?) {
            throw "Could not add the official Scoop Main bucket."
        }
    }
    Write-Host "Scoop ready."
}

function Get-VerifiedZip {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$Pattern
    )

    $matches = @(Get-ChildItem -LiteralPath $Directory -Filter $Pattern -File)
    if ($matches.Count -ne 1) {
        throw "Expected exactly one $Pattern in $Directory; found $($matches.Count)."
    }

    $zip = $matches[0]
    $checksumPath = "$($zip.FullName).sha256"
    if (-not (Test-Path -LiteralPath $checksumPath -PathType Leaf)) {
        throw "Missing checksum file: $checksumPath"
    }

    $expectedHash = ((Get-Content -LiteralPath $checksumPath -Raw).Trim() -split "\s+")[0].ToLowerInvariant()
    $actualHash = (Get-FileHash -LiteralPath $zip.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actualHash -ne $expectedHash) {
        throw "SHA-256 mismatch for $($zip.Name): expected $expectedHash, got $actualHash."
    }

    Write-Host "Verified SHA-256: $($zip.Name) $actualHash"
    return $zip
}

function Get-ScoopPrefix {
    param([Parameter(Mandatory)][string]$AppName)

    $output = & scoop prefix $AppName
    if (-not $?) {
        throw "Could not resolve Scoop installation prefix for $AppName."
    }
    $path = ($output | Select-Object -Last 1).ToString().Trim()
    if (-not (Test-Path -LiteralPath $path -PathType Container)) {
        throw "Scoop prefix does not exist for $($AppName): $path"
    }
    return $path
}

function Assert-ShortcutNames {
    param([Parameter(Mandatory)][object]$Manifest)

    $shortcutProperty = $Manifest.PSObject.Properties["shortcuts"]
    if (-not $shortcutProperty) {
        return
    }

    foreach ($shortcut in $shortcutProperty.Value) {
        if ($shortcut.Count -lt 2) {
            throw "Each Scoop shortcut must contain a target and a display name."
        }
        $shortcutName = [string]$shortcut[1]
        if ($shortcutName -match "[^\x00-\x7F]") {
            throw "Scoop Start Menu shortcut names must be ASCII because Scoop's WScript.Shell shortcut writer cannot reliably save Unicode names in Windows CI: $shortcutName"
        }
    }
}

function Assert-AppPayload {
    param(
        [Parameter(Mandatory)][string]$AppDirectory,
        [Parameter(Mandatory)][bool]$FfmpegBundled
    )

    $required = @(
        "yingce.exe",
        "caddy.exe",
        "web/index.html",
        "runtime/node/node.exe",
        "runtime/pi/agent-runtime.mjs",
        "runtime/pi/node_modules",
        "plugin-packages"
    )
    foreach ($relative in $required) {
        $path = Join-Path $AppDirectory $relative
        if (-not (Test-Path -LiteralPath $path)) {
            throw "Required application payload is missing: $path"
        }
    }

    $plugins = @(Get-ChildItem -LiteralPath (Join-Path $AppDirectory "plugin-packages") -Filter "*.yingce-plugin" -File)
    if ($plugins.Count -lt 5) {
        throw "Expected at least five official payment/plugin packages; found $($plugins.Count)."
    }

    $buildManifestPath = Join-Path $AppDirectory "build-manifest.json"
    $buildManifest = Get-Content -LiteralPath $buildManifestPath -Raw | ConvertFrom-Json
    if ([bool]$buildManifest.ffmpegBundled -ne $FfmpegBundled) {
        throw "Unexpected ffmpegBundled value in $buildManifestPath."
    }

    if ($FfmpegBundled) {
        foreach ($name in @("ffmpeg.exe", "ffprobe.exe")) {
            if (-not (Test-Path -LiteralPath (Join-Path $AppDirectory "ffmpeg/$name") -PathType Leaf)) {
                throw "Standalone ZIP is missing bundled $name."
            }
        }
    }
    else {
        if (Test-Path -LiteralPath (Join-Path $AppDirectory "ffmpeg")) {
            throw "Scoop package unexpectedly contains a bundled FFmpeg directory."
        }
        if ($buildManifest.ffmpegProvider -notlike "*ffmpeg-essentials*") {
            throw "Scoop package does not declare the ffmpeg-essentials provider."
        }
    }

    Write-Host "Payload verified: $AppDirectory"
}

function Invoke-VideoSmoke {
    param(
        [Parameter(Mandatory)][string]$FfmpegPath,
        [Parameter(Mandatory)][string]$FfprobePath,
        [Parameter(Mandatory)][string]$Label
    )

    foreach ($path in @($FfmpegPath, $FfprobePath)) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Missing FFmpeg executable: $path"
        }
    }

    $videoPath = Join-Path $runnerTemp "$($Label)-ffmpeg-smoke.mp4"
    Remove-Item -LiteralPath $videoPath -Force -ErrorAction SilentlyContinue
    & $FfmpegPath -hide_banner -loglevel error -f lavfi -i "color=c=black:s=64x64:d=1" -frames:v 10 -c:v mpeg4 -pix_fmt yuv420p -y $videoPath
    if (-not $?) {
        throw "FFmpeg failed to generate a test video for $Label."
    }

    $probeOutput = (& $FfprobePath -v error -select_streams v:0 -show_entries stream=codec_name,width,height -of json $videoPath | Out-String)
    if (-not $?) {
        throw "FFprobe failed to inspect the generated test video for $Label."
    }
    $probe = $probeOutput | ConvertFrom-Json
    $streams = @($probe.streams)
    if ($streams.Count -ne 1 -or $streams[0].width -ne 64 -or $streams[0].height -ne 64) {
        throw "FFmpeg video round-trip validation failed for $Label."
    }

    Write-Host "Video processing passed for $($Label): $($streams[0].codec_name), 64x64."
}

function Invoke-AppStartupSmoke {
    param(
        [Parameter(Mandatory)][string]$AppDirectory,
        [Parameter(Mandatory)][string]$DataDirectory,
        [Parameter(Mandatory)][string]$Label
    )

    $startScript = Join-Path $AppDirectory "start.ps1"
    $stopScript = Join-Path $AppDirectory "stop.ps1"
    if (-not (Test-Path -LiteralPath $startScript) -or -not (Test-Path -LiteralPath $stopScript)) {
        throw "Start/stop scripts are missing from $AppDirectory."
    }

    try {
        & $startScript -NoBrowser -TimeoutSeconds 240 -DataDirectory $DataDirectory
        $ui = Invoke-WebRequest -Uri "http://127.0.0.1:3000/" -UseBasicParsing -TimeoutSec 15
        $health = Invoke-WebRequest -Uri "http://127.0.0.1:3000/api/health/ready" -UseBasicParsing -TimeoutSec 15
        if ($ui.StatusCode -ne 200 -or $health.StatusCode -ne 200) {
            throw "$Label did not pass its frontend and backend health checks."
        }
        Write-Host "$Label startup passed: frontend HTTP $($ui.StatusCode), backend HTTP $($health.StatusCode)."
    }
    finally {
        & $stopScript -DataDirectory $DataDirectory
    }
}

function Test-InstalledScoopApp {
    param(
        [Parameter(Mandatory)][string]$AppName,
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$DataDirectory
    )

    $dependencyDirectory = Get-ScoopPrefix "ffmpeg-essentials"
    $ffmpegPath = Join-Path $dependencyDirectory "bin/ffmpeg.exe"
    $ffprobePath = Join-Path $dependencyDirectory "bin/ffprobe.exe"
    if (-not (Test-Path -LiteralPath $ffmpegPath -PathType Leaf) -or -not (Test-Path -LiteralPath $ffprobePath -PathType Leaf)) {
        throw "Scoop did not install FFmpeg and FFprobe from ffmpeg-essentials."
    }

    $shimsDirectory = Join-Path $HOME "scoop/shims"
    $ffmpegShim = Get-Command "ffmpeg.exe" -ErrorAction Stop
    $ffprobeShim = Get-Command "ffprobe.exe" -ErrorAction Stop
    if (-not $ffmpegShim.Source.StartsWith($shimsDirectory, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "FFmpeg is not being resolved through the Scoop shim: $($ffmpegShim.Source)"
    }
    if (-not $ffprobeShim.Source.StartsWith($shimsDirectory, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "FFprobe is not being resolved through the Scoop shim: $($ffprobeShim.Source)"
    }
    & $ffmpegShim.Source -version | Out-Null
    if (-not $?) {
        throw "The Scoop FFmpeg shim could not launch ffmpeg.exe."
    }
    & $ffprobeShim.Source -version | Out-Null
    if (-not $?) {
        throw "The Scoop FFprobe shim could not launch ffprobe.exe."
    }

    $appDirectory = Get-ScoopPrefix $AppName
    Assert-AppPayload -AppDirectory $appDirectory -FfmpegBundled:$false
    Invoke-VideoSmoke -FfmpegPath $ffmpegPath -FfprobePath $ffprobePath -Label "$($Label)-scoop"
    Invoke-AppStartupSmoke -AppDirectory $appDirectory -DataDirectory $DataDirectory -Label "$Label Scoop layout"
    return $appDirectory
}

Install-Scoop

if (-not [string]::IsNullOrWhiteSpace($ManifestUrl)) {
    $manifestPath = Join-Path $repoRoot "bucket/yingce.json"
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    Assert-ShortcutNames -Manifest $manifest
    if (@($manifest.depends) -notcontains "ffmpeg-essentials") {
        throw "Published Scoop manifest does not declare ffmpeg-essentials."
    }

    & scoop install $ManifestUrl
    if (-not $?) {
        throw "Scoop could not install Yingce from the published manifest URL: $ManifestUrl"
    }

    $publishedDataDirectory = Join-Path $runnerTemp "yingce-published-scoop-data"
    $appDirectory = Test-InstalledScoopApp -AppName "yingce" -Label "published" -DataDirectory $publishedDataDirectory
    & scoop uninstall yingce
    if (-not $?) {
        throw "Scoop could not uninstall the published Yingce package."
    }
    if (-not (Test-Path -LiteralPath $publishedDataDirectory)) {
        throw "Scoop uninstall removed the published application data directory."
    }
    Write-Host "Published Scoop manifest installation test passed. App directory: $appDirectory"
    exit 0
}

if ([string]::IsNullOrWhiteSpace($ScoopArtifactDirectory) -or [string]::IsNullOrWhiteSpace($PortableArtifactDirectory)) {
    throw "Provide either -ManifestUrl or both artifact directories."
}

$scoopZip = Get-VerifiedZip -Directory $ScoopArtifactDirectory -Pattern "Yingce-Scoop-Windows-x64-*.zip"
$portableZip = Get-VerifiedZip -Directory $PortableArtifactDirectory -Pattern "Yingce-Windows-x64-*.zip"

$serverDirectory = Join-Path $runnerTemp "yingce-scoop-artifact-http"
New-Item -ItemType Directory -Force -Path $serverDirectory | Out-Null
Copy-Item -LiteralPath $scoopZip.FullName -Destination (Join-Path $serverDirectory $scoopZip.Name) -Force
Copy-Item -LiteralPath "$($scoopZip.FullName).sha256" -Destination (Join-Path $serverDirectory "$($scoopZip.Name).sha256") -Force
$pythonPath = (Get-Command "python.exe" -ErrorAction Stop).Source
$server = $null

try {
    $server = Start-Process -FilePath $pythonPath -ArgumentList "-m http.server 8765 --bind 127.0.0.1 --directory $serverDirectory" -PassThru -WindowStyle Hidden
    $serverReady = $false
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        if ($server.HasExited) {
            throw "The local HTTP server exited before it became ready."
        }
        try {
            $null = Invoke-WebRequest -Uri "http://127.0.0.1:8765/" -UseBasicParsing -TimeoutSec 2
            $serverReady = $true
            break
        }
        catch {
            Start-Sleep -Seconds 1
        }
    }
    if (-not $serverReady) {
        throw "The local HTTP server did not become ready."
    }

    $version = (Get-Content -LiteralPath (Join-Path $repoRoot "VERSION") -Raw).Trim().TrimStart("v")
    $scoopManifest = Get-Content -LiteralPath (Join-Path $repoRoot "bucket/yingce.json") -Raw | ConvertFrom-Json
    Assert-ShortcutNames -Manifest $scoopManifest
    $packageUrl = "http://127.0.0.1:8765/$($scoopZip.Name)"
    $scoopManifest.version = $version
    $scoopHash = (Get-FileHash -LiteralPath $scoopZip.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    $scoopManifest.architecture.'64bit'.url = $packageUrl
    $scoopManifest.architecture.'64bit'.hash = $scoopHash
    $scoopManifest | Add-Member -MemberType NoteProperty -Name depends -Value @("ffmpeg-essentials") -Force
    $scoopManifest.autoupdate.architecture.'64bit'.url = $packageUrl
    $scoopManifest.autoupdate.architecture.'64bit'.hash.url = "$packageUrl.sha256"

    $testManifestPath = Join-Path $runnerTemp "yingce-ci-test.json"
    $scoopManifest | ConvertTo-Json -Depth 50 | Set-Content -LiteralPath $testManifestPath -Encoding UTF8

    & scoop install $testManifestPath
    if (-not $?) {
        throw "Scoop could not install the current Scoop artifact from the temporary manifest."
    }

    $scoopDataDirectory = Join-Path $runnerTemp "yingce-artifact-scoop-data"
    $scoopAppDirectory = Test-InstalledScoopApp -AppName "yingce-ci-test" -Label "artifact" -DataDirectory $scoopDataDirectory
    if (-not (Test-Path -LiteralPath $scoopDataDirectory)) {
        throw "Scoop startup did not create its persistent data directory."
    }

    & scoop uninstall yingce-ci-test
    if (-not $?) {
        throw "Scoop could not uninstall the temporary Yingce test package."
    }
    if (-not (Test-Path -LiteralPath $scoopDataDirectory)) {
        throw "Scoop uninstall removed the application data directory."
    }

    $portableExtractDirectory = Join-Path $runnerTemp "yingce-portable-full-extract"
    if (Test-Path -LiteralPath $portableExtractDirectory) {
        Remove-Item -LiteralPath $portableExtractDirectory -Recurse -Force
    }
    Expand-Archive -LiteralPath $portableZip.FullName -DestinationPath $portableExtractDirectory -Force
    $portableAppDirectory = Join-Path $portableExtractDirectory "Yingce"
    if (-not (Test-Path -LiteralPath $portableAppDirectory -PathType Container)) {
        throw "The standalone ZIP does not contain the expected Yingce directory."
    }

    Assert-AppPayload -AppDirectory $portableAppDirectory -FfmpegBundled:$true
    $portableFfmpeg = Join-Path $portableAppDirectory "ffmpeg/ffmpeg.exe"
    $portableFfprobe = Join-Path $portableAppDirectory "ffmpeg/ffprobe.exe"
    Invoke-VideoSmoke -FfmpegPath $portableFfmpeg -FfprobePath $portableFfprobe -Label "standalone"
    Invoke-AppStartupSmoke -AppDirectory $portableAppDirectory -DataDirectory (Join-Path $runnerTemp "yingce-standalone-data") -Label "standalone portable layout"

    Write-Host "All current-artifact Scoop and standalone portable regression tests passed."
}
finally {
    if ($server -and -not $server.HasExited) {
        Stop-Process -Id $server.Id -Force
    }
}
