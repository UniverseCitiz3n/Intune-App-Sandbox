function New-LogonScriptContent {
    <#
    .SYNOPSIS
        Generates the Sandbox package preparation and initial-install script.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Params)

    $ToastNotificationPath = $Params.ToastNotificationPath
    $ToastTitle = $Params.ToastTitle
    $SandboxTempFolder = $Params.SandboxTempFolder
    $FullStartupPath = $Params.FullStartupPath
    $SandboxDesktopPath = $Params.SandboxDesktopPath
    $FileName = $Params.FileName
    $FileNameZIP = $Params.FileNameZIP
    $FileNameRun = $Params.FileNameRun
    $PackageFolderName = $Params.PackageFolderName
    $SessionContextPath = $Params.SessionContextPath
        $Quote = { param([string]$Value) "'" + $Value.Replace("'","''") + "'" }
        $ToastXmlLiteral = & $Quote "$ToastNotificationPath\toast.xml"
        $ToastTitleLiteral = & $Quote $ToastTitle
        $TempFolderLiteral = & $Quote $SandboxTempFolder
        $ZipFilenameLiteral = & $Quote $FileNameZIP
        $StartupPathLiteral = & $Quote $FullStartupPath.Trim('"')
        $InitializerLiteral = & $Quote "$SandboxDesktopPath\bin\Initialize-SandboxCompanion.ps1"
        $ContextPathLiteral = & $Quote "$SandboxDesktopPath\bin\$SessionContextPath"
        $DecoderLiteral = & $Quote "$SandboxDesktopPath\bin\IntuneWinAppUtilDecoder.exe"
        $DecoderArgumentLiteral = & $Quote "`"$SandboxTempFolder\$FileName`" /s"
        $DecodedArchiveLiteral = & $Quote "$SandboxTempFolder\$FileName.decoded"
        $ZipArchiveLiteral = & $Quote "$SandboxTempFolder\$FileNameZIP"
        $SetupFilenameLiteral = & $Quote $FileNameRun
        $FallbackRunnerPathLiteral = & $Quote "$SandboxTempFolder\$PackageFolderName-TaskRunner.ps1"
        $FallbackEntryPathLiteral = & $Quote "$SandboxTempFolder\$FileNameRun"
        $FallbackResultPathLiteral = & $Quote "$SandboxDesktopPath\$PackageFolderName"
        $FallbackPowerShellLiteral = & $Quote "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        $CompanionLauncherLiteral = & $Quote "$env:ProgramData\IntuneAppSandbox\App\Companion\Start-Companion.ps1"
        $LogSyncRegistrarLiteral = & $Quote "$SandboxDesktopPath\bin\Register-SandboxLogSync.ps1"
        $LogSyncPackageRootLiteral = & $Quote "$SandboxDesktopPath\$PackageFolderName"
        $ScheduledTaskUser = if ($Params.RunAsUser) { 'WDAGUtilityAccount' } else { 'SYSTEM' }
        $UseExecutableLiteral = if ($FileNameRun -eq 'Deploy-Application.exe') { '$true' } else { '$false' }
        $FallbackRunnerContent = @"
    `$ErrorActionPreference = 'Stop'
    `$RunPath = $FallbackEntryPathLiteral
    `$ResultFolder = $FallbackResultPathLiteral
    `$PowerShellPath = $FallbackPowerShellLiteral
    `$UseExecutable = $UseExecutableLiteral
    `$ExitCode = 1
    try {
        if (`$UseExecutable) {
            `$Process = Start-Process -FilePath `$RunPath -WorkingDirectory (Split-Path `$RunPath) -PassThru -Wait -ErrorAction Stop
        } else {
            `$EntryLiteral = "'" + (`$RunPath -replace "['\u2018\u2019\u201A\u201B]", '`$0`$0') + "'"
            `$Bootstrap = "try { & `$EntryLiteral; ```$succeeded = ```$? } catch { [Console]::Error.WriteLine((```$_ | Out-String)); exit 1 }``r``n" +
                'if (`$null -ne `$LASTEXITCODE) { exit `$LASTEXITCODE }; if (`$succeeded) { exit 0 }; exit 1'
            `$Encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes(`$Bootstrap))
            `$Arguments = '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + `$Encoded
            `$Process = Start-Process -FilePath `$PowerShellPath -ArgumentList `$Arguments -WorkingDirectory (Split-Path `$RunPath) -PassThru -Wait -ErrorAction Stop
        }
        `$ExitCode = `$Process.ExitCode
    } catch {
        Write-Error "Installer execution failed: `$_" -ErrorAction Continue
    }
    # Ask the log sync task to copy the final installer log lines before the result is published.
    `$LogSyncFlush = `$null
    `$LogSyncFlushed = `$null
    try {
        if ([Threading.EventWaitHandle]::TryOpenExisting('Global\IntuneAppSandboxLogSync-Flush', [ref]`$LogSyncFlush) -and
            [Threading.EventWaitHandle]::TryOpenExisting('Global\IntuneAppSandboxLogSync-Flushed', [ref]`$LogSyncFlushed)) {
            `$null = `$LogSyncFlushed.Reset()
            `$null = `$LogSyncFlush.Set()
            `$null = `$LogSyncFlushed.WaitOne(5000)
        }
    } catch {
        Write-Warning "Log sync flush request failed: `$(`$_.Exception.Message)" -WarningAction Continue
    } finally {
        if (`$LogSyncFlush) { `$LogSyncFlush.Dispose() }
        if (`$LogSyncFlushed) { `$LogSyncFlushed.Dispose() }
    }
    New-Item -Path (Join-Path '$SandboxTempFolder' "`$ExitCode.code") -ItemType File -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path '$SandboxTempFolder' "`$ExitCode.code") -Destination `$ResultFolder -Force
    Get-ItemProperty -Path HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*,HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*,HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*,HKCU:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\* -ErrorAction SilentlyContinue |
        Where-Object DisplayName |
        Select-Object DisplayName,DisplayVersion,UninstallString,InstallDate |
        Sort-Object DisplayName |
        Export-Csv -LiteralPath (Join-Path `$ResultFolder 'detection.csv') -NoTypeInformation -Force
    exit `$ExitCode
"@
        $FallbackRunnerContentLiteral = & $Quote $FallbackRunnerContent

    $GeneratedScript = @"
param([ref]`$StartupHasError)

`$ErrorActionPreference = 'Stop'
    New-ToastNotification -XmlPath $ToastXmlLiteral -Title $ToastTitleLiteral -Body 'Preparing Sandbox Companion and decoding package'

    if (!(Test-Path -LiteralPath $TempFolderLiteral -PathType Container)) {
        New-Item -Path $TempFolderLiteral -ItemType Directory -Force | Out-Null
    }
    try {
        `$null = & $LogSyncRegistrarLiteral -PackageRoot $LogSyncPackageRootLiteral -UserTemp `$env:TEMP -DecodedRoot $TempFolderLiteral
    } catch {
        if (`$null -ne `$StartupHasError) { `$StartupHasError.Value = `$true }
        Write-Warning "Log streaming is unavailable: `$(`$_.Exception.Message). Continuing without real-time log copies." -WarningAction Continue
        [IO.File]::AppendAllText((Join-Path $TempFolderLiteral 'LogSyncStartup.log'), "`$([DateTime]::UtcNow.ToString('o')) Log streaming unavailable: `$_`r`n")
    }
    `$Initializer = $InitializerLiteral
    `$ContextPath = $ContextPathLiteral
    `$CompanionReady = `$true
    try {
        & `$Initializer -ContextPath `$ContextPath
    } catch {
        `$CompanionReady = `$false
        if (`$null -ne `$StartupHasError) { `$StartupHasError.Value = `$true }
        Write-Warning "Companion provisioning failed: `$(`$_.Exception.Message). Continuing with the initial installation." -WarningAction Continue
        [IO.File]::AppendAllText((Join-Path $TempFolderLiteral 'CompanionProvisioning.log'), "`$([DateTime]::UtcNow.ToString('o')) Companion unavailable: `$_`r`n")
    }

    Copy-Item -LiteralPath $StartupPathLiteral -Destination $TempFolderLiteral -Force
    `$Decoder = Start-Process -FilePath $DecoderLiteral -ArgumentList $DecoderArgumentLiteral -NoNewWindow -PassThru -Wait
if (`$Decoder.ExitCode -ne 0) { throw "IntuneWinAppUtilDecoder.exe failed with exit code `$(`$Decoder.ExitCode)." }

    `$DecodedArchive = $DecodedArchiveLiteral
if (!(Test-Path -LiteralPath `$DecodedArchive -PathType Leaf)) { throw "Decoded archive was not created: `$DecodedArchive" }
    Rename-Item -LiteralPath `$DecodedArchive -NewName $ZipFilenameLiteral -Force
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($ZipArchiveLiteral, $TempFolderLiteral)
    Remove-Item -LiteralPath $ZipArchiveLiteral -Force

`$ModulePath = Join-Path `$env:ProgramData 'IntuneAppSandbox\App\Runtime\SandboxOperations.psm1'
`$SessionPath = Join-Path `$env:ProgramData 'IntuneAppSandbox\State\Session.json'
if (`$CompanionReady) {
    Import-Module -Name `$ModulePath -Force
    `$Session = Read-SandboxJson `$SessionPath
    `$SetupPath = Resolve-SandboxPath `$Session.DecodedRoot $SetupFilenameLiteral
} else {
    `$SetupPath = Join-Path $TempFolderLiteral $SetupFilenameLiteral
}
if (!(Test-Path -LiteralPath `$SetupPath -PathType Leaf)) {
    throw "Decoded setup entry point not found: `$SetupPath"
}
    if (`$CompanionReady) {
        `$Session.Stage = 'Scheduling'
        Write-SandboxJson `$SessionPath `$Session
        `$null = Start-SandboxOperation -Action Install -Source Decoded -Initial
        `$CompanionLauncher = $CompanionLauncherLiteral
        `$CompanionArguments = '-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "' + `$CompanionLauncher + '" -SessionPath "' + `$SessionPath + '"'
        Start-Process -FilePath $FallbackPowerShellLiteral -ArgumentList `$CompanionArguments -WindowStyle Hidden -ErrorAction Stop
        New-ToastNotification -XmlPath $ToastXmlLiteral -Title $ToastTitleLiteral -Body 'Companion is ready; initial installation is running'
    } else {
        `$TaskRunnerPath = $FallbackRunnerPathLiteral
        Set-Content -LiteralPath `$TaskRunnerPath -Value $FallbackRunnerContentLiteral -Encoding UTF8 -Force
        `$TaskActionArgument = '-NoProfile -ExecutionPolicy Bypass -File "' + `$TaskRunnerPath + '"'
        `$TaskAction = New-ScheduledTaskAction -Execute $FallbackPowerShellLiteral -Argument `$TaskActionArgument
        `$TaskTrigger = New-ScheduledTaskTrigger -Once -At `$(Get-Date).AddSeconds(10)
        `$TaskPrincipal = if ('$ScheduledTaskUser' -eq 'SYSTEM') {
            New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount
        } else {
            New-ScheduledTaskPrincipal -UserId 'WDAGUtilityAccount' -LogonType Interactive
        }
        `$TaskSettings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::FromHours(1)) -AllowStartIfOnBatteries
        Register-ScheduledTask -TaskName 'Install App' -Action `$TaskAction -Trigger `$TaskTrigger -Principal `$TaskPrincipal -Settings `$TaskSettings -Force | Out-Null
        Start-ScheduledTask -TaskName 'Install App'
        New-ToastNotification -XmlPath $ToastXmlLiteral -Title $ToastTitleLiteral -Body 'Companion unavailable; continuing with the initial installation'
    }
"@
    return $GeneratedScript
}
