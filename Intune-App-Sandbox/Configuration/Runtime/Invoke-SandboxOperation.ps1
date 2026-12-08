param([Parameter(Mandatory)][guid]$RunId)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'SandboxOperations.psm1') -Force
$runDir = Get-SandboxRunPath $RunId
$request = Read-SandboxJson "$runDir\request.json"
$activePath = Join-Path $env:ProgramData 'IntuneAppSandbox\Runs\Active.json'
if (!(Test-Path -LiteralPath $activePath) -or (Read-SandboxJson $activePath) -ne $RunId.ToString()) {
    throw 'The operation is no longer active; refusing to run a stale task.'
}
$session = Get-SandboxSession
if ($request.SessionId -ne $session.SessionId -or $request.RunId -ne $RunId.ToString()) {
    throw 'The operation request does not match the active Sandbox session.'
}
$operation = $null
$exitCode = $null
$failure = $null
$cancelled = $false
$interrupted = $false
$cleanupUncertain = $false
$outputDetached = $false
$inventoryError = $null
$combinedLogError = $null

try {
    $operation = Resolve-SandboxOperation $session $request.Action $request.Source $request.UninstallScript $request.Parameters
    $worker = Get-Process -Id $PID
    Write-SandboxJson "$runDir\status.json" @{
        Stage = 'Running'
        WorkerPid = $PID
        WorkerStart = $worker.StartTime.ToUniversalTime().Ticks.ToString()
        Started = [datetime]::UtcNow.ToString('o')
        Action = $request.Action
        Source = $request.Source
        Entry = $operation.Entry
        WorkingDirectory = $operation.Root
        Identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    }
    Write-SandboxOperationLog "$runDir\operation.log" "Running: entry=$($operation.Entry) workingDirectory=$($operation.Root)"

    $command = New-SandboxEntryCommand $operation $request.Action
    $run = Invoke-SandboxProcess -FilePath $command.FilePath -ArgumentList $command.ArgumentList `
        -WorkingDirectory $operation.Root -StdoutPath "$runDir\stdout.log" -StderrPath "$runDir\stderr.log" `
        -StopPath "$runDir\stop.request" -CombinedLogPath (Join-Path ([IO.Path]::GetDirectoryName($runDir)) 'Companion.log')
    $cancelled = $run.Cancelled
    $interrupted = $run.Interrupted
    $cleanupUncertain = $run.CleanupUncertain
    $outputDetached = $run.OutputDetached
    $failure = $run.Error
    $exitCode = $run.ExitCode
    $combinedLogError = $run.CombinedLogError
} catch {
    $failure = $_.Exception.ToString()
    [IO.File]::AppendAllText("$runDir\stderr.log", "$failure`r`n", [Text.UTF8Encoding]::new($true))
} finally {
    if (!$failure -and !$cancelled -and $null -eq $exitCode) { $failure = 'Worker ended without an exit code.' }
    $stage = if ($cancelled -or $interrupted) { 'Interrupted' } elseif ($failure -or $exitCode -ne 0) { 'Failed' } else { 'Completed' }
    if ($cancelled -and !$failure) {
        $failure = 'The worker was stopped. Package changes are not rolled back; start a fresh Sandbox before another test.'
    }
    Write-SandboxOperationLog "$runDir\operation.log" "Finished: stage=$stage exitCode=$exitCode cancelled=$cancelled cleanupUncertain=$cleanupUncertain outputDetached=$outputDetached error=$failure"
    # Copy the final installer log lines to the host before the result is published.
    try { $null = Request-SandboxLogSync -TimeoutSeconds 5 } catch { Write-Verbose "Log sync flush request failed: $($_.Exception.Message)" }
    try {
        Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
            'HKCU:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
            Where-Object DisplayName |
            Select-Object DisplayName,DisplayVersion,UninstallString,InstallDate |
            Sort-Object DisplayName |
            Export-Csv -LiteralPath (Join-Path $runDir 'detection.csv') -NoTypeInformation -Force -ErrorAction Stop
    } catch { $inventoryError = $_.Exception.Message }
    $result = @{
        SchemaVersion = 1; SessionId = $session.SessionId; RunId = $RunId.ToString()
        Action = $request.Action; Source = $request.Source; Entry = $operation.Entry
        WorkingDirectory = $operation.Root
        Identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        Stage = $stage; ExitCode = $exitCode; Error = $failure; Cancelled = $cancelled; CleanupUncertain = $cleanupUncertain
        Inventory = if (!$inventoryError) { Join-Path $runDir 'detection.csv' } else { $null }
        InventoryError = $inventoryError; CombinedLogError = $combinedLogError
        Started = if (Test-Path "$runDir\status.json") { (Read-SandboxJson "$runDir\status.json").Started } else { $null }
        Completed = [datetime]::UtcNow.ToString('o')
        Stdout = "$runDir\stdout.log"; Stderr = "$runDir\stderr.log"
    }
    if ($request.Initial) {
        if ($null -ne $exitCode) {
            try {
                $marker = "$exitCode.code"
                [IO.File]::WriteAllText((Join-Path $session.OriginalRoot $marker), '', [Text.Encoding]::ASCII)
            } catch { $result.ExportError = "Could not write the legacy exit-code marker: $($_.Exception.Message)" }
        }
        if ($result.Inventory -and (Test-Path -LiteralPath $result.Inventory -PathType Leaf)) {
            try {
                Copy-Item -LiteralPath $result.Inventory -Destination (Join-Path $session.OriginalRoot 'detection.csv') -Force
            } catch { $result.InventoryExportError = $_.Exception.Message }
        }
        Send-SandboxToast "Initial installation finished: $stage (exit $exitCode)"
    } else {
        $submitted = ([datetime]$request.Submitted).ToUniversalTime()
        $runFolder = '{0}_{1}' -f $submitted.ToString('yyyyMMdd-HHmmss-fff', [Globalization.CultureInfo]::InvariantCulture), $request.Action
        $export = Join-Path $session.OriginalRoot "Test artefacts\IntuneAppSandboxResults\$runFolder"
        try {
            $null = [IO.Directory]::CreateDirectory($export)
            $result.ExportPath = $export
            Get-ChildItem -LiteralPath $runDir -File | Where-Object Name -ne 'result.json' | Copy-Item -Destination $export -Force
        } catch {
            $result.ExportError = $_.Exception.Message
        }
    }
    Write-SandboxJson "$runDir\result.json" $result
    if (!$request.Initial -and !$result.ExportError) {
        try { Copy-Item -LiteralPath "$runDir\result.json" -Destination $result.ExportPath -Force }
        catch {
            $result.ExportError = $_.Exception.Message
            Write-SandboxJson "$runDir\result.json" $result
        }
    }
    $session.Stage = if ($cancelled -or $interrupted) { 'Interrupted' } else { 'Ready' }
    $session.LastRunId = $RunId.ToString()
    Write-SandboxJson (Join-Path $env:ProgramData 'IntuneAppSandbox\State\Session.json') $session
    if (!$cleanupUncertain) { [IO.File]::Delete((Join-Path $env:ProgramData 'IntuneAppSandbox\Runs\Active.json')) }
}
