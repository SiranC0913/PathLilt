#requires -Version 7.0
[CmdletBinding()]
param(
    [string]$Exe,
    [switch]$Live
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)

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
    foreach ($argument in $Arguments) {
        [void]$info.ArgumentList.Add($argument)
    }

    $process = [System.Diagnostics.Process]::Start($info)
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($TimeoutMs)) {
        try { $process.Kill() } catch {}
        [void]$process.WaitForExit(2000)
        $process.Dispose()
        throw "Command timed out: $($Arguments -join ' ')"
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
    foreach ($argument in $Arguments) {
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
        throw "${Context}: invalid JSON ($Text): $($_.Exception.Message)"
    }
}

function Assert-ApiError {
    param(
        [string]$Text,
        [string]$ExpectedCode,
        [int]$ExpectedExit,
        [string]$Context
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
    Assert-True ($exitValue -is [int] -or $exitValue -is [long]) "${Context}: error exit is not an integer."
    Assert-True ([int]$exitValue -eq $ExpectedExit) "${Context}: expected error.exit $ExpectedExit, got $Text"
}

function Read-Count {
    param([string]$Text, [string]$Context)
    $value = Read-Json -Text $Text -Context $Context
    Assert-True ($value -is [int] -or $value -is [long]) "${Context}: expected an integer count, got $Text"
    [int]$value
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

$versionRun = Invoke-Native -Arguments @('--version')
Assert-True ($versionRun.ExitCode -eq 0) "Version check exited with $($versionRun.ExitCode): $($versionRun.Stdout)"
Assert-True ($versionRun.Stderr.Length -eq 0) "Version check wrote stderr: $($versionRun.Stderr)"
Assert-True ($versionRun.Stdout.Trim() -ceq 'PathLilt 0.6.0-rc.6') "Unexpected version: $($versionRun.Stdout.Trim())"

$helpRun = Invoke-Native -Arguments @('--help')
Assert-True ($helpRun.ExitCode -eq 0) "Help check exited with $($helpRun.ExitCode)."
Assert-True ($helpRun.Stderr.Length -eq 0) "Help check wrote stderr: $($helpRun.Stderr)"
foreach ($token in @('PathLilt 0.6.0-rc.6', 'Usage:', '--query', '--worker', '--normalize', '--intent', '--name-year', '--name-year-missing', '--name-year-in', '--name-year-not-in', '--scan-limit', '--version', '--help')) {
    Assert-True ($helpRun.Stdout.Contains($token)) "Help output is missing: $token"
}

$tooManyYears = ((1900..2099) + @('1900', 'missing')) -join ','
$invalidCli = @(
    [pscustomobject]@{ Name = 'no arguments'; Args = [string[]]@() }
    [pscustomobject]@{ Name = 'unknown option'; Args = [string[]]@('--unknown') }
    [pscustomobject]@{ Name = 'blank query'; Args = [string[]]@('--query', '   ') }
    [pscustomobject]@{ Name = 'zero limit'; Args = [string[]]@('--query', 'x', '--limit', '0') }
    [pscustomobject]@{ Name = 'duplicate query'; Args = [string[]]@('--query', 'x', '--query', 'y') }
    [pscustomobject]@{ Name = 'help with query'; Args = [string[]]@('--help', '--query', 'x') }
    [pscustomobject]@{ Name = 'worker with query'; Args = [string[]]@('--worker', '--query', 'x') }
    [pscustomobject]@{ Name = 'normalize without worker'; Args = [string[]]@('--query', 'x', '--normalize') }
    [pscustomobject]@{ Name = 'normalize with query'; Args = [string[]]@('--worker', '--normalize', '--query', 'x') }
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
)
foreach ($case in $invalidCli) {
    $run = Invoke-Native -Arguments $case.Args
    Assert-True ($run.ExitCode -eq 3) "Invalid CLI case '$($case.Name)' exited with $($run.ExitCode)."
    Assert-True ($run.Stderr.Length -eq 0) "Invalid CLI case '$($case.Name)' wrote stderr: $($run.Stderr)"
    Assert-ApiError -Text $run.Stdout -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context "CLI $($case.Name)"
}

$missingInstance = 'pathliltmissing' + [guid]::NewGuid().ToString('N')
$validOfflineCli = @(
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
    )
    foreach ($case in $invalidWorkerRequests) {
        $response = Send-WorkerLine -Worker $offlineWorker -Line $case.Line
        Assert-ApiError -Text $response -ExpectedCode 'INVALID_ARGUMENT' -ExpectedExit 3 -Context "worker $($case.Name)"
    }

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"offline-smoke-missing","intent":"count","name_year":2024}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'worker valid year request'

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"offline-smoke-missing","intent":"summary","name_year_missing":true,"scan_limit":1000}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'worker valid missing-year request'

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"offline-smoke-missing","intent":"count","name_year_in":[2023,2025,null]}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'worker valid name_year_in request'

    $response = Send-WorkerLine -Worker $offlineWorker -Line '{"query":"offline-smoke-missing","intent":"summary","name_year_not_in":[2024,2026],"scan_limit":1000}'
    Assert-ApiError -Text $response -ExpectedCode 'EVERYTHING_NOT_RUNNING' -ExpectedExit 8 -Context 'worker valid name_year_not_in request'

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

if ($Live) {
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
    } catch {
        $liveFailure = $_
    } finally {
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
