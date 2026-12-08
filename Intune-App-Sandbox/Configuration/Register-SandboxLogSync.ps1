[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PackageRoot,
    [string]$UserTemp,
    [string]$DecodedRoot = 'C:\Temp',
    [string]$InstallRoot = (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'IntuneAppSandbox\LogSync'),
    [ValidatePattern('^[\w .-]+$')][string]$TaskName = 'IntuneAppSandbox-LogSync'
)

$ErrorActionPreference = 'Stop'

foreach ($path in @($PackageRoot, $InstallRoot, $UserTemp, $DecodedRoot)) {
    if (![string]::IsNullOrWhiteSpace($path) -and $path.Contains('"')) { throw "Log sync paths cannot contain quotation marks: $path" }
}
if (!(Test-Path -LiteralPath $PackageRoot -PathType Container)) { throw "The package folder was not found: $PackageRoot" }
$PackageRoot = (Resolve-Path -LiteralPath $PackageRoot).ProviderPath
$InstallRoot = [IO.Path]::GetFullPath($InstallRoot)

$runtime = Join-Path $PSScriptRoot 'Runtime'
$null = [IO.Directory]::CreateDirectory($InstallRoot)
foreach ($name in 'SandboxLogSync.psm1', 'Start-SandboxLogSync.ps1') {
    $source = Join-Path $runtime $name
    $target = Join-Path $InstallRoot $name
    Copy-Item -LiteralPath $source -Destination $target -Force
    if ((Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash) {
        throw "The log sync runtime file could not be staged: $target"
    }
}

try { Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop } catch { Write-Verbose "No running log sync task was stopped: $($_.Exception.Message)" }
$configPath = Join-Path $InstallRoot 'config.json'
foreach ($name in 'state.json', 'LogSync.log', 'config.json') {
    $stale = Join-Path $InstallRoot $name
    if ([IO.File]::Exists($stale)) {
        try { [IO.File]::Delete($stale) } catch { Write-Verbose "The previous log sync file could not be removed: $($_.Exception.Message)" }
    }
}

$sessionId = [guid]::NewGuid().ToString()
$destination = Join-Path $PackageRoot ('Test artefacts\IntuneAppSandboxLogs\{0}_{1}' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $sessionId.Substring(0, 8))
$null = [IO.Directory]::CreateDirectory($destination)
$config = [ordered]@{
    SchemaVersion   = 1
    SessionId       = $sessionId
    DestinationRoot = $destination
    StatePath       = Join-Path $InstallRoot 'state.json'
    LogPath         = Join-Path $InstallRoot 'LogSync.log'
    InstallRoot     = $InstallRoot
    DecodedRoot     = $DecodedRoot
    OriginalRoot    = $PackageRoot
    UserTemp        = $UserTemp
    Created         = [datetime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
}
[IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json), [Text.UTF8Encoding]::new($false))

$powershell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$entry = Join-Path $InstallRoot 'Start-SandboxLogSync.ps1'
$arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -ConfigPath "{1}"' -f $entry, $configPath
$mode = 'ScheduledTask'
$taskError = $null
try {
    $action = New-ScheduledTaskAction -Execute $powershell -Argument $arguments -WorkingDirectory $InstallRoot
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 3 -RestartInterval ([TimeSpan]::FromMinutes(1)) `
        -MultipleInstances IgnoreNew -Priority 7 -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal -Settings $settings -Force -ErrorAction Stop | Out-Null
    Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
} catch {
    $taskError = $_.Exception.Message
    Write-Warning "The log sync task could not be started as SYSTEM ($taskError). Starting it in the current session instead."
    Start-Process -FilePath $powershell -ArgumentList $arguments -WorkingDirectory $InstallRoot -WindowStyle Hidden | Out-Null
    $mode = 'Process'
}

[pscustomobject]@{
    Mode            = $mode
    DestinationRoot = $destination
    ConfigPath      = $configPath
    TaskName        = $TaskName
    SessionId       = $sessionId
    TaskError       = $taskError
}
