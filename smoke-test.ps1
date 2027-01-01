#requires -Version 7.0
[CmdletBinding()]
param(
    [string]$Exe,
    [switch]$Live,
    [string]$Instance
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)
$script:LiveInstanceArgs = @()

if ([string]::IsNullOrWhiteSpace($Exe)) {
    $candidates = @(
        (Join-Path $PSScriptRoot 'pathlilt.exe'),
        (Join-Path $PSScriptRoot 'work\bin\pathlilt.exe')
    )
    $discovered = $candidates |
        Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
        Select-Object -First 1
    if ($null -eq $discovered) {
        $workRoot = Join-Path $PSScriptRoot 'work'
        if (Test-Path -LiteralPath $workRoot -PathType Container) {
            $discovered = Get-ChildItem -LiteralPath $workRoot -Filter 'pathlilt.exe' -File -Recurse -ErrorAction SilentlyContinue |
                Where-Object { $_.Directory.Name -eq 'bin' } |
                Sort-Object LastWriteTime -Descending |
                Select-Object -First 1 -ExpandProperty FullName
        }
    }
    if ($null -eq $discovered) {
        throw "Executable not found under $PSScriptRoot. Build first or pass -Exe <path>."
    }
    $Exe = [string]$discovered
}
$script:ExePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Exe)
if (-not (Test-Path -LiteralPath $script:ExePath -PathType Leaf)) {
    throw "Executable not found: $script:ExePath"
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Invoke-Native {
    param(
        [AllowEmptyCollection()]
        [string[]]$Arguments,
        [int]$TimeoutMs = 15000
    )

    $info = [System.Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $script:ExePath
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = $script:Utf8
    $info.StandardErrorEncoding = $script:Utf8
    foreach ($argument in ($script:LiveInstanceArgs + $Arguments)) {
        [void]$info.ArgumentList.Add($argument)
    }

    $process = [System.Diagnostics.Process]::Start($info)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutMs)) {
        try { $process.Kill() } catch {}
        [void]$process.WaitForExit(2000)
        $process.Dispose()
        throw 'Native command timed out.'
    }
    $exitCode = $process.ExitCode
    $stdout = $stdoutTask.GetAwaiter().GetResult()
    $stderr = $stderrTask.GetAwaiter().GetResult()
    $process.Dispose()
    [pscustomobject]@{ ExitCode = $exitCode; Stdout = $stdout; Stderr = $stderr }
}

function Start-Worker {
    param([string[]]$Arguments)

    $info = [System.Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $script:ExePath
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = $script:Utf8
    $info.StandardErrorEncoding = $script:Utf8
    foreach ($argument in ($script:LiveInstanceArgs + $Arguments)) {
        [void]$info.ArgumentList.Add($argument)
    }

    $process = [System.Diagnostics.Process]::Start($info)
    [pscustomobject]@{
        Process = $process
        Input = $process.StandardInput.BaseStream
        StderrTask = $process.StandardError.ReadToEndAsync()
    }
}

function Send-WorkerLine {
    param(
        [Parameter(Mandatory)]$Worker,
        [AllowEmptyString()]
        [Parameter(Mandatory)][string]$Line,
        [int]$TimeoutMs = 15000
    )

    $bytes = $script:Utf8.GetBytes($Line + "`n")
    $Worker.Input.Write($bytes, 0, $bytes.Length)
    $Worker.Input.Flush()
    $task = $Worker.Process.StandardOutput.ReadLineAsync()
    if (-not $task.Wait($TimeoutMs)) {
        throw 'Worker response timed out.'
    }
    $response = $task.Result
    if ($null -eq $response) {
        throw 'Worker closed stdout before replying.'
    }
    $response
}

function Complete-Worker {
    param([Parameter(Mandatory)]$Worker, [int]$TimeoutMs = 5000)

    $issues = [System.Collections.Generic.List[string]]::new()
    try {
        $Worker.Input.Close()
    } catch {
        $issues.Add("Failed to close worker stdin: $($_.Exception.Message)")
    }

    $exited = $false
    try {
        $exited = $Worker.Process.WaitForExit($TimeoutMs)
        if (-not $exited) {
            try { $Worker.Process.Kill() } catch {}
            [void]$Worker.Process.WaitForExit(2000)
            $issues.Add('Worker required termination after stdin closed.')
        }
    } catch {
        $issues.Add("Worker wait failed: $($_.Exception.Message)")
    }

    if ($exited) {
        try {
            $extra = $Worker.Process.StandardOutput.ReadToEnd()
            if ($extra.Length -gt 0) {
                $issues.Add('Worker returned unexpected trailing output.')
            }
            $stderr = $Worker.StderrTask.GetAwaiter().GetResult()
            if ($stderr.Length -gt 0) {
                $issues.Add("Worker wrote stderr: $stderr")
            }
            if ($Worker.Process.ExitCode -ne 0) {
                $issues.Add("Worker exited with code $($Worker.Process.ExitCode).")
            }
        } catch {
            $issues.Add("Failed to finalize worker output: $($_.Exception.Message)")
        }
    }

    $Worker.Process.Dispose()
    $issues.ToArray()
}

function Read-Json {
    param([string]$Text, [string]$Context)
    try {
        return ($Text | ConvertFrom-Json -ErrorAction Stop)
    } catch {
        throw "${Context}: invalid JSON."
    }
}

function Assert-ApiError {
    param(
        [string]$Text,
        [string]$ExpectedCode,
        [int]$ExpectedExit,
        [string]$Context,
        [string]$ExpectedMessage
    )

    $doc = Read-Json -Text $Text -Context $Context
    $rootProperties = @($doc.PSObject.Properties)
    Assert-True ($rootProperties.Count -eq 1 -and $rootProperties[0].Name -ceq 'error') "${Context}: expected only an error field."

    $errorValue = $rootProperties[0].Value
    $errorProperties = @($errorValue.PSObject.Properties)
    $names = @($errorProperties.Name | Sort-Object) -join ','
    Assert-True ($errorProperties.Count -eq 3 -and $names -ceq 'code,exit,message') "${Context}: unexpected error fields."

    $code = $errorValue.PSObject.Properties['code'].Value
    $message = $errorValue.PSObject.Properties['message'].Value
    $exitValue = $errorValue.PSObject.Properties['exit'].Value
    Assert-True ($code -is [string] -and $code -ceq $ExpectedCode) "${Context}: expected code $ExpectedCode, got $Text"
    Assert-True ($message -is [string] -and -not [string]::IsNullOrWhiteSpace($message)) "${Context}: error message is empty."
    if ($PSBoundParameters.ContainsKey('ExpectedMessage')) {
        Assert-True ($message -ceq $ExpectedMessage) "${Context}: expected message '$ExpectedMessage', got $Text"
    }
    Assert-True ($exitValue -is [int] -or $exitValue -is [long]) "${Context}: error exit is not an integer."
    Assert-True ([int]$exitValue -eq $ExpectedExit) "${Context}: expected error.exit $ExpectedExit, got $Text"
}

function Read-Count {
    param([string]$Text, [string]$Context)
    $value = Read-Json -Text $Text -Context $Context
    Assert-True ($value -is [int] -or $value -is [long]) "${Context}: expected an integer count, got $Text"
    [int]$value
}

function Assert-SummaryEquivalent {
    param(
        [Parameter(Mandatory)]$Expected,
        [Parameter(Mandatory)]$Actual,
        [string]$Context
    )

    $expectedNames = @($Expected.PSObject.Properties.Name | Sort-Object)
    $actualNames = @($Actual.PSObject.Properties.Name | Sort-Object)
    Assert-True (($expectedNames -join ',') -ceq ($actualNames -join ',')) "${Context}: summary fields differ."
    foreach ($name in $expectedNames) {
        $expectedValue = ConvertTo-Json -InputObject $Expected.PSObject.Properties[$name].Value -Compress -Depth 8
        $actualValue = ConvertTo-Json -InputObject $Actual.PSObject.Properties[$name].Value -Compress -Depth 8
        Assert-True ($actualValue -ceq $expectedValue) "${Context}: summary field '$name' differs."
    }
}

function Remove-SmokeSample {
    param(
        [System.Collections.Generic.List[string]]$Files,
        [System.Collections.Generic.List[string]]$Directories
    )

    $issues = [System.Collections.Generic.List[string]]::new()
    foreach ($path in $Files) {
        try {
            if ([System.IO.File]::Exists($path)) {
                [System.IO.File]::Delete($path)
            }
        } catch {
            $issues.Add("Failed to remove smoke file ${path}: $($_.Exception.Message)")
        }
    }

    for ($index = $Directories.Count - 1; $index -ge 0; $index--) {
        $path = $Directories[$index]
        try {
            if (-not [System.IO.Directory]::Exists($path)) {
                continue
            }
            if ([System.IO.Directory]::GetFileSystemEntries($path).Length -eq 0) {
                [System.IO.Directory]::Delete($path, $false)
            } else {
                $issues.Add("Left non-empty smoke directory in place: $path")
            }
        } catch {
            $issues.Add("Failed to remove smoke directory ${path}: $($_.Exception.Message)")
        }
    }
    $issues.ToArray()
}

$expectedVersion = 'PathLilt 0.10.0-dev'
$allFields = 'full_path,name,dir,extension,is_dir,size_bytes,date_modified,date_created'
$versionRun = Invoke-Native -Arguments @('--version')
Assert-True ($versionRun.ExitCode -eq 0) "Version check exited with $($versionRun.ExitCode): $($versionRun.Stdout)"
Assert-True ($versionRun.Stderr.Length -eq 0) "Version check wrote stderr: $($versionRun.Stderr)"
Assert-True ($versionRun.Stdout.Trim() -ceq $expectedVersion) "Unexpected version: $($versionRun.Stdout.Trim())"

$helpRun = Invoke-Native -Arguments @('--help')
Assert-True ($helpRun.ExitCode -eq 0) "Help check exited with $($helpRun.ExitCode)."
Assert-True ($helpRun.Stderr.Length -eq 0) "Help check wrote stderr: $($helpRun.Stderr)"
foreach ($token in @($expectedVersion, 'Usage:', '[--instance NAME] --doctor', '--fields LIST', $allFields, '--query', '--worker', '--contract', '--normalize', '--guided', '--intent', '--name-year', '--name-year-missing', '--name-year-in', '--name-year-not-in', '--scan-limit', '--version', '--help')) {
    Assert-True ($helpRun.Stdout.Contains($token)) "Help output is missing: $token"
}

$tooManyYears = ((1900..2099) + @('1900', 'missing')) -join ','
$missingInstance = 'pathliltmissing' + [guid]::NewGuid().ToString('N')
$doctorArgs = @('--instance', $missingInstance, '--doctor')
$fieldsArgs = @('--instance', $missingInstance, '--query', 'offline-smoke-missing', '--fields')
$invalidCli = @(
    [pscustomobject]@{ Name = 'duplicate doctor'; Args = $doctorArgs + '--doctor' }
    [pscustomobject]@{ Name = 'doctor with query'; Args = $doctorArgs + @('--query', 'x') }
    [pscustomobject]@{ Name = 'doctor with worker'; Args = $doctorArgs + '--worker' }
    [pscustomobject]@{ Name = 'doctor with fields'; Args = $doctorArgs + @('--fields', 'name') }
    [pscustomobject]@{ Name = 'doctor with output budget'; Args = $doctorArgs + @('--max-bytes', '128') }
    [pscustomobject]@{ Name = 'doctor invalid instance'; Args = @('--doctor', '--instance', 'bad/name') }
    foreach ($spec in @('', 'unknown', 'Name', 'name,name', 'name,', ',name', 'name,,dir', 'name, dir', 'name，dir')) {
        [pscustomobject]@{ Name = "invalid fields '$spec'"; Args = $fieldsArgs + $spec }
    }
    [pscustomobject]@{ Name = 'missing fields value'; Args = $fieldsArgs }
    [pscustomobject]@{ Name = 'duplicate fields option'; Args = $fieldsArgs + @('name', '--fields', 'dir') }
    [pscustomobject]@{ Name = 'fields with count-only'; Args = $fieldsArgs + @('name', '--count-only') }
    [pscustomobject]@{ Name = 'fields with aggregate'; Args = $fieldsArgs + @('name', '--aggregate') }
    [pscustomobject]@{ Name = 'fields with count intent'; Args = $fieldsArgs + @('name', '--intent', 'count') }
    [pscustomobject]@{ Name = 'fields with summary intent'; Args = $fieldsArgs + @('name', '--intent', 'summary') }
    [pscustomobject]@{ Name = 'fields on worker command line'; Args = @('--worker', '--fields', 'name') }
    [pscustomobject]@{ Name = 'no arguments'; Args = [string[]]@() }
    [pscustomobject]@{ Name = 'unknown option'; Args = [string[]]@('--unknown') }
    [pscustomobject]@{ Name = 'blank query'; Args = [string[]]@('--query', '   ') }
    [pscustomobject]@{ Name = 'zero limit'; Args = [string[]]@('--query', 'x', '--limit', '0') }
    [pscustomobject]@{ Name = 'duplicate query'; Args = [string[]]@('--query', 'x', '--query', 'y') }
    [pscustomobject]@{ Name = 'help with query'; Args = [string[]]@('--help', '--query', 'x') }
    [pscustomobject]@{ Name = 'worker with query'; Args = [string[]]@('--worker', '--query', 'x') }
    [pscustomobject]@{ Name = 'normalize without worker'; Args = [string[]]@('--query', 'x', '--normalize') }
    [pscustomobject]@{ Name = 'normalize with query'; Args = [string[]]@('--worker', '--normalize', '--query', 'x') }
    [pscustomobject]@{ Name = 'guided without worker'; Args = [string[]]@('--query', 'x', '--guided') }
    [pscustomobject]@{ Name = 'guided with query'; Args = [string[]]@('--worker', '--guided', '--query', 'x') }
    [pscustomobject]@{ Name = 'duplicate guided'; Args = [string[]]@('--worker', '--guided', '--guided') }
    [pscustomobject]@{ Name = 'year below range'; Args = [string[]]@('--query', 'x', '--name-year', '1899') }
    [pscustomobject]@{ Name = 'year above range'; Args = [string[]]@('--query', 'x', '--name-year', '2100') }
    [pscustomobject]@{ Name = 'invalid year'; Args = [string[]]@('--query', 'x', '--name-year', '2024x') }
    [pscustomobject]@{ Name = 'mutually exclusive year filters'; Args = [string[]]@('--query', 'x', '--name-year', '2024', '--name-year-missing') }
    [pscustomobject]@{ Name = 'zero scan limit with year'; Args = [string[]]@('--query', 'x', '--name-year', '2024', '--scan-limit', '0') }
    [pscustomobject]@{ Name = 'scan limit above max with year'; Args = [string[]]@('--query', 'x', '--name-year', '2024', '--scan-limit', '250001') }
    [pscustomobject]@{ Name = 'scan limit without aggregate or year'; Args = [string[]]@('--query', 'x', '--scan-limit', '1000') }
    [pscustomobject]@{ Name = 'empty name year set'; Args = [string[]]@('--query', 'x', '--name-year-in', '') }
    [pscustomobject]@{ Name = 'name year set with space'; Args = [string[]]@('--query', 'x', '--name-year-in', '2023, 2025') }
    [pscustomobject]@{ Name = 'name year set leading zero'; Args = [string[]]@('--query', 'x', '--name-year-in', '02023') }
    [pscustomobject]@{ Name = 'name year set empty item'; Args = [string[]]@('--query', 'x', '--name-year-not-in', '2024,,2026') }
    [pscustomobject]@{ Name = 'name year set duplicate'; Args = [string[]]@('--query', 'x', '--name-year-in', '2024,2024') }
    [pscustomobject]@{ Name = 'name year set below range'; Args = [string[]]@('--query', 'x', '--name-year-in', '1899') }
    [pscustomobject]@{ Name = 'name year set above range'; Args = [string[]]@('--query', 'x', '--name-year-not-in', '2100') }
    [pscustomobject]@{ Name = 'name year set invalid token'; Args = [string[]]@('--query', 'x', '--name-year-in', '2024年') }
    [pscustomobject]@{ Name = 'name year set too large'; Args = [string[]]@('--query', 'x', '--name-year-in', $tooManyYears) }
    [pscustomobject]@{ Name = 'both name year sets'; Args = [string[]]@('--query', 'x', '--name-year-in', '2024', '--name-year-not-in', '2025') }
    [pscustomobject]@{ Name = 'name year set conflicts with scalar'; Args = [string[]]@('--query', 'x', '--name-year-in', '2024', '--name-year', '2024') }
    [pscustomobject]@{ Name = 'not-in set conflicts with missing'; Args = [string[]]@('--query', 'x', '--name-year-not-in', '2024', '--name-year-missing') }
    [pscustomobject]@{ Name = 'contract without worker'; Args = [string[]]@('--contract') }
    [pscustomobject]@{ Name = 'contract with query'; Args = [string[]]@('--worker', '--contract', '--query', 'x') }
    [pscustomobject]@{ Name = 'contract with normalize'; Args = [string[]]@('--worker', '--contract', '--normalize') }
    [pscustomobject]@{ Name = 'contract with guided'; Args = [string[]]@('--worker', '--contract', '--guided') }
    [pscustomobject]@{ Name = 'duplicate contract'; Args = [string[]]@('--worker', '--contract', '--contract') }
    [pscustomobject]@{ Name = 'contract with aggregate'; Args = [string[]]@('--worker', '--contract', '--aggregate') }
)
foreach ($case in $invalidCli) {
    $run = Invoke-Native -Arguments $case.Args
    Assert-True ($run.ExitCode -eq 3) "Invalid CLI case '$($case.Name)' exited with $($run.ExitCode)."
    Assert-True ($run.Stderr.Length -eq 0) "Invalid CLI case '$($case.Name)' wrote stderr: $($run.Stderr)"
    Assert-ApiError -Text $run.Stdout -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context "CLI $($case.Name)"
}

$validOfflineCli = @(
    [pscustomobject]@{ Name = 'doctor missing instance'; Args = $doctorArgs }
    [pscustomobject]@{ Name = 'legacy fields'; Args = $fieldsArgs + $allFields }
    [pscustomobject]@{ Name = 'latest fields'; Args = $fieldsArgs + @('size_bytes,name', '--intent', 'latest') }
    [pscustomobject]@{ Name = 'legacy query'; Args = [string[]]@('--instance', $missingInstance, '--query', 'offline-smoke-missing') }
    [pscustomobject]@{ Name = 'year query'; Args = [string[]]@('--instance', $missingInstance, '--query', 'offline-smoke-missing', '--name-year', '2024', '--scan-limit', '1000') }
    [pscustomobject]@{ Name = 'missing year query'; Args = [string[]]@('--instance', $missingInstance, '--query', 'offline-smoke-missing', '--name-year-missing', '--scan-limit', '1000') }
    [pscustomobject]@{ Name = 'name year in query'; Args = [string[]]@('--instance', $missingInstance, '--query', 'offline-smoke-missing', '--name-year-in', '2023,2025,missing', '--scan-limit', '1000') }
    [pscustomobject]@{ Name = 'name year not-in query'; Args = [string[]]@('--instance', $missingInstance, '--query', 'offline-smoke-missing', '--name-year-not-in', '2024,2026', '--scan-limit', '1000') }
    [pscustomobject]@{ Name = 'aggregate scan limit'; Args = [string[]]@('--instance', $missingInstance, '--query', 'offline-smoke-missing', '--aggregate', '--scan-limit', '1000') }
)
foreach ($case in $validOfflineCli) {
    $run = Invoke-Native -Arguments $case.Args
    Assert-True ($run.ExitCode -eq 3) "Offline CLI case '$($case.Name)' exited with $($run.ExitCode)."
    Assert-True ($run.Stderr.Length -eq 0) "Offline CLI case '$($case.Name)' wrote stderr: $($run.Stderr)"
    Assert-ApiError -Text $run.Stdout -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context "CLI $($case.Name)"
}

$offlineWorker = Start-Worker -Arguments ([string[]]@('--instance', $missingInstance, '--worker'))
$missingRequest = '{"query":"offline-smoke-missing","intent":"count"}'
$offlineCloseIssues = @()
try {
    $response = Send-WorkerLine -Worker $offlineWorker -Line '{'
    Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context 'worker malformed JSON'

    $response = Send-WorkerLine -Worker $offlineWorker -Line $missingRequest
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'worker missing instance'

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"x","query":"y"}'
    Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context 'worker duplicate field'

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"x","intent":"count","max_bytes":127}'
    Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context 'worker invalid max_bytes'

    $tooManyWorkerLine = '{"query":"x","name_year_in":[' + $tooManyYears + ']}'
    $invalidWorkerRequests = @(
        [pscustomobject]@{ Name = 'fields array'; Line = '{"query":"x","fields":["name"]}' }
        [pscustomobject]@{ Name = 'duplicate fields key'; Line = '{"query":"x","fields":"dir","fields":"name"}' }
        [pscustomobject]@{ Name = 'duplicate column'; Line = '{"query":"x","fields":"name,dir,name"}' }
        [pscustomobject]@{ Name = 'fields with count_only'; Line = '{"query":"x","count_only":true,"fields":"name"}' }
        [pscustomobject]@{ Name = 'fields with aggregate'; Line = '{"query":"x","aggregate":true,"fields":"name"}' }
        [pscustomobject]@{ Name = 'fields with count'; Line = '{"query":"x","intent":"count","fields":"name"}' }
        [pscustomobject]@{ Name = 'fields with summary'; Line = '{"query":"x","intent":"summary","fields":"name"}' }
        [pscustomobject]@{ Name = 'fields with groups'; Line = '{"query":"x","intent":"groups","group_by":"extension","fields":"name"}' }
        [pscustomobject]@{ Name = 'fields with sizes'; Line = '{"query":"x","intent":"sizes","group_by":"extension","fields":"name"}' }
        [pscustomobject]@{ Name = 'fields with top'; Line = '{"query":"x","intent":"top","top":1,"fields":"name"}' }
        [pscustomobject]@{ Name = 'missing query with year'; Line = '{"name_year":2024,"intent":"count"}' }
        [pscustomobject]@{ Name = 'year below range'; Line = '{"query":"x","name_year":1899}' }
        [pscustomobject]@{ Name = 'year above range'; Line = '{"query":"x","name_year":2100}' }
        [pscustomobject]@{ Name = 'year string'; Line = '{"query":"x","name_year":"2024"}' }
        [pscustomobject]@{ Name = 'mutually exclusive year filters'; Line = '{"query":"x","name_year":2024,"name_year_missing":true}' }
        [pscustomobject]@{ Name = 'name_year_missing false'; Line = '{"query":"x","name_year_missing":false}' }
        [pscustomobject]@{ Name = 'zero scan limit with year'; Line = '{"query":"x","name_year":2024,"scan_limit":0}' }
        [pscustomobject]@{ Name = 'scan limit above max with year'; Line = '{"query":"x","name_year":2024,"scan_limit":250001}' }
        [pscustomobject]@{ Name = 'scan limit without aggregate or year'; Line = '{"query":"x","scan_limit":1000}' }
        [pscustomobject]@{ Name = 'empty name_year_in'; Line = '{"query":"x","name_year_in":[]}' }
        [pscustomobject]@{ Name = 'name_year_in not array'; Line = '{"query":"x","name_year_in":2024}' }
        [pscustomobject]@{ Name = 'name_year_in duplicate'; Line = '{"query":"x","name_year_in":[2024,2024]}' }
        [pscustomobject]@{ Name = 'name_year_in below range'; Line = '{"query":"x","name_year_in":[1899]}' }
        [pscustomobject]@{ Name = 'name_year_not_in above range'; Line = '{"query":"x","name_year_not_in":[2100]}' }
        [pscustomobject]@{ Name = 'name_year_in string entry'; Line = '{"query":"x","name_year_in":["2024"]}' }
        [pscustomobject]@{ Name = 'name_year_in duplicate null'; Line = '{"query":"x","name_year_in":[null,null]}' }
        [pscustomobject]@{ Name = 'name_year_in too large'; Line = $tooManyWorkerLine }
        [pscustomobject]@{ Name = 'both name year sets'; Line = '{"query":"x","name_year_in":[2024],"name_year_not_in":[2025]}' }
        [pscustomobject]@{ Name = 'name_year_in conflicts with scalar'; Line = '{"query":"x","name_year_in":[2024],"name_year":2024}' }
        [pscustomobject]@{ Name = 'name_year_not_in conflicts with missing'; Line = '{"query":"x","name_year_not_in":[2024],"name_year_missing":true}' }
        [pscustomobject]@{ Name = 'strict count include_meta false'; Line = '{"query":"x","intent":"count","include_meta":false}' }
        [pscustomobject]@{ Name = 'strict summary include_meta false'; Line = '{"query":"x","intent":"summary","include_meta":false}' }
        [pscustomobject]@{ Name = 'strict groups include_meta false'; Line = '{"query":"x","intent":"groups","group_by":"extension","include_meta":false}' }
        [pscustomobject]@{ Name = 'strict sizes include_meta false'; Line = '{"query":"x","intent":"sizes","group_by":"extension","include_meta":false}' }
        [pscustomobject]@{ Name = 'strict top include_meta false'; Line = '{"query":"x","intent":"top","top":1,"include_meta":false}' }
        [pscustomobject]@{ Name = 'default rejects top_each'; Line = '{"query":"x","intent":"top_each","top":1,"group_by":"extension"}' }
        [pscustomobject]@{ Name = 'default rejects summary query array'; Line = '{"query":["x","y"],"intent":"summary"}' }
    )
    foreach ($case in $invalidWorkerRequests) {
        $response = Send-WorkerLine -Worker $offlineWorker -Line $case.Line
        Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context "worker $($case.Name)"
    }

    foreach ($intent in @('legacy', 'paths', 'latest', 'largest')) {
        $request = @{ query = 'offline-smoke-missing'; fields = 'size_bytes,name'; include_meta = $true }
        if ($intent -ne 'legacy') { $request.intent = $intent }
        $response = Send-WorkerLine -Worker $offlineWorker -Line (ConvertTo-Json -InputObject $request -Compress)
        Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context "worker $intent fields"
    }

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"offline-smoke-missing","intent":"count","name_year":2024}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'worker valid year request'

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"offline-smoke-missing","intent":"summary","name_year_missing":true,"scan_limit":1000}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'worker valid missing-year request'

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"offline-smoke-missing","intent":"count","name_year_in":[2023,2025,null]}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'worker valid name_year_in request'

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"offline-smoke-missing","intent":"summary","name_year_not_in":[2024,2026],"scan_limit":1000}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'worker valid name_year_not_in request'

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"offline-smoke-missing","intent":"top","top":1,"group_by":"extension"}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'default worker keeps grouped top'

    $response = Send-WorkerLine -Worker $offlineWorker -Line $missingRequest
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'worker recovery'
} finally {
    $offlineCloseIssues = @(Complete-Worker -Worker $offlineWorker)
}
Assert-True ($offlineCloseIssues.Count -eq 0) ($offlineCloseIssues -join ' ')

$normalizedOfflineWorker = Start-Worker -Arguments ([string[]]@('--instance', $missingInstance, '--worker', '--normalize'))
$normalizedOfflineCloseIssues = @()
try {
    $normalizedValidOfflineRequests = @(
        [pscustomobject]@{ Name = 'count include_meta false'; Line = '{"query":"offline-smoke-missing","intent":"count","include_meta":false}' }
        [pscustomobject]@{ Name = 'summary include_meta false'; Line = '{"query":"offline-smoke-missing","intent":"summary","include_meta":false}' }
        [pscustomobject]@{ Name = 'groups include_meta false'; Line = '{"query":"offline-smoke-missing","intent":"groups","group_by":"extension","include_meta":false}' }
        [pscustomobject]@{ Name = 'sizes include_meta false'; Line = '{"query":"offline-smoke-missing","intent":"sizes","group_by":"extension","include_meta":false}' }
        [pscustomobject]@{ Name = 'top include_meta false'; Line = '{"query":"offline-smoke-missing","intent":"top","top":1,"include_meta":false}' }
        [pscustomobject]@{ Name = 'paths include_meta false remains valid'; Line = '{"query":"offline-smoke-missing","intent":"paths","include_meta":false}' }
    )
    foreach ($case in $normalizedValidOfflineRequests) {
        $response = Send-WorkerLine -Worker $normalizedOfflineWorker -Line $case.Line
        Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context "normalized worker $($case.Name)"
    }

    $normalizedInvalidRequests = @(
        [pscustomobject]@{ Name = 'include_meta true'; Line = '{"query":"x","intent":"count","include_meta":true}' }
        [pscustomobject]@{ Name = 'include_meta string false'; Line = '{"query":"x","intent":"count","include_meta":"false"}' }
        [pscustomobject]@{ Name = 'include_meta numeric false'; Line = '{"query":"x","intent":"count","include_meta":0}' }
        [pscustomobject]@{ Name = 'include_meta null'; Line = '{"query":"x","intent":"summary","include_meta":null}' }
        [pscustomobject]@{ Name = 'count extra limit'; Line = '{"query":"x","intent":"count","limit":1,"include_meta":false}' }
        [pscustomobject]@{ Name = 'count explicit count_only'; Line = '{"query":"x","intent":"count","count_only":true,"include_meta":false}' }
        [pscustomobject]@{ Name = 'groups missing group_by'; Line = '{"query":"x","intent":"groups","include_meta":false}' }
        [pscustomobject]@{ Name = 'top missing top'; Line = '{"query":"x","intent":"top","include_meta":false}' }
        [pscustomobject]@{ Name = 'summary explicit aggregate'; Line = '{"query":"x","intent":"summary","aggregate":true,"include_meta":false}' }
        [pscustomobject]@{ Name = 'legacy aggregate include_meta false'; Line = '{"query":"x","aggregate":true,"include_meta":false}' }
    )
    foreach ($case in $normalizedInvalidRequests) {
        $response = Send-WorkerLine -Worker $normalizedOfflineWorker -Line $case.Line
        Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context "normalized worker $($case.Name)"
    }

    $response = Send-WorkerLine -Worker $normalizedOfflineWorker -Line '{"query":"offline-smoke-missing","intent":"summary","include_meta":false}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'normalized worker recovery'
} finally {
    $normalizedOfflineCloseIssues = @(Complete-Worker -Worker $normalizedOfflineWorker)
}
Assert-True ($normalizedOfflineCloseIssues.Count -eq 0) ($normalizedOfflineCloseIssues -join ' ')

$guidedOfflineWorker = Start-Worker -Arguments ([string[]]@('--instance', $missingInstance, '--worker', '--guided'))
$guidedOfflineCloseIssues = @()
try {
    $guidedValidOfflineRequests = @(
        [pscustomobject]@{ Name = 'string summary'; Line = '{"query":"offline-smoke-missing","intent":"summary"}' }
        [pscustomobject]@{ Name = 'global top'; Line = '{"query":"offline-smoke-missing","intent":"top","top":2}' }
        [pscustomobject]@{ Name = 'global top with rank and scan_limit'; Line = '{"query":"offline-smoke-missing","intent":"top","top":2,"rank":"latest","scan_limit":1000}' }
        [pscustomobject]@{ Name = 'grouped top_each'; Line = '{"query":"offline-smoke-missing","intent":"top_each","top":2,"group_by":"extension"}' }
        [pscustomobject]@{ Name = 'grouped top_each with options'; Line = '{"query":"offline-smoke-missing","intent":"top_each","top":2,"rank":"smallest","group_by":"directory,name_year","group_limit":10,"scan_limit":1000}' }
        [pscustomobject]@{ Name = 'two-query summary'; Line = '{"query":["offline-smoke-missing","offline-smoke-other"],"intent":"summary"}' }
        [pscustomobject]@{ Name = 'eight-query summary'; Line = '{"query":["offline-smoke-1","offline-smoke-2","offline-smoke-3","offline-smoke-4","offline-smoke-5","offline-smoke-6","offline-smoke-7","offline-smoke-8"],"intent":"summary"}' }
        [pscustomobject]@{ Name = 'duplicate summary query'; Line = '{"query":["offline-smoke-missing","offline-smoke-missing"],"intent":"summary"}' }
        [pscustomobject]@{ Name = 'summary array shared filters'; Line = '{"query":["offline-smoke-missing","offline-smoke-other"],"intent":"summary","name_year":2024,"scan_limit":1000,"max_bytes":4096}' }
    )
    foreach ($case in $guidedValidOfflineRequests) {
        $response = Send-WorkerLine -Worker $guidedOfflineWorker -Line $case.Line
        Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context "guided worker $($case.Name)"
    }

    $guidedInvalidRequests = @(
        [pscustomobject]@{ Name = 'top_each forbids fields'; Line = '{"query":"x","intent":"top_each","top":1,"group_by":"extension","fields":"name"}' }
        [pscustomobject]@{ Name = 'top forbids group_by'; Line = '{"query":"x","intent":"top","top":1,"group_by":"extension"}' }
        [pscustomobject]@{ Name = 'top forbids grouped group_limit'; Line = '{"query":"x","intent":"top","top":1,"group_by":"extension","group_limit":1}' }
        [pscustomobject]@{ Name = 'top forbids limit'; Line = '{"query":"x","intent":"top","top":1,"limit":1}' }
        [pscustomobject]@{ Name = 'top with group_limit only'; Line = '{"query":"x","intent":"top","top":1,"group_limit":1}' }
        [pscustomobject]@{ Name = 'top_each requires group_by'; Line = '{"query":"x","intent":"top_each","top":1}' }
        [pscustomobject]@{ Name = 'top_each requires top'; Line = '{"query":"x","intent":"top_each","group_by":"extension"}' }
        [pscustomobject]@{ Name = 'top_each forbids limit'; Line = '{"query":"x","intent":"top_each","top":1,"group_by":"extension","limit":1}' }
        [pscustomobject]@{ Name = 'top_each group_limit needs group_by'; Line = '{"query":"x","intent":"top_each","top":1,"group_limit":1}' }
        [pscustomobject]@{ Name = 'top_each invalid group_by'; Line = '{"query":"x","intent":"top_each","top":1,"group_by":"extension,extension"}' }
        [pscustomobject]@{ Name = 'top_each strict include_meta false'; Line = '{"query":"x","intent":"top_each","top":1,"group_by":"extension","include_meta":false}' }
        [pscustomobject]@{ Name = 'summary empty query array'; Line = '{"query":[],"intent":"summary"}' }
        [pscustomobject]@{ Name = 'summary one-query array'; Line = '{"query":["x"],"intent":"summary"}' }
        [pscustomobject]@{ Name = 'summary nine-query array'; Line = '{"query":["a","b","c","d","e","f","g","h","i"],"intent":"summary"}' }
        [pscustomobject]@{ Name = 'summary query array non-string'; Line = '{"query":["x",1],"intent":"summary"}' }
        [pscustomobject]@{ Name = 'summary query array null'; Line = '{"query":["x",null],"intent":"summary"}' }
        [pscustomobject]@{ Name = 'summary query array blank entry'; Line = '{"query":["x","   "],"intent":"summary"}' }
        [pscustomobject]@{ Name = 'summary query array invalid max_bytes'; Line = '{"query":["x","y"],"intent":"summary","max_bytes":127}' }
        [pscustomobject]@{ Name = 'summary query array forbidden field'; Line = '{"query":["x","y"],"intent":"summary","limit":1}' }
        [pscustomobject]@{ Name = 'guided is not a request field'; Line = '{"query":"x","intent":"top","top":1,"guided":true}' }
        [pscustomobject]@{ Name = 'count query array'; Line = '{"query":["x","y"],"intent":"count"}' }
        [pscustomobject]@{ Name = 'top query array'; Line = '{"query":["x","y"],"intent":"top","top":1}' }
        [pscustomobject]@{ Name = 'top_each query array'; Line = '{"query":["x","y"],"intent":"top_each","top":1,"group_by":"extension"}' }
    )
    foreach ($case in $guidedInvalidRequests) {
        $response = Send-WorkerLine -Worker $guidedOfflineWorker -Line $case.Line
        Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context "guided worker $($case.Name)"
    }

    $response = Send-WorkerLine -Worker $guidedOfflineWorker -Line '{"query":"offline-smoke-missing","intent":"top_each","top":1,"group_by":"extension"}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'guided worker recovery'
} finally {
    $guidedOfflineCloseIssues = @(Complete-Worker -Worker $guidedOfflineWorker)
}
Assert-True ($guidedOfflineCloseIssues.Count -eq 0) ($guidedOfflineCloseIssues -join ' ')

$guidedNormalizedOfflineWorker = Start-Worker -Arguments ([string[]]@('--instance', $missingInstance, '--guided', '--worker', '--normalize'))
$guidedNormalizedOfflineCloseIssues = @()
try {
    $guidedNormalizedValidRequests = @(
        [pscustomobject]@{ Name = 'guided top include_meta false'; Line = '{"query":"offline-smoke-missing","intent":"top","top":1,"include_meta":false}' }
        [pscustomobject]@{ Name = 'guided top_each include_meta false'; Line = '{"query":"offline-smoke-missing","intent":"top_each","top":1,"group_by":"extension","include_meta":false}' }
        [pscustomobject]@{ Name = 'guided top_each'; Line = '{"query":"offline-smoke-missing","intent":"top_each","top":1,"group_by":"extension"}' }
        [pscustomobject]@{ Name = 'guided summary array include_meta false'; Line = '{"query":["offline-smoke-missing","offline-smoke-other"],"intent":"summary","include_meta":false}' }
    )
    foreach ($case in $guidedNormalizedValidRequests) {
        $response = Send-WorkerLine -Worker $guidedNormalizedOfflineWorker -Line $case.Line
        Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context "guided normalized worker $($case.Name)"
    }

    $guidedNormalizedInvalidRequests = @(
        [pscustomobject]@{ Name = 'guided top still forbids group_by'; Line = '{"query":"x","intent":"top","top":1,"group_by":"extension","include_meta":false}' }
        [pscustomobject]@{ Name = 'top_each still requires group_by'; Line = '{"query":"x","intent":"top_each","top":1,"include_meta":false}' }
        [pscustomobject]@{ Name = 'summary still requires 2 queries'; Line = '{"query":["x"],"intent":"summary","include_meta":false}' }
        [pscustomobject]@{ Name = 'guided top include_meta true'; Line = '{"query":"x","intent":"top","top":1,"include_meta":true}' }
        [pscustomobject]@{ Name = 'legacy aggregate include_meta false'; Line = '{"query":"x","aggregate":true,"include_meta":false}' }
    )
    foreach ($case in $guidedNormalizedInvalidRequests) {
        $response = Send-WorkerLine -Worker $guidedNormalizedOfflineWorker -Line $case.Line
        Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context "guided normalized worker $($case.Name)"
    }

    $response = Send-WorkerLine -Worker $guidedNormalizedOfflineWorker -Line '{"query":"offline-smoke-missing","intent":"summary","include_meta":false}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'guided normalized worker recovery'
} finally {
    $guidedNormalizedOfflineCloseIssues = @(Complete-Worker -Worker $guidedNormalizedOfflineWorker)
}
Assert-True ($guidedNormalizedOfflineCloseIssues.Count -eq 0) ($guidedNormalizedOfflineCloseIssues -join ' ')

$contractOfflineWorker = Start-Worker -Arguments ([string[]]@('--instance', $missingInstance, '--worker', '--contract'))
$contractOfflineCloseIssues = @()
try {
    $response = Send-WorkerLine -Worker $contractOfflineWorker -Line '{'
    Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context 'contract worker malformed JSON'

    $response = Send-WorkerLine -Worker $contractOfflineWorker -Line '{"result":"count","where":"x","result":"count"}'
    Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context 'contract worker duplicate JSON key'

    $tooManyContractYears = ((1..202 | ForEach-Object { 'null' }) -join ',')
    $tooManyContractYearsLine = '{"result":"count","where":"x","name_year_in":[' + $tooManyContractYears + ']}'
    $invalidContractRequests = @(
        [pscustomobject]@{ Name = 'fields null'; Line = '{"result":"paths","where":"x","fields":null}' }
        [pscustomobject]@{ Name = 'fields array'; Line = '{"result":"page","where":"x","fields":["name"]}' }
        [pscustomobject]@{ Name = 'fields unknown'; Line = '{"result":"all","where":"x","limit":1,"fields":"name,unknown"}' }
        [pscustomobject]@{ Name = 'fields duplicate'; Line = '{"result":"paths","where":"x","fields":"name,name"}' }
        [pscustomobject]@{ Name = 'fields with count'; Line = '{"result":"count","where":"x","fields":"name"}' }
        [pscustomobject]@{ Name = 'fields with total'; Line = '{"result":"total","where":"x","fields":"name"}' }
        [pscustomobject]@{ Name = 'fields with top'; Line = '{"result":"top","where":"x","n":1,"fields":"name"}' }
        [pscustomobject]@{ Name = 'fields with compare'; Line = '{"result":"compare","where":["x","y"],"fields":"name"}' }
        [pscustomobject]@{ Name = 'non-object request'; Line = '[]' }
        [pscustomobject]@{ Name = 'empty object'; Line = '{}' }
        [pscustomobject]@{ Name = 'missing result'; Line = '{"where":"x"}' }
        [pscustomobject]@{ Name = 'missing where'; Line = '{"result":"count"}' }
        [pscustomobject]@{ Name = 'unknown field'; Line = '{"result":"count","where":"x","extra":1}' }
        [pscustomobject]@{ Name = 'legacy query field'; Line = '{"query":"x","intent":"count"}' }
        [pscustomobject]@{ Name = 'legacy intent field'; Line = '{"result":"count","where":"x","intent":"count"}' }
        [pscustomobject]@{ Name = 'legacy include_meta field'; Line = '{"result":"count","where":"x","include_meta":false}' }
        [pscustomobject]@{ Name = 'legacy group_by field'; Line = '{"result":"top","where":"x","n":1,"group_by":"extension"}' }
        [pscustomobject]@{ Name = 'legacy group_limit field'; Line = '{"result":"top","where":"x","n":1,"by":"extension","group_limit":10}' }
        [pscustomobject]@{ Name = 'legacy sort field'; Line = '{"result":"paths","where":"x","sort":"name"}' }
        [pscustomobject]@{ Name = 'duplicate contract field'; Line = '{"result":"count","where":"x","where":"y"}' }
        [pscustomobject]@{ Name = 'result non-string'; Line = '{"result":1,"where":"x"}' }
        [pscustomobject]@{ Name = 'unsupported result'; Line = '{"result":"list","where":"x"}' }
        [pscustomobject]@{ Name = 'compare without array'; Line = '{"result":"compare","where":"x"}' }
        [pscustomobject]@{ Name = 'where single-item array'; Line = '{"result":"count","where":["x"]}' }
        [pscustomobject]@{ Name = 'compare single-item array'; Line = '{"result":"compare","where":["x"]}' }
        [pscustomobject]@{ Name = 'where nine-item array'; Line = '{"result":"count","where":["a","b","c","d","e","f","g","h","i"]}' }
        [pscustomobject]@{ Name = 'where non-string branch'; Line = '{"result":"count","where":["x",1]}' }
        [pscustomobject]@{ Name = 'where numeric branch'; Line = '{"result":"count","where":[2024,2025]}' }
        [pscustomobject]@{ Name = 'where scalar number'; Line = '{"result":"count","where":5}' }
        [pscustomobject]@{ Name = 'where blank scalar'; Line = '{"result":"count","where":"   "}' }
        [pscustomobject]@{ Name = 'where empty union branch'; Line = '{"result":"count","where":["","x"]}' }
        [pscustomobject]@{ Name = 'where blank union branch'; Line = '{"result":"count","where":["x","   "]}' }
        [pscustomobject]@{ Name = 'by with paths'; Line = '{"result":"paths","where":"x","by":"extension"}' }
        [pscustomobject]@{ Name = 'by with page'; Line = '{"result":"page","where":"x","by":"extension"}' }
        [pscustomobject]@{ Name = 'by with compare'; Line = '{"result":"compare","where":["x","y"],"by":"extension"}' }
        [pscustomobject]@{ Name = 'by non-string'; Line = '{"result":"count","where":"x","by":1}' }
        [pscustomobject]@{ Name = 'by unsupported dimension'; Line = '{"result":"count","where":"x","by":"unknown"}' }
        [pscustomobject]@{ Name = 'n with count'; Line = '{"result":"count","where":"x","n":1}' }
        [pscustomobject]@{ Name = 'n with total'; Line = '{"result":"total","where":"x","n":1}' }
        [pscustomobject]@{ Name = 'top missing n'; Line = '{"result":"top","where":"x"}' }
        [pscustomobject]@{ Name = 'top n zero'; Line = '{"result":"top","where":"x","n":0}' }
        [pscustomobject]@{ Name = 'top n above max'; Line = '{"result":"top","where":"x","n":51}'; ExpectedMessage = 'n must be an integer from 1 to 50. For unranked paths use result=all with an explicit limit or result=page for pagination.' }
        [pscustomobject]@{ Name = 'top n float'; Line = '{"result":"top","where":"x","n":1.5}' }
        [pscustomobject]@{ Name = 'top n boolean'; Line = '{"result":"top","where":"x","n":true}' }
        [pscustomobject]@{ Name = 'order with count'; Line = '{"result":"count","where":"x","order":"latest"}' }
        [pscustomobject]@{ Name = 'order non-string'; Line = '{"result":"top","where":"x","n":1,"order":1}' }
        [pscustomobject]@{ Name = 'order unsupported value'; Line = '{"result":"top","where":"x","n":1,"order":"newest"}' }
        [pscustomobject]@{ Name = 'limit with count'; Line = '{"result":"count","where":"x","limit":1}'; ExpectedMessage = 'limit is only allowed for paths, page, or all' }
        [pscustomobject]@{ Name = 'offset with total'; Line = '{"result":"total","where":"x","offset":0}'; ExpectedMessage = 'offset is only allowed for paths or page' }
        [pscustomobject]@{ Name = 'limit zero'; Line = '{"result":"paths","where":"x","limit":0}' }
        [pscustomobject]@{ Name = 'offset non-integer'; Line = '{"result":"paths","where":"x","offset":"0"}' }
        [pscustomobject]@{ Name = 'offset plus limit overflow'; Line = '{"result":"paths","where":"x","limit":1,"offset":2147483647}' }
        [pscustomobject]@{ Name = 'all missing limit'; Line = '{"result":"all","where":"x"}' }
        [pscustomobject]@{ Name = 'all offset zero'; Line = '{"result":"all","where":"x","limit":1,"offset":0}' }
        [pscustomobject]@{ Name = 'all offset nonzero'; Line = '{"result":"all","where":"x","limit":1,"offset":1}' }
        [pscustomobject]@{ Name = 'all limit zero'; Line = '{"result":"all","where":"x","limit":0}' }
        [pscustomobject]@{ Name = 'all limit above max'; Line = '{"result":"all","where":"x","limit":50001}' }
        [pscustomobject]@{ Name = 'all limit string'; Line = '{"result":"all","where":"x","limit":"1"}' }
        [pscustomobject]@{ Name = 'all limit float'; Line = '{"result":"all","where":"x","limit":1.5}' }
        [pscustomobject]@{ Name = 'all by field'; Line = '{"result":"all","where":"x","limit":1,"by":"extension"}' }
        [pscustomobject]@{ Name = 'all n field'; Line = '{"result":"all","where":"x","limit":1,"n":1}' }
        [pscustomobject]@{ Name = 'all order field'; Line = '{"result":"all","where":"x","limit":1,"order":"latest"}' }
        [pscustomobject]@{ Name = 'all scan_limit without year'; Line = '{"result":"all","where":"x","limit":1,"scan_limit":1000}' }
        [pscustomobject]@{ Name = 'all name_year_in duplicate'; Line = '{"result":"all","where":"x","limit":1,"name_year_in":[2024,2024]}' }
        [pscustomobject]@{ Name = 'all name_year_in below range'; Line = '{"result":"all","where":"x","limit":1,"name_year_in":[1899]}' }
        [pscustomobject]@{ Name = 'max_bytes non-integer'; Line = '{"result":"count","where":"x","max_bytes":"128"}' }
        [pscustomobject]@{ Name = 'max_bytes below range'; Line = '{"result":"count","where":"x","max_bytes":127}' }
        [pscustomobject]@{ Name = 'max_bytes above range'; Line = '{"result":"count","where":"x","max_bytes":16777217}' }
        [pscustomobject]@{ Name = 'scan_limit non-integer'; Line = '{"result":"count","where":"x","scan_limit":"10"}' }
        [pscustomobject]@{ Name = 'scan_limit zero with year'; Line = '{"result":"count","where":"x","name_year":2024,"scan_limit":0}' }
        [pscustomobject]@{ Name = 'scan_limit above max with year'; Line = '{"result":"count","where":"x","name_year":2024,"scan_limit":250001}' }
        [pscustomobject]@{ Name = 'scan_limit with paths without year'; Line = '{"result":"paths","where":"x","scan_limit":1000}' }
        [pscustomobject]@{ Name = 'scan_limit with page without year'; Line = '{"result":"page","where":"x","scan_limit":1000}' }
        [pscustomobject]@{ Name = 'name_year non-integer'; Line = '{"result":"count","where":"x","name_year":"2024"}' }
        [pscustomobject]@{ Name = 'name_year below range'; Line = '{"result":"count","where":"x","name_year":1899}' }
        [pscustomobject]@{ Name = 'name_year above range'; Line = '{"result":"count","where":"x","name_year":2100}' }
        [pscustomobject]@{ Name = 'name_year_missing false'; Line = '{"result":"count","where":"x","name_year_missing":false}' }
        [pscustomobject]@{ Name = 'name_year_missing non-boolean'; Line = '{"result":"count","where":"x","name_year_missing":1}' }
        [pscustomobject]@{ Name = 'name_year_in not array'; Line = '{"result":"count","where":"x","name_year_in":2024}' }
        [pscustomobject]@{ Name = 'name_year_not_in not array'; Line = '{"result":"count","where":"x","name_year_not_in":2024}' }
        [pscustomobject]@{ Name = 'name_year_in empty'; Line = '{"result":"count","where":"x","name_year_in":[]}' }
        [pscustomobject]@{ Name = 'name_year_in duplicate'; Line = '{"result":"count","where":"x","name_year_in":[2024,2024]}' }
        [pscustomobject]@{ Name = 'name_year_in duplicate null'; Line = '{"result":"count","where":"x","name_year_in":[null,null]}' }
        [pscustomobject]@{ Name = 'name_year_in below range'; Line = '{"result":"count","where":"x","name_year_in":[1899]}' }
        [pscustomobject]@{ Name = 'name_year_not_in above range'; Line = '{"result":"count","where":"x","name_year_not_in":[2100]}' }
        [pscustomobject]@{ Name = 'name_year_in string entry'; Line = '{"result":"count","where":"x","name_year_in":["2024"]}' }
        [pscustomobject]@{ Name = 'name_year_in float entry'; Line = '{"result":"count","where":"x","name_year_in":[2024.5]}' }
        [pscustomobject]@{ Name = 'name_year_in too large'; Line = $tooManyContractYearsLine }
        [pscustomobject]@{ Name = 'both name year sets'; Line = '{"result":"count","where":"x","name_year_in":[2024],"name_year_not_in":[2025]}' }
        [pscustomobject]@{ Name = 'name_year_in conflicts with scalar'; Line = '{"result":"count","where":"x","name_year":2024,"name_year_in":[2024]}' }
        [pscustomobject]@{ Name = 'name_year_missing conflicts with scalar'; Line = '{"result":"count","where":"x","name_year":2024,"name_year_missing":true}' }
        [pscustomobject]@{ Name = 'name_year_not_in conflicts with missing'; Line = '{"result":"count","where":"x","name_year_missing":true,"name_year_not_in":[2024]}' }
    )
    foreach ($case in $invalidContractRequests) {
        $response = Send-WorkerLine -Worker $contractOfflineWorker -Line $case.Line
        $expected = @{}
        if ($case.PSObject.Properties['ExpectedMessage']) {
            $expected.ExpectedMessage = $case.ExpectedMessage
        }
        Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context "contract worker $($case.Name)" @expected
    }

    $validContractRequests = @(
        [pscustomobject]@{ Name = 'paths fields'; Line = '{"result":"paths","where":"offline-smoke-missing","fields":"dir,name"}' }
        [pscustomobject]@{ Name = 'page fields'; Line = '{"result":"page","where":"offline-smoke-missing","fields":"date_created,is_dir"}' }
        [pscustomobject]@{ Name = 'all fields'; Line = '{"result":"all","where":"offline-smoke-missing","limit":1,"fields":"extension,full_path"}' }
        [pscustomobject]@{ Name = 'count string'; Line = '{"result":"count","where":"offline-smoke-missing"}' }
        [pscustomobject]@{ Name = 'count empty where'; Line = '{"result":"count","where":""}' }
        [pscustomobject]@{ Name = 'count union'; Line = '{"result":"count","where":["offline-smoke-a","offline-smoke-b"]}' }
        [pscustomobject]@{ Name = 'count union with duplicate branch'; Line = '{"result":"count","where":["offline-smoke-a","offline-smoke-a","offline-smoke-b"]}' }
        [pscustomobject]@{ Name = 'count duplicate branches'; Line = '{"result":"count","where":["offline-smoke-a","offline-smoke-a"]}' }
        [pscustomobject]@{ Name = 'count groups'; Line = '{"result":"count","where":"offline-smoke-missing","by":"extension"}' }
        [pscustomobject]@{ Name = 'count year'; Line = '{"result":"count","where":"offline-smoke-missing","name_year":2024}' }
        [pscustomobject]@{ Name = 'count year with scan_limit'; Line = '{"result":"count","where":"offline-smoke-missing","name_year":2024,"scan_limit":1000}' }
        [pscustomobject]@{ Name = 'count missing year'; Line = '{"result":"count","where":"offline-smoke-missing","name_year_missing":true,"scan_limit":1000}' }
        [pscustomobject]@{ Name = 'count name_year_in'; Line = '{"result":"count","where":"offline-smoke-missing","name_year_in":[2023,2025,null]}' }
        [pscustomobject]@{ Name = 'count name_year_not_in'; Line = '{"result":"count","where":"offline-smoke-missing","name_year_not_in":[2024,2026],"scan_limit":1000}' }
        [pscustomobject]@{ Name = 'total summary'; Line = '{"result":"total","where":"offline-smoke-missing"}' }
        [pscustomobject]@{ Name = 'total sizes'; Line = '{"result":"total","where":"offline-smoke-missing","by":"extension"}' }
        [pscustomobject]@{ Name = 'total union'; Line = '{"result":"total","where":["offline-smoke-a","offline-smoke-b"]}' }
        [pscustomobject]@{ Name = 'top global'; Line = '{"result":"top","where":"offline-smoke-missing","n":2,"order":"latest"}' }
        [pscustomobject]@{ Name = 'top limited scan'; Line = '{"result":"top","where":"offline-smoke-missing","n":2,"scan_limit":1000}' }
        [pscustomobject]@{ Name = 'top grouped'; Line = '{"result":"top","where":"offline-smoke-missing","n":2,"by":"extension"}' }
        [pscustomobject]@{ Name = 'top grouped options'; Line = '{"result":"top","where":"offline-smoke-missing","n":2,"by":"extension","order":"smallest","scan_limit":1000}' }
        [pscustomobject]@{ Name = 'top union'; Line = '{"result":"top","where":["offline-smoke-a","offline-smoke-b"],"n":2}' }
        [pscustomobject]@{ Name = 'paths defaults'; Line = '{"result":"paths","where":"offline-smoke-missing"}' }
        [pscustomobject]@{ Name = 'paths paging'; Line = '{"result":"paths","where":"offline-smoke-missing","limit":10,"offset":0,"max_bytes":2048}' }
        [pscustomobject]@{ Name = 'paths year paging'; Line = '{"result":"paths","where":"offline-smoke-missing","name_year":2024,"limit":3,"offset":1,"scan_limit":1000}' }
        [pscustomobject]@{ Name = 'all minimal'; Line = '{"result":"all","where":"offline-smoke-missing","limit":1}' }
        [pscustomobject]@{ Name = 'all max limit'; Line = '{"result":"all","where":"offline-smoke-missing","limit":50000}' }
        [pscustomobject]@{ Name = 'all union'; Line = '{"result":"all","where":["offline-smoke-a","offline-smoke-b"],"limit":10}' }
        [pscustomobject]@{ Name = 'all year filtered'; Line = '{"result":"all","where":"offline-smoke-missing","name_year":2024,"limit":2,"scan_limit":1000}' }
        [pscustomobject]@{ Name = 'all year set'; Line = '{"result":"all","where":"offline-smoke-missing","name_year_in":[2023,2025,null],"limit":2}' }
        [pscustomobject]@{ Name = 'all max_bytes'; Line = '{"result":"all","where":"offline-smoke-missing","limit":2,"max_bytes":4096}' }
        [pscustomobject]@{ Name = 'page defaults'; Line = '{"result":"page","where":"offline-smoke-missing"}' }
        [pscustomobject]@{ Name = 'page paging'; Line = '{"result":"page","where":"offline-smoke-missing","limit":10,"offset":0}' }
        [pscustomobject]@{ Name = 'page year paging'; Line = '{"result":"page","where":"offline-smoke-missing","name_year":2024,"limit":5,"offset":0,"scan_limit":1000}' }
        [pscustomobject]@{ Name = 'page union'; Line = '{"result":"page","where":["offline-smoke-a","offline-smoke-b"],"limit":5}' }
        [pscustomobject]@{ Name = 'compare duplicate branches'; Line = '{"result":"compare","where":["offline-smoke-a","offline-smoke-a"]}' }
        [pscustomobject]@{ Name = 'compare three branches'; Line = '{"result":"compare","where":["offline-smoke-a","offline-smoke-b","offline-smoke-a"]}' }
        [pscustomobject]@{ Name = 'compare year'; Line = '{"result":"compare","where":["offline-smoke-a","offline-smoke-b"],"name_year":2024,"scan_limit":1000}' }
    )
    foreach ($case in $validContractRequests) {
        $response = Send-WorkerLine -Worker $contractOfflineWorker -Line $case.Line
        Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context "contract worker $($case.Name)"
    }

    $response = Send-WorkerLine -Worker $contractOfflineWorker -Line '{"result":"count","where":"offline-smoke-missing","name_year":2024,"scan_limit":1000}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'contract worker recovery'
} finally {
    $contractOfflineCloseIssues = @(Complete-Worker -Worker $contractOfflineWorker)
}
Assert-True ($contractOfflineCloseIssues.Count -eq 0) ($contractOfflineCloseIssues -join ' ')

if ($Live) {
    $instanceKind = 'default'
    if ($PSBoundParameters.ContainsKey('Instance')) {
        $script:LiveInstanceArgs = @('--instance', $Instance)
        $instanceKind = 'named'
    }
    $doctor = Invoke-Native -Arguments @('--doctor')
    Assert-True ($doctor.ExitCode -eq 0 -and $doctor.Stderr.Length -eq 0) 'Live doctor failed or wrote stderr.'
    Assert-True ($doctor.Stdout -ceq ('{"ok":true,"instance":"' + $instanceKind + '","search":true}' + "`n")) 'Unexpected live doctor response.'

    $id = [guid]::NewGuid().ToString('N')
    $letters = -join ($id.ToCharArray() | ForEach-Object {
        if ([char]::IsDigit($_)) {
            [char]([int][char]'a' + ([int]$_ - [int][char]'0'))
        } else {
            [char]([int]$_ + 6)
        }
    })
    $marker = 'pathliltsmoke' + $letters.Substring(0, 12)
    $yearMarker = 'pathliltyear' + $letters.Substring(12, 12)
    $sampleToken = $letters.Substring(24, 8)
    $sampleDir = [System.IO.Path]::GetFullPath((Join-Path ([System.IO.Path]::GetTempPath()) "pathlilt-smoke-$sampleToken")).TrimEnd('\')
    $dirA = Join-Path $sampleDir 'a'
    $dirB = Join-Path $sampleDir 'b'
    $dirC = Join-Path $sampleDir 'c'
    $yearDir = Join-Path $dirC ($yearMarker + '_2024_目录')
    $createdDirs = [System.Collections.Generic.List[string]]::new()
    $createdFiles = [System.Collections.Generic.List[string]]::new()
    $liveWorker = $null
    $normalizedLiveWorker = $null
    $guidedLiveWorker = $null
    $guidedNormalizedLiveWorker = $null
    $contractLiveWorker = $null
    $liveFailure = $null
    $cleanupIssues = [System.Collections.Generic.List[string]]::new()

    try {
        if ([System.IO.Directory]::Exists($sampleDir) -or [System.IO.File]::Exists($sampleDir)) {
            throw "Temporary sample path already exists: $sampleDir"
        }
        foreach ($directory in @($sampleDir, $dirA, $dirB, $dirC, $yearDir)) {
            [void][System.IO.Directory]::CreateDirectory($directory)
            $createdDirs.Add($directory)
        }

        $samples = @(
            [pscustomobject]@{ Directory = $dirA; Name = "${marker}_月报_星澜校验.txt"; Content = 'alpha' }
            [pscustomobject]@{ Directory = $dirB; Name = "${marker}_月报_英语.txt"; Content = 'beta' }
            [pscustomobject]@{ Directory = $dirA; Name = "${marker}_季报_数学.log"; Content = 'gamma' }
            [pscustomobject]@{ Directory = $dirB; Name = "${marker}_记录_数学.md"; Content = 'delta' }
        )
        foreach ($sample in $samples) {
            $path = Join-Path $sample.Directory $sample.Name
            $createdFiles.Add($path)
            [System.IO.File]::WriteAllText($path, $sample.Content, $script:Utf8)
        }

        $yearSamples = @(
            [pscustomobject]@{ Directory = $dirC; Name = "${yearMarker}_2024_年报_年度校验.txt"; Content = 'year-alpha' }
            [pscustomobject]@{ Directory = $dirC; Name = "${yearMarker}_2025_记录_数学.md"; Content = 'year-beta' }
            [pscustomobject]@{ Directory = $yearDir; Name = "${yearMarker}_2024_季报_数学.log"; Content = 'year-gamma' }
        )
        foreach ($sample in $yearSamples) {
            $path = Join-Path $sample.Directory $sample.Name
            $createdFiles.Add($path)
            [System.IO.File]::WriteAllText($path, $sample.Content, $script:Utf8)
        }

        $liveWorker = Start-Worker -Arguments ([string[]]@('--worker'))
        $normalizedLiveWorker = Start-Worker -Arguments ([string[]]@('--worker', '--normalize'))
        $guidedLiveWorker = Start-Worker -Arguments ([string[]]@('--worker', '--guided'))
        $guidedNormalizedLiveWorker = Start-Worker -Arguments ([string[]]@('--worker', '--normalize', '--guided'))
        $contractLiveWorker = Start-Worker -Arguments ([string[]]@('--worker', '--contract'))
        $scope = 'file: "' + $sampleDir + '\" '
        $baseQuery = $scope + $marker
        $countLine = ConvertTo-Json -InputObject @{ query = $baseQuery; intent = 'count' } -Compress

        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        $indexedCount = -1
        while ([DateTime]::UtcNow -lt $deadline) {
            $response = Send-WorkerLine -Worker $liveWorker -Line $countLine
            $indexedCount = Read-Count -Text $response -Context 'live index wait'
            if ($indexedCount -eq 4) {
                break
            }
            if ($indexedCount -gt 4) {
                throw "Live sample count exceeded 4: $indexedCount"
            }
            Start-Sleep -Milliseconds 250
        }
        Assert-True ($indexedCount -eq 4) "Timed out waiting for the 4 sample files; last count was $indexedCount."

        $countChecks = @(
            [pscustomobject]@{ Name = 'unique sample total'; Query = $baseQuery; Expected = 4 }
            [pscustomobject]@{ Name = 'compound marker and word'; Query = $scope + "$marker 月报"; Expected = 2 }
            [pscustomobject]@{ Name = 'compound words with Chinese'; Query = $scope + "$marker 月报 星澜校验"; Expected = 1 }
            [pscustomobject]@{ Name = 'Chinese term'; Query = $scope + '星澜校验'; Expected = 1 }
        )
        foreach ($check in $countChecks) {
            $line = ConvertTo-Json -InputObject @{ query = $check.Query; intent = 'count' } -Compress
            $response = Send-WorkerLine -Worker $liveWorker -Line $line
            $actual = Read-Count -Text $response -Context $check.Name
            Assert-True ($actual -eq $check.Expected) "$($check.Name): expected $($check.Expected), got $actual"
        }

        $groupLine = ConvertTo-Json -InputObject @{ query = $baseQuery; intent = 'groups'; group_by = 'extension' } -Compress
        $groupResponse = Send-WorkerLine -Worker $liveWorker -Line $groupLine
        $groups = Read-Json -Text $groupResponse -Context 'live groups'
        foreach ($name in @('complete', 'group_count', 'groups_truncated', 'columns', 'rows')) {
            Assert-True ($null -ne $groups.PSObject.Properties[$name]) "Live groups response is missing $name."
        }
        Assert-True ($groups.complete) 'Live groups reported an incomplete scan.'
        Assert-True ($groups.groups_truncated -eq $false) 'Live groups were unexpectedly truncated.'
        Assert-True ([int]$groups.group_count -eq 3) "Expected 3 extension groups, got $($groups.group_count)."
        Assert-True ((@($groups.columns) -join ',') -ceq 'extension,files') "Unexpected group columns: $($groups.columns -join ',')"
        $rows = @($groups.rows)
        Assert-True ($rows.Count -eq 3) "Expected 3 group rows, got $($rows.Count)."
        $encodedRows = @($rows | ForEach-Object { $row = $_; '{0}={1}' -f $row[0], [int]$row[1] }) -join ','
        Assert-True ($encodedRows -ceq 'txt=2,log=1,md=1') "Unexpected group rows: $encodedRows"

        $legacyGroupLimitOneLine = ConvertTo-Json -InputObject @{ query = $baseQuery; intent = 'groups'; group_by = 'extension'; group_limit = 1 } -Compress
        $legacyGroupLimitOneResponse = Send-WorkerLine -Worker $liveWorker -Line $legacyGroupLimitOneLine
        $legacyGroupLimitOne = Read-Json -Text $legacyGroupLimitOneResponse -Context 'live groups group_limit 1'
        Assert-True ($null -eq $legacyGroupLimitOne.PSObject.Properties['error']) "Live groups group_limit 1 returned an error: $legacyGroupLimitOneResponse"
        Assert-True ($legacyGroupLimitOne.complete -eq $true) 'Live groups group_limit 1 reported an incomplete scan.'
        Assert-True ([int]$legacyGroupLimitOne.group_count -eq 3) "Live groups group_limit 1 expected 3 groups, got $($legacyGroupLimitOne.group_count)."
        Assert-True ($legacyGroupLimitOne.groups_truncated -eq $true) 'Live groups group_limit 1 expected groups_truncated=true.'
        Assert-True ((@($legacyGroupLimitOne.columns) -join ',') -ceq 'extension,files') "Unexpected group_limit 1 columns: $(@($legacyGroupLimitOne.columns) -join ',')"
        $legacyLimitOneRows = @($legacyGroupLimitOne.rows)
        Assert-True ($legacyLimitOneRows.Count -eq 1) "Live groups group_limit 1 expected 1 row, got $($legacyLimitOneRows.Count)."

        $legacyGroupLimitFullLine = ConvertTo-Json -InputObject @{ query = $baseQuery; intent = 'groups'; group_by = 'extension'; group_limit = 3 } -Compress
        $legacyGroupLimitFullResponse = Send-WorkerLine -Worker $liveWorker -Line $legacyGroupLimitFullLine
        $legacyGroupLimitFull = Read-Json -Text $legacyGroupLimitFullResponse -Context 'live groups group_limit 3'
        Assert-True ($null -eq $legacyGroupLimitFull.PSObject.Properties['error']) "Live groups group_limit 3 returned an error: $legacyGroupLimitFullResponse"
        Assert-True ($legacyGroupLimitFull.complete -eq $true) 'Live groups group_limit 3 reported an incomplete scan.'
        Assert-True ([int]$legacyGroupLimitFull.group_count -eq 3) "Live groups group_limit 3 expected 3 groups, got $($legacyGroupLimitFull.group_count)."
        Assert-True ($legacyGroupLimitFull.groups_truncated -eq $false) 'Live groups group_limit 3 was unexpectedly truncated.'
        Assert-True ((@($legacyGroupLimitFull.columns) -join ',') -ceq 'extension,files') "Unexpected group_limit 3 columns: $(@($legacyGroupLimitFull.columns) -join ',')"
        $legacyFullRows = @($legacyGroupLimitFull.rows)
        Assert-True ($legacyFullRows.Count -eq 3) "Live groups group_limit 3 expected 3 rows, got $($legacyFullRows.Count)."
        Assert-True ($legacyGroupLimitFullResponse -ceq $groupResponse) 'Live groups group_limit 3 differed from the complete baseline response.'
        Assert-True ($legacyGroupLimitOne.complete -eq $legacyGroupLimitFull.complete -and [int]$legacyGroupLimitOne.group_count -eq [int]$legacyGroupLimitFull.group_count) 'Live groups group_limit 1 summary differed from the group_limit 3 baseline.'
        $limitOneFirstRow = ConvertTo-Json -InputObject $legacyLimitOneRows[0] -Compress -Depth 8
        $fullFirstRow = ConvertTo-Json -InputObject $legacyFullRows[0] -Compress -Depth 8
        Assert-True ($limitOneFirstRow -ceq $fullFirstRow) 'Live groups group_limit 1 first row differed from the group_limit 3 baseline.'

        $encodedBaseQuery = ConvertTo-Json -InputObject $baseQuery -Compress
        $normalizedLiveCases = @(
            [pscustomobject]@{ Name = 'count'; Canonical = '{"query":' + $encodedBaseQuery + ',"intent":"count"}' }
            [pscustomobject]@{ Name = 'summary'; Canonical = '{"query":' + $encodedBaseQuery + ',"intent":"summary"}' }
            [pscustomobject]@{ Name = 'groups'; Canonical = '{"query":' + $encodedBaseQuery + ',"intent":"groups","group_by":"extension"}' }
            [pscustomobject]@{ Name = 'sizes'; Canonical = '{"query":' + $encodedBaseQuery + ',"intent":"sizes","group_by":"extension"}' }
            [pscustomobject]@{ Name = 'top'; Canonical = '{"query":' + $encodedBaseQuery + ',"intent":"top","top":2}' }
        )
        foreach ($check in $normalizedLiveCases) {
            $strictResponse = Send-WorkerLine -Worker $liveWorker -Line $check.Canonical
            $strictDoc = Read-Json -Text $strictResponse -Context "live strict baseline $($check.Name)"
            Assert-True ($null -eq $strictDoc.PSObject.Properties['error']) "Live strict baseline $($check.Name) returned an error: $strictResponse"
            $probeLine = $check.Canonical.Substring(0, $check.Canonical.Length - 1) + ',"include_meta":false}'
            $strictProbeResponse = Send-WorkerLine -Worker $liveWorker -Line $probeLine
            Assert-ApiError -Text $strictProbeResponse -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context "live strict $($check.Name) include_meta false"
            $normalizedBaselineResponse = Send-WorkerLine -Worker $normalizedLiveWorker -Line $check.Canonical
            Assert-True ($normalizedBaselineResponse -ceq $strictResponse) "Live normalized baseline $($check.Name): expected $strictResponse, got $normalizedBaselineResponse"
            $normalizedProbeResponse = Send-WorkerLine -Worker $normalizedLiveWorker -Line $probeLine
            Assert-True ($normalizedProbeResponse -ceq $strictResponse) "Live normalized $($check.Name): expected $strictResponse, got $normalizedProbeResponse"
        }

        $yearQuery = '"' + $sampleDir + '\" ' + $yearMarker
        $yearLegacyLine = ConvertTo-Json -InputObject @{ query = $yearQuery; intent = 'count' } -Compress
        $yearDeadline = [DateTime]::UtcNow.AddSeconds(30)
        $yearLegacyCount = -1
        while ([DateTime]::UtcNow -lt $yearDeadline) {
            $response = Send-WorkerLine -Worker $liveWorker -Line $yearLegacyLine
            $yearLegacyCount = Read-Count -Text $response -Context 'year index wait'
            if ($yearLegacyCount -eq 4) {
                break
            }
            if ($yearLegacyCount -gt 4) {
                throw "Year sample count exceeded 4: $yearLegacyCount"
            }
            Start-Sleep -Milliseconds 250
        }
        Assert-True ($yearLegacyCount -eq 4) "Timed out waiting for 3 year files and 1 year directory; last count was $yearLegacyCount."

        $strictGlobalTopLine = '{"query":' + $encodedBaseQuery + ',"intent":"top","top":2}'
        $strictGlobalTopResponse = Send-WorkerLine -Worker $liveWorker -Line $strictGlobalTopLine
        $strictGlobalTopDoc = Read-Json -Text $strictGlobalTopResponse -Context 'live strict global top'
        Assert-True ($null -eq $strictGlobalTopDoc.PSObject.Properties['error']) "Live strict global top returned an error: $strictGlobalTopResponse"
        $guidedGlobalTopResponse = Send-WorkerLine -Worker $guidedLiveWorker -Line $strictGlobalTopLine
        Assert-True ($guidedGlobalTopResponse -ceq $strictGlobalTopResponse) "Guided global top differed from strict top: expected $strictGlobalTopResponse, got $guidedGlobalTopResponse"

        $normalizedGuidedTopLine = '{"query":' + $encodedBaseQuery + ',"intent":"top","top":2,"include_meta":false}'
        $normalizedGuidedTopResponse = Send-WorkerLine -Worker $guidedNormalizedLiveWorker -Line $normalizedGuidedTopLine
        Assert-True ($normalizedGuidedTopResponse -ceq $strictGlobalTopResponse) "Normalized guided top differed from strict top: expected $strictGlobalTopResponse, got $normalizedGuidedTopResponse"

        $strictGroupedTopLine = '{"query":' + $encodedBaseQuery + ',"intent":"top","top":2,"group_by":"extension"}'
        $strictGroupedTopResponse = Send-WorkerLine -Worker $liveWorker -Line $strictGroupedTopLine
        $strictGroupedTopDoc = Read-Json -Text $strictGroupedTopResponse -Context 'live strict grouped top'
        Assert-True ($null -eq $strictGroupedTopDoc.PSObject.Properties['error']) "Live strict grouped top returned an error: $strictGroupedTopResponse"
        $guidedTopEachLine = '{"query":' + $encodedBaseQuery + ',"intent":"top_each","top":2,"group_by":"extension"}'
        $guidedTopEachResponse = Send-WorkerLine -Worker $guidedLiveWorker -Line $guidedTopEachLine
        Assert-True ($guidedTopEachResponse -ceq $strictGroupedTopResponse) "Guided top_each differed from strict grouped top: expected $strictGroupedTopResponse, got $guidedTopEachResponse"

        $summaryQueries = @($baseQuery, ($scope + "$marker 月报"), ($scope + '星澜校验'))
        $summaryBaselines = @()
        foreach ($summaryQuery in $summaryQueries) {
            $summaryLine = ConvertTo-Json -InputObject @{ query = $summaryQuery; intent = 'summary' } -Compress
            $summaryResponse = Send-WorkerLine -Worker $liveWorker -Line $summaryLine
            $summaryDoc = Read-Json -Text $summaryResponse -Context 'live strict summary baseline'
            Assert-True ($null -eq $summaryDoc.PSObject.Properties['error']) "Live strict summary baseline returned an error: $summaryResponse"
            $summaryBaselines += [pscustomobject]@{ Response = $summaryResponse; Doc = $summaryDoc }
        }

        $orderedSummaryQueries = @($summaryQueries[0], $summaryQueries[1], $summaryQueries[0])
        $orderedSummaryLine = ConvertTo-Json -InputObject @{ query = $orderedSummaryQueries; intent = 'summary' } -Compress
        $orderedSummaryResponse = Send-WorkerLine -Worker $guidedLiveWorker -Line $orderedSummaryLine
        $orderedSummaryItems = @(Read-Json -Text $orderedSummaryResponse -Context 'live guided ordered summary array')
        Assert-True ($orderedSummaryItems.Count -eq 3) "Guided summary array expected 3 items, got $($orderedSummaryItems.Count)."
        Assert-SummaryEquivalent -Expected $summaryBaselines[0].Doc -Actual $orderedSummaryItems[0] -Context 'guided summary array item 0'
        Assert-SummaryEquivalent -Expected $summaryBaselines[1].Doc -Actual $orderedSummaryItems[1] -Context 'guided summary array item 1'
        Assert-SummaryEquivalent -Expected $summaryBaselines[0].Doc -Actual $orderedSummaryItems[2] -Context 'guided summary array duplicate item'

        $twoSummaryQueries = @($summaryQueries[0], $summaryQueries[1])
        $guidedTwoSummaryLine = ConvertTo-Json -InputObject @{ query = $twoSummaryQueries; intent = 'summary' } -Compress
        $guidedTwoSummaryResponse = Send-WorkerLine -Worker $guidedLiveWorker -Line $guidedTwoSummaryLine
        $guidedTwoSummaryItems = @(Read-Json -Text $guidedTwoSummaryResponse -Context 'live guided two-query summary baseline')
        Assert-True ($guidedTwoSummaryItems.Count -eq 2) "Guided two-query summary expected 2 items, got $($guidedTwoSummaryItems.Count)."
        $normalizedGuidedSummaryLine = ConvertTo-Json -InputObject @{ query = $twoSummaryQueries; intent = 'summary'; include_meta = $false } -Compress
        $normalizedGuidedSummaryResponse = Send-WorkerLine -Worker $guidedNormalizedLiveWorker -Line $normalizedGuidedSummaryLine
        Assert-True ($normalizedGuidedSummaryResponse -ceq $guidedTwoSummaryResponse) "Normalized guided summary array differed from guided summary: expected $guidedTwoSummaryResponse, got $normalizedGuidedSummaryResponse"

        $singleSummaryResponse = $summaryBaselines[0].Response
        $singleSummaryBytes = $script:Utf8.GetByteCount($singleSummaryResponse)
        $rowBudget = [int][Math]::Max(128, $singleSummaryBytes + 16)
        $guidedSingleBudgetLine = '{"query":' + $encodedBaseQuery + ',"intent":"summary","max_bytes":' + $rowBudget + '}'
        $guidedSingleBudgetResponse = Send-WorkerLine -Worker $guidedLiveWorker -Line $guidedSingleBudgetLine
        Assert-True ($guidedSingleBudgetResponse -ceq $singleSummaryResponse) "Guided single summary with row budget differed: expected $singleSummaryResponse, got $guidedSingleBudgetResponse"
        $eightSummaryQueries = @(
            $baseQuery, $baseQuery, $baseQuery, $baseQuery,
            $baseQuery, $baseQuery, $baseQuery, $baseQuery
        )
        $eightSummaryLine = ConvertTo-Json -InputObject @{ query = $eightSummaryQueries; intent = 'summary' } -Compress
        $eightSummaryResponse = Send-WorkerLine -Worker $guidedLiveWorker -Line $eightSummaryLine
        $eightSummaryItems = @(Read-Json -Text $eightSummaryResponse -Context 'live guided eight-query summary baseline')
        Assert-True ($eightSummaryItems.Count -eq 8) "Guided eight-query summary expected 8 items, got $($eightSummaryItems.Count)."
        $eightSummaryBytes = $script:Utf8.GetByteCount($eightSummaryResponse)
        Assert-True ($rowBudget -lt $eightSummaryBytes) "Smoke budget did not separate single and whole-row summary sizes."
        $eightLimitedLine = ConvertTo-Json -InputObject @{ query = $eightSummaryQueries; intent = 'summary'; max_bytes = $rowBudget } -Compress
        $eightLimitedResponse = Send-WorkerLine -Worker $guidedLiveWorker -Line $eightLimitedLine
        Assert-ApiError -Text $eightLimitedResponse -ExpectedCode 'OUTPUT_LIMIT' -ExpectedExit 3 -Context 'guided summary whole-row max_bytes'

        $soloYearFilterQuery = $scope + $yearMarker + ' 年报'
        $cliFields = Invoke-Native -Arguments @('--query', $yearQuery, '--fields', $allFields)
        Assert-True ($cliFields.ExitCode -eq 0 -and $cliFields.Stderr.Length -eq 0) 'Live CLI --fields failed or wrote stderr.'
        $projected = @(Read-Json -Text $cliFields.Stdout -Context 'live CLI fields')
        Assert-True ($projected.Count -eq 4) 'Expected three projected files and one directory.'
        # ConvertFrom-Json can coerce ISO strings to DateTime. Check the wire format before conversion.
        $utcField = '"date_(?:modified|created)":(?:null|"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")(?=[,}])'
        Assert-True ([regex]::Matches($cliFields.Stdout, $utcField).Count -eq 8) 'Expected UTC timestamps to the second or null.'
        $directorySample = [pscustomobject]@{ Directory = $dirC; Name = [IO.Path]::GetFileName($yearDir); Content = $null }
        foreach ($sample in ($yearSamples + $directorySample)) {
            $matchesByName = @($projected | Where-Object { $_.name -ceq $sample.Name })
            Assert-True ($matchesByName.Count -eq 1) 'Missing or duplicate projected name.'
            $item = $matchesByName[0]
            Assert-True (($item.PSObject.Properties.Name -join ',') -ceq $allFields) 'Projected keys or order differ.'
            $isDir = $null -eq $sample.Content
            $expectedPath = Join-Path $sample.Directory $sample.Name
            if ($isDir) { $expectedPath += '\' }
            Assert-True ($item.full_path -eq $expectedPath -and $item.dir -eq $sample.Directory) 'Projected path or parent differs.'
            Assert-True ($item.is_dir -is [bool] -and $item.is_dir -eq $isDir) 'Projected is_dir differs.'
            Assert-True ($item.extension -ceq [IO.Path]::GetExtension($sample.Name).TrimStart('.')) 'Projected extension differs.'
            if ($isDir) {
                Assert-True ($null -eq $item.size_bytes) 'Directory size must be null.'
            } else {
                Assert-True (($item.size_bytes -is [long] -or $item.size_bytes -is [int]) -and $item.size_bytes -eq $script:Utf8.GetByteCount($sample.Content)) 'Projected file size differs.'
            }
        }

        foreach ($result in @('paths', 'all')) {
            $line = ConvertTo-Json -InputObject @{ result = $result; where = $yearQuery; fields = $allFields; limit = 4 } -Compress
            $response = Send-WorkerLine -Worker $contractLiveWorker -Line $line
            Assert-True ($response -ceq $cliFields.Stdout.Trim()) "Contract $result projection differs from CLI."
        }
        $subset = 'size_bytes,is_dir,name'
        $line = ConvertTo-Json -InputObject @{ result = 'page'; where = $yearQuery; fields = $subset; offset = 1; limit = 2 } -Compress
        $page = Read-Json -Text (Send-WorkerLine -Worker $contractLiveWorker -Line $line) -Context 'live projected page'
        Assert-True ($page.matched -eq 4 -and $page.returned -eq 2 -and $page.has_more -and $page.next_offset -eq 3) 'Projected page metadata differs.'
        $expectedItems = @($projected[1..2] | Select-Object -Property ($subset -split ','))
        Assert-True ((ConvertTo-Json -InputObject $page.items -Compress) -ceq (ConvertTo-Json -InputObject $expectedItems -Compress)) 'Projected page items or key order differ.'

        $solo = $yearSamples[0]
        $expectedSolo = [ordered]@{ size_bytes = $script:Utf8.GetByteCount($solo.Content); is_dir = $false; name = $solo.Name }
        foreach ($intent in @('legacy', 'paths', 'latest', 'largest')) {
            $request = @{ query = $soloYearFilterQuery; fields = $subset }
            if ($intent -ne 'legacy') { $request.intent = $intent }
            $response = Send-WorkerLine -Worker $liveWorker -Line (ConvertTo-Json -InputObject $request -Compress)
            Assert-True ($response -ceq (ConvertTo-Json -InputObject @($expectedSolo) -Compress)) "Live worker $intent projection differs."
        }

        $soloYearSummaryLine = ConvertTo-Json -InputObject @{ query = $soloYearFilterQuery; intent = 'summary'; name_year = 2024; scan_limit = 2 } -Compress
        $soloYearSummaryResponse = Send-WorkerLine -Worker $guidedLiveWorker -Line $soloYearSummaryLine
        $soloYearSummaryDoc = Read-Json -Text $soloYearSummaryResponse -Context 'live guided single filtered summary'
        Assert-True ($null -eq $soloYearSummaryDoc.PSObject.Properties['error']) "Live guided single filtered summary returned an error: $soloYearSummaryResponse"
        $failingSummaryLine = ConvertTo-Json -InputObject @{ query = @($soloYearFilterQuery, $yearQuery); intent = 'summary'; name_year = 2024; scan_limit = 2 } -Compress
        $failingSummaryResponse = Send-WorkerLine -Worker $guidedLiveWorker -Line $failingSummaryLine
        Assert-ApiError -Text $failingSummaryResponse -ExpectedCode 'SCAN_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'guided summary whole-row failure'

        $guidedRecoveryResponse = Send-WorkerLine -Worker $guidedLiveWorker -Line $countLine
        $guidedRecoveredCount = Read-Count -Text $guidedRecoveryResponse -Context 'guided worker recovery after row failure'
        Assert-True ($guidedRecoveredCount -eq 4) "Guided worker did not recover after row failure: $guidedRecoveredCount"

        $yearCountLine = ConvertTo-Json -InputObject @{ query = $yearQuery; intent = 'count'; name_year = 2024 } -Compress
        $response = Send-WorkerLine -Worker $liveWorker -Line $yearCountLine
        $yearCount = Read-Count -Text $response -Context 'live name_year 2024'
        Assert-True ($yearCount -eq 2) "Live name_year 2024: expected 2, got $yearCount"

        $nextYearLine = ConvertTo-Json -InputObject @{ query = $yearQuery; intent = 'count'; name_year = 2025 } -Compress
        $response = Send-WorkerLine -Worker $liveWorker -Line $nextYearLine
        $nextYearCount = Read-Count -Text $response -Context 'live name_year 2025'
        Assert-True ($nextYearCount -eq 1) "Live name_year 2025: expected 1, got $nextYearCount"

        $yearMissingLine = ConvertTo-Json -InputObject @{ query = $yearQuery; intent = 'count'; name_year_missing = $true } -Compress
        $response = Send-WorkerLine -Worker $liveWorker -Line $yearMissingLine
        $yearMissingCount = Read-Count -Text $response -Context 'live year directory exclusion'
        Assert-True ($yearMissingCount -eq 0) "Live name_year_missing on year samples: expected 0, got $yearMissingCount"

        $baseMissingLine = ConvertTo-Json -InputObject @{ query = $baseQuery; intent = 'count'; name_year_missing = $true } -Compress
        $response = Send-WorkerLine -Worker $liveWorker -Line $baseMissingLine
        $baseMissingCount = Read-Count -Text $response -Context 'live name_year_missing'
        Assert-True ($baseMissingCount -eq 4) "Live name_year_missing: expected 4, got $baseMissingCount"

        $encodedYearQuery = ConvertTo-Json -InputObject $yearQuery -Compress
        $workerSetCases = @(
            [pscustomobject]@{ Name = 'name_year_in includes missing'; Line = '{"query":' + $encodedYearQuery + ',"intent":"count","name_year_in":[2024,2025,null]}'; Expected = 3 }
            [pscustomobject]@{ Name = 'name_year_not_in keeps no-year default on year samples'; Line = '{"query":' + $encodedYearQuery + ',"intent":"count","name_year_not_in":[2024,2026]}'; Expected = 1 }
            [pscustomobject]@{ Name = 'name_year_in exact year'; Line = '{"query":' + $encodedYearQuery + ',"intent":"count","name_year_in":[2024]}'; Expected = 2 }
            [pscustomobject]@{ Name = 'name_year_in excludes unlisted no-year'; Line = '{"query":' + (ConvertTo-Json -InputObject $baseQuery -Compress) + ',"intent":"count","name_year_in":[2024,2025]}'; Expected = 0 }
            [pscustomobject]@{ Name = 'name_year_in with null keeps no-year'; Line = '{"query":' + (ConvertTo-Json -InputObject $baseQuery -Compress) + ',"intent":"count","name_year_in":[2024,2025,null]}'; Expected = 4 }
            [pscustomobject]@{ Name = 'name_year_not_in keeps no-year'; Line = '{"query":' + (ConvertTo-Json -InputObject $baseQuery -Compress) + ',"intent":"count","name_year_not_in":[2024,2026]}'; Expected = 4 }
            [pscustomobject]@{ Name = 'name_year_not_in with null drops no-year'; Line = '{"query":' + (ConvertTo-Json -InputObject $baseQuery -Compress) + ',"intent":"count","name_year_not_in":[2024,2026,null]}'; Expected = 0 }
        )
        foreach ($check in $workerSetCases) {
            $response = Send-WorkerLine -Worker $liveWorker -Line $check.Line
            $actual = Read-Count -Text $response -Context "live worker $($check.Name)"
            Assert-True ($actual -eq $check.Expected) "Live worker $($check.Name): expected $($check.Expected), got $actual"
        }

        $setPageLine = '{"query":' + $encodedYearQuery + ',"intent":"paths","name_year_in":[2024,2025],"limit":1,"offset":1,"include_meta":true}'
        $setPageResponse = Send-WorkerLine -Worker $liveWorker -Line $setPageLine
        $setPage = Read-Json -Text $setPageResponse -Context 'live set filter pagination'
        Assert-True ($setPage.returned -eq 1) "Live set pagination returned: expected 1, got $($setPage.returned)"
        Assert-True ($setPage.offset -eq 1 -and $setPage.limit -eq 1) 'Live set pagination did not preserve offset and limit.'
        Assert-True ($setPage.has_more) 'Live set pagination expected has_more=true.'
        Assert-True ($setPage.next_offset -eq 2) "Live set pagination next_offset: expected 2, got $($setPage.next_offset)"
        Assert-True (@($setPage.items).Count -eq 1) "Live set pagination items: expected 1, got $(@($setPage.items).Count)"

        $setGroupLine = '{"query":' + $encodedYearQuery + ',"intent":"groups","group_by":"name_year","name_year_in":[2024,2025],"scan_limit":4}'
        $setGroupResponse = Send-WorkerLine -Worker $liveWorker -Line $setGroupLine
        $setGroups = Read-Json -Text $setGroupResponse -Context 'live set filter groups'
        Assert-True ($setGroups.complete) 'Live set groups reported an incomplete scan.'
        Assert-True ($setGroups.groups_truncated -eq $false) 'Live set groups were unexpectedly truncated.'
        Assert-True ([int]$setGroups.group_count -eq 2) "Live set groups expected 2 groups, got $($setGroups.group_count)."
        $setRows = @($setGroups.rows)
        Assert-True ($setRows.Count -eq 2) "Live set groups expected 2 rows, got $($setRows.Count)."
        $encodedSetRows = @($setRows | ForEach-Object { $row = $_; '{0}={1}' -f $row[0], [int]$row[1] }) -join ','
        Assert-True ($encodedSetRows -ceq '2024=2,2025=1') "Unexpected live set group rows: $encodedSetRows"

        $cliYear = Invoke-Native -Arguments ([string[]]@('--query', $yearQuery, '--intent', 'count', '--name-year', '2024', '--max-bytes', '8192'))
        Assert-True ($cliYear.ExitCode -eq 0) "CLI --name-year exited with $($cliYear.ExitCode)."
        Assert-True ($cliYear.Stderr.Length -eq 0) "CLI --name-year wrote stderr: $($cliYear.Stderr)"
        $cliYearCount = Read-Count -Text $cliYear.Stdout -Context 'CLI live name_year 2024'
        Assert-True ($cliYearCount -eq 2) "CLI --name-year 2024: expected 2, got $cliYearCount"

        $cliMissing = Invoke-Native -Arguments ([string[]]@('--query', $baseQuery, '--intent', 'count', '--name-year-missing', '--max-bytes', '8192'))
        Assert-True ($cliMissing.ExitCode -eq 0) "CLI --name-year-missing exited with $($cliMissing.ExitCode)."
        Assert-True ($cliMissing.Stderr.Length -eq 0) "CLI --name-year-missing wrote stderr: $($cliMissing.Stderr)"
        $cliMissingCount = Read-Count -Text $cliMissing.Stdout -Context 'CLI live name_year_missing'
        Assert-True ($cliMissingCount -eq 4) "CLI --name-year-missing: expected 4, got $cliMissingCount"

        $liveCliSetCases = @(
            [pscustomobject]@{ Name = 'name-year-in with missing'; Args = [string[]]@('--query', $yearQuery, '--intent', 'count', '--name-year-in', '2024,2025,missing', '--max-bytes', '8192'); Expected = 3 }
            [pscustomobject]@{ Name = 'name-year-not-in'; Args = [string[]]@('--query', $yearQuery, '--intent', 'count', '--name-year-not-in', '2024,2026', '--max-bytes', '8192'); Expected = 1 }
            [pscustomobject]@{ Name = 'name-year-in without missing'; Args = [string[]]@('--query', $baseQuery, '--intent', 'count', '--name-year-in', '2024,2025', '--max-bytes', '8192'); Expected = 0 }
            [pscustomobject]@{ Name = 'name-year-in with missing on no-year files'; Args = [string[]]@('--query', $baseQuery, '--intent', 'count', '--name-year-in', '2024,2025,missing', '--max-bytes', '8192'); Expected = 4 }
            [pscustomobject]@{ Name = 'name-year-not-in retains no-year'; Args = [string[]]@('--query', $baseQuery, '--intent', 'count', '--name-year-not-in', '2024,2026', '--max-bytes', '8192'); Expected = 4 }
            [pscustomobject]@{ Name = 'name-year-not-in with missing drops no-year'; Args = [string[]]@('--query', $baseQuery, '--intent', 'count', '--name-year-not-in', '2024,2026,missing', '--max-bytes', '8192'); Expected = 0 }
        )
        foreach ($check in $liveCliSetCases) {
            $run = Invoke-Native -Arguments $check.Args
            Assert-True ($run.ExitCode -eq 0) "CLI live $($check.Name) exited with $($run.ExitCode)."
            Assert-True ($run.Stderr.Length -eq 0) "CLI live $($check.Name) wrote stderr: $($run.Stderr)"
            $actual = Read-Count -Text $run.Stdout -Context "CLI live $($check.Name)"
            Assert-True ($actual -eq $check.Expected) "CLI live $($check.Name): expected $($check.Expected), got $actual"
        }

        $scanOkLine = ConvertTo-Json -InputObject @{ query = $yearQuery; intent = 'count'; name_year = 2024; scan_limit = 4 } -Compress
        $response = Send-WorkerLine -Worker $liveWorker -Line $scanOkLine
        $scanOkCount = Read-Count -Text $response -Context 'live scan_limit boundary'
        Assert-True ($scanOkCount -eq 2) "Live scan_limit boundary: expected 2, got $scanOkCount"

        $scanFailLine = ConvertTo-Json -InputObject @{ query = $yearQuery; intent = 'count'; name_year = 2024; scan_limit = 3 } -Compress
        $scanFailResponse = Send-WorkerLine -Worker $liveWorker -Line $scanFailLine
        Assert-ApiError -Text $scanFailResponse -ExpectedCode 'SCAN_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'live scan_limit fail closed'

        $response = Send-WorkerLine -Worker $liveWorker -Line $yearCountLine
        $scanRecoveryCount = Read-Count -Text $response -Context 'live recovery after SCAN_LIMIT_EXCEEDED'
        Assert-True ($scanRecoveryCount -eq 2) "Worker did not recover after SCAN_LIMIT_EXCEEDED: $scanRecoveryCount"

        $setInvalidLine = '{"query":' + $encodedYearQuery + ',"intent":"count","name_year_in":[2024,2024]}'
        $setInvalidResponse = Send-WorkerLine -Worker $liveWorker -Line $setInvalidLine
        Assert-ApiError -Text $setInvalidResponse -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context 'live set filter invalid worker request'

        $setRecoveryLine = '{"query":' + $encodedYearQuery + ',"intent":"count","name_year_in":[2024,2025,null],"scan_limit":4}'
        $setRecoveryResponse = Send-WorkerLine -Worker $liveWorker -Line $setRecoveryLine
        $setRecoveryCount = Read-Count -Text $setRecoveryResponse -Context 'live recovery after invalid set request'
        Assert-True ($setRecoveryCount -eq 3) "Worker did not recover after invalid set request: $setRecoveryCount"

        $setScanFailLine = '{"query":' + $encodedYearQuery + ',"intent":"count","name_year_in":[2024,2025],"scan_limit":3}'
        $setScanFailResponse = Send-WorkerLine -Worker $liveWorker -Line $setScanFailLine
        Assert-ApiError -Text $setScanFailResponse -ExpectedCode 'SCAN_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'live set scan_limit fail closed'

        $setScanRecoveryResponse = Send-WorkerLine -Worker $liveWorker -Line $setRecoveryLine
        $setScanRecoveryCount = Read-Count -Text $setScanRecoveryResponse -Context 'live recovery after set SCAN_LIMIT_EXCEEDED'
        Assert-True ($setScanRecoveryCount -eq 3) "Worker did not recover after set SCAN_LIMIT_EXCEEDED: $setScanRecoveryCount"

        $cliSetScanFail = Invoke-Native -Arguments ([string[]]@('--query', $yearQuery, '--intent', 'count', '--name-year-in', '2024,2025', '--scan-limit', '3'))
        Assert-True ($cliSetScanFail.ExitCode -eq 3) "CLI set SCAN_LIMIT_EXCEEDED exited with $($cliSetScanFail.ExitCode)."
        Assert-True ($cliSetScanFail.Stderr.Length -eq 0) "CLI set SCAN_LIMIT_EXCEEDED wrote stderr: $($cliSetScanFail.Stderr)"
        Assert-ApiError -Text $cliSetScanFail.Stdout -ExpectedCode 'SCAN_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'CLI live set scan_limit fail closed'

        $cliSetRecovery = Invoke-Native -Arguments ([string[]]@('--query', $yearQuery, '--intent', 'count', '--name-year-in', '2024,2025,missing', '--scan-limit', '4'))
        Assert-True ($cliSetRecovery.ExitCode -eq 0) "CLI set recovery exited with $($cliSetRecovery.ExitCode)."
        Assert-True ($cliSetRecovery.Stderr.Length -eq 0) "CLI set recovery wrote stderr: $($cliSetRecovery.Stderr)"
        $cliSetRecoveryCount = Read-Count -Text $cliSetRecovery.Stdout -Context 'CLI live set recovery'
        Assert-True ($cliSetRecoveryCount -eq 3) "CLI live set recovery: expected 3, got $cliSetRecoveryCount"

        $limitLine = ConvertTo-Json -InputObject @{ query = $baseQuery; intent = 'paths'; limit = 10; max_bytes = 128 } -Compress
        $limitResponse = Send-WorkerLine -Worker $liveWorker -Line $limitLine
        Assert-ApiError -Text $limitResponse -ExpectedCode 'OUTPUT_LIMIT' -ExpectedExit 3 -Context 'live output limit'

        $recoveryResponse = Send-WorkerLine -Worker $liveWorker -Line $countLine
        $recoveredCount = Read-Count -Text $recoveryResponse -Context 'live recovery after OUTPUT_LIMIT'
        Assert-True ($recoveredCount -eq 4) "Worker did not recover after OUTPUT_LIMIT: $recoveredCount"

        $monthlyQuery = $scope + "$marker 月报"
        $quarterlyQuery = $scope + "$marker 季报"
        $contractCountCases = @(
            [pscustomobject]@{ Name = 'marker total'; Request = @{ result = 'count'; where = $baseQuery }; Expected = 4 }
            [pscustomobject]@{ Name = 'year candidates include directory'; Request = @{ result = 'count'; where = $yearQuery }; Expected = 4 }
            [pscustomobject]@{ Name = 'year filtered files'; Request = @{ result = 'count'; where = $yearQuery; name_year = 2024 }; Expected = 2 }
            [pscustomobject]@{ Name = 'missing year files'; Request = @{ result = 'count'; where = $baseQuery; name_year_missing = $true }; Expected = 4 }
            [pscustomobject]@{ Name = 'union of two branches'; Request = @{ result = 'count'; where = @($monthlyQuery, $quarterlyQuery) }; Expected = 3 }
            [pscustomobject]@{ Name = 'deduplicated union'; Request = @{ result = 'count'; where = @($monthlyQuery, $monthlyQuery, $quarterlyQuery) }; Expected = 3 }
            [pscustomobject]@{ Name = 'duplicate branches collapse'; Request = @{ result = 'count'; where = @($monthlyQuery, $monthlyQuery) }; Expected = 2 }
            [pscustomobject]@{ Name = 'name_year_in filtered files'; Request = @{ result = 'count'; where = $yearQuery; name_year_in = @(2024, 2025); scan_limit = 1000 }; Expected = 3 }
        )
        foreach ($check in $contractCountCases) {
            $line = ConvertTo-Json -InputObject $check.Request -Compress
            $response = Send-WorkerLine -Worker $contractLiveWorker -Line $line
            $actual = Read-Count -Text $response -Context "contract live $($check.Name)"
            Assert-True ($actual -eq $check.Expected) "Contract live $($check.Name): expected $($check.Expected), got $actual"
        }

        $contractGroupLine = ConvertTo-Json -InputObject @{ result = 'count'; where = $baseQuery; by = 'extension' } -Compress
        $contractGroupResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $contractGroupLine
        $contractGroups = Read-Json -Text $contractGroupResponse -Context 'contract live count by extension'
        Assert-True ($null -eq $contractGroups.PSObject.Properties['error']) "Contract live groups returned an error: $contractGroupResponse"
        Assert-True ($contractGroups.complete -eq $true) 'Contract live groups reported an incomplete scan.'
        Assert-True ([int]$contractGroups.group_count -eq 3) "Contract live groups expected 3 groups, got $($contractGroups.group_count)."
        Assert-True ((@($contractGroups.columns) -join ',') -ceq 'extension,files') "Unexpected contract live group columns: $(@($contractGroups.columns) -join ',')"
        $contractEncodedRows = @(@($contractGroups.rows) | ForEach-Object { $row = $_; '{0}={1}' -f $row[0], [int]$row[1] } | Sort-Object) -join ','
        Assert-True ($contractEncodedRows -ceq 'log=1,md=1,txt=2') "Unexpected contract live group rows: $contractEncodedRows"

        $unionGroupLine = ConvertTo-Json -InputObject @{ result = 'count'; where = @($monthlyQuery, $monthlyQuery, $quarterlyQuery); by = 'extension' } -Compress
        $unionGroupResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $unionGroupLine
        $unionGroups = Read-Json -Text $unionGroupResponse -Context 'contract live deduplicated union groups'
        Assert-True ($null -eq $unionGroups.PSObject.Properties['error']) "Contract live union groups returned an error: $unionGroupResponse"
        Assert-True ($unionGroups.complete -eq $true) 'Contract live union groups reported an incomplete scan.'
        Assert-True ([int]$unionGroups.group_count -eq 2) "Contract live union groups expected 2 groups, got $($unionGroups.group_count)."
        $unionEncodedRows = @(@($unionGroups.rows) | ForEach-Object { $row = $_; '{0}={1}' -f $row[0], [int]$row[1] } | Sort-Object) -join ','
        Assert-True ($unionEncodedRows -ceq 'log=1,txt=2') "Unexpected contract live union group rows: $unionEncodedRows"

        $baseTotalLine = ConvertTo-Json -InputObject @{ result = 'total'; where = $baseQuery } -Compress
        $baseTotalResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $baseTotalLine
        $baseTotalDoc = Read-Json -Text $baseTotalResponse -Context 'contract live total baseline'
        Assert-True ($null -eq $baseTotalDoc.PSObject.Properties['error']) "Contract live total baseline returned an error: $baseTotalResponse"
        Assert-True ($baseTotalDoc.complete -eq $true -and [int]$baseTotalDoc.files -eq 4) "Contract live total baseline unexpected: $baseTotalResponse"
        $monthlyTotalLine = ConvertTo-Json -InputObject @{ result = 'total'; where = $monthlyQuery } -Compress
        $monthlyTotalResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $monthlyTotalLine
        $monthlyTotalDoc = Read-Json -Text $monthlyTotalResponse -Context 'contract live monthly total baseline'
        Assert-True ($null -eq $monthlyTotalDoc.PSObject.Properties['error']) "Contract live monthly total baseline returned an error: $monthlyTotalResponse"
        Assert-True ($monthlyTotalDoc.complete -eq $true -and [int]$monthlyTotalDoc.files -eq 2) "Contract live monthly total baseline unexpected: $monthlyTotalResponse"

        $compareLine = ConvertTo-Json -InputObject @{ result = 'compare'; where = @($baseQuery, $monthlyQuery, $baseQuery) } -Compress
        $compareResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $compareLine
        $compareItems = @(Read-Json -Text $compareResponse -Context 'contract live compare')
        Assert-True ($compareItems.Count -eq 3) "Contract live compare expected 3 items, got $($compareItems.Count)."
        Assert-SummaryEquivalent -Expected $baseTotalDoc -Actual $compareItems[0] -Context 'contract compare item 0'
        Assert-SummaryEquivalent -Expected $monthlyTotalDoc -Actual $compareItems[1] -Context 'contract compare item 1'
        Assert-SummaryEquivalent -Expected $baseTotalDoc -Actual $compareItems[2] -Context 'contract compare duplicate item'

        $compareDuplicateLine = ConvertTo-Json -InputObject @{ result = 'compare'; where = @($baseQuery, $baseQuery) } -Compress
        $compareDuplicateResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $compareDuplicateLine
        $compareDuplicateItems = @(Read-Json -Text $compareDuplicateResponse -Context 'contract live compare duplicate branches')
        Assert-True ($compareDuplicateItems.Count -eq 2) "Contract live compare duplicate branches expected 2 items, got $($compareDuplicateItems.Count)."
        Assert-SummaryEquivalent -Expected $baseTotalDoc -Actual $compareDuplicateItems[0] -Context 'contract compare duplicate branch item 0'
        Assert-SummaryEquivalent -Expected $baseTotalDoc -Actual $compareDuplicateItems[1] -Context 'contract compare duplicate branch item 1'

        $pageYearLine = ConvertTo-Json -InputObject @{ result = 'page'; where = $yearQuery; name_year = 2024; limit = 1; offset = 0; scan_limit = 4 } -Compress
        $firstPageRaw = Send-WorkerLine -Worker $contractLiveWorker -Line $pageYearLine
        $firstPage = Read-Json -Text $firstPageRaw -Context 'contract live year page first'
        Assert-True ($null -eq $firstPage.PSObject.Properties['error']) "Contract live year page first returned an error: $firstPageRaw"
        $pageFieldNames = @($firstPage.PSObject.Properties.Name | Sort-Object) -join ','
        Assert-True ($pageFieldNames -ceq 'has_more,items,limit,matched,next_offset,offset,returned') "Contract live page fields: $pageFieldNames"
        Assert-True ([int]$firstPage.matched -eq 2) "Contract live year page matched: expected 2, got $($firstPage.matched)"
        Assert-True ([int]$firstPage.returned -eq 1) "Contract live year page returned: expected 1, got $($firstPage.returned)"
        Assert-True ([int]$firstPage.limit -eq 1 -and [int]$firstPage.offset -eq 0) 'Contract live year page did not preserve limit and offset.'
        Assert-True ($firstPage.has_more -eq $true -and $null -ne $firstPage.next_offset -and [int]$firstPage.next_offset -eq 1) 'Contract live year page expected has_more=true and next_offset=1.'
        $firstItems = @($firstPage.items)
        Assert-True ($firstItems.Count -eq 1 -and $firstItems[0] -is [string] -and -not $firstItems[0].EndsWith('\') -and $firstItems[0].Contains($yearMarker)) 'Contract live year page returned an unexpected item.'

        $lastPageLine = ConvertTo-Json -InputObject @{ result = 'page'; where = $yearQuery; name_year = 2024; limit = 1; offset = 1; scan_limit = 4 } -Compress
        $lastPageRaw = Send-WorkerLine -Worker $contractLiveWorker -Line $lastPageLine
        $lastPage = Read-Json -Text $lastPageRaw -Context 'contract live year page last'
        Assert-True ($null -eq $lastPage.PSObject.Properties['error']) "Contract live year last page returned an error: $lastPageRaw"
        Assert-True ([int]$lastPage.matched -eq 2 -and [int]$lastPage.returned -eq 1) "Contract live year last page unexpected counts: $($lastPage.matched)/$($lastPage.returned)"
        Assert-True ([int]$lastPage.offset -eq 1 -and [int]$lastPage.limit -eq 1) 'Contract live year last page did not preserve limit and offset.'
        Assert-True ($lastPage.has_more -eq $false -and $null -eq $lastPage.next_offset) 'Contract live year last page expected has_more=false and null next_offset.'
        $lastItems = @($lastPage.items)
        Assert-True ($lastItems.Count -eq 1 -and $lastItems[0] -is [string] -and -not $lastItems[0].EndsWith('\')) 'Contract live year last page returned an unexpected item.'

        $pastPageLine = ConvertTo-Json -InputObject @{ result = 'page'; where = $yearQuery; name_year = 2024; limit = 1; offset = 2; scan_limit = 4 } -Compress
        $pastPageRaw = Send-WorkerLine -Worker $contractLiveWorker -Line $pastPageLine
        $pastPage = Read-Json -Text $pastPageRaw -Context 'contract live year page past last'
        Assert-True ($null -eq $pastPage.PSObject.Properties['error']) "Contract live year past-last page returned an error: $pastPageRaw"
        Assert-True ([int]$pastPage.matched -eq 2) "Contract live year past-last page matched: expected 2, got $($pastPage.matched)"
        Assert-True ([int]$pastPage.returned -eq 0 -and @($pastPage.items).Count -eq 0) 'Contract live year past-last page should return no items.'
        Assert-True ($pastPage.has_more -eq $false -and $null -eq $pastPage.next_offset) 'Contract live year past-last page expected has_more=false and null next_offset.'

        $fullPageLine = ConvertTo-Json -InputObject @{ result = 'page'; where = $yearQuery; name_year = 2024; scan_limit = 4 } -Compress
        $fullPageRaw = Send-WorkerLine -Worker $contractLiveWorker -Line $fullPageLine
        $fullPage = Read-Json -Text $fullPageRaw -Context 'contract live year page defaults'
        Assert-True ($null -eq $fullPage.PSObject.Properties['error']) "Contract live year default page returned an error: $fullPageRaw"
        Assert-True ([int]$fullPage.matched -eq 2 -and [int]$fullPage.returned -eq 2) "Contract live year default page unexpected counts: $($fullPage.matched)/$($fullPage.returned)"
        Assert-True ([int]$fullPage.limit -eq 50 -and [int]$fullPage.offset -eq 0) "Contract live year default page expected limit 50 and offset 0, got $($fullPage.limit)/$($fullPage.offset)"
        Assert-True ($fullPage.has_more -eq $false -and $null -eq $fullPage.next_offset) 'Contract live year default page expected has_more=false and null next_offset.'
        Assert-True (@($fullPage.items).Count -eq 2) "Contract live year default page items: expected 2, got $(@($fullPage.items).Count)"

        $basePageLine = ConvertTo-Json -InputObject @{ result = 'page'; where = $baseQuery; limit = 2; offset = 2 } -Compress
        $basePageRaw = Send-WorkerLine -Worker $contractLiveWorker -Line $basePageLine
        $basePage = Read-Json -Text $basePageRaw -Context 'contract live page without year filter'
        Assert-True ($null -eq $basePage.PSObject.Properties['error']) "Contract live unfiltered page returned an error: $basePageRaw"
        Assert-True ([int]$basePage.matched -eq 4) "Contract live unfiltered page matched: expected 4, got $($basePage.matched)"
        Assert-True ([int]$basePage.returned -eq 2 -and @($basePage.items).Count -eq 2) 'Contract live unfiltered page should return 2 items.'
        Assert-True ($basePage.has_more -eq $false -and $null -eq $basePage.next_offset) 'Contract live unfiltered last page expected has_more=false and null next_offset.'

        $pageScanFailLine = ConvertTo-Json -InputObject @{ result = 'page'; where = $yearQuery; name_year = 2024; limit = 1; offset = 0; scan_limit = 3 } -Compress
        $pageScanFailResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $pageScanFailLine
        Assert-ApiError -Text $pageScanFailResponse -ExpectedCode 'SCAN_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'contract live year page scan_limit fail closed'
        $pageScanRecoveryRaw = Send-WorkerLine -Worker $contractLiveWorker -Line $pageYearLine
        Assert-True ($pageScanRecoveryRaw -ceq $firstPageRaw) "Contract worker did not recover after SCAN_LIMIT_EXCEEDED: expected $firstPageRaw, got $pageScanRecoveryRaw"

        $firstPageBytes = $script:Utf8.GetByteCount($firstPageRaw)
        Assert-True ($firstPageBytes -ge 128) "Contract live page baseline is too small for max_bytes checks: $firstPageBytes"
        $pageBudgetOkLine = ConvertTo-Json -InputObject @{ result = 'page'; where = $yearQuery; name_year = 2024; limit = 1; offset = 0; scan_limit = 4; max_bytes = ($firstPageBytes + 1) } -Compress
        $pageBudgetOkResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $pageBudgetOkLine
        Assert-True ($pageBudgetOkResponse -ceq $firstPageRaw) "Contract live page whole-row budget differed: expected $firstPageRaw, got $pageBudgetOkResponse"
        $pageBudgetFailLine = ConvertTo-Json -InputObject @{ result = 'page'; where = $yearQuery; name_year = 2024; limit = 1; offset = 0; scan_limit = 4; max_bytes = $firstPageBytes } -Compress
        $pageBudgetFailResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $pageBudgetFailLine
        Assert-ApiError -Text $pageBudgetFailResponse -ExpectedCode 'OUTPUT_LIMIT' -ExpectedExit 3 -Context 'contract live page max_bytes'
        $pageBudgetRecovery = Send-WorkerLine -Worker $contractLiveWorker -Line $pageYearLine
        Assert-True ($pageBudgetRecovery -ceq $firstPageRaw) "Contract worker did not recover after page OUTPUT_LIMIT: expected $firstPageRaw, got $pageBudgetRecovery"

        $allPathsLine = ConvertTo-Json -InputObject @{ result = 'paths'; where = $baseQuery; limit = 50000 } -Compress
        $allPathsResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allPathsLine
        $allPathsDoc = Read-Json -Text $allPathsResponse -Context 'contract live full paths baseline'
        Assert-True ($null -eq $allPathsDoc.PSObject.Properties['error']) "Contract live full paths baseline returned an error: $allPathsResponse"
        Assert-True (@($allPathsDoc).Count -eq 4) "Contract live full paths baseline expected 4 paths, got $(@($allPathsDoc).Count)."

        $allLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $baseQuery; limit = 4 } -Compress
        $allResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allLine
        Assert-True ($allResponse -ceq $allPathsResponse) "Contract live all differed from full paths: expected $allPathsResponse, got $allResponse"
        $allAboveLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $baseQuery; limit = 10 } -Compress
        $allAboveResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allAboveLine
        Assert-True ($allAboveResponse -ceq $allPathsResponse) "Contract live all above matched count differed from full paths: expected $allPathsResponse, got $allAboveResponse"

        $allYearPathsLine = ConvertTo-Json -InputObject @{ result = 'paths'; where = $yearQuery; name_year = 2024; limit = 50000; scan_limit = 4 } -Compress
        $allYearPathsResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allYearPathsLine
        $allYearPathsDoc = Read-Json -Text $allYearPathsResponse -Context 'contract live year full paths baseline'
        Assert-True ($null -eq $allYearPathsDoc.PSObject.Properties['error']) "Contract live year full paths baseline returned an error: $allYearPathsResponse"
        Assert-True (@($allYearPathsDoc).Count -eq 2) "Contract live year full paths baseline expected 2 paths, got $(@($allYearPathsDoc).Count)."
        $allYearLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $yearQuery; name_year = 2024; limit = 2; scan_limit = 4 } -Compress
        $allYearResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allYearLine
        Assert-True ($allYearResponse -ceq $allYearPathsResponse) "Contract live all year differed from full paths: expected $allYearPathsResponse, got $allYearResponse"

        $allOverLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $baseQuery; limit = 3 } -Compress
        $allOverResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allOverLine
        Assert-ApiError -Text $allOverResponse -ExpectedCode 'RESULT_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'contract live all result limit' -ExpectedMessage 'matched count exceeds limit'
        $allOverRecovery = Send-WorkerLine -Worker $contractLiveWorker -Line $allLine
        Assert-True ($allOverRecovery -ceq $allPathsResponse) "Contract worker did not recover after RESULT_LIMIT_EXCEEDED: expected $allPathsResponse, got $allOverRecovery"

        $allYearOverLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $yearQuery; name_year = 2024; limit = 1; scan_limit = 4 } -Compress
        $allYearOverResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allYearOverLine
        Assert-ApiError -Text $allYearOverResponse -ExpectedCode 'RESULT_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'contract live all year result limit' -ExpectedMessage 'matched count exceeds limit'

        $allScanFirstLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $yearQuery; name_year = 2024; limit = 1; scan_limit = 3 } -Compress
        $allScanFirstResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allScanFirstLine
        Assert-ApiError -Text $allScanFirstResponse -ExpectedCode 'SCAN_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'contract live all scan_limit precedes result limit'

        $allLimitFirstLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $baseQuery; limit = 3; max_bytes = 128 } -Compress
        $allLimitFirstResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allLimitFirstLine
        Assert-ApiError -Text $allLimitFirstResponse -ExpectedCode 'RESULT_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'contract live all result limit precedes output budget' -ExpectedMessage 'matched count exceeds limit'

        $allBytes = $script:Utf8.GetByteCount($allResponse)
        Assert-True ($allBytes -ge 128) "Contract live all baseline is too small for max_bytes checks: $allBytes"
        $allBudgetOkLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $baseQuery; limit = 4; max_bytes = ($allBytes + 1) } -Compress
        $allBudgetOkResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allBudgetOkLine
        Assert-True ($allBudgetOkResponse -ceq $allResponse) "Contract live all whole-row budget differed: expected $allResponse, got $allBudgetOkResponse"
        $allBudgetFailLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $baseQuery; limit = 4; max_bytes = $allBytes } -Compress
        $allBudgetFailResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allBudgetFailLine
        Assert-ApiError -Text $allBudgetFailResponse -ExpectedCode 'OUTPUT_LIMIT' -ExpectedExit 3 -Context 'contract live all max_bytes'
        $allBudgetRecovery = Send-WorkerLine -Worker $contractLiveWorker -Line $allLine
        Assert-True ($allBudgetRecovery -ceq $allResponse) "Contract worker did not recover after all OUTPUT_LIMIT: expected $allResponse, got $allBudgetRecovery"

        $allMissingOverLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $baseQuery; name_year_missing = $true; limit = 3; scan_limit = 4; max_bytes = 128 } -Compress
        $allMissingOverResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allMissingOverLine
        Assert-ApiError -Text $allMissingOverResponse -ExpectedCode 'RESULT_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'contract live all missing-year result limit' -ExpectedMessage 'matched count exceeds limit'
        $allMissingOkLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $baseQuery; name_year_missing = $true; limit = 4; scan_limit = 4; max_bytes = ($allBytes + 1) } -Compress
        $allMissingOkResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allMissingOkLine
        Assert-True ($allMissingOkResponse -ceq $allResponse) "Contract live all missing-year whole-row budget differed: expected $allResponse, got $allMissingOkResponse"
        $allMissingFailLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $baseQuery; name_year_missing = $true; limit = 4; scan_limit = 4; max_bytes = $allBytes } -Compress
        $allMissingFailResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allMissingFailLine
        Assert-ApiError -Text $allMissingFailResponse -ExpectedCode 'OUTPUT_LIMIT' -ExpectedExit 3 -Context 'contract live all missing-year max_bytes'
        $allMissingRecovery = Send-WorkerLine -Worker $contractLiveWorker -Line $allMissingOkLine
        Assert-True ($allMissingRecovery -ceq $allResponse) "Contract worker did not recover after missing-year all OUTPUT_LIMIT: expected $allResponse, got $allMissingRecovery"

        $allYearNoFilterPathsLine = ConvertTo-Json -InputObject @{ result = 'paths'; where = $yearQuery; limit = 50000 } -Compress
        $allYearNoFilterPathsResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allYearNoFilterPathsLine
        $allYearNoFilterPathsDoc = Read-Json -Text $allYearNoFilterPathsResponse -Context 'contract live year no-filter full paths'
        Assert-True ($null -eq $allYearNoFilterPathsDoc.PSObject.Properties['error']) "Contract live year no-filter full paths returned an error: $allYearNoFilterPathsResponse"
        $allYearNoFilterItems = @($allYearNoFilterPathsDoc)
        Assert-True ($allYearNoFilterItems.Count -eq 4) "Contract live year no-filter full paths expected 4 items, got $($allYearNoFilterItems.Count)."
        $expectedYearDirectory = $yearDir + '\'
        Assert-True (@($allYearNoFilterItems | Where-Object { $_ -ceq $expectedYearDirectory }).Count -eq 1) 'Contract live year no-filter paths did not include the year directory with a trailing backslash.'
        $yearNoFilterFileItems = @($allYearNoFilterItems | Where-Object { $_ -cne $expectedYearDirectory })
        Assert-True ($yearNoFilterFileItems.Count -eq 3) "Contract live year no-filter paths expected 3 file entries, got $($yearNoFilterFileItems.Count)."
        Assert-True (@($yearNoFilterFileItems | Where-Object { $_.EndsWith('\') }).Count -eq 0) 'Contract live year no-filter file entries unexpectedly ended with a backslash.'

        $allYearNoFilterLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $yearQuery; limit = 4 } -Compress
        $allYearNoFilterResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allYearNoFilterLine
        Assert-True ($allYearNoFilterResponse -ceq $allYearNoFilterPathsResponse) "Contract live year no-filter all differed from full paths: expected $allYearNoFilterPathsResponse, got $allYearNoFilterResponse"
        $allYearNoFilterDoc = Read-Json -Text $allYearNoFilterResponse -Context 'contract live year no-filter all'
        Assert-True (@($allYearNoFilterDoc).Count -eq 4) "Contract live year no-filter all expected 4 items, got $(@($allYearNoFilterDoc).Count)."

        $allYearNoFilterOverLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $yearQuery; limit = 3 } -Compress
        $allYearNoFilterOverResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $allYearNoFilterOverLine
        Assert-ApiError -Text $allYearNoFilterOverResponse -ExpectedCode 'RESULT_LIMIT_EXCEEDED' -ExpectedExit 3 -Context 'contract live year no-filter all result limit' -ExpectedMessage 'matched count exceeds limit'

        $zeroHitToken = 'pathliltabsent' + $sampleToken
        $zeroHitQuery = $scope + 'filename:' + $zeroHitToken
        $zeroAllLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $zeroHitQuery; limit = 1 } -Compress
        $zeroAllResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $zeroAllLine
        Assert-True ($zeroAllResponse -ceq '[]') "Contract live zero-hit all expected raw [], got $zeroAllResponse"

        $unionWhere = @($monthlyQuery, $monthlyQuery, $quarterlyQuery)
        $unionPathsLine = ConvertTo-Json -InputObject @{ result = 'paths'; where = $unionWhere; limit = 50000 } -Compress
        $unionPathsResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $unionPathsLine
        $unionPathsDoc = Read-Json -Text $unionPathsResponse -Context 'contract live union full paths'
        Assert-True ($null -eq $unionPathsDoc.PSObject.Properties['error']) "Contract live union full paths returned an error: $unionPathsResponse"
        $unionPathsItems = @($unionPathsDoc)
        Assert-True ($unionPathsItems.Count -eq 3) "Contract live union full paths expected 3 deduplicated files, got $($unionPathsItems.Count)."

        $unionAllLine = ConvertTo-Json -InputObject @{ result = 'all'; where = $unionWhere; limit = 3 } -Compress
        $unionAllResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $unionAllLine
        Assert-True ($unionAllResponse -ceq $unionPathsResponse) "Contract live union all differed from full paths: expected $unionPathsResponse, got $unionAllResponse"
        $unionAllDoc = Read-Json -Text $unionAllResponse -Context 'contract live union all'
        Assert-True (@($unionAllDoc).Count -eq 3) "Contract live union all expected 3 deduplicated files, got $(@($unionAllDoc).Count)."

        $compareBytes = $script:Utf8.GetByteCount($compareResponse)
        $compareBudgetFailLine = ConvertTo-Json -InputObject @{ result = 'compare'; where = @($baseQuery, $monthlyQuery, $baseQuery); max_bytes = $compareBytes } -Compress
        $compareBudgetFailResponse = Send-WorkerLine -Worker $contractLiveWorker -Line $compareBudgetFailLine
        Assert-ApiError -Text $compareBudgetFailResponse -ExpectedCode 'OUTPUT_LIMIT' -ExpectedExit 3 -Context 'contract live compare max_bytes'
        $compareBudgetRecovery = Send-WorkerLine -Worker $contractLiveWorker -Line $compareLine
        Assert-True ($compareBudgetRecovery -ceq $compareResponse) "Contract worker did not recover after compare OUTPUT_LIMIT: expected $compareResponse, got $compareBudgetRecovery"

        $legacyContractLine = ConvertTo-Json -InputObject @{ result = 'count'; where = $baseQuery } -Compress
        $legacyContractResponse = Send-WorkerLine -Worker $liveWorker -Line $legacyContractLine
        Assert-ApiError -Text $legacyContractResponse -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context 'legacy worker rejects contract request'
        $legacyRecoveryResponse = Send-WorkerLine -Worker $liveWorker -Line $countLine
        $legacyRecoveredCount = Read-Count -Text $legacyRecoveryResponse -Context 'legacy worker recovery after contract request'
        Assert-True ($legacyRecoveredCount -eq 4) "Legacy worker did not recover after contract request: $legacyRecoveredCount"
    } catch {
        $liveFailure = $_
    } finally {
        if ($null -ne $contractLiveWorker) {
            foreach ($issue in @(Complete-Worker -Worker $contractLiveWorker)) {
                $cleanupIssues.Add($issue)
            }
        }
        if ($null -ne $guidedNormalizedLiveWorker) {
            foreach ($issue in @(Complete-Worker -Worker $guidedNormalizedLiveWorker)) {
                $cleanupIssues.Add($issue)
            }
        }
        if ($null -ne $guidedLiveWorker) {
            foreach ($issue in @(Complete-Worker -Worker $guidedLiveWorker)) {
                $cleanupIssues.Add($issue)
            }
        }
        if ($null -ne $normalizedLiveWorker) {
            foreach ($issue in @(Complete-Worker -Worker $normalizedLiveWorker)) {
                $cleanupIssues.Add($issue)
            }
        }
        if ($null -ne $liveWorker) {
            foreach ($issue in @(Complete-Worker -Worker $liveWorker)) {
                $cleanupIssues.Add($issue)
            }
        }
        foreach ($issue in @(Remove-SmokeSample -Files $createdFiles -Directories $createdDirs)) {
            $cleanupIssues.Add($issue)
        }
    }

    if ($null -ne $liveFailure) {
        foreach ($issue in $cleanupIssues) {
            Write-Warning $issue
        }
        throw $liveFailure
    }
    Assert-True ($cleanupIssues.Count -eq 0) ($cleanupIssues -join ' ')
}

if ($Live) {
    Write-Host 'Smoke test passed, including live index checks.'
} else {
    Write-Host 'Offline smoke test passed (use -Live to test the local Everything index).'
}
