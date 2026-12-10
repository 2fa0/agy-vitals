<#
.SYNOPSIS
Unified Windows installer for the agy-vitals suite:
  * agy-statusline.exe      - Antigravity CLI terminal statusline
  * AGY Desktop Status      - Antigravity 2.0 Desktop right-pane panel plugin

.DESCRIPTION
Works both remotely via:
  irm https://raw.githubusercontent.com/2fa0/agy-vitals/main/install.ps1 | iex
and locally from a source checkout:
  powershell -ExecutionPolicy Bypass -File .\install.ps1
#>
param(
    [switch]$CliOnly,
    [switch]$PanelOnly,
    [switch]$Link,
    [switch]$Copy,
    [switch]$Doctor,
    [switch]$Json,
    [switch]$Uninstall,
    [string]$Tag = "",
    [string]$CliDir = "",
    [switch]$Help
)

$ErrorActionPreference = "Stop"
$IsScriptFile = [bool]$PSCommandPath

function Stop-Script([int]$Code) {
    if ($IsScriptFile) {
        exit $Code
    }
    if ($Code -ne 0) {
        throw "agy-vitals installer exited with code $Code."
    }
}

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

if ($Help) {
    @"
Usage: .\install.ps1 [OPTIONS]

Installs both the CLI statusline (agy-statusline.exe) and the Desktop side panel plugin by default.

Options:
  -CliOnly        Install only the CLI statusline
  -PanelOnly      Install only the Desktop panel plugin
  -Copy           Copy plugin files into the plugins directory (default)
  -Link           Symlink plugin directory (only valid outside a git checkout)
  -Doctor         Diagnose installation status without making changes
  -Json           With -Doctor: emit machine-readable JSON diagnostics
  -Uninstall      Remove CLI statusline and Desktop panel plugin (keeps config.json & quota.json)
  -Tag <tag>      Pin a release tag, e.g. v0.6.0 (default: latest)
  -CliDir <path>  Override CLI install directory
  -Help           Show this help

Environment variables:
  AGY_STATUSLINE_TAG           Pin release tag (default: latest)
  AGY_STATUSLINE_REPO          Override GitHub repo slug (default: 2fa0/agy-vitals)
  AGY_STATUSLINE_RELEASE_BASE  Override release download base URL (supports file://)
  AGY_CLI_DIR                  Override CLI install directory
  AGY_STATUSLINE_SETTINGS      Override config.json path
"@ | Write-Host
    Stop-Script 0
    return
}

$RepoSlug = if ($env:AGY_STATUSLINE_REPO) { $env:AGY_STATUSLINE_REPO } else { "2fa0/agy-vitals" }
$ReleaseTag = if ($Tag) { $Tag } elseif ($env:AGY_STATUSLINE_TAG) { $env:AGY_STATUSLINE_TAG } else { "latest" }
$HomeDir = if ($env:USERPROFILE) { $env:USERPROFILE } elseif ($HOME) { $HOME } else { throw "Cannot determine user home directory." }
$CliRoot = if ($CliDir) { $CliDir } elseif ($env:AGY_CLI_DIR) { $env:AGY_CLI_DIR } else { Join-Path $HomeDir ".gemini\antigravity-cli" }
$PluginName = "agy-desktop-status"
$PluginDir = Join-Path $HomeDir ".gemini\config\plugins\$PluginName"
$SettingsFile = if ($env:AGY_STATUSLINE_SETTINGS) { $env:AGY_STATUSLINE_SETTINGS } else { Join-Path $HomeDir ".gemini\agy-statusline\config.json" }

$WantCli = -not $PanelOnly
$WantPanel = -not $CliOnly
if ($Json) { $Doctor = $true }

function Write-Info([string]$Msg) { Write-Host "  $Msg" }
function Write-Ok([string]$Msg) { Write-Host "  [OK] $Msg" -ForegroundColor Green }
function Write-WarnMsg([string]$Msg) { Write-Host "  [!] $Msg" -ForegroundColor Yellow }
function Write-Step([string]$Msg) { Write-Host ""; Write-Host $Msg -ForegroundColor Cyan }
function Fail([string]$Msg) {
    Write-Host "  [X] $Msg" -ForegroundColor Red
    if ($IsScriptFile) { exit 1 }
    throw $Msg
}

function Read-Utf8Text([string]$Path) {
    return (Get-Content -Path $Path -Raw -Encoding UTF8)
}

function Write-Utf8Text([string]$Path, [string]$Text) {
    try {
        $enc = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($Path, $Text, $enc)
    } catch {
        # PowerShell 5.1 `-Encoding UTF8` prepends a BOM that breaks strict JSON parsers;
        # use `-Encoding ASCII` when text is pure ASCII so JSON stays BOM-free even in ConstrainedLanguage mode.
        if ($Text -match '[^\x00-\x7F]') {
            Set-Content -Path $Path -Value $Text -Encoding UTF8 -NoNewline
        } else {
            Set-Content -Path $Path -Value $Text -Encoding ASCII -NoNewline
        }
    }
}

function Get-Platform {
    $arch = $env:PROCESSOR_ARCHITECTURE
    if ($arch -eq "ARM64") { return "windows-arm64" }
    if ($arch -eq "AMD64" -or $env:PROCESSOR_ARCHITEW6432 -eq "AMD64") { return "windows-x64" }
    return ""
}

function Get-ReleaseBase {
    if ($env:AGY_STATUSLINE_RELEASE_BASE) {
        return $env:AGY_STATUSLINE_RELEASE_BASE.TrimEnd("/")
    }
    if ($ReleaseTag -eq "latest") {
        return "https://github.com/$RepoSlug/releases/latest/download"
    }
    return "https://github.com/$RepoSlug/releases/download/$ReleaseTag"
}

function Resolve-FileUri([string]$Url) {
    try {
        return ([System.Uri]$Url).LocalPath
    } catch {
        $path = $Url -replace '^file:///?', ''
        try {
            $path = [System.Uri]::UnescapeDataString($path)
        } catch {
            $decoded = ""
            $i = 0
            while ($i -lt $path.Length) {
                if ($path[$i] -eq '%' -and ($i + 2) -lt $path.Length) {
                    $hex = $path.Substring($i + 1, 2)
                    if ($hex -match '^[0-9a-fA-F]{2}$') {
                        $decoded += [string][char][int]("0x$hex")
                        $i += 3
                        continue
                    }
                }
                $decoded += $path[$i]
                $i++
            }
            $path = $decoded
        }
        return $path.Replace('/', '\')
    }
}

function Expand-ZipArchive([string]$ZipPath, [string]$DestDir) {
    # Clear the target first: Expand-Archive refuses to overwrite, and -Force reaches for a
    # three-argument ExtractToDirectory overload some .NET Framework builds do not expose.
    if (Test-Path $DestDir) { Remove-Item -Path $DestDir -Recurse -Force }
    $prevProgress = $global:ProgressPreference
    $global:ProgressPreference = "SilentlyContinue"
    try {
        try {
            Expand-Archive -Path $ZipPath -DestinationPath $DestDir -ErrorAction Stop
            return
        } catch {
            # Hosts that bind Expand-Archive to a missing overload must still install:
            # fall back to the bsdtar that ships with Windows 10 1803 and later.
            $tar = Join-Path $env:SystemRoot "System32\tar.exe"
            if (!(Test-Path $tar)) {
                throw "Cannot extract $ZipPath. Expand-Archive failed ($($_.Exception.Message)) and $tar is missing."
            }
            if (Test-Path $DestDir) { Remove-Item -Path $DestDir -Recurse -Force }
            New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
        }
        & $tar -xf $ZipPath -C $DestDir
        if ($LASTEXITCODE -ne 0) { throw "tar could not extract $ZipPath (exit $LASTEXITCODE)." }
    } finally {
        $global:ProgressPreference = $prevProgress
    }
}

function Fetch-File([string]$Url, [string]$Dest) {
    if ($Url -match '^file://') {
        $localPath = Resolve-FileUri $Url
        if (!(Test-Path $localPath)) {
            throw "Local release file not found: $localPath"
        }
        Copy-Item -Path $localPath -Destination $Dest -Force
        return
    }
    $prevProgress = $global:ProgressPreference
    $global:ProgressPreference = "SilentlyContinue"
    try {
        Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $Dest
    } finally {
        $global:ProgressPreference = $prevProgress
    }
}

function Unblock-Path([string]$Path) {
    if (!(Test-Path $Path)) { return }
    try {
        if (Test-Path $Path -PathType Container) {
            Get-ChildItem -Path $Path -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue
        } else {
            Unblock-File -Path $Path -ErrorAction SilentlyContinue
        }
    } catch {}
}

function Get-Sha256Hex([string]$FilePath) {
    # 1. Built-in cmdlet (catalog-signed, works in ConstrainedLanguage mode).
    try {
        $hash = (Get-FileHash -LiteralPath $FilePath -Algorithm SHA256 -ErrorAction Stop).Hash
        if ($hash -match '^[0-9a-fA-F]{64}$') {
            return $hash.ToLower()
        }
    } catch {}

    # 2. Direct .NET API (handles hosts with a broken PSModulePath in FullLanguage mode).
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $stream = [System.IO.File]::OpenRead($FilePath)
            try {
                $bytes = $sha.ComputeHash($stream)
            } finally {
                $stream.Dispose()
            }
        } finally {
            $sha.Dispose()
        }
        $hex = ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLower()
        if ($hex -match '^[0-9a-f]{64}$') {
            return $hex
        }
    } catch {}

    # 3. Native certutil.exe (works even when both modules and .NET methods are restricted).
    $certutil = Join-Path $env:SystemRoot "System32\certutil.exe"
    if (Test-Path $certutil) {
        try {
            $lines = & $certutil -hashfile $FilePath SHA256
            if ($LASTEXITCODE -eq 0) {
                foreach ($line in $lines) {
                    $compact = ("$line" -replace '\s+', '')
                    if ($compact -match '^[0-9a-fA-F]{64}$') {
                        return $compact.ToLower()
                    }
                }
            }
        } catch {}
    }

    throw "Unable to compute SHA256 checksum for $FilePath."
}

function Verify-Checksum([string]$SumsFile, [string]$AssetName, [string]$FilePath) {
    if (!(Test-Path $SumsFile)) { return }
    $expected = ""
    foreach ($line in (Get-Content -Path $SumsFile -Encoding UTF8)) {
        if ($line -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$') {
            if ($Matches[2] -eq $AssetName) {
                $expected = $Matches[1].ToLower()
                break
            }
        }
    }
    if (!$expected) {
        Write-WarnMsg "SHA256SUMS.txt does not list $AssetName; skipping checksum verification."
        return
    }
    $actual = Get-Sha256Hex $FilePath
    if ($actual -ne $expected) {
        Write-WarnMsg "Checksum mismatch for $AssetName"
        Write-Info "Expected: $expected"
        Write-Info "Actual:   $actual"
        Fail "Download may be corrupted or tampered with. Installation aborted."
    }
    Write-Ok "Checksum verified: $AssetName"
}

function Install-WindowsBinary([string]$Source, [string]$Dest) {
    $destDir = Split-Path -Parent $Dest
    if (!(Test-Path $destDir)) { New-Item -ItemType Directory -Force -Path $destDir | Out-Null }
    $baseName = Split-Path -Leaf $Dest
    Get-ChildItem -Path $destDir -Filter "$baseName.old.*" -ErrorAction SilentlyContinue | ForEach-Object {
        Remove-Item -Path $_.FullName -Force -ErrorAction SilentlyContinue
    }
    try {
        Copy-Item -Path $Source -Destination $Dest -Force
    } catch {
        if (Test-Path $Dest) {
            $stale = "$Dest.old.$PID"
            try {
                Move-Item -Path $Dest -Destination $stale -Force
                Copy-Item -Path $Source -Destination $Dest -Force
            } catch {
                Fail "Cannot replace $Dest because it is currently in use. Please close Antigravity Desktop and re-run the installer."
            }
        } else {
            throw
        }
    }
    Unblock-Path $Dest
}

function Probe-Binary([string]$BinPath, [string]$Label) {
    try {
        $out = (& $BinPath --version 2>&1 | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and $out) {
            Write-Ok "${Label}: $out"
            return
        }
        Write-WarnMsg "$Label failed to start (exit $LASTEXITCODE): $out"
    } catch {
        Write-WarnMsg "$Label failed to start: $($_.Exception.Message)"
    }
    Write-Info "If Windows Defender / SmartScreen blocked the binary, run: Unblock-File `"$BinPath`""
    Fail "$Label self-check failed."
}

function Run-BinaryVersion([string]$BinPath) {
    try {
        $out = (& $BinPath --version 2>&1 | Out-String).Trim()
        return @{ Ok = ($LASTEXITCODE -eq 0 -and [bool]$out); Output = $out }
    } catch {
        return @{ Ok = $false; Output = $_.Exception.Message }
    }
}

function Resolve-PanelNativeSource([string]$Dir) {
    if (!$Dir) { return "" }
    $packaged = Join-Path $Dir "bin\windows-x64\agy-desktop-backend.exe"
    if (Test-Path $packaged) { return $packaged }
    $built = Join-Path $Dir "sidecars\status\agy-desktop-backend.exe"
    if (Test-Path $built) { return $built }
    return ""
}

function Set-PanelWindowsBackendCommands([string]$TargetDir) {
    $sidecarPath = Join-Path $TargetDir "sidecars\status\sidecar.json"
    $sidecar = (Read-Utf8Text $sidecarPath) | ConvertFrom-Json
    $sidecar.command = "./agy-desktop-backend.exe"
    $sidecarJson = (($sidecar | ConvertTo-Json -Depth 20) -replace "`r`n", "`n") + "`n"
    Write-Utf8Text $sidecarPath $sidecarJson

    # Windows runs hook commands via `cmd /c`, which rejects leading `./` forward slashes.
    $hooksPath = Join-Path $TargetDir "hooks.json"
    $hooksRaw = Read-Utf8Text $hooksPath
    $hooksFixed = $hooksRaw.Replace("./sidecars/status/agy-desktop-backend.exe hook", ".\\sidecars\\status\\agy-desktop-backend.exe hook")
    $hooksFixed = $hooksFixed.Replace("./sidecars/status/agy-desktop-backend hook", ".\\sidecars\\status\\agy-desktop-backend.exe hook")
    Write-Utf8Text $hooksPath $hooksFixed
}

function Copy-PanelDirectoryMerge([string]$SourceDir, [string]$DestDir, [string[]]$ExcludeNames = @()) {
    New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    Get-ChildItem -Path $SourceDir -Force | ForEach-Object {
        if ($ExcludeNames -contains $_.Name) { return }
        if ($_.Name -like "*.obj" -or $_.Name -like "*.pdb" -or $_.Name -like "*.old.*") { return }
        $dest = Join-Path $DestDir $_.Name
        if ($_.PSIsContainer) {
            Copy-PanelDirectoryMerge $_.FullName $dest $ExcludeNames
        } elseif ($_.Name -like "*.exe") {
            Install-WindowsBinary $_.FullName $dest
        } else {
            Copy-Item -Path $_.FullName -Destination $dest -Force
        }
    }
}

function Copy-PanelTree([string]$SourceDir, [string]$DestDir) {
    New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    Get-ChildItem -Path $SourceDir -Force | Where-Object {
        $_.Name -notin @("node_modules", "__pycache__", "tests", ".DS_Store", "macos-notch", "VERSION", ".zig-cache") -and
        $_.Name -notlike "*.obj" -and $_.Name -notlike "*.pdb" -and $_.Name -notlike "*.old.*"
    } | ForEach-Object {
        $dest = Join-Path $DestDir $_.Name
        if ($_.PSIsContainer) {
            if ($_.Name -eq "ui") {
                Copy-PanelDirectoryMerge $_.FullName $dest @("node_modules")
            } else {
                Copy-PanelDirectoryMerge $_.FullName $dest
            }
        } elseif ($_.Name -like "*.exe") {
            Install-WindowsBinary $_.FullName $dest
        } else {
            Copy-Item -Path $_.FullName -Destination $dest -Force
        }
    }
}

function Install-PanelFromDir([string]$SourceDir, [string]$TargetDir) {
    $nativeSource = Resolve-PanelNativeSource $SourceDir
    if (!$nativeSource) {
        Fail "Native Windows backend missing in $SourceDir."
    }
    $pluginsRoot = Split-Path -Parent $TargetDir
    New-Item -ItemType Directory -Force -Path $pluginsRoot | Out-Null
    if (Test-Path $TargetDir) {
        try {
            Remove-Item -Recurse -Force $TargetDir
        } catch {
            Write-Info "Existing plugin directory is in use; updating files in place..."
        }
    }
    Copy-PanelTree $SourceDir $TargetDir
    $destBackend = Join-Path $TargetDir "sidecars\status\agy-desktop-backend.exe"
    Install-WindowsBinary $nativeSource $destBackend
    Set-PanelWindowsBackendCommands $TargetDir
    Unblock-Path $TargetDir
    Write-Ok "Installed $PluginName to $TargetDir"
}

# Detect local source checkout vs remote `irm | iex`.
$LocalRoot = ""
if ($PSScriptRoot) {
    $candidate = $PSScriptRoot
    if ((Test-Path (Join-Path $candidate "main.zig")) -and (Test-Path (Join-Path $candidate "desktop-panel\plugin.json"))) {
        $LocalRoot = $candidate
    }
}

# ------------------------------------------------------------------ Diagnostics

function Get-Remediation([string]$Code) {
    switch ($Code) {
        "cli_missing" { return "CLI statusline not found; run .\install.ps1 -CliOnly to install." }
        "cli_not_runnable" { return "CLI binary failed to run; unblock it with Unblock-File or reinstall." }
        "panel_missing" { return "Desktop panel plugin not found; run .\install.ps1 -PanelOnly and restart Antigravity Desktop." }
        "manifest_missing" { return "plugin.json is missing in the plugin directory; reinstall the panel plugin." }
        "manifest_invalid" { return "plugin.json is unreadable or missing a version; reinstall the panel plugin." }
        "backend_missing" { return "Native Windows backend missing; reinstall the panel plugin." }
        "backend_not_runnable" { return "Native backend failed to start; unblock it with Unblock-File or reinstall, then restart Antigravity Desktop." }
        "hooks_invalid_windows_path" { return "hooks.json uses a POSIX './' path which fails under Windows cmd /c; reinstall the panel plugin." }
        "version_mismatch" { return "Plugin manifest and native backend versions differ; reinstall the panel plugin." }
        "statusline_not_configured" { return "CLI is installed but settings.json has no statusLine entry; add it to $CliRoot\settings.json." }
        default { return "" }
    }
}

function Invoke-Doctor {
    $cliBin = Join-Path $CliRoot "agy-statusline.exe"
    $backend = Join-Path $PluginDir "sidecars\status\agy-desktop-backend.exe"
    $manifest = Join-Path $PluginDir "plugin.json"
    $hooksPath = Join-Path $PluginDir "hooks.json"
    $settings = Join-Path $CliRoot "settings.json"
    $sourceVersion = ""
    if ($LocalRoot -and (Test-Path (Join-Path $LocalRoot "VERSION"))) {
        $sourceVersion = (Read-Utf8Text (Join-Path $LocalRoot "VERSION")).Trim()
    }

    $script:DoctorChecks = @()
    $script:DoctorCodes = @()
    function Add-Check([string]$Key, [string]$Value, [string]$Code) {
        $script:DoctorChecks += [ordered]@{ key = $Key; value = $Value; code = $Code }
        if ($Code -and $Code -ne "ok" -and ($script:DoctorCodes -notcontains $Code)) {
            $script:DoctorCodes += $Code
        }
    }

    $platStr = "Windows $($env:PROCESSOR_ARCHITECTURE)"
    Add-Check "platform" $platStr "ok"
    Add-Check "release_channel" $ReleaseTag "ok"

    $cliOk = $false
    if (Test-Path $cliBin) {
        Add-Check "cli.path" $cliBin "ok"
        $probe = Run-BinaryVersion $cliBin
        if ($probe.Ok) {
            Add-Check "cli.version" $probe.Output "ok"
            $cliOk = $true
        } else {
            Add-Check "cli.version" $(if ($probe.Output) { $probe.Output } else { "no output" }) "cli_not_runnable"
        }
        if ($cliOk) {
            $configured = $false
            if (Test-Path $settings) {
                try {
                    $rawSettings = Read-Utf8Text $settings
                    if ($rawSettings -match 'agy-statusline') { $configured = $true }
                } catch {}
            }
            if ($configured) {
                Add-Check "cli.statusline" "configured" "ok"
            } else {
                Add-Check "cli.statusline" "missing" "statusline_not_configured"
            }
        }
    } else {
        Add-Check "cli.path" $cliBin "cli_missing"
    }

    if (Test-Path $PluginDir) {
        Add-Check "panel.dir" $PluginDir "ok"
        $pluginVersion = ""
        if (Test-Path $manifest) {
            try {
                $mObj = (Read-Utf8Text $manifest) | ConvertFrom-Json
                if ($mObj.version) { $pluginVersion = "$($mObj.version)".Trim() }
            } catch {}
            if ($pluginVersion) {
                Add-Check "panel.version" $pluginVersion "ok"
            } else {
                Add-Check "panel.version" "unreadable or missing version" "manifest_invalid"
            }
        } else {
            Add-Check "panel.manifest" $manifest "manifest_missing"
        }

        if (Test-Path $hooksPath) {
            try {
                $hooksRaw = Read-Utf8Text $hooksPath
                if ($hooksRaw -match '"./sidecars/status/agy-desktop-backend') {
                    Add-Check "panel.hooks" "posix ./ path breaks cmd /c" "hooks_invalid_windows_path"
                } else {
                    Add-Check "panel.hooks" "windows-compatible" "ok"
                }
            } catch {}
        }

        if (Test-Path $backend) {
            $bProbe = Run-BinaryVersion $backend
            if ($bProbe.Ok) {
                Add-Check "backend.version" $bProbe.Output "ok"
                $parts = $bProbe.Output -split '\s+'
                $backendVer = if ($parts.Length -gt 0) { $parts[$parts.Length - 1] } else { "" }
                if ($pluginVersion -and $backendVer -and $pluginVersion -ne $backendVer) {
                    Add-Check "backend.version_match" "$pluginVersion != $backendVer" "version_mismatch"
                } elseif ($sourceVersion -and $pluginVersion -and $pluginVersion -ne $sourceVersion) {
                    Add-Check "plugin.bundle_version" $sourceVersion "version_mismatch"
                }
            } else {
                Add-Check "backend.version" $(if ($bProbe.Output) { $bProbe.Output } else { "no output" }) "backend_not_runnable"
            }
        } else {
            Add-Check "backend.path" $backend "backend_missing"
        }
    } else {
        Add-Check "panel.dir" $PluginDir "panel_missing"
    }

    $ok = ($script:DoctorCodes.Count -eq 0)
    if ($Json) {
        $rem = [ordered]@{}
        foreach ($code in $script:DoctorCodes) { $rem[$code] = Get-Remediation $code }
        $payload = [ordered]@{
            ok          = $ok
            platform    = $platStr
            release     = $ReleaseTag
            codes       = @($script:DoctorCodes)
            remediation = $rem
            checks      = @($script:DoctorChecks)
        }
        Write-Output ($payload | ConvertTo-Json -Depth 10 -Compress)
        if ($ok) { Stop-Script 0; return }
        if ($IsScriptFile) { exit 1 }
        return
    }

    Write-Step "AGY Vitals Diagnostics (Windows)"
    foreach ($item in $script:DoctorChecks) {
        if ($item.code -eq "ok") {
            Write-Ok "$($item.key): $($item.value)"
        } else {
            Write-WarnMsg "$($item.key): $($item.value) [$($item.code)]"
        }
    }
    if (-not $ok) {
        Write-Step "Suggested Fixes"
        foreach ($code in $script:DoctorCodes) {
            Write-Info "[$code] $(Get-Remediation $code)"
        }
        if ($IsScriptFile) { exit 1 }
        return
    }
    Write-Step "All checks passed."
    Stop-Script 0
    return
}

# -------------------------------------------------------------------- Uninstall

function Invoke-Uninstall {
    Write-Step "Uninstalling agy-vitals"
    if (Test-Path $PluginDir) {
        try {
            Remove-Item -Recurse -Force $PluginDir
            Write-Ok "Removed $PluginDir"
        } catch {
            Fail "Failed to remove $PluginDir (is Antigravity Desktop still running?). Close Antigravity Desktop and retry."
        }
    } else {
        Write-Info "Desktop panel plugin is not installed."
    }
    $cliBin = Join-Path $CliRoot "agy-statusline.exe"
    if (Test-Path $cliBin) {
        Remove-Item -Force $cliBin
        Write-Ok "Removed $cliBin"
    } else {
        Write-Info "CLI statusline is not installed."
    }
    Write-Info "Preserved $SettingsFile and quota.json."
    Write-Info "If statusLine is still configured in $CliRoot\settings.json, remove it manually (or run /statusline delete in agy)."
    Stop-Script 0
    return
}

if ($Doctor) { Invoke-Doctor; return }
if ($Uninstall) { Invoke-Uninstall; return }

# ---------------------------------------------------------------------- Install

if (-not $WantCli -and -not $WantPanel) {
    Fail "Nothing selected. Use default (both), -CliOnly, or -PanelOnly."
}

$Platform = Get-Platform
if (-not $LocalRoot -and $Platform -ne "windows-x64") {
    Write-WarnMsg "Detected Windows architecture '$($env:PROCESSOR_ARCHITECTURE)'. Release builds target windows-x64 (runs via emulation on Windows ARM64)."
    $Platform = "windows-x64"
}

$TempBase = if ($env:TEMP) { $env:TEMP } elseif ($env:TMP) { $env:TMP } else { $HomeDir }
$TmpDir = Join-Path $TempBase ("agy-vitals-install-" + $PID + "-" + (Get-Random))
New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null

try {
    $SumsFile = Join-Path $TmpDir "SHA256SUMS.txt"
    if (-not $LocalRoot) {
        try {
            Fetch-File "$(Get-ReleaseBase)/SHA256SUMS.txt" $SumsFile
        } catch {
            Write-WarnMsg "Release has no SHA256SUMS.txt; skipping checksum verification."
        }
    }

    Write-Step "agy-vitals Installer (Windows)"
    Write-Info "Platform: $Platform$(if ($LocalRoot) { ' (local source)' } else { '' })"
    Write-Info "Release:  $ReleaseTag"

    if ($WantCli) {
        Write-Step "Installing CLI statusline"
        $cliDest = Join-Path $CliRoot "agy-statusline.exe"
        if ($LocalRoot) {
            $localCli = Join-Path $LocalRoot "agy-statusline.exe"
            if (!(Test-Path $localCli)) {
                Fail "Local mode requires agy-statusline.exe. Run .\build.ps1 first."
            }
            Install-WindowsBinary $localCli $cliDest
        } else {
            $asset = "agy-statusline-windows-x64.zip"
            $zipPath = Join-Path $TmpDir $asset
            Write-Info "Downloading $asset ..."
            Fetch-File "$(Get-ReleaseBase)/$asset" $zipPath
            Verify-Checksum $SumsFile $asset $zipPath
            $cliExtract = Join-Path $TmpDir "cli"
            Expand-ZipArchive $zipPath $cliExtract
            $extractedBin = Join-Path $cliExtract "agy-statusline.exe"
            if (!(Test-Path $extractedBin)) {
                Fail "Archive $asset does not contain agy-statusline.exe."
            }
            Install-WindowsBinary $extractedBin $cliDest
        }
        Probe-Binary $cliDest "agy-statusline.exe"
    }

    if ($WantPanel) {
        Write-Step "Installing Desktop side panel plugin"
        $panelArgs = @{}
        if ($Link -and $LocalRoot) { $panelArgs["Link"] = $true }
        if ($LocalRoot) {
            $panelScript = Join-Path $LocalRoot "desktop-panel\install.ps1"
            if (!(Test-Path $panelScript)) { Fail "Missing $panelScript" }
            & $panelScript @panelArgs
        } else {
            if ($Link) {
                Write-WarnMsg "-Link only applies to local installations; using copy mode for release archive."
            }
            $asset = "agy-desktop-status-plugin.zip"
            $zipPath = Join-Path $TmpDir $asset
            Write-Info "Downloading $asset ..."
            Fetch-File "$(Get-ReleaseBase)/$asset" $zipPath
            Verify-Checksum $SumsFile $asset $zipPath
            $panelExtract = Join-Path $TmpDir "plugin"
            Expand-ZipArchive $zipPath $panelExtract
            $root = Join-Path $panelExtract $PluginName
            if (!(Test-Path (Join-Path $root "plugin.json"))) { $root = $panelExtract }
            # Install in-process instead of invoking extracted install.ps1 from disk,
            # which fails under default Restricted/AllSigned ExecutionPolicy and WDAC/AppLocker.
            Install-PanelFromDir $root $PluginDir
        }
        $backendExe = Join-Path $PluginDir "sidecars\status\agy-desktop-backend.exe"
        Unblock-Path $PluginDir
        Probe-Binary $backendExe "agy-desktop-backend.exe"
    }

    if ($WantPanel) {
        if (Test-Path $SettingsFile) {
            Write-Info "Config already exists, preserving: $SettingsFile"
        } else {
            $settingsParent = Split-Path -Parent $SettingsFile
            if (!(Test-Path $settingsParent)) { New-Item -ItemType Directory -Force -Path $settingsParent | Out-Null }
            $defaultConfig = @"
{
  "enabled": true,
  "layout": "compact",
  "pollSec": 0,
  "lowSpeedWarnTokS": 50,
  "cli": { "theme": "auto" },
  "thresholds": { "waitSec": 20, "stallSec": 25, "toolGraceSec": 120 },
  "modules": { "session": true, "quota": true, "history": true, "context": true, "models": true },
  "debug": false
}
"@
            $defaultConfigLf = ($defaultConfig -replace "`r`n", "`n") + "`n"
            Write-Utf8Text $SettingsFile $defaultConfigLf
            Write-Ok "Wrote default config to $SettingsFile"
        }
    }

    Write-Step "Done!"
    if ($WantCli) {
        $cliCmdJson = (Join-Path $CliRoot "agy-statusline.exe").Replace("\", "\\")
        Write-Info "CLI: add the following to $CliRoot\settings.json :"
        Write-Host ""
        Write-Host "    {"
        Write-Host '      "statusLine": {'
        Write-Host '        "type": "command",'
        Write-Host "        `"command`": `"$cliCmdJson`","
        Write-Host '        "stack_with_default": true'
        Write-Host "      }"
        Write-Host "    }"
        Write-Host ""
    }
    if ($WantPanel) {
        Write-Info "Desktop Panel: restart Antigravity Desktop, then click '+' in the top-right auxiliary pane -> AGY Status."
    }
    Write-Info "Diagnostics: re-run with -Doctor (or -Doctor -Json)."
} finally {
    if (Test-Path $TmpDir) {
        Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
    }
}
