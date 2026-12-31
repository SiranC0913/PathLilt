#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Destination
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$skillDir = Join-Path $repoRoot 'pathlilt'
$skillSource = Join-Path $skillDir 'SKILL.md'
$referencesSource = Join-Path $skillDir 'references'
$queriesSource = Join-Path $referencesSource 'queries.md'
$schemaSource = Join-Path $referencesSource 'request.schema.json'
$exeSource = Join-Path $repoRoot 'work\p6\bin\pathlilt.exe'
$licenseSource = Join-Path $repoRoot 'LICENSE'
$licensesSource = Join-Path $PSScriptRoot 'licenses'
$thirdPartySource = Join-Path $PSScriptRoot 'THIRD-PARTY.md'
$requiredLicenseNames = @('Everything3.txt', 'yyjson.txt')

$files = [ordered]@{
    'SKILL.md' = $skillSource
    'LICENSE' = $licenseSource
    'bin/pathlilt.exe' = $exeSource
    'references/queries.md' = $queriesSource
}
foreach ($name in $requiredLicenseNames) {
    $files["licenses/$name"] = Join-Path $licensesSource $name
}
foreach ($source in @($files.Values) + $thirdPartySource) {
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
        throw "Missing required file: $source"
    }
}
foreach ($file in Get-ChildItem -LiteralPath $licensesSource -Filter '*.txt' -File) {
    $files["licenses/$($file.Name)"] = $file.FullName
}
foreach ($file in Get-ChildItem -LiteralPath $referencesSource -Filter '*.md' -File) {
    $files["references/$($file.Name)"] = $file.FullName
}
if (Test-Path -LiteralPath $schemaSource -PathType Leaf) {
    $files['references/request.schema.json'] = $schemaSource
}

$thirdParty = (Get-Content -LiteralPath $thirdPartySource -Raw -Encoding utf8).Replace('../LICENSE', 'LICENSE')
if ($thirdParty.Contains('../')) {
    throw "Could not prepare THIRD-PARTY.md for packaging"
}
foreach ($name in $requiredLicenseNames) {
    if (-not $thirdParty.Contains("licenses/$name")) {
        throw "THIRD-PARTY.md does not reference required license: $name"
    }
}

try {
    $destinationPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
}
catch {
    throw "Invalid -Destination path: $Destination"
}
$destinationPath = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($destinationPath))
if ($destinationPath -ceq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetPathRoot($destinationPath))) {
    throw "Destination cannot be a filesystem root: $destinationPath"
}
if ([IO.File]::Exists($destinationPath) -or [IO.Directory]::Exists($destinationPath)) {
    throw "Destination already exists: $destinationPath"
}
$destinationParent = [IO.Path]::GetDirectoryName($destinationPath)
if ([string]::IsNullOrWhiteSpace($destinationParent)) {
    throw "Destination has no parent directory: $destinationPath"
}
if ([IO.File]::Exists($destinationParent)) {
    throw "Destination parent is a file: $destinationParent"
}
if (-not [IO.Directory]::Exists($destinationParent)) {
    [void][IO.Directory]::CreateDirectory($destinationParent)
}

$stagingLeaf = ".pathlilt-skill-staging-$([guid]::NewGuid().ToString('N'))"
$stagingPath = [IO.Path]::GetFullPath((Join-Path $destinationParent $stagingLeaf))
$stagingCreated = $false
$published = $false
try {
    [void][IO.Directory]::CreateDirectory($stagingPath)
    $stagingCreated = $true

    foreach ($dir in @('bin', 'licenses', 'references')) {
        [void][IO.Directory]::CreateDirectory((Join-Path $stagingPath $dir))
    }
    foreach ($entry in $files.GetEnumerator()) {
        [IO.File]::Copy($entry.Value, (Join-Path $stagingPath $entry.Key))
    }
    [IO.File]::WriteAllText(
        (Join-Path $stagingPath 'THIRD-PARTY.md'),
        $thirdParty,
        [Text.UTF8Encoding]::new($false)
    )

    $expectedFiles = @($files.Keys) + 'THIRD-PARTY.md'
    foreach ($relative in $expectedFiles) {
        if (-not [IO.File]::Exists((Join-Path $stagingPath $relative.Replace('/', '\')))) {
            throw "Staged file missing: $relative"
        }
    }
    $stagedCount = @(Get-ChildItem -LiteralPath $stagingPath -Recurse -Force -File).Count
    if ($stagedCount -ne $expectedFiles.Count) {
        throw "Unexpected staged file count: expected $($expectedFiles.Count), found $stagedCount."
    }

    $skillText = [IO.File]::ReadAllText((Join-Path $stagingPath 'SKILL.md'))
    $frontmatter = [regex]::Match($skillText, '\A---\r?\n(?<body>[\s\S]*?)\r?\n---(?:\r?\n|\z)')
    if (-not $frontmatter.Success) {
        throw 'SKILL.md has no YAML frontmatter'
    }
    $versionLines = @($frontmatter.Groups['body'].Value -split '\r?\n' | Where-Object { $_ -match '^\s*version\s*:' })
    if ($versionLines.Count -ne 1) {
        throw "SKILL.md frontmatter must contain exactly one version line, found $($versionLines.Count)."
    }
    $versionMatch = [regex]::Match($versionLines[0], '^  version: "(?<version>[^"\s]+)"$')
    if (-not $versionMatch.Success) {
        throw 'Expected a quoted version in SKILL.md metadata'
    }
    $skillVersion = $versionMatch.Groups['version'].Value

    $exe = Join-Path $stagingPath 'bin/pathlilt.exe'
    $versionOutput = @(& $exe --version) -join "`n"
    if ($LASTEXITCODE -ne 0) {
        throw "pathlilt.exe --version failed ($LASTEXITCODE): $versionOutput"
    }
    if ($versionOutput.Trim() -cne "PathLilt $skillVersion") {
        throw "pathlilt.exe --version must report exactly 'PathLilt $skillVersion', got: $versionOutput"
    }

    # The same-volume move fails if a concurrent packager created the target.
    [IO.Directory]::Move($stagingPath, $destinationPath)
    $published = $true
}
finally {
    if (-not $published -and $stagingCreated -and [IO.Directory]::Exists($stagingPath)) {
        $stagingFull = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($stagingPath))
        $parentFull = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($destinationParent))
        if ([IO.Path]::GetDirectoryName($stagingFull) -ine $parentFull -or [IO.Path]::GetFileName($stagingFull) -cne $stagingLeaf) {
            throw "Refusing to clean unexpected staging path: $stagingFull"
        }
        Remove-Item -LiteralPath $stagingFull -Recurse -Force
    }
}

Write-Output "Packaged $($expectedFiles.Count) files to $destinationPath"
