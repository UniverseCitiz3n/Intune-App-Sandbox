function New-PreLogonScriptContent {
    <#
    .SYNOPSIS
        Generates the pre-logon script content for sandbox initialization.
    .DESCRIPTION
        Creates the PowerShell script that loads the toast helper, runs the main
        logon script, and writes a desktop transcript only when startup fails.
    .PARAMETER SandboxDesktopPath
        The sandbox desktop path (e.g., C:\Users\WDAGUtilityAccount\Desktop).
    .PARAMETER PackageFolderName
        The name of the package folder for the logon script filename.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SandboxDesktopPath,

        [Parameter(Mandatory)]
        [string]$PackageFolderName
    )

    $DesktopLiteral = $SandboxDesktopPath.Replace("'", "''")
    $LogonScriptLiteral = "${PackageFolderName}_LogonCommand.ps1".Replace("'", "''")

    @"
`$ErrorActionPreference = 'Stop'
`$DesktopLogPath = Join-Path '$DesktopLiteral' 'Intune-App-Sandbox-startup.log'
`$StartupHasError = `$false
`$TranscriptStarted = `$false
try {
    `$TranscriptPath = Join-Path ([IO.Path]::GetTempPath()) ('Intune-App-Sandbox-startup-{0}.log' -f [guid]::NewGuid().ToString('N'))
    Start-Transcript -LiteralPath `$TranscriptPath -NoClobber | Out-Null
    if (!(Test-Path -LiteralPath `$TranscriptPath -PathType Leaf)) {
        Stop-Transcript | Out-Null
        throw "The startup transcript was not created: `$TranscriptPath"
    }
    `$TranscriptStarted = `$true
    . (Join-Path `$PSScriptRoot 'New-ToastNotification.ps1')
    & (Join-Path `$PSScriptRoot '$LogonScriptLiteral') -StartupHasError ([ref]`$StartupHasError)
}
catch {
    `$StartupHasError = `$true
    `$StartupError = `$_
    Write-Error -ErrorRecord `$StartupError -ErrorAction Continue
    if (!`$TranscriptStarted) {
        `$StartupError | Format-List * -Force | Out-String | Set-Content -LiteralPath `$DesktopLogPath -Encoding UTF8 -Force
    }
    throw
}
finally {
    if (`$TranscriptStarted) {
        Stop-Transcript | Out-Null
        if (`$StartupHasError) {
            Move-Item -LiteralPath `$TranscriptPath -Destination `$DesktopLogPath -Force
        } else {
            Remove-Item -LiteralPath `$TranscriptPath -Force
        }
    }
}
"@
}
