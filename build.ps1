<#
.SYNOPSIS
Build agy-statusline.exe and desktop-panel\sidecars\status\agy-desktop-backend.exe on Windows.

.DESCRIPTION
Requires Zig 0.14.1 on PATH (or set $env:ZIG). Downloads the SQLite amalgamation
into .zig-cache on first run and statically links it into both binaries.
#>
param(
    [switch]$CliOnly,
    [switch]$PanelOnly,
    [string]$SqliteDir = ""
)

$ErrorActionPreference = "Stop"

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

$Root = $PSScriptRoot
$Zig = if ($env:ZIG) { $env:ZIG } else { "zig" }
if (!(Get-Command $Zig -ErrorAction SilentlyContinue)) {
    throw "Zig 0.14.1 is required. Install Zig and ensure 'zig' is on PATH (or set `$env:ZIG)."
}

$WantCli = -not $PanelOnly
$WantPanel = -not $CliOnly
if (-not $WantCli -and -not $WantPanel) {
    throw "Nothing selected; omit both -CliOnly and -PanelOnly to build everything."
}

$SqliteVersion = "3490100"
$SqliteCache = if ($SqliteDir) { $SqliteDir } else { Join-Path $Root ".zig-cache\sqlite-amalgamation-$SqliteVersion" }
$SqliteC = Join-Path $SqliteCache "sqlite3.c"

if (!(Test-Path $SqliteC)) {
    $cacheParent = Split-Path -Parent $SqliteCache
    New-Item -ItemType Directory -Force -Path $cacheParent | Out-Null
    $zipPath = Join-Path $cacheParent "sqlite-amalgamation-$SqliteVersion.zip"
    $url = "https://www.sqlite.org/2025/sqlite-amalgamation-$SqliteVersion.zip"
    Write-Host "Downloading SQLite amalgamation from $url ..."
    $prevProgress = $global:ProgressPreference
    $global:ProgressPreference = "SilentlyContinue"
    try {
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $zipPath
        Expand-Archive -Path $zipPath -DestinationPath $cacheParent -Force
    } finally {
        $global:ProgressPreference = $prevProgress
    }
    Remove-Item -Force $zipPath -ErrorAction SilentlyContinue
}

if (!(Test-Path $SqliteC)) {
    throw "sqlite3.c not found at $SqliteC"
}

Push-Location $Root
try {
    if ($WantCli) {
        Write-Host "Building agy-statusline.exe ..."
        & $Zig build-exe main.zig `
            -cflags "-DSQLITE_THREADSAFE=0" "-DSQLITE_OMIT_LOAD_EXTENSION" "--" `
            $SqliteC `
            -I $SqliteCache `
            -target x86_64-windows-gnu -O ReleaseFast -fstrip -lc `
            "-femit-bin=agy-statusline.exe"
        if ($LASTEXITCODE -ne 0) { throw "Failed to build agy-statusline.exe" }
        Write-Host "Built $(Join-Path $Root 'agy-statusline.exe')"
    }

    if ($WantPanel) {
        Write-Host "Building desktop-panel\sidecars\status\agy-desktop-backend.exe ..."
        Copy-Item -Path (Join-Path $Root "VERSION") -Destination (Join-Path $Root "desktop-panel\VERSION") -Force
        $outDir = Join-Path $Root "desktop-panel\sidecars\status"
        New-Item -ItemType Directory -Force -Path $outDir | Out-Null
        $outBin = Join-Path $outDir "agy-desktop-backend.exe"
        & $Zig build-exe desktop-panel/backend.zig `
            -cflags "-DSQLITE_THREADSAFE=0" "-DSQLITE_OMIT_LOAD_EXTENSION" "--" `
            $SqliteC `
            -I $SqliteCache `
            -target x86_64-windows-gnu -O ReleaseSafe -fstrip -lc `
            "-femit-bin=$outBin"
        if ($LASTEXITCODE -ne 0) { throw "Failed to build agy-desktop-backend.exe" }
        Write-Host "Built $outBin"
    }
} finally {
    Pop-Location
}
