[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ConfigPath,
    [ValidateRange(50, 60000)][int]$PollMilliseconds = 1000,
    [ValidateRange(1, 3600)][int]$RescanSeconds = 5,
    [ValidateRange(0, [int]::MaxValue)][int]$MaxCycles = 0,
    [ValidatePattern('^(Global|Local)\\[\w.-]+$')][string]$EventPrefix = 'Global\IntuneAppSandboxLogSync'
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'SandboxLogSync.psm1') -Force

$config = Read-SandboxLogSyncConfig -Path $ConfigPath
$log = $config.LogPath
$mutex = [Threading.Mutex]::new($false, "$EventPrefix-Instance")
$owned = $false
try {
    $owned = $mutex.WaitOne(0)
} catch {
    for ($inner = $_.Exception; $inner; $inner = $inner.InnerException) {
        if ($inner -is [Threading.AbandonedMutexException]) { $owned = $true; break }
    }
    if (!$owned) { throw }
}
if (!$owned) {
    Write-SandboxLogSyncEvent -LogPath $log -Message 'Another log sync instance is already running; this instance exits.'
    $mutex.Dispose()
    exit 0
}

$flush = $null
$flushed = $null
$stopRequested = [Threading.ManualResetEvent]::new($false)
$stopped = [Threading.ManualResetEvent]::new($false)
$state = $null
$sources = @()
try {
    $flush = New-SandboxLogSyncSignal -Name "$EventPrefix-Flush" -Mode AutoReset
    $flushed = New-SandboxLogSyncSignal -Name "$EventPrefix-Flushed" -Mode ManualReset
    $null = Register-SandboxLogSyncShutdown -StopRequested $stopRequested -Stopped $stopped -WaitMilliseconds 2500
    $sources = @(Get-SandboxLogSyncSource -Config $config)
    $state = Read-SandboxLogSyncState -Path $config.StatePath -DestinationRoot $config.DestinationRoot
    Write-SandboxLogSyncEvent -LogPath $log -Message "Log sync started (PID $PID). Copying $($sources.Count) source folder(s) to $($config.DestinationRoot)."
    $cycleArgs = @{ State = $state; Sources = $sources; DestinationRoot = $config.DestinationRoot; LogPath = $log }

    $rescanClock = $null
    $saveClock = [Diagnostics.Stopwatch]::StartNew()
    $unsaved = $false
    # Start with an immediate cycle instead of waiting for the first poll interval.
    $pending = $true
    $cycles = 0
    while ($true) {
        $flushRequested = $false
        if ($pending) {
            if ($stopRequested.WaitOne(0)) { break }
            $flushRequested = $flush.WaitOne(0)
        } else {
            $signal = [Threading.WaitHandle]::WaitAny([Threading.WaitHandle[]]@($flush, $stopRequested), $PollMilliseconds)
            if ($signal -eq 1) { break }
            $flushRequested = $signal -eq 0
        }

        $rescan = $flushRequested -or $null -eq $rescanClock -or $rescanClock.Elapsed.TotalSeconds -ge $RescanSeconds
        if ($rescan) { $rescanClock = [Diagnostics.Stopwatch]::StartNew() }
        try {
            if ($flushRequested) {
                $deadline = [Diagnostics.Stopwatch]::StartNew()
                $first = $true
                do {
                    $result = Invoke-SandboxLogSyncCycle @cycleArgs -Rescan:$first -Force -TimeLimitMilliseconds 1000
                    $first = $false
                } while ($result.Pending -and $deadline.ElapsedMilliseconds -lt 3000)
                $pending = $result.Pending
                Save-SandboxLogSyncState -State $state -Path $config.StatePath
                Write-SandboxLogSyncManifest -State $state -Config $config
                $unsaved = $false
                $saveClock.Restart()
            } else {
                $result = Invoke-SandboxLogSyncCycle @cycleArgs -Rescan:$rescan
                $pending = $result.Pending
                if ($result.Copied -gt 0) { $unsaved = $true }
                if ($result.Changed -or ($unsaved -and $saveClock.Elapsed.TotalSeconds -ge 5)) {
                    Save-SandboxLogSyncState -State $state -Path $config.StatePath
                    Write-SandboxLogSyncManifest -State $state -Config $config
                    $unsaved = $false
                    $saveClock.Restart()
                }
            }
        } catch {
            $pending = $false
            Write-SandboxLogSyncEvent -LogPath $log -Level Error -Message "Log sync cycle failed: $($_.Exception.Message)"
        } finally {
            if ($flushRequested) { $null = $flushed.Set() }
        }

        $cycles++
        if ($MaxCycles -gt 0 -and $cycles -ge $MaxCycles) { break }
    }
} catch {
    Write-SandboxLogSyncEvent -LogPath $log -Level Error -Message "Log sync stopped after an error: $($_.Exception.Message)"
    throw
} finally {
    try {
        Write-SandboxLogSyncEvent -LogPath $log -Message 'Log sync is stopping; copying final changes.'
        if ($null -ne $state) {
            $null = Invoke-SandboxLogSyncCycle -State $state -Sources $sources -DestinationRoot $config.DestinationRoot -LogPath $log -Rescan -Force -TimeLimitMilliseconds 1500
            Save-SandboxLogSyncState -State $state -Path $config.StatePath
            Write-SandboxLogSyncManifest -State $state -Config $config
        }
    } catch {
        Write-SandboxLogSyncEvent -LogPath $log -Level Error -Message "The final log sync failed: $($_.Exception.Message)"
    } finally {
        $null = $stopped.Set()
        $mutex.ReleaseMutex()
        foreach ($handle in @($flush, $flushed, $mutex)) { if ($null -ne $handle) { $handle.Dispose() } }
    }
}
