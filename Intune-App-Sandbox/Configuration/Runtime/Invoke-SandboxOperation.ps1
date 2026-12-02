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
$operation = Resolve-SandboxOperation $session $request.Action $request.Source $request.UninstallScript $request.Parameters
$process = $null
$stdoutWriter = $null
$stderrWriter = $null
$exitCode = $null
$failure = $null
$cancelled = $false
$inventoryError = $null

try {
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

    $arguments = @()
    if ($operation.Entry -eq 'Deploy-Application.exe' -and $request.Action -eq 'Uninstall') {
        $arguments += '-DeploymentType'
        $arguments += 'Uninstall'
    } elseif ($operation.Entry -like '*.ps1') {
        $arguments += '-NoLogo'
        $arguments += '-NoProfile'
        $arguments += '-NonInteractive'
        $arguments += '-ExecutionPolicy'
        $arguments += 'Bypass'
        $arguments += '-File'
        $arguments += $operation.Path
        foreach ($name in $operation.Arguments.Keys) {
            $value = $operation.Arguments[$name]
            if ($value -is [bool]) {
                if ($value) { $arguments += "-$name" }
            } else {
                $arguments += "-$name"
                $arguments += [string]$value
            }
        }
    } elseif ($request.Action -eq 'Uninstall') {
        throw 'Uninstall is available only through a supported PowerShell entry point.'
    }

    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = if ($operation.Entry -eq 'Deploy-Application.exe') { $operation.Path } else { Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe' }
    $info.Arguments = (($arguments | ForEach-Object { ConvertTo-WindowsArgument ([string]$_) }) -join ' ')
    $info.WorkingDirectory = $operation.Root
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    if (!$process.Start()) { throw 'Could not start the package entry point.' }
    $stdoutWriter = [IO.StreamWriter]::new("$runDir\stdout.log",$false,[Text.UTF8Encoding]::new($true))
    $stderrWriter = [IO.StreamWriter]::new("$runDir\stderr.log",$false,[Text.UTF8Encoding]::new($true))
    $outTask = $process.StandardOutput.ReadLineAsync()
    $errTask = $process.StandardError.ReadLineAsync()
    $outDone = $false
    $errDone = $false
    while (!$process.HasExited -or !$outDone -or !$errDone) {
        if ([IO.File]::Exists("$runDir\stop.request")) {
            $cancelled = $true
            if (!$process.HasExited) { $process.Kill() }
        }
        if (!$outDone -and $outTask.Wait(100)) {
            $line = $outTask.GetAwaiter().GetResult()
            if ($null -eq $line) { $outDone = $true } else { $stdoutWriter.WriteLine($line); $stdoutWriter.Flush(); $outTask = $process.StandardOutput.ReadLineAsync() }
        }
        if (!$errDone -and $errTask.Wait(100)) {
            $line = $errTask.GetAwaiter().GetResult()
            if ($null -eq $line) { $errDone = $true } else { $stderrWriter.WriteLine($line); $stderrWriter.Flush(); $errTask = $process.StandardError.ReadLineAsync() }
        }
    }
    if (!$cancelled) { $exitCode = $process.ExitCode }
} catch {
    $failure = $_.Exception.ToString()
    [IO.File]::AppendAllText("$runDir\stderr.log", "$failure`r`n", [Text.UTF8Encoding]::new($true))
} finally {
    if ($stdoutWriter) { $stdoutWriter.Dispose() }
    if ($stderrWriter) { $stderrWriter.Dispose() }
    if ($process) { $process.Dispose() }
    if (!$failure -and !$cancelled -and $null -eq $exitCode) { $failure = 'Worker ended without an exit code.' }
    $stage = if ($cancelled) { 'Interrupted' } elseif ($failure -or $exitCode -ne 0) { 'Failed' } else { 'Completed' }
    if ($cancelled -and !$failure) {
        $failure = 'The worker was stopped. Package changes are not rolled back; start a fresh Sandbox before another test.'
    }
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
        Stage = $stage; ExitCode = $exitCode; Error = $failure; Cancelled = $cancelled
        Inventory = if (!$inventoryError) { Join-Path $runDir 'detection.csv' } else { $null }
        InventoryError = $inventoryError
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
        $export = Join-Path $session.OriginalRoot "IntuneAppSandboxResults\$($session.SessionId)\$RunId"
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
    $session.Stage = if ($cancelled) { 'Interrupted' } else { 'Ready' }
    $session.LastRunId = $RunId.ToString()
    Write-SandboxJson (Join-Path $env:ProgramData 'IntuneAppSandbox\State\Session.json') $session
    [IO.File]::Delete((Join-Path $env:ProgramData 'IntuneAppSandbox\Runs\Active.json'))
}
