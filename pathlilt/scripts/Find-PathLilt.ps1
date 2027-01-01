#Requires -Version 7.5
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$Query = '',
    [string]$Root,
    [switch]$NoRecurse,
    [ValidateSet('Any', 'File', 'Folder')][string]$Type = 'Any',
    [string[]]$Ext,
    [int]$Limit,
    [long]$Offset,
    [ValidateSet('Name', 'Path', 'Size', 'Modified', 'Created', 'Extension')][string]$Sort,
    [switch]$Descending,
    [string]$Instance,
    [switch]$IncludeMeta,
    [switch]$AsObject,
    [switch]$CountOnly,
    [switch]$PathsOnly,
    [string[]]$Fields
)

$ErrorActionPreference = 'Stop'
$bound = $PSBoundParameters
if ($CountOnly -and ($PathsOnly -or $IncludeMeta -or $Descending -or $Sort -or
    $bound.ContainsKey('Fields') -or $bound.ContainsKey('Limit') -or $bound.ContainsKey('Offset'))) {
    throw 'Find-PathLilt: -CountOnly cannot be combined with list, paging, or sorting options.'
}
if ($PathsOnly -and $bound.ContainsKey('Fields')) {
    throw 'Find-PathLilt: -PathsOnly cannot be combined with -Fields.'
}

$parts = [System.Collections.Generic.List[string]]::new()
if ($bound.ContainsKey('Root')) {
    if ([string]::IsNullOrWhiteSpace($Root)) { throw 'Find-PathLilt: -Root must be an existing directory.' }
    $dir = Get-Item -LiteralPath $Root -Force -ErrorAction Stop
    if ($dir.PSProvider.Name -ne 'FileSystem' -or -not $dir.PSIsContainer) { throw "Find-PathLilt: -Root is not a directory: $Root" }
    $full = $dir.FullName
    if (-not $full.EndsWith('\')) { $full += '\' }
    $rootTerm = '"' + $full + '"'
    if ($NoRecurse) { $rootTerm = 'parent:' + $rootTerm }
    $parts.Add($rootTerm)
} elseif ($NoRecurse) {
    throw 'Find-PathLilt: -NoRecurse requires -Root.'
}
if ($Type -eq 'File') { $parts.Add('file:') } elseif ($Type -eq 'Folder') { $parts.Add('folder:') }
if ($bound.ContainsKey('Ext')) {
    $extList = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($Ext)) {
        foreach ($piece in (([string]$entry) -split ',')) {
            $token = $piece.Trim()
            if (-not $token) { throw 'Find-PathLilt: -Ext contains an empty extension.' }
            if ($token -cnotmatch '^[A-Za-z0-9_-]+$') { throw "Find-PathLilt: invalid extension '$token'." }
            $extList.Add($token)
        }
    }
    if (-not $extList.Count) { throw 'Find-PathLilt: -Ext must not be empty.' }
    $parts.Add('ext:' + ($extList -join ';'))
}
if ($bound.ContainsKey('Query')) {
    if ([string]::IsNullOrWhiteSpace($Query) -or $Query.Contains([char]0)) {
        throw 'Find-PathLilt: -Query must be nonblank and contain no NUL.'
    }
    if ($parts.Count -gt 0) {
        # Keep both sides of an OR inside the supplied scope. Quoted text
        # and numeric comparisons do not open or close an angle group.
        $depth = 0
        $syntax = '(?i)"[^"]*"|(?<![\w:])(?:size|dm|dc|da|datecreated|datemodified):[<>]=?(?=[0-9])|["<>]'
        foreach ($token in [regex]::Matches($Query, $syntax)) {
            if ($token.Value -eq '<') { $depth++ }
            if ($token.Value -eq '>') { $depth-- }
            if ($depth -lt 0 -or $token.Value -eq '"') {
                throw 'Find-PathLilt: unbalanced -Query group or quote.'
            }
        }
        if ($depth) { throw 'Find-PathLilt: unbalanced -Query group.' }
        $parts.Add('<' + $Query + '>')
    } else {
        $parts.Add($Query)
    }
}
$nativeQuery = $parts -join ' '
if ([string]::IsNullOrWhiteSpace($nativeQuery)) {
    throw 'Find-PathLilt: specify -Root, -Query, -Type File/Folder, or -Ext.'
}

$allowedFields = @('full_path', 'name', 'dir', 'size_bytes', 'date_modified', 'date_created', 'extension', 'is_dir')
$fieldsValue = 'full_path,name,dir,size_bytes,date_modified,extension,is_dir'
if ($bound.ContainsKey('Fields')) {
    $fieldList = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($Fields)) {
        foreach ($piece in (([string]$entry) -split ',')) {
            $token = $piece.Trim().ToLowerInvariant()
            if (-not $token) { throw 'Find-PathLilt: -Fields contains an empty field.' }
            if ($token -notin $allowedFields) { throw "Find-PathLilt: unknown field '$token'." }
            if ($fieldList.Contains($token)) { throw "Find-PathLilt: duplicate field '$token'." }
            $fieldList.Add($token)
        }
    }
    if ($fieldList.Count -eq 0) { throw 'Find-PathLilt: -Fields must not be empty.' }
    $fieldsValue = $fieldList -join ','
}

if ($bound.ContainsKey('Limit') -and ($Limit -lt 1 -or $Limit -gt 50000)) { throw 'Find-PathLilt: -Limit must be 1..50000.' }
if ($bound.ContainsKey('Offset') -and ($Offset -lt 0 -or $Offset -gt 2147483647)) { throw 'Find-PathLilt: -Offset must be 0..2147483647.' }
if ($bound.ContainsKey('Instance') -and ([string]::IsNullOrWhiteSpace($Instance) -or $Instance.Contains([char]0))) {
    throw 'Find-PathLilt: -Instance must be nonblank and contain no NUL.'
}

$nativeArgs = [System.Collections.Generic.List[string]]::new()
if ($bound.ContainsKey('Instance')) { $nativeArgs.Add('--instance'); $nativeArgs.Add($Instance) }
$nativeArgs.Add('--query'); $nativeArgs.Add($nativeQuery)
if ($CountOnly) {
    $nativeArgs.Add('--count-only')
} else {
    if ($Sort) { $nativeArgs.Add('--sort'); $nativeArgs.Add($Sort.ToLowerInvariant()) }
    if ($Descending) { $nativeArgs.Add('--descending') }
    $limitValue = if ($bound.ContainsKey('Limit')) { $Limit } else { 50 }
    if ($Offset + $limitValue -gt 2147483647) { throw 'Find-PathLilt: -Offset plus -Limit exceeds 2147483647.' }
    $nativeArgs.Add('--limit'); $nativeArgs.Add([string]$limitValue)
    if ($bound.ContainsKey('Offset')) { $nativeArgs.Add('--offset'); $nativeArgs.Add([string]$Offset) }
    if ($IncludeMeta) { $nativeArgs.Add('--include-meta') }
    if (-not $PathsOnly) { $nativeArgs.Add('--fields'); $nativeArgs.Add($fieldsValue) }
}

$exe = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../bin/pathlilt.exe'))
if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw "Find-PathLilt: binary not found: $exe" }
$psi = [System.Diagnostics.ProcessStartInfo]::new()
$psi.FileName = $exe
$psi.UseShellExecute = $false
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
$psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
foreach ($arg in $nativeArgs) { [void]$psi.ArgumentList.Add($arg) }
$process = [System.Diagnostics.Process]::new()
$process.StartInfo = $psi
try {
    [void]$process.Start()
    $outTask = $process.StandardOutput.ReadToEndAsync()
    $errTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $stdout = $outTask.GetAwaiter().GetResult()
    $stderr = $errTask.GetAwaiter().GetResult()
    $exitCode = $process.ExitCode
} finally {
    $process.Dispose()
}
if ($exitCode -ne 0) {
    $detail = $stderr.Trim()
    if (-not $detail) { $detail = $stdout.Trim() }
    if (-not $detail) { $detail = "exit code $exitCode" }
    throw "Find-PathLilt: pathlilt failed: $detail"
}
$json = $stdout.Trim()
if (-not $json) { throw 'Find-PathLilt: pathlilt returned no output.' }
if ($AsObject) { $json | ConvertFrom-Json -DateKind String } else { $json }
