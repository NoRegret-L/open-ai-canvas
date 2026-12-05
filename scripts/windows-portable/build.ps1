param(
    [Parameter(Mandatory = $true)]
    [string]$WebDirectory,

    [Parameter(Mandatory = $true)]
    [string]$PaymentPluginDirectory,

    [Parameter(Mandatory = $true)]
    [string]$OutputDirectory,

    [string]$Commit = "unknown",

    [string]$BuildTime = "",

    [string]$BackendExecutable = "",

    [string]$GoVersion = "",

    [switch]$CreateFullPortable
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest
$ProgressPreference = "SilentlyContinue"

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot "../..")).Path
$version = (Get-Content -LiteralPath (Join-Path $repoRoot "VERSION") -Raw).Trim()
if ([string]::IsNullOrWhiteSpace($version)) {
    throw "VERSION is empty."
}
if ([string]::IsNullOrWhiteSpace($BuildTime)) {
    $BuildTime = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
}
if ($env:GITHUB_REF -like "refs/tags/portable-v*") {
    $tagVersion = $env:GITHUB_REF.Substring("refs/tags/portable-v".Length)
    if ($tagVersion -ne $version) {
        throw "Portable release tag version '$tagVersion' does not match VERSION '$version'."
    }
}

$webSource = (Resolve-Path -LiteralPath $WebDirectory).Path
$paymentSource = (Resolve-Path -LiteralPath $PaymentPluginDirectory).Path
$OutputDirectory = [System.IO.Path]::GetFullPath($OutputDirectory)
$bundleRoot = Join-Path $OutputDirectory "Yingce"
$downloadRoot = Join-Path $env:RUNNER_TEMP "portable-downloads"
$tempRoot = Join-Path $env:RUNNER_TEMP "portable-extract"
$versions = Get-Content -LiteralPath (Join-Path $PSScriptRoot "versions.json") -Raw | ConvertFrom-Json

New-Item -ItemType Directory -Force -Path $OutputDirectory, $downloadRoot, $tempRoot | Out-Null
if (Test-Path -LiteralPath $bundleRoot) {
    Remove-Item -LiteralPath $bundleRoot -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $bundleRoot | Out-Null

function Get-VerifiedDownload {
    param(
        [string]$Url,
        [string]$Destination,
        [string]$ExpectedSha256
    )

    $download = Join-Path $downloadRoot $Destination
    $valid = $false
    if (Test-Path -LiteralPath $download) {
        $actual = (Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash.ToLowerInvariant()
        $valid = ($actual -eq $ExpectedSha256)
    }
    if (-not $valid) {
        Remove-Item -LiteralPath $download -Force -ErrorAction SilentlyContinue
        Invoke-WebRequest -Uri $Url -OutFile $download
        $actual = (Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $ExpectedSha256) {
            throw "SHA-256 mismatch for $Url. Expected $ExpectedSha256, got $actual."
        }
    }
    return $download
}

function Copy-RequiredFile {
    param([string]$Source, [string]$Destination)
    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) {
        throw "Required file is missing: $Source"
    }
    Copy-Item -LiteralPath $Source -Destination $Destination -Force
}

$backendOutput = Join-Path $bundleRoot "yingce.exe"
if ([string]::IsNullOrWhiteSpace($BackendExecutable)) {
    # The application uses mattn/go-sqlite3 through GORM. Native Windows CGO
    # compilation is intentional; MinGW is supplied by the UCRT64 MSYS2 job step.
    $gcc = (Get-Command gcc -ErrorAction Stop).Source
    $backendOutput = Join-Path $bundleRoot "yingce.exe"
    $ldflags = "-s -w -linkmode=external -extldflags=-static -X yingce/backend/internal/buildinfo.Version=$version -X yingce/backend/internal/buildinfo.Commit=$Commit -X yingce/backend/internal/buildinfo.BuildTime=$BuildTime"
    $oldCgo = $env:CGO_ENABLED
    $oldCC = $env:CC
    $oldGoos = $env:GOOS
    $oldGoarch = $env:GOARCH
    try {
        $env:CGO_ENABLED = "1"
        $env:CC = $gcc
        $env:GOOS = "windows"
        $env:GOARCH = "amd64"
        Push-Location (Join-Path $repoRoot "backend")
        try {
            & go build -trimpath -ldflags $ldflags -o $backendOutput ./cmd/server
            if ($LASTEXITCODE -ne 0) {
                throw "Windows backend build failed with exit code $LASTEXITCODE."
            }
        }
        finally {
            Pop-Location
        }
    }
    finally {
        $env:CGO_ENABLED = $oldCgo
        $env:CC = $oldCC
        $env:GOOS = $oldGoos
        $env:GOARCH = $oldGoarch
    }
    
    $buildInfo = (& go version -m $backendOutput | Out-String)
    if ($buildInfo -notmatch "GOOS=windows" -or $buildInfo -notmatch "GOARCH=amd64" -or $buildInfo -notmatch "CGO_ENABLED=1") {
        throw "The backend binary does not report windows/amd64 with CGO_ENABLED=1."
    }
    $objdump = (Get-Command objdump -ErrorAction Stop).Source
    $runtimeDlls = @(& $objdump -p $backendOutput | Select-String "DLL Name:" | ForEach-Object {
        ($_ -split ":", 2)[1].Trim().ToLowerInvariant()
    } | Where-Object {
        $_ -in @("libgcc_s_seh-1.dll", "libwinpthread-1.dll", "libstdc++-6.dll", "libatomic-1.dll")
    })
    if ($runtimeDlls.Count -gt 0) {
        throw "The backend still depends on MinGW runtime DLLs that are not bundled: $($runtimeDlls -join ', ')."
    }
    
    
    if ([string]::IsNullOrWhiteSpace($GoVersion)) {
        $GoVersion = (& go version).Trim()
    }
}
else {
    Copy-RequiredFile $BackendExecutable $backendOutput
    if ([string]::IsNullOrWhiteSpace($GoVersion)) {
        $GoVersion = "cross-compiled Windows backend"
    }
}

# Build Pi Agent dependencies on Windows so npm selects target-OS optional packages.
$piSource = Join-Path $repoRoot "backend/agent-runtime/pi"
$piDestination = Join-Path $bundleRoot "runtime/pi"
New-Item -ItemType Directory -Force -Path $piDestination | Out-Null
Push-Location $piSource
try {
    $cachedModules = ($env:PI_NODE_MODULES_CACHE_HIT -eq "true") -and (Test-Path -LiteralPath (Join-Path $piSource "node_modules/.package-lock.json"))
    if ($cachedModules) {
        Write-Host "Using the exact-lockfile Windows Pi Agent node_modules cache."
    }
    else {
        & npm ci --omit=dev --ignore-scripts
        if ($LASTEXITCODE -ne 0) {
            throw "npm ci for the Pi Agent runtime failed with exit code $LASTEXITCODE."
        }
    }
}
finally {
    Pop-Location
}
Copy-RequiredFile (Join-Path $piSource "package.json") (Join-Path $piDestination "package.json")
Copy-RequiredFile (Join-Path $piSource "package-lock.json") (Join-Path $piDestination "package-lock.json")
Copy-RequiredFile (Join-Path $piSource "agent-runtime.mjs") (Join-Path $piDestination "agent-runtime.mjs")
Copy-Item -LiteralPath (Join-Path $piSource "node_modules") -Destination (Join-Path $piDestination "node_modules") -Recurse -Force

# Assemble the production frontend and the hidden offline inspiration payload.
$webDestination = Join-Path $bundleRoot "web"
New-Item -ItemType Directory -Force -Path $webDestination | Out-Null
Copy-Item -Path (Join-Path $webSource "*") -Destination $webDestination -Recurse -Force
if (-not (Test-Path -LiteralPath (Join-Path $webDestination "index.html") -PathType Leaf)) {
    throw "The production frontend is missing index.html."
}
$inspirationManifest = Join-Path $webDestination ".canvas-inspirations/current/inspirations/manifest.json"
if (-not (Test-Path -LiteralPath $inspirationManifest -PathType Leaf)) {
    throw "The offline inspiration content was not included in the frontend artifact."
}

# Preserve all committed protocol packages, then replace the five payment
# archives with Windows x64 executables built by the dedicated Linux job.
$pluginDestination = Join-Path $bundleRoot "plugin-packages"
New-Item -ItemType Directory -Force -Path $pluginDestination | Out-Null
$committedPackages = @(Get-ChildItem -LiteralPath (Join-Path $repoRoot "plugin-packages") -Filter "*.yingce-plugin" -File)
if ($committedPackages.Count -eq 0) {
    throw "No committed official plugin packages were found."
}
foreach ($package in $committedPackages) {
    Copy-Item -LiteralPath $package.FullName -Destination $pluginDestination -Force
}
$paymentPackages = @(Get-ChildItem -LiteralPath $paymentSource -Filter "official-payment-*.yingce-plugin" -File)
if ($paymentPackages.Count -ne 5) {
    throw "Expected five Windows payment plugin packages, found $($paymentPackages.Count)."
}
foreach ($package in $paymentPackages) {
    Copy-Item -LiteralPath $package.FullName -Destination $pluginDestination -Force
}

# Download pinned portable runtimes and verify each archive before extraction.
$nodeArchive = Get-VerifiedDownload $versions.node.url "node-win-x64.zip" $versions.node.sha256
$caddyArchive = Get-VerifiedDownload $versions.caddy.url "caddy-win-x64.zip" $versions.caddy.sha256
$ffmpegArchive = Get-VerifiedDownload $versions.ffmpeg.url "ffmpeg-essentials-win-x64.zip" $versions.ffmpeg.sha256

$nodeExtract = Join-Path $tempRoot "node"
$caddyExtract = Join-Path $tempRoot "caddy"
$ffmpegExtract = Join-Path $tempRoot "ffmpeg"
foreach ($directory in @($nodeExtract, $caddyExtract, $ffmpegExtract)) {
    if (Test-Path -LiteralPath $directory) {
        Remove-Item -LiteralPath $directory -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
}
Expand-Archive -LiteralPath $nodeArchive -DestinationPath $nodeExtract -Force
Expand-Archive -LiteralPath $caddyArchive -DestinationPath $caddyExtract -Force
Expand-Archive -LiteralPath $ffmpegArchive -DestinationPath $ffmpegExtract -Force

$nodeSource = Join-Path $nodeExtract "node-v$($versions.node.version)-win-x64"
$nodeDestination = Join-Path $bundleRoot "runtime/node"
if (-not (Test-Path -LiteralPath (Join-Path $nodeSource "node.exe"))) {
    throw "The Node.js archive did not contain the expected Windows x64 runtime."
}
New-Item -ItemType Directory -Force -Path $nodeDestination | Out-Null
Copy-RequiredFile (Join-Path $nodeSource "node.exe") (Join-Path $nodeDestination "node.exe")
Copy-RequiredFile (Join-Path $nodeSource "LICENSE") (Join-Path $nodeDestination "LICENSE")

$caddyFile = Get-ChildItem -LiteralPath $caddyExtract -Filter "caddy.exe" -File -Recurse | Select-Object -First 1
if (-not $caddyFile) {
    throw "The Caddy archive did not contain caddy.exe."
}
Copy-Item -LiteralPath $caddyFile.FullName -Destination (Join-Path $bundleRoot "caddy.exe") -Force

$ffmpegRoot = Get-ChildItem -LiteralPath $ffmpegExtract -Directory | Where-Object {
    Test-Path -LiteralPath (Join-Path $_.FullName "bin")
} | Select-Object -First 1
if (-not $ffmpegRoot) {
    throw "The FFmpeg archive did not contain a bin directory."
}
$ffmpegSource = Join-Path $ffmpegRoot.FullName "bin"
$ffmpegDestination = Join-Path $bundleRoot "ffmpeg"
$licenseDestination = Join-Path $bundleRoot "licenses"
New-Item -ItemType Directory -Force -Path $ffmpegDestination, $licenseDestination | Out-Null
$ffmpegFiles = @(Get-ChildItem -LiteralPath $ffmpegSource -File | Where-Object {
    $_.Name -in @("ffmpeg.exe", "ffprobe.exe") -or $_.Extension -eq ".dll"
})
foreach ($required in @("ffmpeg.exe", "ffprobe.exe")) {
    if (-not ($ffmpegFiles | Where-Object { $_.Name -eq $required })) {
        throw "The FFmpeg archive is missing $required."
    }
}
foreach ($file in $ffmpegFiles) {
    Copy-Item -LiteralPath $file.FullName -Destination $ffmpegDestination -Force
}
foreach ($noticeName in @("LICENSE.txt", "README.txt")) {
    $noticePath = Join-Path $ffmpegRoot.FullName $noticeName
    if (Test-Path -LiteralPath $noticePath -PathType Leaf) {
        Copy-Item -LiteralPath $noticePath -Destination (Join-Path $bundleRoot "licenses/FFmpeg-$noticeName") -Force
    }
}

# Include application files, launchers, and third-party license notices.
Copy-RequiredFile (Join-Path $PSScriptRoot "Caddyfile") (Join-Path $bundleRoot "Caddyfile")
Copy-RequiredFile (Join-Path $PSScriptRoot "start.ps1") (Join-Path $bundleRoot "start.ps1")
Copy-RequiredFile (Join-Path $PSScriptRoot "stop.ps1") (Join-Path $bundleRoot "stop.ps1")
Copy-RequiredFile (Join-Path $PSScriptRoot "start.bat") (Join-Path $bundleRoot "start.bat")
Copy-RequiredFile (Join-Path $PSScriptRoot "stop.bat") (Join-Path $bundleRoot "stop.bat")
Copy-RequiredFile (Join-Path $PSScriptRoot "README-Windows.md") (Join-Path $bundleRoot "README.md")
Copy-RequiredFile (Join-Path $PSScriptRoot "THIRD-PARTY-NOTICES.md") (Join-Path $bundleRoot "THIRD-PARTY-NOTICES.md")
Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot "licenses") -File | Copy-Item -Destination $licenseDestination -Force
Copy-RequiredFile (Join-Path $repoRoot "LICENSE") (Join-Path $bundleRoot "LICENSE")
Copy-RequiredFile (Join-Path $repoRoot "NOTICE") (Join-Path $bundleRoot "NOTICE")
Copy-RequiredFile (Join-Path $repoRoot "VERSION") (Join-Path $bundleRoot "VERSION")
Copy-RequiredFile (Join-Path $nodeDestination "LICENSE") (Join-Path $bundleRoot "licenses/Node-LICENSE.txt")

# Record component versions and build provenance.
$manifest = [ordered]@{
    application = "Yingce"
    version = $version
    commit = $Commit
    buildTime = $BuildTime
    target = "windows/amd64"
    go = $GoVersion
    node = $versions.node.version
    caddy = $versions.caddy.version
    ffmpeg = $versions.ffmpeg.version
    ffmpegBundled = $true
    ffmpegProvider = "bundled"
    nodeSha256 = $versions.node.sha256
    caddySha256 = $versions.caddy.sha256
    ffmpegSha256 = $versions.ffmpeg.sha256
    database = "sqlite"
    containerRuntime = $null
}
$manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $bundleRoot "build-manifest.json") -Encoding UTF8

# Validate bundled executables and Caddy routing before starting the app.
$nodeExe = Join-Path $nodeDestination "node.exe"
$caddyExe = Join-Path $bundleRoot "caddy.exe"
$ffmpegExe = Join-Path $ffmpegDestination "ffmpeg.exe"
$ffprobeExe = Join-Path $ffmpegDestination "ffprobe.exe"
if ((& $nodeExe --version).Trim() -ne "v$($versions.node.version)") {
    throw "Bundled Node.js version validation failed."
}
if ((& $caddyExe version | Out-String) -notmatch [regex]::Escape("v$($versions.caddy.version)")) {
    throw "Bundled Caddy version validation failed."
}
$ffmpegVersionOutput = & $ffmpegExe -version
if (($ffmpegVersionOutput | Select-Object -First 1 | Out-String) -notmatch [regex]::Escape($versions.ffmpeg.version)) {
    throw "Bundled FFmpeg version validation failed."
}
$ffmpegVersionOutput | Set-Content -LiteralPath (Join-Path $licenseDestination "FFmpeg-build-info.txt") -Encoding UTF8
& $ffprobeExe -version | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Bundled FFprobe failed to start."
}

$env:CANVAS_WEB_DIR = $webDestination.Replace([char]92, [char]47)
$env:CANVAS_INSPIRATION_DIR = (Join-Path $webDestination ".canvas-inspirations/current").Replace([char]92, [char]47)
$env:CANVAS_LOG_DIR = (Join-Path $env:RUNNER_TEMP "portable-caddy-logs").Replace([char]92, [char]47)
New-Item -ItemType Directory -Force -Path $env:CANVAS_LOG_DIR | Out-Null
& $caddyExe validate --config (Join-Path $bundleRoot "Caddyfile") --adapter caddyfile
if ($LASTEXITCODE -ne 0) {
    throw "Caddy configuration validation failed."
}

if ($CreateFullPortable) {
    # Exercise the real portable startup path: SQLite, Agent discovery, FFmpeg,
    # static frontend serving, and the backend health endpoint.
    $smokeData = Join-Path $OutputDirectory "smoke-data"
    $smokeSucceeded = $false
    try {
        & (Join-Path $bundleRoot "start.ps1") -NoBrowser -TimeoutSeconds 240 -DataDirectory $smokeData
        $uiResponse = Invoke-WebRequest -Uri "http://127.0.0.1:3000/" -UseBasicParsing -TimeoutSec 10
        if ($uiResponse.StatusCode -ne 200 -or $uiResponse.Content -notmatch "<html") {
            throw "The packaged frontend did not return index.html."
        }
        $healthResponse = Invoke-WebRequest -Uri "http://127.0.0.1:3000/api/health/ready" -UseBasicParsing -TimeoutSec 10
        if ($healthResponse.StatusCode -ne 200) {
            throw "The packaged backend health endpoint did not return HTTP 200."
        }
        $smokeSucceeded = $true
    }
    finally {
        & (Join-Path $bundleRoot "stop.ps1") -DataDirectory $smokeData
        if ($smokeSucceeded) {
            Remove-Item -LiteralPath $smokeData -Recurse -Force -ErrorAction SilentlyContinue
        }
        else {
            Write-Host "Smoke-test logs were preserved at $smokeData"
        }
    }
    
    $archiveName = "Yingce-Windows-x64-$version.zip"
    $archivePath = Join-Path $OutputDirectory $archiveName
    if (Test-Path -LiteralPath $archivePath) {
        Remove-Item -LiteralPath $archivePath -Force
    }
    Compress-Archive -LiteralPath $bundleRoot -DestinationPath $archivePath -CompressionLevel Optimal -Force
    $archiveHash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    $checksumPath = "$archivePath.sha256"
    "$archiveHash  $archiveName" | Set-Content -LiteralPath $checksumPath -Encoding ASCII
    
    Write-Host "Portable package: $archivePath"
    Write-Host "SHA-256: $archiveHash"
    
    
}
else {
    Write-Host "Skipping standalone ZIP smoke-test and compression on this non-release run."
}

$scoopArchiveName = "Yingce-Scoop-Windows-x64-$version.zip"
$scoopArchivePath = Join-Path $OutputDirectory $scoopArchiveName
$scoopFfmpegBackup = Join-Path $tempRoot "ffmpeg-scoop-dependency"
$scoopSmokeData = Join-Path $OutputDirectory "scoop-smoke-data"
$originalPath = $env:PATH
$scoopSmokeSucceeded = $false
try {
    if (Test-Path -LiteralPath $scoopFfmpegBackup) {
        Remove-Item -LiteralPath $scoopFfmpegBackup -Recurse -Force
    }
    Move-Item -LiteralPath $ffmpegDestination -Destination $scoopFfmpegBackup
    $env:PATH = "$ffmpegSource;$originalPath"

    $manifest.ffmpegBundled = $false
    $manifest.ffmpegProvider = "Scoop dependency: ffmpeg-essentials"
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $bundleRoot "build-manifest.json") -Encoding UTF8

    # Exercise the Scoop layout without a local FFmpeg directory. CI supplies the same
    # pinned FFmpeg binaries through PATH; Scoop supplies them through its shims.
    & (Join-Path $bundleRoot "start.ps1") -NoBrowser -TimeoutSeconds 240 -DataDirectory $scoopSmokeData
    $scoopUiResponse = Invoke-WebRequest -Uri "http://127.0.0.1:3000/" -UseBasicParsing -TimeoutSec 10
    if ($scoopUiResponse.StatusCode -ne 200 -or $scoopUiResponse.Content -notmatch "<html") {
        throw "The Scoop-layout frontend did not return index.html."
    }
    $scoopHealthResponse = Invoke-WebRequest -Uri "http://127.0.0.1:3000/api/health/ready" -UseBasicParsing -TimeoutSec 10
    if ($scoopHealthResponse.StatusCode -ne 200) {
        throw "The Scoop-layout backend health endpoint did not return HTTP 200."
    }
    $scoopSmokeSucceeded = $true
    & (Join-Path $bundleRoot "stop.ps1") -DataDirectory $scoopSmokeData

    if (Test-Path -LiteralPath $scoopArchivePath) {
        Remove-Item -LiteralPath $scoopArchivePath -Force
    }
    Compress-Archive -LiteralPath $bundleRoot -DestinationPath $scoopArchivePath -CompressionLevel Optimal -Force
    $scoopHash = (Get-FileHash -LiteralPath $scoopArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
    "$scoopHash  $scoopArchiveName" | Set-Content -LiteralPath "$scoopArchivePath.sha256" -Encoding ASCII
}
finally {
    if (Test-Path -LiteralPath $scoopSmokeData) {
        & (Join-Path $bundleRoot "stop.ps1") -DataDirectory $scoopSmokeData
    }
    if (Test-Path -LiteralPath $scoopFfmpegBackup) {
        Move-Item -LiteralPath $scoopFfmpegBackup -Destination $ffmpegDestination
    }
    $env:PATH = $originalPath
    $manifest.ffmpegBundled = $true
    $manifest.ffmpegProvider = "bundled"
    $manifest | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $bundleRoot "build-manifest.json") -Encoding UTF8
    if ($scoopSmokeSucceeded) {
        Remove-Item -LiteralPath $scoopSmokeData -Recurse -Force -ErrorAction SilentlyContinue
    }
    else {
        Write-Host "Scoop-layout smoke-test logs were preserved at $scoopSmokeData"
    }
}

Write-Host "Scoop package: $scoopArchivePath"
Write-Host "SHA-256: $scoopHash"
