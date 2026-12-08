[CmdletBinding()]
param([string]$SessionPath,[switch]$Preview)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -ne 5 -or $PSVersionTable.PSVersion.Minor -lt 1) {
    throw 'Intune App Sandbox requires Windows PowerShell 5.1.'
}
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') {
    throw 'Start the desktop shortcut, which launches Windows PowerShell in STA mode.'
}

$appRoot = Split-Path $PSScriptRoot
$logPath = Join-Path (Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'IntuneAppSandbox\Logs') 'Companion.log'
$handlers = New-Object System.Collections.ArrayList
$window = $null
$timer = $null
try {
    Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase
    Import-Module (Join-Path $appRoot 'Runtime\SandboxOperations.psm1') -Force
    if (!$Preview) {
        if ([string]::IsNullOrWhiteSpace($SessionPath) -or !(Test-Path -LiteralPath $SessionPath -PathType Leaf)) {
            throw 'Sandbox session context was not found. Start a fresh Sandbox using Run test in Sandbox.'
        }
        $session = Get-SandboxSession
        $provided = Read-SandboxJson $SessionPath
        if ($provided.SessionId -ne $session.SessionId) { throw 'The supplied session context does not match the provisioned Sandbox.' }
    } else {
        $session = [pscustomobject]@{
            PackageFolder = 'Preview package'; Identity = 'Host preview (execution disabled)'
            Stage = 'Preview'; DecodedRoot = 'C:\Temp'; OriginalRoot = 'Original source folder'
        }
    }

    $xamlPath = Join-Path $PSScriptRoot 'MainWindow.xaml'
    if (!(Test-Path -LiteralPath $xamlPath -PathType Leaf)) { throw "Required XAML is missing: $xamlPath" }
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $reader = [Xml.XmlReader]::Create($xamlPath,$settings)
    try { $window = [Windows.Markup.XamlReader]::Load($reader) } finally { $reader.Dispose() }
    $controls = @{}
    foreach ($name in @('PackageName','SessionStatus','SourceMode','OriginalWarning','InstallButton',
            'UninstallButton','CancelButton','Outcome','LogOutput','OpenTempButton','OpenImeButton',
            'OpenPsadtButton','OpenRunButton','ClearLogsButton','ReloadLogsButton')) {
        $controls[$name] = $window.FindName($name)
        if (!$controls[$name]) { throw "Required Companion control is missing: $name" }
    }
    $state = @{ Session = $session; ActiveId = $null; Busy = $false; Preview = $Preview.IsPresent
        LogRuns = (New-Object System.Collections.ArrayList); LogContents = @{}; ClearedLogs = @{}
        LogOffsets = @{}; LogDecoders = @{}; CompletedLogs = @{}; LogsDirty = $false }
    $controls.PackageName.Text = "Intune App Sandbox - $($session.PackageFolder)"
    $controls.SessionStatus.Text = "Context: $($session.Identity)    Status: $($session.Stage)"
    if ($Preview) {
        $controls.InstallButton.IsEnabled = $false
        $controls.UninstallButton.IsEnabled = $false
        $controls.SourceMode.IsEnabled = $false
        $controls.SessionStatus.Text += '    Preview only - execution disabled'
        $controls.LogOutput.Text = 'Host preview: package execution and source browsing are disabled.'
        foreach ($name in @('OpenTempButton','OpenImeButton','OpenPsadtButton','OpenRunButton','ClearLogsButton','ReloadLogsButton')) {
            $controls[$name].IsEnabled = $false
        }
    }

    $updateAvailability = {
        if ($state.Preview) { return }
        $busy = $state.Busy -or $state.Session.Stage -ne 'Ready'
        $source = if ($controls.SourceMode.SelectedIndex -eq 1) { 'Original' } else { 'Decoded' }
        $root = if ($source -eq 'Original') { $state.Session.OriginalRoot } else { $state.Session.DecodedRoot }
        $installPath = Join-Path $root $state.Session.Setup
        $installAvailable = Test-Path -LiteralPath $installPath -PathType Leaf
        $controls.InstallButton.IsEnabled = !$busy -and $installAvailable
        if ($state.Session.Setup -eq 'Deploy-Application.exe') {
            $uninstallEntry = 'Deploy-Application.ps1'
        } elseif ($state.Session.Setup -eq 'Invoke-AppDeployToolkit.ps1') {
            $uninstallEntry = $state.Session.Setup
        } else {
            $uninstallEntry = $null
        }
        $uninstallAvailable = if ($uninstallEntry) {
            Test-Path -LiteralPath (Join-Path $root $uninstallEntry) -PathType Leaf
        } else {
            @(Get-ChildItem -LiteralPath $root -Filter '*.ps1' -File -Recurse -ErrorAction SilentlyContinue).Count -gt 0
        }
        $controls.UninstallButton.IsEnabled = !$busy -and $uninstallAvailable
        if (!$installAvailable) {
            $controls.Outcome.Text = "Installation unavailable: '$($state.Session.Setup)' was not found in the selected $source sources."
        } elseif (!$uninstallAvailable) {
            $controls.Outcome.Text = "Uninstall unavailable: no supported uninstall entry point was found in the selected $source sources."
        }
    }.GetNewClosure()

    $setLogOutput = {
        param([string]$Text)
        if ($controls.LogOutput.Text -ceq $Text) { return }
        $scrollOffset = $controls.LogOutput.VerticalOffset
        $isAtBottom = $controls.LogOutput.ExtentHeight - $controls.LogOutput.ViewportHeight - $scrollOffset -le 1
        $controls.LogOutput.Text = $Text
        $controls.LogOutput.UpdateLayout()
        if ($isAtBottom) { $controls.LogOutput.ScrollToEnd() }
        else { $controls.LogOutput.ScrollToVerticalOffset($scrollOffset) }
    }.GetNewClosure()

    $updateLogs = {
        $changed = $state.LogsDirty
        foreach ($runId in $state.LogRuns) {
            $runDir = Get-SandboxRunPath $runId
            # result.json is written after the worker closes its logs, so one more read captures them completely.
            $complete = [IO.File]::Exists((Join-Path $runDir 'result.json'))
            foreach ($file in @('stdout.log','stderr.log')) {
                $path = Join-Path $runDir $file
                if ($state.CompletedLogs.ContainsKey($path)) { continue }
                if ($null -eq $state.LogContents[$path]) { $state.LogContents[$path] = '' }
                if ([IO.File]::Exists($path)) {
                    $stream = [IO.FileStream]::new($path,[IO.FileMode]::Open,[IO.FileAccess]::Read,[IO.FileShare]'ReadWrite, Delete')
                    try {
                        $offset = [long]$state.LogOffsets[$path]
                        if ($stream.Length -lt $offset) {
                            $offset = 0
                            $state.LogContents[$path] = ''
                            $state.LogDecoders.Remove($path)
                            $state.ClearedLogs.Remove($path)
                            $changed = $true
                        }
                        if ($stream.Length -gt $offset) {
                            $bytes = New-Object byte[] ($stream.Length - $offset)
                            $stream.Position = $offset
                            $count = 0
                            while ($count -lt $bytes.Length) {
                                $read = $stream.Read($bytes,$count,$bytes.Length - $count)
                                if (!$read) { break }
                                $count += $read
                            }
                            $start = 0
                            $decoder = $state.LogDecoders[$path]
                            if (!$decoder) {
                                $decoder = [Text.UTF8Encoding]::new($false).GetDecoder()
                                $state.LogDecoders[$path] = $decoder
                                if ($count -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $start = 3 }
                            }
                            $chars = New-Object char[] ($count - $start + 1)
                            $decoded = $decoder.GetChars($bytes,$start,$count - $start,$chars,0)
                            $state.LogContents[$path] += [string]::new($chars,0,$decoded)
                            $state.LogOffsets[$path] = $offset + $count
                            $changed = $true
                        }
                    } finally { $stream.Dispose() }
                }
                if ($complete) { $state.CompletedLogs[$path] = $true }
            }
        }
        if (!$changed) { return }
        $state.LogsDirty = $false
        $parts = @()
        foreach ($runId in $state.LogRuns) {
            foreach ($file in @('stdout.log','stderr.log')) {
                $path = Join-Path (Get-SandboxRunPath $runId) $file
                $content = [string]$state.LogContents[$path]
                $cleared = [int]$state.ClearedLogs[$path]
                if ($cleared) { $content = $content.Substring([Math]::Min($cleared,$content.Length)) }
                if ($content) {
                    $parts += "[$runId $file]`r`n" + $content.TrimEnd("`r","`n")
                }
            }
        }
        & $setLogOutput ($parts -join [Environment]::NewLine)
    }.GetNewClosure()

    $refresh = {
        if ($state.Preview) { return }
        $state.Session = Get-SandboxSession
        $runsRoot = Join-Path $env:ProgramData 'IntuneAppSandbox\Runs'
        $activePath = Join-Path $runsRoot 'Active.json'
        $state.ActiveId = $null
        if (Test-Path -LiteralPath $activePath) {
            try { $state.ActiveId = [guid](Read-SandboxJson $activePath) }
            catch { throw "The active operation record is invalid. Start a fresh Sandbox. $($_.Exception.Message)" }
        }
        if ($state.ActiveId) {
            $result = Get-SandboxOperation $state.ActiveId
            $controls.SessionStatus.Text = "Context: $($state.Session.Identity)    Status: $($result.Stage)"
            if ($null -ne $result.ExitCode) {
                $controls.Outcome.Text = "$($result.Action) from $($result.Source)    Exit code: $($result.ExitCode)    $($result.Stage)"
                if ($result.ExportError) { $controls.Outcome.Text += "    Results export failed: $($result.ExportError)" }
                if ($result.CombinedLogError) { $controls.Outcome.Text += "    Companion log failed: $($result.CombinedLogError)" }
                if ($result.InventoryError) { $controls.Outcome.Text += "    Inventory unavailable: $($result.InventoryError)" }
                if ($result.InventoryExportError) { $controls.Outcome.Text += "    Inventory export failed: $($result.InventoryExportError)" }
            } elseif ($result.Error) {
                $controls.Outcome.Text = "$($result.Stage): $($result.Error)"
                if ($result.CombinedLogError) { $controls.Outcome.Text += "    Companion log failed: $($result.CombinedLogError)" }
            }
            if ($result.Stage -in 'Interrupted','Unknown') { $state.Session.Stage = $result.Stage }
            if (!$state.LogRuns.Contains($state.ActiveId)) { [void]$state.LogRuns.Add($state.ActiveId) }
            $state.Busy = $result.Stage -in 'Scheduled','Running'
            $controls.CancelButton.IsEnabled = $state.Busy
        } else {
            $controls.SessionStatus.Text = "Context: $($state.Session.Identity)    Status: $($state.Session.Stage)"
            $state.Busy = $state.Session.Stage -eq 'Provisioning'
            $controls.CancelButton.IsEnabled = $false
            if ($state.Session.LastRunId) {
                $lastRun = Join-Path (Join-Path $runsRoot $state.Session.LastRunId) 'result.json'
                if (Test-Path -LiteralPath $lastRun) {
                    $result = Read-SandboxJson $lastRun
                    if ($null -ne $result.ExitCode) {
                        $controls.Outcome.Text = "$($result.Action) from $($result.Source)    Exit code: $($result.ExitCode)    $($result.Stage)"
                        if ($result.ExportError) { $controls.Outcome.Text += "    Results export failed: $($result.ExportError)" }
                        if ($result.CombinedLogError) { $controls.Outcome.Text += "    Companion log failed: $($result.CombinedLogError)" }
                        if ($result.InventoryError) { $controls.Outcome.Text += "    Inventory unavailable: $($result.InventoryError)" }
                        if ($result.InventoryExportError) { $controls.Outcome.Text += "    Inventory export failed: $($result.InventoryExportError)" }
                    } elseif ($result.Error) {
                        $controls.Outcome.Text = "$($result.Stage): $($result.Error)"
                        if ($result.CombinedLogError) { $controls.Outcome.Text += "    Companion log failed: $($result.CombinedLogError)" }
                    }
                    $lastRunId = [guid]$state.Session.LastRunId
                    if (!$state.LogRuns.Contains($lastRunId)) { [void]$state.LogRuns.Add($lastRunId) }
                }
            }
        }
        & $updateLogs
        & $updateAvailability
    }.GetNewClosure()

    $clearLogs = {
        & $updateLogs
        $state.ClearedLogs = @{}
        foreach ($path in @($state.LogContents.Keys)) { $state.ClearedLogs[$path] = $state.LogContents[$path].Length }
        & $setLogOutput ''
    }.GetNewClosure()
    $reloadLogs = {
        $state.ClearedLogs = @{}
        $state.LogsDirty = $true
        & $updateLogs
    }.GetNewClosure()
    $clearLogsHandler = [Windows.RoutedEventHandler]{
        try { & $clearLogs } catch { $controls.Outcome.Text = "Could not clear live logs: $($_.Exception.Message)" }
    }.GetNewClosure()
    $controls.ClearLogsButton.add_Click($clearLogsHandler)
    [void]$handlers.Add(@($controls.ClearLogsButton,'Click',$clearLogsHandler))
    $reloadLogsHandler = [Windows.RoutedEventHandler]{
        try { & $reloadLogs } catch { $controls.Outcome.Text = "Could not reload logs: $($_.Exception.Message)" }
    }.GetNewClosure()
    $controls.ReloadLogsButton.add_Click($reloadLogsHandler)
    [void]$handlers.Add(@($controls.ReloadLogsButton,'Click',$reloadLogsHandler))

    $sourceHandler = [Windows.Controls.SelectionChangedEventHandler]{
        $controls.OriginalWarning.Visibility = if ($controls.SourceMode.SelectedIndex -eq 1) { 'Visible' } else { 'Collapsed' }
        & $updateAvailability
    }.GetNewClosure()
    $controls.SourceMode.add_SelectionChanged($sourceHandler)
    [void]$handlers.Add(@($controls.SourceMode,'SelectionChanged',$sourceHandler))

    $installHandler = [Windows.RoutedEventHandler]{
        if ($state.Preview) { return }
        try {
            $source = if ($controls.SourceMode.SelectedIndex -eq 1) { 'Original' } else { 'Decoded' }
            $warning = if ($source -eq 'Original') { "`nOriginal files are in a writable host-mapped folder." } else { '' }
            $confirm = [Windows.MessageBox]::Show($window,
                "Run installation from $source sources?`nPackage: $($state.Session.PackageFolder)`nEntry: $($state.Session.Setup)`nContext: $($state.Session.Identity)$warning",
                'Confirm installation',[Windows.MessageBoxButton]::YesNo,[Windows.MessageBoxImage]::Warning)
            if ($confirm -ne [Windows.MessageBoxResult]::Yes) { return }
            $state.ActiveId = [guid](Start-SandboxOperation -Action Install -Source $source)
            $controls.Outcome.Text = "Installation requested from $source sources."
            & $refresh
        } catch { $controls.Outcome.Text = "Could not start installation: $($_.Exception.Message)" }
    }.GetNewClosure()
    $controls.InstallButton.add_Click($installHandler)
    [void]$handlers.Add(@($controls.InstallButton,'Click',$installHandler))

    $uninstallHandler = [Windows.RoutedEventHandler]{
        if ($state.Preview) { return }
        try {
            $source = if ($controls.SourceMode.SelectedIndex -eq 1) { 'Original' } else { 'Decoded' }
            $scriptPath = $null
            if ($state.Session.Setup -notin 'Deploy-Application.exe','Invoke-AppDeployToolkit.ps1') {
                $dialog = [Microsoft.Win32.OpenFileDialog]::new()
                $dialog.Filter = 'PowerShell scripts (*.ps1)|*.ps1'
                $dialog.InitialDirectory = if ($source -eq 'Original') { $state.Session.OriginalRoot } else { $state.Session.DecodedRoot }
                $dialog.Title = 'Select the package uninstall script'
                if (!$dialog.ShowDialog($window)) { return }
                $root = [IO.Path]::GetFullPath($dialog.InitialDirectory).TrimEnd('\') + '\'
                if (!$dialog.FileName.StartsWith($root,[StringComparison]::OrdinalIgnoreCase)) {
                    throw 'Select an uninstall script inside the selected package source folder.'
                }
                $scriptPath = $dialog.FileName.Substring($root.Length)
            }
            $warning = if ($source -eq 'Original') { "`nOriginal files are in a writable host-mapped folder." } else { '' }
            $entry = if ($scriptPath) { $scriptPath } elseif ($state.Session.Setup -eq 'Deploy-Application.exe') {
                'Deploy-Application.ps1 -DeploymentType Uninstall'
            } elseif ($state.Session.Setup -eq 'Invoke-AppDeployToolkit.ps1') {
                "$($state.Session.Setup) -DeploymentType Uninstall"
            } else { 'Selected package-local PowerShell script' }
            $confirm = [Windows.MessageBox]::Show($window,
                "Run uninstall from $source sources?`nEntry: $entry`nContext: $($state.Session.Identity)$warning",
                'Confirm uninstall',[Windows.MessageBoxButton]::YesNo,[Windows.MessageBoxImage]::Warning)
            if ($confirm -ne [Windows.MessageBoxResult]::Yes) { return }
            $state.ActiveId = [guid](Start-SandboxOperation -Action Uninstall -Source $source -UninstallScript $scriptPath)
            $controls.Outcome.Text = "Uninstall requested from $source sources."
            & $refresh
        } catch { $controls.Outcome.Text = "Could not start uninstall: $($_.Exception.Message)" }
    }.GetNewClosure()
    $controls.UninstallButton.add_Click($uninstallHandler)
    [void]$handlers.Add(@($controls.UninstallButton,'Click',$uninstallHandler))

    $cancelHandler = [Windows.RoutedEventHandler]{
        if ($state.ActiveId) {
            try { Stop-SandboxOperation $state.ActiveId; $controls.Outcome.Text = 'Stop requested. This does not roll back package changes.' }
            catch { $controls.Outcome.Text = "Could not request stop: $($_.Exception.Message)" }
        }
    }.GetNewClosure()
    $controls.CancelButton.add_Click($cancelHandler)
    [void]$handlers.Add(@($controls.CancelButton,'Click',$cancelHandler))

    $psadtLogCandidates = @(
        (Join-Path $env:WINDIR 'Logs\Software'),
        (Join-Path $env:ProgramData 'PSAppDeployToolkit\Logs'),
        (Join-Path $session.DecodedRoot 'Logs')
    )
    $optionalPaths = @(
        @{ Name='OpenTempButton'; Path='C:\Temp'; Label='C:\Temp' },
        @{ Name='OpenImeButton'; Path=(Join-Path $env:ProgramData 'Microsoft\IntuneManagementExtension\Logs'); Label='Intune Management Extension logs' },
        @{ Name='OpenPsadtButton'; Path=$null; Label='PSADT Logs folder' },
        @{ Name='OpenRunButton'; Path=$null; Label='Current operation folder' }
    )
    foreach ($item in $optionalPaths) {
        $button = $controls[$item.Name]
        $handler = [Windows.RoutedEventHandler]{
            $path = switch ($item.Name) {
                'OpenRunButton' {
                    if ($state.ActiveId) { Get-SandboxRunPath $state.ActiveId }
                    elseif ($state.Session.LastRunId) { Get-SandboxRunPath $state.Session.LastRunId }
                }
                'OpenPsadtButton' { $psadtLogCandidates | Where-Object { Test-Path -LiteralPath $_ -PathType Container } | Select-Object -First 1 }
                default { $item.Path }
            }
            if (!$path -or !(Test-Path -LiteralPath $path -PathType Container)) {
                [void][Windows.MessageBox]::Show($window,"$($item.Label) is not available.",'Intune App Sandbox')
                return
            }
            Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList "`"$path`""
        }.GetNewClosure()
        $button.add_Click($handler)
        [void]$handlers.Add(@($button,'Click',$handler))
    }

    $timer = [Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds(750)
    $tickHandler = [EventHandler]{
        try { & $refresh } catch {
            $controls.SessionStatus.Text = "Session error: $($_.Exception.Message)"
            $controls.InstallButton.IsEnabled = $false
            $controls.UninstallButton.IsEnabled = $false
            $controls.CancelButton.IsEnabled = $false
        }
    }.GetNewClosure()
    $timer.add_Tick($tickHandler)
    [void]$handlers.Add(@($timer,'Tick',$tickHandler))
    $closedHandler = [EventHandler]{
        $timer.Stop()
        foreach ($handler in $handlers) {
            if ($handler[0] -is [Windows.Threading.DispatcherTimer]) { $handler[0].remove_Tick($handler[2]) }
            elseif ($handler[1] -eq 'Click') { $handler[0].remove_Click($handler[2]) }
            elseif ($handler[1] -eq 'SelectionChanged') { $handler[0].remove_SelectionChanged($handler[2]) }
        }
    }.GetNewClosure()
    $window.add_Closed($closedHandler)
    if (!$Preview) { & $refresh }
    $timer.Start()
    $null = $window.ShowDialog()
} catch {
    $message = $_.Exception.ToString()
    $diagnostics = "Diagnostics: $logPath"
    try {
        $null = [IO.Directory]::CreateDirectory((Split-Path $logPath))
        [IO.File]::AppendAllText($logPath,"$([datetime]::UtcNow.ToString('o')) $message`r`n")
    } catch { $diagnostics = "Diagnostics could not be written: $($_.Exception.Message)" }
    try {
        Add-Type -AssemblyName PresentationFramework -ErrorAction Stop
        [void][Windows.MessageBox]::Show("Intune App Sandbox could not start:`n$message`n`n$diagnostics",
            'Intune App Sandbox',[Windows.MessageBoxButton]::OK,[Windows.MessageBoxImage]::Error)
    } catch {
        $presentationError = $_.Exception.Message
        try {
            (New-Object -ComObject WScript.Shell).Popup(
                "Intune App Sandbox could not start: $message`nDiagnostics: $diagnostics`nMessage display error: $presentationError",
                0,'Intune App Sandbox',0x10) | Out-Null
        } catch {
            throw "Companion startup failed: $message. $diagnostics. Could not display the error with WPF ($presentationError) or Windows Script Host ($($_.Exception.Message))."
        }
    }
    throw
}
