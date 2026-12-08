$ErrorActionPreference = 'Stop'
$script:HomePath = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'IntuneAppSandbox'
$script:SessionPath = Join-Path $HomePath 'State\Session.json'
$script:Runs = Join-Path $HomePath 'Runs'
$script:WindowsPowerShell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'

function Write-SandboxJson($Path, $Value) {
    $temp = "$Path.$([guid]::NewGuid()).tmp"
    try {
        [IO.File]::WriteAllText($temp, ($Value | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) {
            # File.Replace needs a real null backup name under Windows PowerShell.
            [IO.File]::Replace($temp, $Path, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($temp, $Path)
        }
    } finally { [IO.File]::Delete($temp) }
}

function Read-SandboxJson($Path) {
    $json = [IO.File]::ReadAllText($Path)
    if ($json.Length -gt 0 -and $json[0] -eq [char]0xFEFF) { $json = $json.Substring(1) }
    $json | ConvertFrom-Json -ErrorAction Stop
}

if (!('IntuneAppSandbox.ReparseTag' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace IntuneAppSandbox {
    public static class ReparseTag {
        [StructLayout(LayoutKind.Sequential)]
        struct AttributeTagInfo { public uint Attributes, Tag; }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int infoClass, out AttributeTagInfo info, uint size);
        // Opens the entry itself (no link traversal or placeholder hydration) and returns its reparse tag, or 0.
        public static uint Get(string path) {
            using (SafeFileHandle handle = CreateFileW(path, 0x80, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero)) {
                if (handle.IsInvalid) { throw new System.ComponentModel.Win32Exception(); }
                AttributeTagInfo info;
                if (!GetFileInformationByHandleEx(handle, 9, out info, (uint)Marshal.SizeOf(typeof(AttributeTagInfo)))) {
                    throw new System.ComponentModel.Win32Exception();
                }
                return (info.Attributes & 0x400) != 0 ? info.Tag : 0;
            }
        }
    }
}
'@
}

function Resolve-SandboxPath([string]$Root, [string]$RelativePath) {
    if ($Root -notmatch '^[A-Za-z]:\\' -or [string]::IsNullOrWhiteSpace($RelativePath) -or
        $RelativePath -match '[:/*?"<>|\x00-\x1f]' -or
        ($RelativePath.Split('\') | Where-Object { !$_ -or $_ -match '[. ]$|^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)' })) {
        throw "Expected a package-local relative path: '$RelativePath'."
    }
    if ($RelativePath.StartsWith('\') -or $RelativePath.Contains('\\')) { throw "Invalid path: '$RelativePath'." }
    $path = [IO.Path]::GetFullPath([IO.Path]::Combine($Root, $RelativePath))
    # Windows Sandbox projects mapped folders as Cloud Files placeholders; only redirecting
    # (name-surrogate) reparse points such as symlinks, junctions and mount points are rejected.
    for ($cursor = $path; $cursor -and $cursor.Length -gt 3; $cursor = [IO.Path]::GetDirectoryName($cursor)) {
        if ((Test-Path -LiteralPath $cursor) -and ([IntuneAppSandbox.ReparseTag]::Get($cursor) -band 0x20000000)) {
            throw "Symbolic links, junctions and mount points are not supported: '$cursor'."
        }
    }
    $path
}

function Get-SandboxSession {
    $s = Read-SandboxJson $SessionPath
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    if ($s.SchemaVersion -ne 1 -or $s.Machine -ne [Environment]::MachineName -or
        $s.MachineGuid -ne (Get-ItemPropertyValue 'HKLM:\SOFTWARE\Microsoft\Cryptography' MachineGuid) -or
        (!$identity.IsSystem -and ($identity.User.Value -ne $s.UserSid -or $env:USERNAME -ne 'WDAGUtilityAccount')) -or
        $s.Identity -notin 'SYSTEM','WDAGUtilityAccount' -or $s.DecodedRoot -ne 'C:\Temp' -or
        $s.OriginalRoot -ne (Resolve-SandboxPath 'C:\Users\WDAGUtilityAccount\Desktop' $s.PackageFolder) -or
        $s.PackageFolder -match '\\' -or $s.PackageFolder -eq 'bin' -or
        [guid]::Empty -eq [guid]$s.SessionId) {
        throw 'Session is not valid for this Windows Sandbox. Start a fresh Sandbox from the host.'
    }
    $s
}

function Resolve-SandboxOperation {
    param($Session, [ValidateSet('Install','Uninstall')]$Action, [ValidateSet('Decoded','Original')]$Source,
          [string]$UninstallScript, $Parameters)
    $root = if ($Source -eq 'Decoded') { $Session.DecodedRoot } else { $Session.OriginalRoot }
    $entry = $Session.Setup
    $arguments = @{}
    if ($null -ne $Parameters) {
        if ($Parameters -isnot [pscustomobject] -and $Parameters -isnot [System.Collections.IDictionary]) {
            throw 'Parameters must be a JSON object with named scalar values.'
        }
        $names = if ($Parameters -is [System.Collections.IDictionary]) { $Parameters.Keys } else { $Parameters.PSObject.Properties.Name }
        foreach ($name in $names) {
            $value = $Parameters.$name
            if ($name -notmatch '^[A-Za-z][A-Za-z0-9_]*$' -or $value -isnot [ValueType] -and $value -isnot [string]) {
                throw "Unsupported parameter '$name'. Use a named string, number or boolean."
            }
            $arguments[$name] = $value
        }
    }
    if ($Session.Setup -eq 'Deploy-Application.exe' -and $arguments.Count) {
        throw 'Custom parameters require a PowerShell entry point.'
    }
    if ($Session.Setup -in 'Deploy-Application.exe','Invoke-AppDeployToolkit.ps1') {
        if ($arguments.ContainsKey('DeploymentType')) { throw 'DeploymentType is determined by the action.' }
        if ($Action -eq 'Uninstall') {
            $script = if ($Session.Setup -eq 'Deploy-Application.exe') { 'Deploy-Application.ps1' } else { $Session.Setup }
            $definition = Get-Command -Name ([WildcardPattern]::Escape((Resolve-SandboxPath $root $script))) -CommandType ExternalScript
            if (!$definition.Parameters.ContainsKey('DeploymentType')) { throw "$script does not declare DeploymentType." }
            $arguments.DeploymentType = 'Uninstall'
        }
    } elseif ($Action -eq 'Uninstall') {
        if ([IO.Path]::GetExtension($UninstallScript) -ne '.ps1') { throw 'Select a package-local PowerShell uninstall script.' }
        $entry = $UninstallScript
    }
    $path = Resolve-SandboxPath $root $entry
    if (![IO.File]::Exists($path)) { throw "Entry point not found in $Source sources: $path" }
    if ([IO.Path]::GetExtension($path) -ne '.ps1' -and $entry -ne 'Deploy-Application.exe') {
        throw "Unsupported entry point: $entry"
    }
    [pscustomobject]@{ Root = $root; Entry = $entry; Path = $path; Arguments = $arguments }
}

function Get-SandboxRunPath([guid]$RunId) { Join-Path $Runs $RunId.ToString() }

function ConvertTo-WindowsArgument([string]$Value) {
    if ($Value.Length -gt 0 -and $Value -notmatch '[\s"]') { return $Value }
    $builder = [Text.StringBuilder]::new('"')
    $slashes = 0
    foreach ($character in $Value.ToCharArray()) {
        if ($character -eq '\') { $slashes++; continue }
        if ($character -eq '"') {
            [void]$builder.Append(('\' * ($slashes * 2 + 1))).Append('"')
        } else {
            [void]$builder.Append(('\' * $slashes)).Append($character)
        }
        $slashes = 0
    }
    [void]$builder.Append(('\' * ($slashes * 2))).Append('"')
    $builder.ToString()
}

function ConvertTo-SandboxLiteral($Value) {
    # Required by the splat: the generic cast below would turn [bool]'False' into $true.
    if ($Value -is [bool]) { if ($Value) { return '$true' } else { return '$false' } }
    if ($Value -is [string]) { return "'" + ($Value -replace "['\u2018\u2019\u201A\u201B]", '$0$0') + "'" }
    "[$($Value.GetType().FullName)]" + (ConvertTo-SandboxLiteral ([Convert]::ToString($Value, [Globalization.CultureInfo]::InvariantCulture)))
}

function New-SandboxEntryCommand {
    param([Parameter(Mandatory)]$Operation, [Parameter(Mandatory)][ValidateSet('Install','Uninstall')]$Action)
    if ($Operation.Entry -eq 'Deploy-Application.exe') {
        $arguments = if ($Action -eq 'Uninstall') { '-DeploymentType Uninstall' } else { '' }
        return [pscustomobject]@{ FilePath = $Operation.Path; ArgumentList = $arguments }
    }
    if ($Operation.Entry -notlike '*.ps1') { throw 'Uninstall is available only through a supported PowerShell entry point.' }
    $splat = foreach ($name in $Operation.Arguments.Keys) {
        "$(ConvertTo-SandboxLiteral ([string]$name)) = $(ConvertTo-SandboxLiteral $Operation.Arguments[$name])"
    }
    # Matches the pre-Companion runner: an explicit exit or the last native exit code wins, otherwise success maps to 0.
    $bootstrap = @"
`$arguments = @{ $($splat -join '; ') }
try {
    & $(ConvertTo-SandboxLiteral $Operation.Path) @arguments
    `$succeeded = `$?
} catch {
    [Console]::Error.WriteLine((`$_ | Out-String))
    exit 1
}
if (`$null -ne `$LASTEXITCODE) { exit `$LASTEXITCODE }
if (`$succeeded) { exit 0 }
exit 1
"@
    # Windows PowerShell serializes redirected stderr for -EncodedCommand, even with -OutputFormat Text.
    $command = ConvertTo-WindowsArgument $bootstrap
    [pscustomobject]@{
        FilePath = $WindowsPowerShell
        ArgumentList = "-NoLogo -NoProfile -NonInteractive -OutputFormat Text -ExecutionPolicy Bypass -Command $command"
    }
}

function Stop-SandboxProcessTree {
    param([Parameter(Mandatory)][int]$ProcessId, [Parameter(Mandatory)][datetime]$StartTime)
    $processes = @(Get-CimInstance -ClassName Win32_Process -Property ProcessId,ParentProcessId,CreationDate -ErrorAction Stop)
    $root = $processes | Where-Object {
        $_.ProcessId -eq $ProcessId -and
        [Math]::Abs(($_.CreationDate.ToUniversalTime() - $StartTime.ToUniversalTime()).TotalMilliseconds) -lt 10
    } | Select-Object -First 1
    if (!$root) {
        throw 'The package process exited or its identity changed before its process tree could be stopped.'
    }
    $tree = [Collections.Generic.List[object]]::new()
    $tree.Add($root)
    for ($index = 0; $index -lt $tree.Count; $index++) {
        foreach ($candidate in $processes) {
            if ($candidate.ParentProcessId -eq $tree[$index].ProcessId -and
                $candidate.CreationDate -ge $tree[$index].CreationDate -and
                !@($tree | Where-Object ProcessId -eq $candidate.ProcessId).Count) {
                $tree.Add($candidate)
            }
        }
    }
    $handles = [Collections.Generic.List[object]]::new()
    try {
        foreach ($item in $tree) {
            try { $target = [Diagnostics.Process]::GetProcessById([int]$item.ProcessId) }
            catch [ArgumentException] {
                if ($item.ProcessId -eq $ProcessId) { throw 'The package process exited before its tree could be stopped.' }
                continue
            }
            try {
                if ([Math]::Abs(($target.StartTime.ToUniversalTime() - $item.CreationDate.ToUniversalTime()).TotalMilliseconds) -ge 10) {
                    $target.Dispose()
                    if ($item.ProcessId -eq $ProcessId) { throw 'The package process identity changed before it could be stopped.' }
                    continue
                }
                # Bind to this process before it can exit and its PID be reused.
                $null = $target.Handle
                $handles.Add($target)
            } catch {
                $target.Dispose()
                throw
            }
        }
        foreach ($target in $handles) {
            if (!$target.HasExited) { $target.Kill() }
        }
        foreach ($target in $handles) {
            if (!$target.WaitForExit(5000)) { throw "Process $($target.Id) did not exit after termination." }
        }
    } finally {
        foreach ($target in $handles) { $target.Dispose() }
    }
}

function Invoke-SandboxProcess {
    param([Parameter(Mandatory)][string]$FilePath, [string]$ArgumentList,
          [Parameter(Mandatory)][string]$WorkingDirectory, [Parameter(Mandatory)][string]$StdoutPath,
          [Parameter(Mandatory)][string]$StderrPath, [Parameter(Mandatory)][string]$StopPath,
          [TimeSpan]$DrainTimeout = [TimeSpan]::FromSeconds(5), [string]$CombinedLogPath)
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $FilePath
    $info.Arguments = $ArgumentList
    $info.WorkingDirectory = $WorkingDirectory
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $info
    $result = [pscustomobject]@{ ExitCode = $null; Cancelled = $false; Interrupted = $false
        CleanupUncertain = $false; Error = $null; OutputDetached = $false; CombinedLogError = $null }
    $started = $false
    $stdout = $null
    $stderr = $null
    try {
        $stdout = [IO.StreamWriter]::new($StdoutPath, $false, [Text.UTF8Encoding]::new($true))
        $stderr = [IO.StreamWriter]::new($StderrPath, $false, [Text.UTF8Encoding]::new($true))
        if (!$process.Start()) { throw 'Could not start the package entry point.' }
        $started = $true
        $startTime = $process.StartTime
        $streams = @(
            @{ Reader = $process.StandardOutput; Writer = $stdout; Label = 'stdout'; Task = $process.StandardOutput.ReadLineAsync() },
            @{ Reader = $process.StandardError; Writer = $stderr; Label = 'stderr'; Task = $process.StandardError.ReadLineAsync() }
        )
        $exited = $null
        while ($true) {
            $pending = [Threading.Tasks.Task[]]@($streams | Where-Object { $_.Task } | ForEach-Object { $_.Task })
            if ($pending.Count) { [void][Threading.Tasks.Task]::WaitAny($pending, 100) } else { [void]$process.WaitForExit(100) }
            foreach ($stream in $streams) {
                $wrote = $false
                $lines = 0
                $combined = [Text.StringBuilder]::new()
                while ($stream.Task -and $stream.Task.IsCompleted -and $lines -lt 128) {
                    $line = $stream.Task.GetAwaiter().GetResult()
                    if ($null -eq $line) { $stream.Task = $null; continue }
                    $stream.Writer.WriteLine($line)
                    if ($CombinedLogPath) { [void]$combined.Append('[').Append($stream.Label).Append('] ').AppendLine($line) }
                    $wrote = $true
                    $lines++
                    $stream.Task = $stream.Reader.ReadLineAsync()
                }
                if ($wrote) {
                    $stream.Writer.Flush()
                    if ($CombinedLogPath) {
                        try { Write-SandboxCombinedLog -Path $CombinedLogPath -Text $combined.ToString() }
                        catch {
                            $result.CombinedLogError = $_.Exception.Message
                            Write-Warning "Could not append to Companion log '$CombinedLogPath': $($result.CombinedLogError)"
                        }
                    }
                }
            }
            if (!$result.Cancelled -and [IO.File]::Exists($StopPath)) {
                $result.Cancelled = $true
                try { Stop-SandboxProcessTree $process.Id $startTime }
                catch {
                    $result.CleanupUncertain = $true
                    $result.Error = "Could not confirm the package process tree stopped: $($_.Exception.Message) Start a fresh Sandbox before another test."
                    $stderr.WriteLine($result.Error)
                    break
                }
            }
            if (!$process.HasExited) { continue }
            if (!($streams | Where-Object { $_.Task })) { break }
            if (!$exited) { $exited = [Diagnostics.Stopwatch]::StartNew() }
            elseif ($exited.Elapsed -ge $DrainTimeout) {
                # A child that inherited the output pipes (for example an app launched after setup) keeps them open.
                $result.OutputDetached = $true
                $stderr.WriteLine('Output capture stopped: the package process exited but a child process still holds its output.')
                break
            }
        }
        if (!$result.CleanupUncertain) {
            $process.WaitForExit()
            if (!$result.Cancelled) { $result.ExitCode = $process.ExitCode }
        }
        $result
    } catch {
        if (!$started) { throw }
        $result.Interrupted = $true
        $result.Error = "Package execution failed: $($_.Exception.Message) Start a fresh Sandbox before another test."
        try {
            if (!$startTime -or $process.HasExited) { throw 'The process tree can no longer be identified.' }
            Stop-SandboxProcessTree $process.Id $startTime
        } catch {
            $result.CleanupUncertain = $true
            $result.Error += " Could not confirm the process tree stopped: $($_.Exception.Message)"
        }
        $result
    } finally {
        if ($stdout) { $stdout.Dispose() }
        if ($stderr) { $stderr.Dispose() }
        $process.Dispose()
    }
}

function Test-SandboxAdministrator {
    ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-SandboxCombinedLog {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Text)
    $stream = $null
    for ($attempt = 0; $attempt -lt 40; $attempt++) {
        try {
            $stream = [IO.FileStream]::new($Path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::Write, [IO.FileShare]::Read)
            break
        } catch [IO.IOException] {
            $code = $_.Exception.HResult -band 0xFFFF
            if ($code -notin 32, 33 -or $attempt -eq 39) { throw }
            Start-Sleep -Milliseconds 50
        }
    }
    try {
        $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Text)
        $null = $stream.Seek(0, [IO.SeekOrigin]::End)
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
    } finally { if ($stream) { $stream.Dispose() } }
}

function Write-SandboxOperationLog {
    param([string]$Path, [string]$Message)
    try {
        $line = '{0} {1}' -f [datetime]::UtcNow.ToString('o'), $Message
        [IO.File]::AppendAllText($Path, $line + "`r`n", [Text.UTF8Encoding]::new($false))
    } catch {
        Write-Warning "Could not write operation log '$Path': $($_.Exception.Message)"
    }
    $combined = Join-Path ([IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName($Path))) 'Companion.log'
    try {
        $line = '{0} {1}' -f [datetime]::UtcNow.ToString('o'), $Message
        Write-SandboxCombinedLog -Path $combined -Text ($line + "`r`n")
    } catch {
        Write-Warning "Could not append to Companion log '$combined': $($_.Exception.Message)"
    }
}

function Start-SandboxOperation {
    param([Parameter(Mandatory)][ValidateSet('Install','Uninstall')]$Action,
          [Parameter(Mandatory)][ValidateSet('Decoded','Original')]$Source,
          [string]$UninstallScript, $Parameters, [switch]$Initial)
    $s = Get-SandboxSession
    if ((!$Initial -and $s.Stage -ne 'Ready') -or ($Initial -and
        ($s.Stage -ne 'Scheduling' -or $Action -ne 'Install' -or $Source -ne 'Decoded'))) {
        throw "Cannot start while session is $($s.Stage)."
    }
    try {
        if ($s.Identity -eq 'SYSTEM' -and !(Test-SandboxAdministrator)) {
            throw [UnauthorizedAccessException]::new('Administrator approval is required to schedule this SYSTEM operation.')
        }
        $operation = Resolve-SandboxOperation $s $Action $Source $UninstallScript $Parameters
    } catch {
        if ($Initial) {
            $s.Stage = 'Ready'
            Write-SandboxJson $SessionPath $s
        }
        throw
    }
    $id = [guid]::NewGuid()
    $dir = Get-SandboxRunPath $id
    $gate = Join-Path $Runs 'Active.json'
    $claim = Join-Path $Runs "$id.claim"
    Write-SandboxJson $claim $id.ToString()
    try { [IO.File]::Move($claim, $gate) }
    catch [IO.IOException] {
        if ([IO.File]::Exists($gate)) { throw 'Another operation is active or interrupted. Inspect its result before retrying.' }
        throw
    } finally { [IO.File]::Delete($claim) }
    try {
        $null = [IO.Directory]::CreateDirectory($dir)
        $request = [ordered]@{ SchemaVersion = 1; SessionId = $s.SessionId; RunId = $id.ToString(); Action = $Action
            Source = $Source; UninstallScript = $UninstallScript; Parameters = $Parameters; Identity = $s.Identity
            Initial = $Initial.IsPresent; Submitted = [datetime]::UtcNow.ToString('o') }
        Write-SandboxJson "$dir\request.json" $request
        Write-SandboxJson "$dir\status.json" @{ Stage = 'Scheduled' }
        Write-SandboxOperationLog "$dir\operation.log" "Scheduled: run=$id action=$Action source=$Source entry=$($operation.Entry) identity=$($s.Identity) initial=$($Initial.IsPresent)"
        $worker = Join-Path $PSScriptRoot 'Invoke-SandboxOperation.ps1'
        $argsLine = "-NoLogo -NoProfile -ExecutionPolicy Bypass -File `"$worker`" -RunId $id"
        if ($Initial -or $s.Identity -eq 'SYSTEM') {
            $task = New-ScheduledTaskAction -Execute $WindowsPowerShell -Argument $argsLine
            $principal = if ($s.Identity -eq 'SYSTEM') {
                New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount
            } else {
                New-ScheduledTaskPrincipal -UserId $s.UserSid -LogonType Interactive
            }
            $name = "IntuneAppSandbox-$id"
            $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::FromMinutes(65)) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
            Register-ScheduledTask -TaskName $name -Action $task -Principal $principal -Settings $settings -ErrorAction Stop | Out-Null
            Start-ScheduledTask -TaskName $name -ErrorAction Stop
        } else {
            Start-Process $WindowsPowerShell -ArgumentList $argsLine -WindowStyle Hidden -ErrorAction Stop
        }
    } catch {
        if ([IO.Directory]::Exists($dir)) {
            Write-SandboxOperationLog "$dir\operation.log" "Scheduling failed: $($_.Exception.Message)"
            Write-SandboxJson "$dir\result.json" @{
                SchemaVersion = 1; SessionId = $s.SessionId; RunId = $id.ToString()
                Action = $Action; Source = $Source; Stage = 'Failed'
                Error = $_.Exception.Message; ExitCode = $null
                Completed = [datetime]::UtcNow.ToString('o')
            }
        }
        if ($Initial) {
            $s.Stage = 'Ready'
            $s.LastRunId = $id.ToString()
            Write-SandboxJson $SessionPath $s
        }
        [IO.File]::Delete($gate)
        throw
    }
    $id.ToString()
}

function Get-SandboxOperation([guid]$RunId) {
    $dir = Get-SandboxRunPath $RunId
    if ([IO.File]::Exists("$dir\result.json")) {
        $result = Read-SandboxJson "$dir\result.json"
        $statusPath = "$dir\status.json"
        if ([IO.File]::Exists($statusPath)) {
            $status = Read-SandboxJson $statusPath
            if ($status.Stage -eq 'Running') {
                $worker = Get-Process -Id $status.WorkerPid -ErrorAction SilentlyContinue
                if ($worker -and $worker.StartTime.ToUniversalTime().Ticks.ToString() -eq $status.WorkerStart) {
                    return $status
                }
            }
        }
        $gate = Join-Path $Runs 'Active.json'
        if ([IO.File]::Exists($gate) -and (Read-SandboxJson $gate) -eq $RunId.ToString()) {
            $session = Read-SandboxJson $SessionPath
            $session.Stage = if ($result.Stage -eq 'Interrupted') { 'Interrupted' } else { 'Ready' }
            $session.LastRunId = $RunId.ToString()
            Write-SandboxJson $SessionPath $session
            if (!$result.CleanupUncertain) { [IO.File]::Delete($gate) }
        }
        return $result
    }
    if (![IO.File]::Exists("$dir\status.json")) { return [pscustomobject]@{ Stage = 'Scheduling' } }
    $status = Read-SandboxJson "$dir\status.json"
    if ($status.Stage -eq 'Running') {
        $process = Get-Process -Id $status.WorkerPid -ErrorAction SilentlyContinue
        if (!$process -or $process.StartTime.ToUniversalTime().Ticks.ToString() -ne $status.WorkerStart) {
            return [pscustomobject]@{ Stage = 'Interrupted'; Error = 'Worker exited without a result. Start a fresh Sandbox.' }
        }
    } elseif ($status.Stage -eq 'Scheduled' -and [IO.File]::GetLastWriteTimeUtc("$dir\status.json") -lt [datetime]::UtcNow.AddMinutes(-2)) {
        return [pscustomobject]@{ Stage = 'Unknown'; Error = 'Worker did not report startup. Start a fresh Sandbox.' }
    }
    $status
}

function Stop-SandboxOperation([guid]$RunId) {
    $null = Get-SandboxSession
    if ((Read-SandboxJson "$Runs\Active.json") -ne $RunId.ToString()) { throw 'This operation is no longer active.' }
    $dir = Get-SandboxRunPath $RunId
    [IO.File]::WriteAllText("$dir\stop.request", 'Stop requested')
    Write-SandboxOperationLog "$dir\stop.log" 'Stop requested; package changes are not rolled back.'
}

function Send-SandboxToast([string]$Message) {
    try {
        $app = Split-Path $PSScriptRoot
        . (Join-Path $app 'New-ToastNotification.ps1')
        New-ToastNotification -XmlPath "$app\toast.xml" -Title 'Intune App Sandbox' -Body $Message
    } catch { Write-Warning "Toast unavailable: $_" }
}

function Request-SandboxLogSync {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [ValidateRange(0, 60)][int]$TimeoutSeconds = 5,
        [ValidatePattern('^(Global|Local)\\[\w.-]+$')][string]$EventPrefix = 'Global\IntuneAppSandboxLogSync'
    )
    $flush = $null
    $flushed = $null
    try {
        if (![Threading.EventWaitHandle]::TryOpenExisting("$EventPrefix-Flush", [ref]$flush) -or
            ![Threading.EventWaitHandle]::TryOpenExisting("$EventPrefix-Flushed", [ref]$flushed)) {
            return $false
        }
        $null = $flushed.Reset()
        $null = $flush.Set()
        return $flushed.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds))
    } catch {
        Write-Verbose "Log sync flush request failed: $($_.Exception.Message)"
        return $false
    } finally {
        if ($flush) { $flush.Dispose() }
        if ($flushed) { $flushed.Dispose() }
    }
}

Export-ModuleMember -Function Write-SandboxJson, Read-SandboxJson, Resolve-SandboxPath, Resolve-SandboxOperation,
    Get-SandboxSession, Get-SandboxRunPath, ConvertTo-WindowsArgument, Test-SandboxAdministrator,
    New-SandboxEntryCommand, Invoke-SandboxProcess, Stop-SandboxProcessTree,
    Start-SandboxOperation, Get-SandboxOperation, Stop-SandboxOperation, Send-SandboxToast, Request-SandboxLogSync,
    Write-SandboxOperationLog, Write-SandboxCombinedLog
