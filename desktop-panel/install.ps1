<#
.SYNOPSIS
Install, diagnose, or uninstall the AGY Desktop Status right-pane plugin on Windows.

.DESCRIPTION
Works both locally (from an extracted release ZIP or source checkout) and remotely via:
  irm https://raw.githubusercontent.com/2fa0/agy-vitals/main/desktop-panel/install.ps1 | iex
#>
param(
    [switch]$Uninstall,
    [switch]$Link,
    [switch]$Copy,
    [switch]$Doctor,
    [switch]$Json,
    [string]$Tag = "",
    [switch]$Help
)

$ErrorActionPreference = "Stop"
$IsScriptFile = [bool]$PSCommandPath

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

if ($Help) {
    @"
Usage: .\install.ps1 [OPTIONS]

Install, diagnose, or uninstall the AGY Desktop Status right-pane plugin for Antigravity 2.0 Desktop on Windows.

Options:
  -Copy        Copy plugin files into %USERPROFILE%\.gemini\config\plugins\agy-desktop-status (default)
  -Link        Symlink to the local directory (not allowed from a git checkout)
  -Doctor      Diagnose installation status
  -Json        With -Doctor: emit machine-readable JSON diagnostics
  -Uninstall   Remove the installed plugin directory
  -Tag <tag>   Pin a release tag for remote install (default: latest)
  -Help        Show this help
"@ | Write-Host
    if ($IsScriptFile) { exit 0 }
    return
}

$PluginName = "agy-desktop-status"
$HomeDir = if ($env:USERPROFILE) { $env:USERPROFILE } elseif ($HOME) { $HOME } else { throw "Cannot determine user home directory." }
$PluginsRoot = Join-Path $HomeDir ".gemini\config\plugins"
$TargetDir = Join-Path $PluginsRoot $PluginName
$RepoSlug = if ($env:AGY_STATUSLINE_REPO) { $env:AGY_STATUSLINE_REPO } else { "2fa0/agy-vitals" }
$ReleaseTag = if ($Tag) { $Tag } elseif ($env:AGY_STATUSLINE_TAG) { $env:AGY_STATUSLINE_TAG } else { "latest" }

if ($Json) { $Doctor = $true }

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
        if (!(Test-Path $localPath)) { throw "Local file not found: $localPath" }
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
                throw "Cannot replace $Dest because it is currently in use. Please close Antigravity Desktop and re-run the installer."
            }
        } else {
            throw
        }
    }
    Unblock-Path $Dest
}

function Resolve-NativeSource([string]$Dir) {
    if (!$Dir) { return "" }
    $packaged = Join-Path $Dir "bin\windows-x64\agy-desktop-backend.exe"
    if (Test-Path $packaged) { return $packaged }
    $built = Join-Path $Dir "sidecars\status\agy-desktop-backend.exe"
    if (Test-Path $built) { return $built }
    return ""
}

function Set-WindowsBackendCommands([string]$PluginDir) {
    $SidecarPath = Join-Path $PluginDir "sidecars\status\sidecar.json"
    $Sidecar = (Read-Utf8Text $SidecarPath) | ConvertFrom-Json
    $Sidecar.command = "./agy-desktop-backend.exe"
    $SidecarJson = (($Sidecar | ConvertTo-Json -Depth 20) -replace "`r`n", "`n") + "`n"
    Write-Utf8Text $SidecarPath $SidecarJson

    # Windows runs hook commands via `cmd /c`, which rejects leading `./` forward slashes.
    $HooksPath = Join-Path $PluginDir "hooks.json"
    $HooksRaw = Read-Utf8Text $HooksPath
    $HooksFixed = $HooksRaw.Replace("./sidecars/status/agy-desktop-backend.exe hook", ".\\sidecars\\status\\agy-desktop-backend.exe hook")
    $HooksFixed = $HooksFixed.Replace("./sidecars/status/agy-desktop-backend hook", ".\\sidecars\\status\\agy-desktop-backend.exe hook")
    Write-Utf8Text $HooksPath $HooksFixed
}

function Copy-DirectoryMerge([string]$SourceDir, [string]$DestDir, [string[]]$ExcludeNames = @()) {
    New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    Get-ChildItem -Path $SourceDir -Force | ForEach-Object {
        if ($ExcludeNames -contains $_.Name) { return }
        if ($_.Name -like "*.obj" -or $_.Name -like "*.pdb" -or $_.Name -like "*.old.*") { return }
        $Dest = Join-Path $DestDir $_.Name
        if ($_.PSIsContainer) {
            Copy-DirectoryMerge $_.FullName $Dest $ExcludeNames
        } elseif ($_.Name -like "*.exe") {
            Install-WindowsBinary $_.FullName $Dest
        } else {
            Copy-Item -Path $_.FullName -Destination $Dest -Force
        }
    }
}

function Copy-PluginTree([string]$SourceDir, [string]$DestDir) {
    New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    Get-ChildItem -Path $SourceDir -Force | Where-Object {
        $_.Name -notin @("node_modules", "__pycache__", "tests", ".DS_Store", "macos-notch", "VERSION", ".zig-cache") -and
        $_.Name -notlike "*.obj" -and $_.Name -notlike "*.pdb" -and $_.Name -notlike "*.old.*"
    } | ForEach-Object {
        $Dest = Join-Path $DestDir $_.Name
        if ($_.PSIsContainer) {
            if ($_.Name -eq "ui") {
                Copy-DirectoryMerge $_.FullName $Dest @("node_modules")
            } else {
                Copy-DirectoryMerge $_.FullName $Dest
            }
        } elseif ($_.Name -like "*.exe") {
            Install-WindowsBinary $_.FullName $Dest
        } else {
            Copy-Item -Path $_.FullName -Destination $Dest -Force
        }
    }
}

function Same-Path([string]$A, [string]$B) {
    if (!(Test-Path $A) -or !(Test-Path $B)) { return $false }
    return ((Resolve-Path $A).Path -ieq (Resolve-Path $B).Path)
}

if ($Uninstall) {
    if (Test-Path $TargetDir) {
        try {
            Remove-Item -Recurse -Force $TargetDir
            Write-Host "Removed $TargetDir"
        } catch {
            throw "Failed to remove $TargetDir (is Antigravity Desktop still running?). Close Antigravity Desktop and retry."
        }
    } else {
        Write-Host "$TargetDir is not installed."
    }
    if ($IsScriptFile) { exit 0 }
    return
}

$ScriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { "" }

if ($Doctor) {
    if ($ScriptDir) {
        $rootInstaller = Join-Path (Split-Path -Parent $ScriptDir) "install.ps1"
        if (Test-Path $rootInstaller) {
            $fwd = @{ Doctor = $true }
            if ($Json) { $fwd["Json"] = $true }
            & $rootInstaller @fwd
            if ($IsScriptFile) { exit $LASTEXITCODE }
            return
        }
    }
    $script:PanelChecks = @()
    $script:PanelCodes = @()
    function Add-PanelCheck([string]$Key, [string]$Value, [string]$Code) {
        $script:PanelChecks += [ordered]@{ key = $Key; value = $Value; code = $Code }
        if ($Code -and $Code -ne "ok" -and ($script:PanelCodes -notcontains $Code)) { $script:PanelCodes += $Code }
    }
    $platStr = "Windows $($env:PROCESSOR_ARCHITECTURE)"
    Add-PanelCheck "platform" $platStr "ok"
    $installed = Test-Path $TargetDir
    if ($installed) {
        Add-PanelCheck "panel.dir" $TargetDir "ok"
        $manifest = Join-Path $TargetDir "plugin.json"
        $pluginVersion = ""
        if (Test-Path $manifest) {
            Add-PanelCheck "panel.manifest" $manifest "ok"
            try {
                $mObj = (Read-Utf8Text $manifest) | ConvertFrom-Json
                if ($mObj.version) { $pluginVersion = "$($mObj.version)".Trim() }
            } catch {}
            if ($pluginVersion) {
                Add-PanelCheck "panel.version" $pluginVersion "ok"
            } else {
                Add-PanelCheck "panel.version" "unreadable or missing version" "manifest_invalid"
            }
        } else {
            Add-PanelCheck "panel.manifest" $manifest "manifest_missing"
        }
        $hooksPath = Join-Path $TargetDir "hooks.json"
        if (Test-Path $hooksPath) {
            $hooksRaw = Read-Utf8Text $hooksPath
            if ($hooksRaw -match '"./sidecars/status/agy-desktop-backend') {
                Add-PanelCheck "panel.hooks" "posix ./ path breaks cmd /c" "hooks_invalid_windows_path"
            } else {
                Add-PanelCheck "panel.hooks" "windows-compatible" "ok"
            }
        }
        $backend = Join-Path $TargetDir "sidecars\status\agy-desktop-backend.exe"
        if (Test-Path $backend) {
            try {
                $out = (& $backend --version 2>&1 | Out-String).Trim()
                if ($LASTEXITCODE -eq 0 -and $out) {
                    Add-PanelCheck "backend.version" $out "ok"
                    $parts = $out -split '\s+'
                    $backendVer = $parts[$parts.Length - 1]
                    if ($pluginVersion -and $backendVer -and $pluginVersion -ne $backendVer) {
                        Add-PanelCheck "backend.version_match" "$pluginVersion != $backendVer" "version_mismatch"
                    }
                } else {
                    Add-PanelCheck "backend.version" $(if ($out) { $out } else { "no output" }) "backend_not_runnable"
                }
            } catch {
                Add-PanelCheck "backend.version" $_.Exception.Message "backend_not_runnable"
            }
        } else {
            Add-PanelCheck "backend.path" $backend "backend_missing"
        }
    } else {
        Add-PanelCheck "panel.dir" $TargetDir "panel_missing"
    }
    if ($ScriptDir) {
        $pkgBackend = Resolve-NativeSource $ScriptDir
        if ($pkgBackend) {
            try {
                $pOut = (& $pkgBackend --version 2>&1 | Out-String).Trim()
                if ($LASTEXITCODE -eq 0 -and $pOut) {
                    Add-PanelCheck "package.backend" $pOut "ok"
                } else {
                    Add-PanelCheck "package.backend" $(if ($pOut) { $pOut } else { "no output" }) "package_backend_not_runnable"
                }
            } catch {
                Add-PanelCheck "package.backend" $_.Exception.Message "package_backend_not_runnable"
            }
        } else {
            Add-PanelCheck "package.backend" "missing" "package_backend_missing"
        }
    }
    $ok = ($script:PanelCodes.Count -eq 0)
    if ($Json) {
        $rem = [ordered]@{}
        $remMap = @{
            panel_missing                = "Desktop panel plugin not found; run .\install.ps1 to install."
            manifest_missing             = "plugin.json is missing; reinstall the panel plugin."
            manifest_invalid             = "plugin.json is unreadable or missing a version; reinstall the panel plugin."
            backend_missing              = "Native Windows backend missing; reinstall the panel plugin."
            backend_not_runnable         = "Native backend failed to start; run Unblock-File or reinstall."
            hooks_invalid_windows_path   = "hooks.json uses a POSIX './' path which fails under cmd /c; reinstall."
            version_mismatch             = "Plugin manifest and native backend versions differ; reinstall."
            package_backend_missing      = "Release archive is missing bin\windows-x64\agy-desktop-backend.exe."
            package_backend_not_runnable = "Packaged native backend failed to run."
        }
        foreach ($code in $script:PanelCodes) { $rem[$code] = if ($remMap.ContainsKey($code)) { $remMap[$code] } else { "" } }
        $payload = [ordered]@{
            ok          = $ok
            scope       = "plugin"
            complete    = $false
            installed   = $installed
            platform    = $platStr
            release     = $ReleaseTag
            codes       = @($script:PanelCodes)
            remediation = $rem
            checks      = @($script:PanelChecks)
            note        = "Plugin-only diagnostics. Run the repository root install.ps1 -Doctor -Json for full suite diagnostics."
        }
        Write-Output ($payload | ConvertTo-Json -Depth 10 -Compress)
        if ($IsScriptFile) { if ($ok) { exit 0 } else { exit 1 } }
        return
    }
    foreach ($item in $script:PanelChecks) {
        Write-Host "  $($item.key): $($item.value) [$($item.code)]"
    }
    if ($IsScriptFile) { if ($ok) { exit 0 } else { exit 1 } }
    return
}

# Detect local plugin directory vs remote `irm | iex`.
$LocalDir = ""
if ($ScriptDir -and (Test-Path (Join-Path $ScriptDir "plugin.json"))) {
    $LocalDir = $ScriptDir
} elseif ($ScriptDir -and (Test-Path (Join-Path $ScriptDir "desktop-panel\plugin.json"))) {
    $LocalDir = Join-Path $ScriptDir "desktop-panel"
}

$TmpDir = ""
try {
    if (-not $LocalDir) {
        $TempBase = if ($env:TEMP) { $env:TEMP } elseif ($env:TMP) { $env:TMP } else { $HomeDir }
        $TmpDir = Join-Path $TempBase ("agy-desktop-status-" + $PID + "-" + (Get-Random))
        New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null
        $asset = "agy-desktop-status-plugin.zip"
        $zipPath = Join-Path $TmpDir $asset
        $base = Get-ReleaseBase
        Write-Host "Downloading AGY Desktop Status plugin from $base/$asset ..."
        Fetch-File "$base/$asset" $zipPath
        $sumsPath = Join-Path $TmpDir "SHA256SUMS.txt"
        # Only a missing SHA256SUMS.txt may be skipped. A failure to *compute* the
        # local hash must surface instead of being reported as "no checksums".
        $haveSums = $true
        try {
            Fetch-File "$base/SHA256SUMS.txt" $sumsPath
        } catch {
            $haveSums = $false
            Write-Warning "Release has no SHA256SUMS.txt; skipping checksum verification."
        }
        if ($haveSums) {
            $expected = ""
            foreach ($line in (Get-Content -Path $sumsPath -Encoding UTF8)) {
                if ($line -match '^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$' -and $Matches[2] -eq $asset) {
                    $expected = $Matches[1].ToLower()
                    break
                }
            }
            if ($expected) {
                $actual = Get-Sha256Hex $zipPath
                if ($actual -ne $expected) {
                    throw "Checksum mismatch for $asset (expected $expected, got $actual)."
                }
                Write-Host "Checksum verified."
            }
        }
        $extractDir = Join-Path $TmpDir "extracted"
        Expand-ZipArchive $zipPath $extractDir
        $LocalDir = Join-Path $extractDir $PluginName
        if (!(Test-Path (Join-Path $LocalDir "plugin.json"))) { $LocalDir = $extractDir }
        if ($Link) {
            Write-Warning "-Link is not supported for remote downloads; copying instead."
            $Link = $false
        }
    }

    $NativeSource = Resolve-NativeSource $LocalDir
    if (!$NativeSource) {
        throw "Native Windows backend missing. Download the release plugin ZIP, or run .\build.ps1 first."
    }

    $InPlace = Same-Path $TargetDir $LocalDir
    $IsGitCheckout = (Test-Path (Join-Path $LocalDir ".git")) -or (Test-Path (Join-Path (Split-Path -Parent $LocalDir) ".git"))
    if ($Link -and $IsGitCheckout) {
        throw "Windows requires rewriting sidecar.json and hooks.json for .exe paths; omit -Link from a git checkout so tracked files stay clean."
    }

    New-Item -ItemType Directory -Force -Path $PluginsRoot | Out-Null

    if ($InPlace) {
        $NativeTarget = Join-Path $TargetDir "sidecars\status\agy-desktop-backend.exe"
        if (!(Same-Path $NativeSource $NativeTarget)) {
            Install-WindowsBinary $NativeSource $NativeTarget
        }
        Set-WindowsBackendCommands $TargetDir
        Unblock-Path $TargetDir
        Write-Host "Updated native backend in place at $TargetDir"
    } elseif ($Link) {
        $NativeTarget = Join-Path $LocalDir "sidecars\status\agy-desktop-backend.exe"
        if (!(Same-Path $NativeSource $NativeTarget)) {
            Install-WindowsBinary $NativeSource $NativeTarget
        }
        Set-WindowsBackendCommands $LocalDir
        if (Test-Path $TargetDir) { Remove-Item -Recurse -Force $TargetDir }
        New-Item -ItemType SymbolicLink -Path $TargetDir -Target $LocalDir | Out-Null
        Unblock-Path $LocalDir
        Write-Host "Linked $TargetDir -> $LocalDir"
    } else {
        # Try clean removal first; if a running backend locks the exe, overlay in place with rename-aside.
        if (Test-Path $TargetDir) {
            try {
                Remove-Item -Recurse -Force $TargetDir
            } catch {
                Write-Host "Existing plugin directory is in use; updating files in place..."
            }
        }
        Copy-PluginTree $LocalDir $TargetDir
        $destBackend = Join-Path $TargetDir "sidecars\status\agy-desktop-backend.exe"
        Install-WindowsBinary $NativeSource $destBackend
        Set-WindowsBackendCommands $TargetDir
        Unblock-Path $TargetDir
        Write-Host "Installed $PluginName to $TargetDir"
    }

    Write-Host ""
    Write-Host "AGY Desktop Status is ready!"
    Write-Host "1. Open or restart Antigravity Desktop."
    Write-Host "2. Click '+' in the top-right auxiliary pane -> select 'AGY Status'."
} finally {
    if ($TmpDir -and (Test-Path $TmpDir)) {
        Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
    }
}
