#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Destination
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (Test-Path -LiteralPath $Destination) {
    throw "Destination already exists: $Destination"
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$skillDir = Join-Path $repoRoot 'pathlilt'
$skillSource = Join-Path $skillDir 'SKILL.md'
$referencesSource = Join-Path $skillDir 'references'
$exeSource = Join-Path $repoRoot 'work\p6\bin\pathlilt.exe'
$licenseSource = Join-Path $repoRoot 'LICENSE'
$licensesSource = Join-Path $PSScriptRoot 'licenses'
$thirdPartySource = Join-Path $PSScriptRoot 'THIRD-PARTY.md'
$requiredLicenseNames = @('Everything3.txt', 'yyjson.txt')

foreach ($source in @($skillSource, $exeSource, $licenseSource, $thirdPartySource)) {
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
        throw "Missing required file: $source"
    }
}
if (-not (Test-Path -LiteralPath $licensesSource -PathType Container)) {
    throw "Missing license directory: $licensesSource"
}
foreach ($name in $requiredLicenseNames) {
    $licensePath = Join-Path $licensesSource $name
    if (-not (Test-Path -LiteralPath $licensePath -PathType Leaf)) {
        throw "Missing required license file: $licensePath"
    }
}

$licenseFiles = @(Get-ChildItem -LiteralPath $licensesSource -Filter '*.txt' -File)

$referenceFiles = @()
if (Test-Path -LiteralPath $referencesSource -PathType Container) {
    $referenceFiles = @(Get-ChildItem -LiteralPath $referencesSource -Filter '*.md' -File)
    $schemaSource = Join-Path $referencesSource 'request.schema.json'
    if (Test-Path -LiteralPath $schemaSource -PathType Leaf) {
        $referenceFiles += Get-Item -LiteralPath $schemaSource
    }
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

New-Item -ItemType Directory -Path $Destination -Force | Out-Null
Copy-Item -LiteralPath $skillSource -Destination (Join-Path $Destination 'SKILL.md')
Copy-Item -LiteralPath $licenseSource -Destination (Join-Path $Destination 'LICENSE')

$binDestination = Join-Path $Destination 'bin'
New-Item -ItemType Directory -Path $binDestination | Out-Null
Copy-Item -LiteralPath $exeSource -Destination (Join-Path $binDestination 'pathlilt.exe')

$licensesDestination = Join-Path $Destination 'licenses'
New-Item -ItemType Directory -Path $licensesDestination | Out-Null
foreach ($file in $licenseFiles) {
    Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $licensesDestination $file.Name)
}

if ($referenceFiles.Count -gt 0) {
    $referencesDestination = Join-Path $Destination 'references'
    New-Item -ItemType Directory -Path $referencesDestination | Out-Null
    foreach ($file in $referenceFiles) {
        Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $referencesDestination $file.Name)
    }
}

[IO.File]::WriteAllText(
    (Join-Path $Destination 'THIRD-PARTY.md'),
    $thirdParty,
    [Text.UTF8Encoding]::new($false)
)
