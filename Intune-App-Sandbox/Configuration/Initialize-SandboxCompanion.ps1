param([Parameter(Mandatory)][string]$ContextPath)

$ErrorActionPreference = 'Stop'
$guestRoot = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'IntuneAppSandbox'
$appRoot = Join-Path $guestRoot 'App'
$stateRoot = Join-Path $guestRoot 'State'
$runRoot = Join-Path $guestRoot 'Runs'
$logRoot = Join-Path $guestRoot 'Logs'
foreach ($directory in @($appRoot,$stateRoot,$runRoot,$logRoot)) {
    $null = [IO.Directory]::CreateDirectory($directory)
}
$logPath = Join-Path $logRoot 'Provisioning.log'
try {
    $context = [IO.File]::ReadAllText($ContextPath) | ConvertFrom-Json -ErrorAction Stop
    if ($context.SchemaVersion -ne 1 -or [string]::IsNullOrWhiteSpace($context.PackageFolder) -or
        $context.PackageFolder -match '[\\/:*?"<>|\x00-\x1f]' -or $context.PackageFolder -match '[. ]$' -or
        $context.PackageFolder -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)' -or
        $context.PackageFolder -in '.', '..', 'bin' -or
        $context.Identity -notin 'SYSTEM','WDAGUtilityAccount' -or
        $context.Setup -notmatch '^(Deploy-Application\.exe|Invoke-AppDeployToolkit\.ps1|[^\\/:*?"<>|]+\.ps1)$') {
        throw 'The package context is invalid.'
    }
    $desktop = [Environment]::GetFolderPath('Desktop')
    $originalRoot = Join-Path $desktop $context.PackageFolder
    $payload = $PSScriptRoot
    foreach ($relative in @('Companion\Start-Companion.ps1','Companion\MainWindow.xaml',
            'Runtime\SandboxOperations.psm1','Runtime\Invoke-SandboxOperation.ps1',
            'sandbox.ico','New-ToastNotification.ps1','toast.xml')) {
        $source = Join-Path $payload $relative
        if (!(Test-Path -LiteralPath $source -PathType Leaf)) { throw "Required Companion file is missing: $relative" }
        $destination = Join-Path $appRoot $relative
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
        Copy-Item -LiteralPath $source -Destination $destination -Force
        if (!(Test-Path -LiteralPath $destination -PathType Leaf)) { throw "Companion file was not staged: $relative" }
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $session = [ordered]@{
        SchemaVersion = 1; SessionId = [guid]::NewGuid().ToString()
        Machine = [Environment]::MachineName
        MachineGuid = (Get-ItemPropertyValue 'HKLM:\SOFTWARE\Microsoft\Cryptography' MachineGuid)
        UserSid = $identity.User.Value
        ProductVersion = $context.ProductVersion
        PackageFolder = $context.PackageFolder
        Setup = $context.Setup
        Identity = $context.Identity
        DecodedRoot = 'C:\Temp'
        OriginalRoot = $originalRoot
        Stage = 'Provisioning'
        LastRunId = $null
        Created = [datetime]::UtcNow.ToString('o')
    }
    Import-Module (Join-Path $appRoot 'Runtime\SandboxOperations.psm1') -Force
    Write-SandboxJson (Join-Path $stateRoot 'Session.json') $session
    $powershell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $startScript = Join-Path $appRoot 'Companion\Start-Companion.ps1'
    $sessionPath = Join-Path $stateRoot 'Session.json'
    $shortcutPath = Join-Path $desktop 'Intune App Sandbox.lnk'
    $command = "`$scriptPath = '$($startScript.Replace("'","''"))'; `$contextPath = '$($sessionPath.Replace("'","''"))'; if (Test-Path -LiteralPath `$scriptPath) { & `$scriptPath -SessionPath `$contextPath } else { (New-Object -ComObject WScript.Shell).Popup('Intune App Sandbox files are missing. Restage and start a fresh Sandbox.',0,'Intune App Sandbox',0x10) }"
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($shortcutPath)
    $shortcut.TargetPath = $powershell
    $shortcut.Arguments = "-NoLogo -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -Command `"$command`""
    $shortcut.WorkingDirectory = [Environment]::SystemDirectory
    $shortcut.IconLocation = "$(Join-Path $appRoot 'sandbox.ico'),0"
    $shortcut.Save()
    $verified = $shell.CreateShortcut($shortcutPath)
    if ($verified.TargetPath -ne $powershell -or $verified.Arguments -ne $shortcut.Arguments -or
        $verified.IconLocation -ne $shortcut.IconLocation) {
        throw 'The desktop shortcut did not pass verification.'
    }
    if (!(Test-Path -LiteralPath $originalRoot -PathType Container)) { throw "Mapped package folder is missing: $originalRoot" }
    Add-Content -LiteralPath $logPath -Value "Companion staged for $($context.PackageFolder) at $([datetime]::UtcNow.ToString('o'))"
} catch {
    $failure = $_.Exception.Message
    try {
        Add-Content -LiteralPath $logPath -Value "Provisioning failed at $([datetime]::UtcNow.ToString('o')): $failure"
    } catch {
        throw "Companion provisioning failed: $failure. Provisioning diagnostics could not be written: $($_.Exception.Message)"
    }
    throw
}
