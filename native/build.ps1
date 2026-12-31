#requires -Version 7.0
[CmdletBinding()]
param(
    [switch]$Fetch,
    [string]$Zig
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$root = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$buildDir = Join-Path $root 'work\p6\build'
$binDir = Join-Path $root 'work\p6\bin'
$yyjsonDir = Join-Path $root 'work\p6\yyjson'
$sdkSource = Join-Path $root 'work\p5\official\src\Everything3.c'
$sdkHeader = Join-Path $root 'work\p5\official\include\Everything3.h'
$yyjsonSource = Join-Path $yyjsonDir 'yyjson.c'
$yyjsonHeader = Join-Path $yyjsonDir 'yyjson.h'

$sha256 = @{
    Zig    = '2E44AF5BBF7A72EF8CBDAE370284687C95D65A19AFFA469D2AD0364D905B8E84'
    SdkZip = 'D35ED05F339D82B9E7ADD43FDA82EFC497EE5B09818B8FE0152FD90737B614FC'
    SdkC   = '143B2B1701944E281DCC36F36F7A9E584BDDEA8E40FB3E36845965496264870E'
    SdkH   = '98CD7FBDC698317575388289FCED316EA6976CE13F79A9F70801EFCC1350E0F5'
    YyC    = '98489C068AB65298320710E5BE4C1090AF1B5676E41301A3525B2E732641AACE'
    YyH    = 'ADCE02AEF5DFD868F7C0B632BD23BC0E79FA710B70D93BFE334C2BD15B21A41D'
}

function Test-CheckedFile {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Expected,
        [Parameter(Mandatory)][string]$Label
    )
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "$Label is not a file: $Path" }
    $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToUpperInvariant()
    $wanted = $Expected.ToUpperInvariant()
    if ($actual -cne $wanted) {
        throw "SHA256 mismatch ($Label): $Path`nexpected $wanted`nactual   $actual"
    }
    return $true
}

function Clear-PeBuildTimestamp {
    param(
        [Parameter(Mandatory)][string]$Path
    )
    $image = [IO.File]::ReadAllBytes($Path)
    if ($image.Length -lt 64 -or $image[0] -ne 0x4D -or $image[1] -ne 0x5A) {
        throw "Invalid PE DOS header: $Path"
    }
    $peOffset = [BitConverter]::ToInt32($image, 0x3C)
    if ($peOffset -lt 0 -or [int64]$peOffset + 12 -gt $image.Length) {
        throw "Invalid PE header offset: $Path"
    }
    if ($image[$peOffset] -ne 0x50 -or $image[$peOffset + 1] -ne 0x45 -or
        $image[$peOffset + 2] -ne 0 -or $image[$peOffset + 3] -ne 0) {
        throw "Invalid PE signature: $Path"
    }
    $stream = [IO.File]::Open(
        $Path,
        [IO.FileMode]::Open,
        [IO.FileAccess]::Write,
        [IO.FileShare]::None)
    try {
        $stream.Position = [int64]$peOffset + 8
        $stream.Write([byte[]]::new(4), 0, 4)
        $stream.Flush()
    }
    finally {
        $stream.Dispose()
    }
}

function Get-CheckedDownload {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Expected,
        [Parameter(Mandatory)][string]$Label
    )
    if (Test-Path -LiteralPath $Path) { throw "Refusing to overwrite existing file: $Path" }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path), $buildDir | Out-Null
    $temp = Join-Path $buildDir ("download-" + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        Invoke-WebRequest -Uri $Url -OutFile $temp
        $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $temp).Hash.ToUpperInvariant()
        if ($actual -cne $Expected.ToUpperInvariant()) {
            throw "SHA256 mismatch after download ($Label): $Url`nexpected $($Expected.ToUpperInvariant())`nactual   $actual"
        }
        if (Test-Path -LiteralPath $Path) { throw "Refusing to overwrite existing file: $Path" }
        [IO.File]::Move($temp, $Path)
    }
    finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }
    }
}

function Expand-CheckedEntry {
    param(
        [Parameter(Mandatory)][string]$Archive,
        [Parameter(Mandatory)][string]$EntryName,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Expected,
        [Parameter(Mandatory)][string]$Label
    )
    if (Test-Path -LiteralPath $Path) { throw "Refusing to overwrite existing file: $Path" }
    $zip = [IO.Compression.ZipFile]::OpenRead($Archive)
    try {
        $entry = $zip.GetEntry($EntryName)
        if ($null -eq $entry) { throw "Archive entry not found ($Label): $EntryName" }
        $temp = Join-Path $buildDir ("extract-" + [guid]::NewGuid().ToString('N') + '.tmp')
        try {
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $temp, $false)
            $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $temp).Hash.ToUpperInvariant()
            if ($actual -cne $Expected.ToUpperInvariant()) {
                throw "SHA256 mismatch in archive entry ($Label): $EntryName`nexpected $($Expected.ToUpperInvariant())`nactual   $actual"
            }
            if (Test-Path -LiteralPath $Path) { throw "Refusing to overwrite existing file: $Path" }
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
            [IO.File]::Move($temp, $Path)
        }
        finally {
            if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }
        }
    }
    finally {
        $zip.Dispose()
    }
}

$sourcesCsv = Join-Path $root 'deps\sources.csv'
if (-not (Test-Path -LiteralPath $sourcesCsv -PathType Leaf)) {
    $sourcesCsv = Join-Path $root 'benchmarks\phase5a\sources.csv'
}
$sdkRows = @(Import-Csv -LiteralPath $sourcesCsv | Where-Object { $_.id -eq 'sdk3-official' })
if ($sdkRows.Count -ne 1) { throw "Expected one sdk3-official row in $sourcesCsv" }
$sdkRow = $sdkRows[0]
if ($sdkRow.sha256.ToUpperInvariant() -cne $sha256.SdkZip) {
    throw "Unexpected sdk3-official SHA256 in $sourcesCsv"
}
$sdkZip = [IO.Path]::GetFullPath((Join-Path $root $sdkRow.filename))
$rootPrefix = $root.TrimEnd('\') + '\'
if (-not $sdkZip.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw "sdk3-official archive path escapes the workspace: $($sdkRow.filename)"
}

$haveSdkC = Test-CheckedFile $sdkSource $sha256.SdkC 'SDK3 Everything3.c'
$haveSdkH = Test-CheckedFile $sdkHeader $sha256.SdkH 'SDK3 Everything3.h'
$haveYyC = Test-CheckedFile $yyjsonSource $sha256.YyC 'yyjson.c'
$haveYyH = Test-CheckedFile $yyjsonHeader $sha256.YyH 'yyjson.h'
$haveSdkZip = Test-CheckedFile $sdkZip $sha256.SdkZip 'SDK3 release archive'

$missing = @()
if (-not $haveSdkC) { $missing += $sdkSource }
if (-not $haveSdkH) { $missing += $sdkHeader }
if (-not $haveYyC) { $missing += $yyjsonSource }
if (-not $haveYyH) { $missing += $yyjsonHeader }
if ($missing.Count -and -not $Fetch) {
    throw ("Missing dependencies:`n  " + ($missing -join "`n  ") + "`nRun with -Fetch.")
}

if ($Fetch) {
    New-Item -ItemType Directory -Force -Path $buildDir | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem

    if (-not $haveSdkC -or -not $haveSdkH) {
        if (-not $haveSdkZip) {
            Get-CheckedDownload $sdkRow.repo $sdkZip $sha256.SdkZip 'SDK3 release archive'
            $haveSdkZip = $true
        }
        if (-not $haveSdkC) {
            Expand-CheckedEntry $sdkZip 'src/Everything3.c' $sdkSource $sha256.SdkC 'SDK3 Everything3.c'
            $haveSdkC = $true
        }
        if (-not $haveSdkH) {
            Expand-CheckedEntry $sdkZip 'include/Everything3.h' $sdkHeader $sha256.SdkH 'SDK3 Everything3.h'
            $haveSdkH = $true
        }
    }

    $yyjsonBase = 'https://raw.githubusercontent.com/ibireme/yyjson/0.10.0/src/'
    if (-not $haveYyC) {
        Get-CheckedDownload ($yyjsonBase + 'yyjson.c') $yyjsonSource $sha256.YyC 'yyjson.c'
        $haveYyC = $true
    }
    if (-not $haveYyH) {
        Get-CheckedDownload ($yyjsonBase + 'yyjson.h') $yyjsonHeader $sha256.YyH 'yyjson.h'
        $haveYyH = $true
    }
}

$explicitZig = -not [string]::IsNullOrWhiteSpace($Zig)
if ($explicitZig) {
    $zigExe = if ([IO.Path]::IsPathRooted($Zig)) {
        [IO.Path]::GetFullPath($Zig)
    }
    else {
        [IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $Zig))
    }
}
else {
    $zigExe = Join-Path $root 'work\p5b\tool\ziglang\zig.exe'
}
if ($explicitZig) {
    if (-not (Test-Path -LiteralPath $zigExe -PathType Leaf)) {
        throw "Zig executable not found: $zigExe"
    }
}
elseif (-not (Test-CheckedFile $zigExe $sha256.Zig 'Zig 0.13.0')) {
    throw "Zig executable not found: $zigExe"
}
$zigVersion = (& $zigExe version | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $zigVersion -ne '0.13.0') {
    throw "Expected Zig 0.13.0 at $zigExe, got '$zigVersion'"
}

$zigLocal = Join-Path $buildDir 'zig-local'
$zigGlobal = Join-Path $buildDir 'zig-global'
$sdkBuild = Join-Path $buildDir 'sdk'
$sdkBuildSrc = Join-Path $sdkBuild 'src'
$sdkBuildInc = Join-Path $sdkBuild 'include'
$sdkCopySource = Join-Path $sdkBuildSrc 'Everything3.c'
$sdkCopyHeader = Join-Path $sdkBuildInc 'Everything3.h'
$sdkObject = Join-Path $buildDir 'Everything3.obj'
$output = Join-Path $binDir 'pathlilt.exe'
New-Item -ItemType Directory -Force -Path $binDir, $buildDir, $zigLocal, $zigGlobal, $sdkBuildSrc, $sdkBuildInc | Out-Null

Copy-Item -LiteralPath $sdkHeader -Destination $sdkCopyHeader -Force
$sdkText = [IO.File]::ReadAllText($sdkSource)
$oldDeclaration = 'static void _everything3_read_journal(EVERYTHING3_CLIENT *client,const _everything3_read_journal_t *read_journal,int callback_type,void *user_data,void *callback_proc);'
$actualSignature = 'static void _everything3_read_journal(EVERYTHING3_CLIENT *client,const _everything3_read_journal_t *read_journal,int callback_type,void *user_data,EVERYTHING3_BOOL (EVERYTHING3_API *callback_proc)(void *user_data,const EVERYTHING3_JOURNAL_CHANGEUTF8 *journal_change))'
$oldCount = [regex]::Matches($sdkText, [regex]::Escape($oldDeclaration)).Count
$actualCount = [regex]::Matches($sdkText, [regex]::Escape($actualSignature)).Count
if ($oldCount -ne 1 -or $actualCount -ne 1) {
    throw "Unexpected _everything3_read_journal signatures (declaration=$oldCount, definition=$actualCount)"
}
$sdkPatched = $sdkText.Replace($oldDeclaration, $actualSignature + ';')
if ($sdkPatched -ceq $sdkText -or $sdkPatched.Contains($oldDeclaration)) {
    throw 'Failed to patch the SDK3 working copy'
}
. "$PSScriptRoot/sdk-compat.ps1"
$sdkPatched = Repair-SdkComparator -Source $sdkPatched
[IO.File]::WriteAllText($sdkCopySource, $sdkPatched, [Text.UTF8Encoding]::new($false))

$nativeMain = Join-Path $PSScriptRoot 'main.c'
$nativeRequest = Join-Path $PSScriptRoot 'request.c'
$nativeSearch = Join-Path $PSScriptRoot 'search.c'
$nativeAggregate = Join-Path $PSScriptRoot 'aggregate.c'
$nativeContract = Join-Path $PSScriptRoot 'contract.c'
$nativeRow = Join-Path $PSScriptRoot 'row.c'
foreach ($source in $nativeMain, $nativeRequest, $nativeSearch, $nativeAggregate, $nativeRow, $nativeContract) {
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing source file: $source" }
}

$env:ZIG_LOCAL_CACHE_DIR = $zigLocal
$env:ZIG_GLOBAL_CACHE_DIR = $zigGlobal

& $zigExe cc -target x86_64-windows-gnu -std=c17 -O2 `
    -DEVERYTHING3_LIB -DUNICODE -D_UNICODE `
    -fms-extensions `
    "-I$sdkBuildInc" -c $sdkCopySource -o $sdkObject
if ($LASTEXITCODE -ne 0) { throw "SDK3 compilation failed ($LASTEXITCODE)" }

& $zigExe cc -target x86_64-windows-gnu -std=c17 -O2 -municode -static `
    -DUNICODE -D_UNICODE -fms-extensions `
    "-I$PSScriptRoot" "-I$sdkBuildInc" "-I$yyjsonDir" `
    $nativeMain $nativeRequest $nativeSearch $nativeAggregate $nativeRow $nativeContract $yyjsonSource $sdkObject `
    -lole32 -loleaut32 -s -o $output
if ($LASTEXITCODE -ne 0) { throw "PathLilt build failed ($LASTEXITCODE)" }
Clear-PeBuildTimestamp $output
