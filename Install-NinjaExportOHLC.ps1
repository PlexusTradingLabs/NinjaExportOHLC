#Requires -Version 5.1
<#
.SYNOPSIS
Install the NinjaExportOHLC AddOn into NinjaTrader 8.

.DESCRIPTION
End-to-end installer:
  1. Verifies NinjaTrader 8 is installed and not running.
  2. Locates required DLLs (DuckDB.NET.Data, DuckDB.NET.Bindings, duckdb
     native, System.Memory) in common NT directories. Reports missing
     ones with download links, OR fetches them automatically when
     -InstallMissing is specified.
  3. Adds System.Numerics.dll and System.Memory.dll references to
     Documents\NinjaTrader 8\Config.xml so the DuckDB Appender API
     compiles. Backs up Config.xml first. Idempotent.
  4. Copies ExportOHLC.cs (and optionally ExportOHLC.Plexus.cs) into
     Documents\NinjaTrader 8\bin\Custom\AddOns\.

.PARAMETER SourceDir
Directory containing ExportOHLC.cs and (optionally) ExportOHLC.Plexus.cs.
Defaults to the script's own directory.

.PARAMETER NTPath
Path to the NinjaTrader 8 install.
Default: %ProgramFiles%\NinjaTrader 8

.PARAMETER NTUserPath
Path to NT's per-user data directory.
Default: %USERPROFILE%\Documents\NinjaTrader 8

.PARAMETER IncludePlexus
Also install ExportOHLC.Plexus.cs (the optional Plexus-bus integration).

.PARAMETER InstallMissing
Auto-download missing dependencies (DuckDB.NET, System.Memory, native
duckdb.dll) from their official sources. Uses only built-in PowerShell
cmdlets; no nuget/dotnet/VS required. Files land in the first writable
NT bin path — Program Files first (if you ran the script elevated),
otherwise Documents\NinjaTrader 8\bin\Custom\ (no admin needed).

.PARAMETER Force
Skip "NT is running" check and overwrite without prompting.

.EXAMPLE
PS> .\Install-NinjaExportOHLC.ps1

Standard install. Errors if any required DLL is missing.

.EXAMPLE
PS> .\Install-NinjaExportOHLC.ps1 -InstallMissing

Auto-fetches DuckDB.NET + System.Memory + native duckdb if missing.

.EXAMPLE
PS> .\Install-NinjaExportOHLC.ps1 -IncludePlexus -InstallMissing

Adds the Plexus-bus partial and auto-fetches missing dependencies.
#>
[CmdletBinding()]
param(
    [string]$SourceDir   = $PSScriptRoot,
    [string]$NTPath      = "${env:ProgramFiles}\NinjaTrader 8",
    [string]$NTUserPath  = "${env:USERPROFILE}\Documents\NinjaTrader 8",
    [switch]$IncludePlexus,
    [switch]$InstallMissing,
    [switch]$Upgrade,
    [switch]$Force,
    # Pinned, NT8-compatible versions. DuckDB.NET 1.5+ DROPPED netstandard2.0
    # in favor of net8/net10 only, so 1.5+ will NOT load on .NET Framework 4.8
    # (which NT8 uses). Any 1.4.x >= 1.4.3 is OK to override with. The 1.4.3
    # default matches a verified-working install (validated by reflection on
    # a live NT8 host).
    [string]$DuckDBNetVersion                = '1.4.3',
    [string]$SystemMemoryVersion             = '4.6.0',
    [string]$SystemNumericsVectorsVersion    = '4.6.0',
    [string]$SystemRuntimeUnsafeVersion      = '6.1.0'
)

# Validate user override of DuckDB.NET version. Must be in the 1.4.x line and
# >= 1.4.3 (the earliest we've verified working).
$parsedDuckDBVer = $null
if (-not [version]::TryParse($DuckDBNetVersion, [ref]$parsedDuckDBVer)) {
    Write-Host "[ERR] -DuckDBNetVersion must be a valid version string (got '$DuckDBNetVersion')" -ForegroundColor Red
    exit 2
}
if ($parsedDuckDBVer.Major -ne 1 -or $parsedDuckDBVer.Minor -ne 4) {
    Write-Host "[ERR] -DuckDBNetVersion must be in the 1.4.x line (got '$DuckDBNetVersion')" -ForegroundColor Red
    Write-Host "      1.5+ dropped netstandard2.0 and won't load on NT8's .NET Framework 4.8." -ForegroundColor DarkGray
    exit 2
}
if ($parsedDuckDBVer -lt [version]'1.4.3') {
    Write-Host "[ERR] -DuckDBNetVersion must be >= 1.4.3 (got '$DuckDBNetVersion')" -ForegroundColor Red
    Write-Host "      Earlier 1.4.x versions are untested with this AddOn." -ForegroundColor DarkGray
    exit 2
}

# ---- output helpers ---------------------------------------------------------
function Write-Step([string]$msg) { Write-Host ""; Write-Host "==> $msg" -ForegroundColor Cyan }
function Write-OK  ([string]$msg) { Write-Host "  [OK]   $msg" -ForegroundColor Green }
function Write-Warn([string]$msg) { Write-Host "  [WARN] $msg" -ForegroundColor Yellow }
function Write-Err ([string]$msg) { Write-Host "  [ERR]  $msg" -ForegroundColor Red }
function Write-Info([string]$msg) { Write-Host "  [..]   $msg" -ForegroundColor DarkGray }

$ErrorActionPreference = 'Stop'
$installFailed = $false

# ---- 1. NT installation -----------------------------------------------------
Write-Step "Verifying NinjaTrader 8 installation"

if (-not (Test-Path $NTPath)) {
    Write-Err "NT install not found at: $NTPath"
    Write-Host "       Pass -NTPath '<your install path>' if NT is elsewhere." -ForegroundColor DarkGray
    exit 1
}
Write-OK "NT install: $NTPath"

if (-not (Test-Path $NTUserPath)) {
    Write-Err "NT user data not found at: $NTUserPath"
    Write-Host "       Pass -NTUserPath '<your user data path>' if elsewhere." -ForegroundColor DarkGray
    exit 1
}
Write-OK "NT user data: $NTUserPath"

$ntProc = Get-Process NinjaTrader -ErrorAction SilentlyContinue
if ($ntProc) {
    if ($Force) {
        Write-Warn "NinjaTrader is running. Continuing because -Force was specified."
    } else {
        Write-Err "NinjaTrader is currently running."
        Write-Host "       Stop NT before installing, or pass -Force to override (not recommended)." -ForegroundColor DarkGray
        exit 1
    }
}

# ---- 2. Source files --------------------------------------------------------
Write-Step "Locating source files"

$baseFile   = Join-Path $SourceDir 'ExportOHLC.cs'
$plexusFile = Join-Path $SourceDir 'ExportOHLC.Plexus.cs'

if (-not (Test-Path $baseFile)) {
    Write-Err "ExportOHLC.cs not found in: $SourceDir"
    Write-Host "       Pass -SourceDir to specify the location." -ForegroundColor DarkGray
    exit 1
}
Write-OK "Base file: $baseFile"

if ($IncludePlexus) {
    if (-not (Test-Path $plexusFile)) {
        Write-Err "ExportOHLC.Plexus.cs not found (required by -IncludePlexus): $plexusFile"
        exit 1
    }
    Write-OK "Plexus partial: $plexusFile"
}

# ---- 3. Pick a DLL install target -------------------------------------------
$customDir     = Join-Path $NTPath     'bin\Custom'
$ntBinDir      = Join-Path $NTPath     'bin'
$userCustomDir = Join-Path $NTUserPath 'bin\Custom'

# Test write access to Program Files vs Documents. Result determines where
# downloaded DLLs land AND which path prefix we put in Config.xml.
function Test-Writable {
    param([string]$dir)
    try {
        $probe = Join-Path $dir ".__ninjaexportohlc_write_test_$([guid]::NewGuid().ToString('N').Substring(0,6))"
        New-Item -Path $probe -ItemType File -ErrorAction Stop | Out-Null
        Remove-Item -Path $probe -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

$installTargetDir       = $userCustomDir
$configRefPrefix        = '*MyDocuments*\NinjaTrader 8\bin\Custom\'
if (Test-Path $customDir) {
    if (Test-Writable $customDir) {
        $installTargetDir = $customDir
        $configRefPrefix  = '*ProgramFiles*\NinjaTrader 8\bin\Custom\'
    }
}
if (-not (Test-Path $installTargetDir)) {
    New-Item -Path $installTargetDir -ItemType Directory -Force | Out-Null
}

# ---- 4. Download helpers ----------------------------------------------------
function Get-LatestNuGetVersion {
    param([string]$packageId)
    $url = "https://api.nuget.org/v3-flatcontainer/$($packageId.ToLower())/index.json"
    try {
        $resp = Invoke-RestMethod -Uri $url -UseBasicParsing -TimeoutSec 30
        # Prefer stable (no '-' suffix). Take highest semver-ish version.
        $stable = $resp.versions | Where-Object { $_ -notmatch '-' } | Select-Object -Last 1
        if (-not $stable) { $stable = $resp.versions[-1] }
        return $stable
    } catch {
        Write-Warn "  Could not query NuGet for $packageId latest version: $_"
        return $null
    }
}

function Save-NuGetPackage {
    param([string]$packageId, [string]$version)
    if (-not $version) { $version = Get-LatestNuGetVersion $packageId }
    if (-not $version) { return $null }

    $url = "https://api.nuget.org/v3-flatcontainer/$($packageId.ToLower())/$version/$($packageId.ToLower()).$version.nupkg"
    $tmpFile = Join-Path $env:TEMP "$packageId.$version.nupkg.zip"
    $tmpExtract = Join-Path $env:TEMP "$packageId.$version.unpacked"
    if (Test-Path $tmpExtract) { Remove-Item -Recurse -Force $tmpExtract }

    try {
        Write-Info "Downloading $packageId $version (NuGet)..."
        Invoke-WebRequest -Uri $url -OutFile $tmpFile -UseBasicParsing -TimeoutSec 180
        Expand-Archive -Path $tmpFile -DestinationPath $tmpExtract -Force
        Remove-Item $tmpFile -Force
        return $tmpExtract
    } catch {
        Write-Err "  NuGet download failed for $packageId $version : $_"
        return $null
    }
}

function Copy-FromExtract {
    param(
        [string]$extractRoot,
        [string]$leafName,
        [string]$preferRegex,
        [string]$destDir
    )
    if (-not $extractRoot) { return $null }
    $matches = Get-ChildItem -Path $extractRoot -Recurse -Filter $leafName -ErrorAction SilentlyContinue
    if (-not $matches) { return $null }
    $chosen = $null
    if ($preferRegex) {
        $chosen = $matches | Where-Object { $_.FullName -match $preferRegex } | Select-Object -First 1
    }
    if (-not $chosen) { $chosen = $matches | Select-Object -First 1 }
    $dest = Join-Path $destDir $leafName
    Copy-Item $chosen.FullName $dest -Force
    return $dest
}

function Install-DuckDBNetFull {
    param([string]$destDir)
    # Two separate NuGet packages on the 1.4.x line:
    #   DuckDB.NET.Data.Full     -> lib/netstandard2.0/DuckDB.NET.Data.dll
    #   DuckDB.NET.Bindings.Full -> lib/netstandard2.0/DuckDB.NET.Bindings.dll
    #                            -> runtimes/win-x64/native/duckdb.dll
    $ok = $true

    $dataPkg = Save-NuGetPackage -packageId 'DuckDB.NET.Data.Full' -version $DuckDBNetVersion
    if (-not $dataPkg) { return $false }
    try {
        $managed = Copy-FromExtract -extractRoot $dataPkg -leafName 'DuckDB.NET.Data.dll' -preferRegex 'lib[\\/]netstandard2\.0' -destDir $destDir
        if ($managed) { Write-OK "Installed: DuckDB.NET.Data.dll (v$DuckDBNetVersion)" } else { $ok = $false }
    } finally {
        if (Test-Path $dataPkg) { Remove-Item -Recurse -Force $dataPkg -ErrorAction SilentlyContinue }
    }

    $bindPkg = Save-NuGetPackage -packageId 'DuckDB.NET.Bindings.Full' -version $DuckDBNetVersion
    if (-not $bindPkg) { return $false }
    try {
        $bindings = Copy-FromExtract -extractRoot $bindPkg -leafName 'DuckDB.NET.Bindings.dll' -preferRegex 'lib[\\/]netstandard2\.0' -destDir $destDir
        if ($bindings) { Write-OK "Installed: DuckDB.NET.Bindings.dll (v$DuckDBNetVersion)" } else { $ok = $false }
        # Native duckdb.dll lives under runtimes\win-x64\native\
        $native = Get-ChildItem -Path $bindPkg -Recurse -Filter 'duckdb.dll' -ErrorAction SilentlyContinue |
                  Where-Object { $_.FullName -match 'runtimes[\\/]win[-_]x64' } | Select-Object -First 1
        if ($native) {
            Copy-Item $native.FullName (Join-Path $destDir 'duckdb.dll') -Force
            Write-OK "Installed: duckdb.dll (native, v$DuckDBNetVersion)"
        } else { $ok = $false }
    } finally {
        if (Test-Path $bindPkg) { Remove-Item -Recurse -Force $bindPkg -ErrorAction SilentlyContinue }
    }
    return $ok
}

function Install-SystemMemoryFromNuGet {
    param([string]$destDir)
    $pkg = Save-NuGetPackage -packageId 'System.Memory' -version $SystemMemoryVersion
    if (-not $pkg) { return $false }
    try {
        # Prefer net462 facade (compile-time forwarder to FW's built-in Span<T>),
        # fall back to netstandard2.0 implementation if missing.
        $copied = Copy-FromExtract -extractRoot $pkg -leafName 'System.Memory.dll' -preferRegex 'lib[\\/]net462' -destDir $destDir
        if (-not $copied) {
            $copied = Copy-FromExtract -extractRoot $pkg -leafName 'System.Memory.dll' -preferRegex 'lib[\\/]netstandard2\.0' -destDir $destDir
        }
        if ($copied) { Write-OK "Installed: System.Memory.dll (v$SystemMemoryVersion)"; return $true }
        return $false
    } finally {
        if (Test-Path $pkg) { Remove-Item -Recurse -Force $pkg -ErrorAction SilentlyContinue }
    }
}

function Install-SystemNumericsVectors {
    param([string]$destDir)
    $pkg = Save-NuGetPackage -packageId 'System.Numerics.Vectors' -version $SystemNumericsVectorsVersion
    if (-not $pkg) { return $false }
    try {
        $copied = Copy-FromExtract -extractRoot $pkg -leafName 'System.Numerics.Vectors.dll' -preferRegex 'lib[\\/]net46' -destDir $destDir
        if (-not $copied) {
            $copied = Copy-FromExtract -extractRoot $pkg -leafName 'System.Numerics.Vectors.dll' -preferRegex 'lib[\\/]netstandard' -destDir $destDir
        }
        if ($copied) { Write-OK "Installed: System.Numerics.Vectors.dll (v$SystemNumericsVectorsVersion)"; return $true }
        return $false
    } finally {
        if (Test-Path $pkg) { Remove-Item -Recurse -Force $pkg -ErrorAction SilentlyContinue }
    }
}

function Install-SystemRuntimeUnsafe {
    param([string]$destDir)
    $pkg = Save-NuGetPackage -packageId 'System.Runtime.CompilerServices.Unsafe' -version $SystemRuntimeUnsafeVersion
    if (-not $pkg) { return $false }
    try {
        $copied = Copy-FromExtract -extractRoot $pkg -leafName 'System.Runtime.CompilerServices.Unsafe.dll' -preferRegex 'lib[\\/]net46' -destDir $destDir
        if (-not $copied) {
            $copied = Copy-FromExtract -extractRoot $pkg -leafName 'System.Runtime.CompilerServices.Unsafe.dll' -preferRegex 'lib[\\/]netstandard' -destDir $destDir
        }
        if ($copied) { Write-OK "Installed: System.Runtime.CompilerServices.Unsafe.dll (v$SystemRuntimeUnsafeVersion)"; return $true }
        return $false
    } finally {
        if (Test-Path $pkg) { Remove-Item -Recurse -Force $pkg -ErrorAction SilentlyContinue }
    }
}

function Install-DuckDBNativeStandalone {
    param([string]$destDir)
    # Fallback for native duckdb.dll if DuckDB.NET.Data.Full didn't include it.
    $url = 'https://github.com/duckdb/duckdb/releases/latest/download/libduckdb-windows-amd64.zip'
    $tmpZip = Join-Path $env:TEMP 'libduckdb-windows-amd64.zip'
    $tmpDir = Join-Path $env:TEMP 'libduckdb-windows-amd64.extract'
    if (Test-Path $tmpDir) { Remove-Item -Recurse -Force $tmpDir }
    try {
        Write-Info "Downloading duckdb.dll (duckdb.org)..."
        Invoke-WebRequest -Uri $url -OutFile $tmpZip -UseBasicParsing -TimeoutSec 300
        Expand-Archive -Path $tmpZip -DestinationPath $tmpDir -Force
        Remove-Item $tmpZip -Force
        $copied = Copy-FromExtract -extractRoot $tmpDir -leafName 'duckdb.dll' -preferRegex '.*' -destDir $destDir
        if ($copied) { Write-OK "Installed: duckdb.dll (native, standalone)"; return $true }
        return $false
    } catch {
        Write-Err "  Native duckdb.dll download failed: $_"
        return $false
    } finally {
        if (Test-Path $tmpDir) { Remove-Item -Recurse -Force $tmpDir -ErrorAction SilentlyContinue }
    }
}

# ---- 5. Verify (and optionally install) required DLLs -----------------------
Write-Step "Verifying required DLLs"
if ($InstallMissing) {
    Write-Info "-InstallMissing enabled. Missing DLLs will be auto-fetched into:"
    Write-Info "  $installTargetDir"
}
if ($Upgrade) {
    Write-Info "-Upgrade enabled. Existing DLLs older than the pinned versions will be REPLACED."
}

function Find-Dll {
    param([string]$name)
    foreach ($p in @($customDir, $ntBinDir, $userCustomDir)) {
        $candidate = Join-Path $p $name
        if (Test-Path $candidate) { return $candidate }
    }
    return $null
}

# Returns the assembly version of a managed DLL, or $null for native /
# unreadable. Used by the -Upgrade comparator below.
function Get-AssemblyVersion {
    param([string]$path)
    if (-not $path -or -not (Test-Path $path)) { return $null }
    try {
        $asm = [System.Reflection.AssemblyName]::GetAssemblyName($path)
        return $asm.Version
    } catch { return $null }
}

# Native DLLs (like duckdb.dll) carry their version only in VersionInfo.
# Returns a [version] or $null.
function Get-NativeFileVersion {
    param([string]$path)
    if (-not $path -or -not (Test-Path $path)) { return $null }
    try {
        $vi = (Get-Item $path).VersionInfo
        $raw = $vi.FileVersion
        if (-not $raw) { return $null }
        # Native DuckDB reports "v1.4.3" — strip leading 'v'
        $raw = $raw -replace '^v', ''
        # Drop anything after the first whitespace or '+' (build metadata)
        $raw = ($raw -split '[\s+]')[0]
        $parsed = $null
        if ([version]::TryParse($raw, [ref]$parsed)) { return $parsed }
        return $null
    } catch { return $null }
}

# Returns $true if the DLL should be (re-)installed: doesn't exist, OR
# -Upgrade is set AND the existing version is older than the pinned target.
function Should-Install {
    param(
        [string]$existingPath,
        [string]$pinnedVersionString,
        [bool]$isNative = $false
    )
    if (-not $existingPath) { return $true }
    if (-not $Upgrade) { return $false }
    $pinned = $null
    if (-not [version]::TryParse($pinnedVersionString, [ref]$pinned)) { return $false }
    $current = if ($isNative) { Get-NativeFileVersion $existingPath } else { Get-AssemblyVersion $existingPath }
    if (-not $current) { return $false }
    return ($current -lt $pinned)
}

# Track whether the bundle download has been performed (it provides 4 DLLs at once).
$bundleAttempted = $false

# DuckDB.NET.Data.dll
$duckdbData = Find-Dll 'DuckDB.NET.Data.dll'
if ((Should-Install $duckdbData "$DuckDBNetVersion.0") -and $InstallMissing -and -not $bundleAttempted) {
    if (Install-DuckDBNetFull -destDir $installTargetDir) { $bundleAttempted = $true }
    $duckdbData = Find-Dll 'DuckDB.NET.Data.dll'
}
if ($duckdbData) {
    Write-OK "DuckDB.NET.Data.dll: $duckdbData $(Get-AssemblyVersion $duckdbData)"
} else {
    Write-Err "DuckDB.NET.Data.dll NOT FOUND"
    Write-Host "       Download:  https://github.com/Giorgi/DuckDB.NET/releases (tag v$DuckDBNetVersion)" -ForegroundColor Yellow
    Write-Host "                  or re-run with -InstallMissing for auto-fetch" -ForegroundColor DarkGray
    $installFailed = $true
}

# DuckDB.NET.Bindings.dll (same package as above)
$duckdbBindings = Find-Dll 'DuckDB.NET.Bindings.dll'
if ((Should-Install $duckdbBindings "$DuckDBNetVersion.0") -and $InstallMissing -and -not $bundleAttempted) {
    if (Install-DuckDBNetFull -destDir $installTargetDir) { $bundleAttempted = $true }
    $duckdbBindings = Find-Dll 'DuckDB.NET.Bindings.dll'
}
if ($duckdbBindings) {
    Write-OK "DuckDB.NET.Bindings.dll: $duckdbBindings $(Get-AssemblyVersion $duckdbBindings)"
} else {
    Write-Err "DuckDB.NET.Bindings.dll NOT FOUND"
    Write-Host "       Bundled with DuckDB.NET.Data above." -ForegroundColor Yellow
    $installFailed = $true
}

# Native duckdb.dll
$duckdbNative = Find-Dll 'duckdb.dll'
if ((Should-Install $duckdbNative $DuckDBNetVersion -isNative $true) -and $InstallMissing) {
    if (-not $bundleAttempted) {
        if (Install-DuckDBNetFull -destDir $installTargetDir) { $bundleAttempted = $true }
        $duckdbNative = Find-Dll 'duckdb.dll'
    }
    if (-not $duckdbNative) {
        Install-DuckDBNativeStandalone -destDir $installTargetDir | Out-Null
        $duckdbNative = Find-Dll 'duckdb.dll'
    }
}
if ($duckdbNative) {
    Write-OK "duckdb.dll (native): $duckdbNative $(Get-NativeFileVersion $duckdbNative)"
} else {
    Write-Err "duckdb.dll (native x64) NOT FOUND"
    Write-Host "       Download:  https://duckdb.org/docs/installation/" -ForegroundColor Yellow
    Write-Host "                  Windows / C/C++ API / x64. Extract duckdb.dll" -ForegroundColor DarkGray
    Write-Host "                  or re-run with -InstallMissing for auto-fetch" -ForegroundColor DarkGray
    $installFailed = $true
}

# System.Memory.dll (NOT part of stock .NET Framework -- comes from NuGet)
$systemMemory = Find-Dll 'System.Memory.dll'
if ((Should-Install $systemMemory "4.0.5.0") -and $InstallMissing) {
    # Try the bundle first (DuckDB.NET.Data.Full transitively includes it)
    if (-not $bundleAttempted) {
        if (Install-DuckDBNetFull -destDir $installTargetDir) { $bundleAttempted = $true }
        $systemMemory = Find-Dll 'System.Memory.dll'
    }
    # Fall back to the standalone System.Memory NuGet package
    if (-not $systemMemory) {
        Install-SystemMemoryFromNuGet -destDir $installTargetDir | Out-Null
        $systemMemory = Find-Dll 'System.Memory.dll'
    }
}
if ($systemMemory) {
    Write-OK "System.Memory.dll: $systemMemory $(Get-AssemblyVersion $systemMemory)"
} else {
    Write-Err "System.Memory.dll NOT FOUND"
    Write-Host "       Note: NOT part of stock .NET Framework. It's a NuGet package" -ForegroundColor Yellow
    Write-Host "             usually bundled with DuckDB.NET.Data.Full." -ForegroundColor DarkGray
    Write-Host "       Re-run with -InstallMissing for auto-fetch." -ForegroundColor DarkGray
    $installFailed = $true
}

# System.Numerics.Vectors.dll (runtime dep of System.Memory on .NET Framework)
$sysNumVec = Find-Dll 'System.Numerics.Vectors.dll'
if ((Should-Install $sysNumVec "4.6.0.0") -and $InstallMissing) {
    Install-SystemNumericsVectors -destDir $installTargetDir | Out-Null
    $sysNumVec = Find-Dll 'System.Numerics.Vectors.dll'
}
if ($sysNumVec) {
    Write-OK "System.Numerics.Vectors.dll: $sysNumVec $(Get-AssemblyVersion $sysNumVec)"
} else {
    Write-Err "System.Numerics.Vectors.dll NOT FOUND"
    Write-Host "       Runtime dep of System.Memory on .NET Framework targets." -ForegroundColor Yellow
    Write-Host "       Re-run with -InstallMissing for auto-fetch." -ForegroundColor DarkGray
    $installFailed = $true
}

# System.Runtime.CompilerServices.Unsafe.dll (runtime dep of System.Memory)
$sysRtUnsafe = Find-Dll 'System.Runtime.CompilerServices.Unsafe.dll'
if ((Should-Install $sysRtUnsafe "6.1.0.0") -and $InstallMissing) {
    Install-SystemRuntimeUnsafe -destDir $installTargetDir | Out-Null
    $sysRtUnsafe = Find-Dll 'System.Runtime.CompilerServices.Unsafe.dll'
}
if ($sysRtUnsafe) {
    Write-OK "System.Runtime.CompilerServices.Unsafe.dll: $sysRtUnsafe $(Get-AssemblyVersion $sysRtUnsafe)"
} else {
    Write-Err "System.Runtime.CompilerServices.Unsafe.dll NOT FOUND"
    Write-Host "       Runtime dep of DuckDB.NET on .NET Framework targets." -ForegroundColor Yellow
    Write-Host "       Re-run with -InstallMissing for auto-fetch." -ForegroundColor DarkGray
    $installFailed = $true
}

# System.Numerics.dll (always in the .NET Framework 4.x GAC; sanity check only)
$gacNumerics = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\System.Numerics.dll'
if (Test-Path $gacNumerics) {
    Write-OK "System.Numerics.dll (GAC): $gacNumerics"
} else {
    Write-Warn "System.Numerics.dll not at expected GAC path: $gacNumerics"
    Write-Host "       Unusual for a .NET Framework 4.x install. Verify your Windows install." -ForegroundColor DarkGray
}

if ($installFailed) {
    Write-Step "Cannot proceed: one or more required DLLs are missing"
    Write-Host "  Re-run with -InstallMissing for automatic download, or place the" -ForegroundColor Yellow
    Write-Host "  DLLs at the paths shown above and re-run." -ForegroundColor Yellow
    exit 1
}

# ---- 6. Edit Config.xml -----------------------------------------------------
Write-Step "Updating Config.xml references"

$configPath = Join-Path $NTUserPath 'Config.xml'
if (-not (Test-Path $configPath)) {
    Write-Err "Config.xml not found at: $configPath"
    Write-Host "       Has NT been launched at least once? It creates Config.xml on first run." -ForegroundColor DarkGray
    exit 1
}

$backupPath = "$configPath.pre-ninjaexportohlc-bak"
if (-not (Test-Path $backupPath)) {
    Copy-Item $configPath $backupPath
    Write-OK "Backed up Config.xml -> $(Split-Path $backupPath -Leaf)"
} else {
    Write-OK "Backup already exists: $(Split-Path $backupPath -Leaf)"
}

$cfgRaw  = Get-Content $configPath -Raw
$cfgOrig = $cfgRaw
$cfg     = $cfgRaw

# Compute the System.Memory reference path based on where the DLL actually
# landed (or where it was already), so Config.xml points to a real file.
$sysMemoryRef = "${configRefPrefix}System.Memory.dll"
if ($systemMemory) {
    if ($systemMemory -like "$NTPath*") {
        $sysMemoryRef = ($systemMemory -replace [regex]::Escape($NTPath), '*ProgramFiles*\NinjaTrader 8')
    } elseif ($systemMemory -like "$NTUserPath*") {
        $sysMemoryRef = ($systemMemory -replace [regex]::Escape($NTUserPath), '*MyDocuments*\NinjaTrader 8')
    }
}

# Add System.Numerics.dll if not present.
if ($cfg -notmatch '<string>System\.Numerics\.dll</string>') {
    $cfg = $cfg -replace '(<string>System\.Xml\.Linq\.dll</string>)', "`$1`r`n      <string>System.Numerics.dll</string>"
    if ($cfg -ne $cfgOrig) { Write-OK "Added <string>System.Numerics.dll</string>" }
} else {
    Write-OK "System.Numerics.dll already referenced"
}

# Add System.Memory.dll reference if not present.
if ($cfg -notmatch 'System\.Memory\.dll') {
    $insertion = "      <string>$sysMemoryRef</string>"
    # Anchor after DuckDB.NET.Data.dll (or netstandard.dll as fallback).
    $beforeReplace = $cfg
    $cfg = $cfg -replace '(<string>\*ProgramFiles\*\\NinjaTrader 8\\bin\\Custom\\DuckDB\.NET\.Data\.dll</string>)', "`$1`r`n$insertion"
    if ($cfg -eq $beforeReplace) {
        # Fallback: insert before netstandard if DuckDB ref wasn't there
        $cfg = $cfg -replace '(<string>C:\\Windows\\Microsoft\.NET\\Framework64\\v4\.0\.30319\\netstandard\.dll</string>)', "$insertion`r`n      `$1"
    }
    Write-OK "Added <string>$sysMemoryRef</string>"
} else {
    Write-OK "System.Memory.dll already referenced"
}

if ($cfg -ne $cfgOrig) {
    # Preserve original encoding (UTF-8 no BOM) — NT writes Config.xml that way.
    [System.IO.File]::WriteAllText($configPath, $cfg, (New-Object System.Text.UTF8Encoding $false))
    Write-OK "Config.xml updated"
} else {
    Write-OK "Config.xml unchanged (already configured)"
}

# ---- 7. Copy AddOn files ----------------------------------------------------
Write-Step "Copying AddOn files"

$addOnsDir = Join-Path $NTUserPath 'bin\Custom\AddOns'
if (-not (Test-Path $addOnsDir)) {
    Write-Err "AddOns directory not found: $addOnsDir"
    Write-Host "       NT install seems incomplete. Run NT once to initialize, then re-run this script." -ForegroundColor DarkGray
    exit 1
}

# Remove obsolete ExportOHLCTransfer.cs (pre-1.9.0 layout). Its content is
# now in ExportOHLC.Plexus.cs.
$obsoleteTransfer = Join-Path $addOnsDir 'ExportOHLCTransfer.cs'
if (Test-Path $obsoleteTransfer) {
    Remove-Item $obsoleteTransfer -Force
    Write-OK "Removed obsolete ExportOHLCTransfer.cs"
}

Copy-Item $baseFile (Join-Path $addOnsDir 'ExportOHLC.cs') -Force
Write-OK "Installed: ExportOHLC.cs"

if ($IncludePlexus) {
    Copy-Item $plexusFile (Join-Path $addOnsDir 'ExportOHLC.Plexus.cs') -Force
    Write-OK "Installed: ExportOHLC.Plexus.cs"
} else {
    $stalePlexus = Join-Path $addOnsDir 'ExportOHLC.Plexus.cs'
    if (Test-Path $stalePlexus) {
        Write-Warn "ExportOHLC.Plexus.cs already at destination. Pass -IncludePlexus to refresh it,"
        Write-Warn "  or delete it manually if you no longer want Plexus integration."
    }
}

# ---- Done -------------------------------------------------------------------
Write-Step "Installation complete"
Write-Host ""
Write-Host "Next steps:" -ForegroundColor Cyan
Write-Host "  1. Start NinjaTrader 8"
Write-Host "  2. Tools -> NinjaScript Editor -> F5 (Compile)"
Write-Host "  3. Control Center -> New -> 'Export OHLC History (All Contracts)'"
Write-Host ""
Write-Host "If F5 fails with CS0246 (DuckDBConnection) or CS0012 (Span/BigInteger):" -ForegroundColor DarkGray
Write-Host "  Close NT entirely, then re-run this script to re-apply Config.xml changes." -ForegroundColor DarkGray
Write-Host ""
