Describe "CHECK CONFIGURATION FILES ARE PRESENT" {
	# Core configuration files that must exist (excludes IntuneWinAppUtil.exe which is downloaded at runtime)
	$RequiredCoreFiles = @(
		'intunewin-Box-icon.ico',
		'IntuneWinAppUtilDecoder.exe',
		'Initialize-SandboxCompanion.ps1',
		'Invoke-IntunewinUtil.ps1',
		'Invoke-Test.ps1',
		'New-LogonScriptContent.ps1',
		'New-PreLogonScriptContent.ps1',
		'New-ToastNotification.ps1',
		'New-WSBConfig.ps1',
		'Companion\Start-Companion.ps1',
		'Companion\MainWindow.xaml',
		'Runtime\SandboxOperations.psm1',
		'Runtime\Invoke-SandboxOperation.ps1',
		'sandbox.ico',
		'toast.xml'
	)

	foreach ($item in $RequiredCoreFiles) {
		It "Checking for configuration file: $item" {
			Test-Path .\Intune-App-Sandbox\Configuration\$item | Should -Be $true
		}
	}
}

Describe "HOST CONFIGURATION STAGING" {
	It "preserves and refreshes the guest payload layout without replacing the packer" {
		$module = Import-Module (Join-Path $PSScriptRoot '..\Intune-App-Sandbox\Intune-App-Sandbox.psd1') -Force -PassThru
		$source = Join-Path $TestDrive 'Configuration'
		$bin = Join-Path $TestDrive 'bin'
		Copy-Item -LiteralPath (Join-Path $module.ModuleBase 'Configuration') -Destination $source -Recurse
		$null = New-Item -Path $bin -ItemType Directory
		Set-Content -LiteralPath (Join-Path $source 'IntuneWinAppUtil.exe') -Value 'excluded'
		Set-Content -LiteralPath (Join-Path $bin 'IntuneWinAppUtil.exe') -Value 'downloaded'

		& $module { Copy-SandboxConfiguration @args } $source $bin
		foreach ($relative in 'Companion\Start-Companion.ps1','Companion\MainWindow.xaml',
			'Runtime\SandboxOperations.psm1','Runtime\Invoke-SandboxOperation.ps1','Initialize-SandboxCompanion.ps1') {
			Test-Path -LiteralPath (Join-Path $bin $relative) -PathType Leaf | Should -Be $true
		}

		$launcher = 'Companion\Start-Companion.ps1'
		Set-Content -LiteralPath (Join-Path $bin $launcher) -Value 'stale'
		& $module { Copy-SandboxConfiguration @args } $source $bin
		(Get-FileHash -LiteralPath (Join-Path $bin $launcher)).Hash | Should -Be (Get-FileHash -LiteralPath (Join-Path $source $launcher)).Hash
		Get-Content -LiteralPath (Join-Path $bin 'IntuneWinAppUtil.exe') | Should -Be 'downloaded'
	}
}

Describe "GENERATED SANDBOX LOGON SCRIPT" {
	BeforeAll {
		. (Join-Path $PSScriptRoot '..\Intune-App-Sandbox\Configuration\New-LogonScriptContent.ps1')
		$BaseParams = @{
			ToastNotificationPath = 'C:\Users\WDAGUtilityAccount\Desktop\bin'
			ToastTitle            = 'Intune App Sandbox'
			SandboxTempFolder     = 'C:\Temp'
			FullStartupPath       = 'C:\Users\WDAGUtilityAccount\Desktop\Install-App\Install-App.intunewin'
			SandboxDesktopPath    = 'C:\Users\WDAGUtilityAccount\Desktop'
			FileName              = 'Install-App.intunewin'
			FileNameZIP           = 'Install-App.zip'
			FileNameRun           = 'Install-App.ps1'
			PackageFolderName     = 'Install-App'
		}
	}

	It "decodes package contents and requests the shared initial installer" {
		$Params = $BaseParams + @{ RunAsUser = $true }
		$ScriptContent = New-LogonScriptContent -Params $Params

		$ScriptContent | Should -Match 'IntuneWinAppUtilDecoder\.exe failed'
		$ScriptContent | Should -Match 'ZipFile\]::ExtractToDirectory'
		$ScriptContent | Should -Match 'Start-SandboxOperation -Action Install -Source Decoded -Initial'
		$ScriptContent | Should -Match 'Start-Companion\.ps1'
		$ScriptContent | Should -Match 'Start-Process -FilePath .*CompanionArguments -WindowStyle Hidden'
		$ScriptContent | Should -Match 'Initialize-SandboxCompanion\.ps1'
	}

	It "passes the quoted package path and silent switch to the same decoder process" {
		$params = $BaseParams.Clone()
		$params.FileName = "Vendor's App.intunewin"
		$content = New-LogonScriptContent $params
		$block = [scriptblock]::Create($content)
		$call = $block.Ast.Find({
			param($node)
			$node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Start-Process'
		}, $true)
		Mock Start-Process {}
		& ([scriptblock]::Create($call.Extent.Text))
		Should -Invoke Start-Process -Times 1 -Exactly -ParameterFilter {
			$FilePath -eq 'C:\Users\WDAGUtilityAccount\Desktop\bin\IntuneWinAppUtilDecoder.exe' -and
			$ArgumentList -ceq '"C:\Temp\Vendor''s App.intunewin" /s' -and $Wait -and $PassThru
		}
	}

	It "keeps SYSTEM as the default execution context" {
		$Params = $BaseParams + @{ RunAsUser = $false }
		$ScriptContent = New-LogonScriptContent -Params $Params

		$ScriptContent | Should -Match 'Start-SandboxOperation -Action Install'
	}

	It "reports the package's native exit code from the fallback runner" {
		$temp = Join-Path $TestDrive 'FallbackTemp'
		$desktop = Join-Path $TestDrive 'FallbackDesktop'
		$null = New-Item -Path $temp, (Join-Path $desktop 'Install-App') -ItemType Directory -Force
		Set-Content -LiteralPath (Join-Path $temp 'Install-App.ps1') -Value 'cmd.exe /c exit 5; Write-Output "returned normally"'
		$params = $BaseParams.Clone()
		$params.SandboxTempFolder = $temp
		$params.SandboxDesktopPath = $desktop
		$tokens = $null
		$errors = $null
		$ast = [System.Management.Automation.Language.Parser]::ParseInput((New-LogonScriptContent -Params $params),[ref]$tokens,[ref]$errors)
		$runner = $ast.FindAll({
			param($node)
			$node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -match '^\s*\$ErrorActionPreference'
		},$true) | Select-Object -First 1
		$runnerPath = Join-Path $TestDrive 'Runner.ps1'
		Set-Content -LiteralPath $runnerPath -Value $runner.Value -Encoding UTF8
		$powershell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
		& $powershell -NoProfile -ExecutionPolicy Bypass -File $runnerPath | Out-Null
		$LASTEXITCODE | Should -Be 5
		Test-Path -LiteralPath (Join-Path $desktop 'Install-App\5.code') | Should -Be $true
	}

	It "quotes package paths and parses generated PowerShell with apostrophes" {
		$Params = $BaseParams.Clone()
		$Params.PackageFolderName = "Vendor's App"
		$Params.FileName = "Vendor's App.intunewin"
		$Params.FileNameZIP = "Vendor's App.zip"
		$Params.FileNameRun = "Install-Vendor's App.ps1"
		$Params.FullStartupPath = '"C:\Host Files\Vendor''s App\Vendor''s App.intunewin"'
		$Params.SessionContextPath = "Vendor's App_Session.json"
		$ScriptContent = New-LogonScriptContent -Params $Params
		$tokens = $null
		$errors = $null
		[System.Management.Automation.Language.Parser]::ParseInput($ScriptContent,[ref]$tokens,[ref]$errors) | Out-Null
		$errors | Should -BeNullOrEmpty
		$ScriptContent | Should -Match "Install-Vendor''s App\.ps1"

		$ast = [System.Management.Automation.Language.Parser]::ParseInput($ScriptContent,[ref]$tokens,[ref]$errors)
		$setContent = $ast.FindAll({
			param($node)
			$node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Set-Content'
		},$true) | Select-Object -First 1
		$runnerContent = $setContent.CommandElements | Where-Object {
			$_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $_.Value -match '^\s*\$ErrorActionPreference'
		} | Select-Object -First 1
		$runnerContent | Should -Not -BeNullOrEmpty
		[System.Management.Automation.Language.Parser]::ParseInput($runnerContent.Value,[ref]$tokens,[ref]$errors) | Out-Null
		$errors | Should -BeNullOrEmpty

		. (Join-Path $PSScriptRoot '..\Intune-App-Sandbox\Configuration\New-PreLogonScriptContent.ps1')
		$preLogon = New-PreLogonScriptContent -SandboxDesktopPath 'C:\Users\WDAGUtilityAccount\Desktop' -PackageFolderName "Vendor's App"
		[System.Management.Automation.Language.Parser]::ParseInput($preLogon,[ref]$tokens,[ref]$errors) | Out-Null
		$errors | Should -BeNullOrEmpty
	}
}

Describe "SANDBOX COMPANION RUNTIME" {
	BeforeAll {
		$RuntimePath = Join-Path $PSScriptRoot '..\Intune-App-Sandbox\Configuration\Runtime\SandboxOperations.psm1'
		Import-Module $RuntimePath -Force
		$FixtureRoot = Join-Path $TestDrive "Package's Files"
		$null = New-Item -Path $FixtureRoot -ItemType Directory -Force
		$null = New-Item -Path (Join-Path $FixtureRoot 'Install-App.ps1') -ItemType File -Force
		$FixtureSession = [pscustomobject]@{
			Setup = 'Install-App.ps1'
			DecodedRoot = $FixtureRoot
			OriginalRoot = (Join-Path $FixtureRoot 'Original')
		}
	}

	It "resolves only existing package-local entry points and named scalar parameters" {
		$result = Resolve-SandboxOperation -Session $FixtureSession -Action Install -Source Decoded `
			-Parameters ([pscustomobject]@{ Quiet = $true; Mode = 'Test' })
		$result.Path | Should -Be (Join-Path $FixtureRoot 'Install-App.ps1')
		$result.Arguments.Quiet | Should -Be $true
		$result.Arguments.Mode | Should -Be 'Test'
	}

	It "rejects traversal, unsupported parameters and absent entry points" {
		{ Resolve-SandboxPath -Root $FixtureRoot -RelativePath '..\outside.ps1' } | Should -Throw
		{ Resolve-SandboxPath -Root $FixtureRoot -RelativePath 'Install-App.ps1:stream' } | Should -Throw
		{ Resolve-SandboxOperation -Session $FixtureSession -Action Install -Source Decoded -Parameters ([pscustomobject]@{ Values = @{ Nested = 'value' } }) } | Should -Throw
		{ Resolve-SandboxOperation -Session $FixtureSession -Action Install -Source Original } | Should -Throw
	}

	It "rejects junctions while allowing ordinary package paths" {
		$target = Join-Path $TestDrive 'JunctionTarget'
		$null = New-Item -Path (Join-Path $target 'Nested') -ItemType Directory -Force
		$null = New-Item -Path (Join-Path $target 'Install-App.ps1') -ItemType File -Force
		$null = New-Item -Path (Join-Path $target 'Linked') -ItemType Junction -Value (Join-Path $target 'Nested')

		Resolve-SandboxPath -Root $target -RelativePath 'Nested\Install-App.ps1' | Should -Be (Join-Path $target 'Nested\Install-App.ps1')
		{ Resolve-SandboxPath -Root $target -RelativePath 'Linked\Install-App.ps1' } | Should -Throw '*junctions*'
		{ Resolve-SandboxPath -Root (Join-Path $target 'Linked') -RelativePath 'Install-App.ps1' } | Should -Throw '*junctions*'
	}

	It "requires a selected package-local PowerShell script for standard uninstall" {
		$null = New-Item -Path (Join-Path $FixtureRoot 'Remove-App.ps1') -ItemType File -Force
		$result = Resolve-SandboxOperation -Session $FixtureSession -Action Uninstall -Source Decoded -UninstallScript 'Remove-App.ps1'
		$result.Path | Should -Be (Join-Path $FixtureRoot 'Remove-App.ps1')
		{ Resolve-SandboxOperation -Session $FixtureSession -Action Uninstall -Source Decoded -UninstallScript '..\outside.ps1' } | Should -Throw
	}

	It "offers PSADT uninstall only when its deployment script declares the supported parameter" {
		$null = New-Item -Path (Join-Path $FixtureRoot 'Deploy-Application.exe') -ItemType File -Force
		Set-Content -LiteralPath (Join-Path $FixtureRoot 'Deploy-Application.ps1') -Value 'param([string]$DeploymentType)'
		$psadtSession = [pscustomobject]@{
			Setup = 'Deploy-Application.exe'; DecodedRoot = $FixtureRoot; OriginalRoot = $FixtureRoot
		}
		$result = Resolve-SandboxOperation -Session $psadtSession -Action Uninstall -Source Decoded
		$result.Entry | Should -Be 'Deploy-Application.exe'
		$result.Arguments.DeploymentType | Should -Be 'Uninstall'
		Set-Content -LiteralPath (Join-Path $FixtureRoot 'Deploy-Application.ps1') -Value 'param([string]$Mode)'
		{ Resolve-SandboxOperation -Session $psadtSession -Action Uninstall -Source Decoded } | Should -Throw
	}

	It "quotes Windows process arguments containing spaces, quotes, and empty values" {
		ConvertTo-WindowsArgument 'C:\Program Files\App\' | Should -Be '"C:\Program Files\App\\"'
		ConvertTo-WindowsArgument 'a"b' | Should -Be '"a\"b"'
		ConvertTo-WindowsArgument '' | Should -Be '""'
	}

	Context "package process execution" {
		BeforeAll {
			$ProcessRoot = Join-Path $TestDrive "Process's Root"
			$null = New-Item -Path $ProcessRoot -ItemType Directory -Force
			function Invoke-FixtureEntry([string]$Name, [string]$Body, [hashtable]$Arguments = @{}, [TimeSpan]$DrainTimeout = [TimeSpan]::FromSeconds(5)) {
				$path = Join-Path $ProcessRoot $Name
				Set-Content -LiteralPath $path -Value $Body
				$command = New-SandboxEntryCommand ([pscustomobject]@{ Entry = $Name; Path = $path; Root = $ProcessRoot; Arguments = $Arguments }) Install
				Invoke-SandboxProcess -FilePath $command.FilePath -ArgumentList $command.ArgumentList -WorkingDirectory $ProcessRoot `
					-StdoutPath (Join-Path $ProcessRoot "$Name.out") -StderrPath (Join-Path $ProcessRoot "$Name.err") `
					-StopPath (Join-Path $ProcessRoot "$Name.stop") -DrainTimeout $DrainTimeout
			}
		}

		It "reports exit code <Expected> for <Name> like the pre-Companion runner" -ForEach @(
			@{ Name = 'Native.ps1'; Body = 'cmd.exe /c exit 5; Write-Output "returned normally"'; Expected = 5 }
			@{ Name = 'Explicit.ps1'; Body = 'exit 3'; Expected = 3 }
			@{ Name = 'Clean.ps1'; Body = 'Write-Output ok'; Expected = 0 }
			@{ Name = 'Throws.ps1'; Body = 'throw "boom"'; Expected = 1 }
		) {
			(Invoke-FixtureEntry $Name $Body).ExitCode | Should -Be $Expected
		}

		It "preserves string argument <Value> through the exit-code bootstrap" -ForEach @(
			@{ Value = 'Uninstall' }
			@{ Value = 'quoted "value", apostrophe''s, $literal and C:\trailing\' }
		) {
			$run = Invoke-FixtureEntry "Vendor's Deploy.ps1" 'param([string]$DeploymentType) "DeploymentType=$DeploymentType"' @{ DeploymentType = $Value }
			$run.ExitCode | Should -Be 0
			[IO.File]::ReadAllText((Join-Path $ProcessRoot "Vendor's Deploy.ps1.out")).Trim() | Should -Be "DeploymentType=$Value"
		}

		It "captures PowerShell host and diagnostic streams as readable text" {
			$run = Invoke-FixtureEntry 'Streams.ps1' @'
Write-Host 'host message'
Write-Information 'information message' -InformationAction Continue
Write-Warning 'warning message'
Write-Error 'error message' -ErrorAction Continue
Write-Output 'pipeline message'
'@
			$run.ExitCode | Should -Be 0
			$output = [IO.File]::ReadAllText((Join-Path $ProcessRoot 'Streams.ps1.out')) +
				[IO.File]::ReadAllText((Join-Path $ProcessRoot 'Streams.ps1.err'))
			foreach ($message in 'host message','information message','warning message','error message','pipeline message') {
				$output | Should -Match $message
			}
			$output | Should -Not -Match '#< CLIXML|<Objs|<Obj '
		}

		It "drains a busy stdout without waiting on a silent stderr" {
			$timer = [Diagnostics.Stopwatch]::StartNew()
			$run = Invoke-FixtureEntry 'Chatty.ps1' '1..3000 | ForEach-Object { [Console]::Out.WriteLine("line $_") }'
			$timer.Stop()
			$run.ExitCode | Should -Be 0
			@([IO.File]::ReadAllLines((Join-Path $ProcessRoot 'Chatty.ps1.out'))).Count | Should -Be 3000
			$timer.Elapsed.TotalSeconds | Should -BeLessThan 60
		}

		It "stops the whole process tree when a stop is requested" {
			$stop = (Join-Path $ProcessRoot 'Tree.ps1.stop').Replace("'", "''")
			$childPid = (Join-Path $ProcessRoot 'Tree.pid').Replace("'", "''")
			$grandchildPid = (Join-Path $ProcessRoot 'Tree-grandchild.pid').Replace("'", "''")
			$childScript = @"
`$grandchild = Start-Process ping.exe -ArgumentList '-n 60 127.0.0.1' -NoNewWindow -PassThru
Set-Content -LiteralPath '$grandchildPid' -Value `$grandchild.Id
`$grandchild.WaitForExit()
"@
			$childArguments = "'-NoProfile -Command " + (ConvertTo-WindowsArgument $childScript).Replace("'", "''") + "'"
			$timer = [Diagnostics.Stopwatch]::StartNew()
			$run = Invoke-FixtureEntry 'Tree.ps1' @"
`$child = Start-Process powershell.exe -ArgumentList $childArguments -NoNewWindow -PassThru
Set-Content -LiteralPath '$childPid' -Value `$child.Id
`$deadline = [datetime]::UtcNow.AddSeconds(10)
while (!(Test-Path -LiteralPath '$grandchildPid')) {
    if ([datetime]::UtcNow -gt `$deadline) { throw 'Child fixture did not start.' }
    Start-Sleep -Milliseconds 50
}
Write-Host 'Stopping package fixture'
Write-Warning 'Stop is not rollback'
Set-Content -LiteralPath '$stop' -Value 'stop'
`$child.WaitForExit()
"@
			$timer.Stop()
			$run.Cancelled | Should -Be $true
			$run.ExitCode | Should -BeNullOrEmpty
			$output = [IO.File]::ReadAllText((Join-Path $ProcessRoot 'Tree.ps1.out')) +
				[IO.File]::ReadAllText((Join-Path $ProcessRoot 'Tree.ps1.err'))
			$output | Should -Match 'Stopping package fixture'
			$output | Should -Match 'Stop is not rollback'
			$output | Should -Not -Match '#< CLIXML|<Objs|<Obj '
			$timer.Elapsed.TotalSeconds | Should -BeLessThan 30
			Get-Process -Id ([int](Get-Content -LiteralPath (Join-Path $ProcessRoot 'Tree.pid'))) -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
			Get-Process -Id ([int](Get-Content -LiteralPath (Join-Path $ProcessRoot 'Tree-grandchild.pid'))) -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
		}

		It "does not terminate a process when its recorded start time does not match" {
			$start = (Get-Process -Id $PID).StartTime.AddMinutes(-1)
			{ Stop-SandboxProcessTree -ProcessId $PID -StartTime $start } | Should -Throw '*identity changed*'
		}

		It "reports uncertain cleanup without waiting for a process that could not be stopped" {
			Mock Stop-SandboxProcessTree -ModuleName SandboxOperations { throw 'access denied' }
			$stop = (Join-Path $ProcessRoot 'Denied.ps1.stop').Replace("'", "''")
			$pidPath = Join-Path $ProcessRoot 'Denied.pid'
			$pidLiteral = $pidPath.Replace("'", "''")
			try {
				$timer = [Diagnostics.Stopwatch]::StartNew()
				$run = Invoke-FixtureEntry 'Denied.ps1' @"
Set-Content -LiteralPath '$pidLiteral' -Value `$PID
Set-Content -LiteralPath '$stop' -Value 'stop'
Start-Sleep -Seconds 60
"@
				$timer.Elapsed.TotalSeconds | Should -BeLessThan 30
				$run.Cancelled | Should -Be $true
				$run.CleanupUncertain | Should -Be $true
				$run.Error | Should -Match 'access denied'
			} finally {
				if (Test-Path -LiteralPath $pidPath) {
					$fixture = Get-Process -Id ([int](Get-Content -LiteralPath $pidPath)) -ErrorAction SilentlyContinue
					if ($fixture) { $fixture.Kill(); $fixture.WaitForExit(); $fixture.Dispose() }
				}
			}
		}

		It "finishes when a launched app keeps the output pipe open after setup exits" {
			$childPid = (Join-Path $ProcessRoot 'Detached.pid').Replace("'", "''")
			$run = Invoke-FixtureEntry 'Detached.ps1' @"
`$info = [Diagnostics.ProcessStartInfo]::new('ping.exe', '-n 60 127.0.0.1')
`$info.UseShellExecute = `$false
Set-Content -LiteralPath '$childPid' -Value ([Diagnostics.Process]::Start(`$info).Id)
"@ -DrainTimeout ([TimeSpan]::FromSeconds(2))
			try {
				$run.ExitCode | Should -Be 0
				$run.OutputDetached | Should -Be $true
			} finally {
				Stop-Process -Id ([int](Get-Content -LiteralPath (Join-Path $ProcessRoot 'Detached.pid'))) -Force -ErrorAction SilentlyContinue
			}
		}
	}

	It "keeps the active gate when process termination was uncertain" {
		$module = Get-Module SandboxOperations
		$previous = & $module { @($script:Runs, $script:SessionPath) }
		$runs = Join-Path $TestDrive 'GatedRuns'
		$id = [guid]::NewGuid()
		$dir = Join-Path $runs $id.ToString()
		$null = New-Item -ItemType Directory -Path $dir -Force
		$sessionPath = Join-Path $TestDrive 'GatedSession.json'
		Write-SandboxJson $sessionPath @{ Stage = 'Ready'; LastRunId = $null }
		Write-SandboxJson (Join-Path $runs 'Active.json') $id.ToString()
		Write-SandboxJson (Join-Path $dir 'result.json') @{ Stage = 'Interrupted'; CleanupUncertain = $true }
		& $module { param($r, $s) $script:Runs = $r; $script:SessionPath = $s } $runs $sessionPath
		try {
			(Get-SandboxOperation $id).Stage | Should -Be 'Interrupted'
			(Read-SandboxJson $sessionPath).Stage | Should -Be 'Interrupted'
			Test-Path -LiteralPath (Join-Path $runs 'Active.json') | Should -Be $true
		} finally {
			& $module { param($r, $s) $script:Runs = $r; $script:SessionPath = $s } $previous[0] $previous[1]
		}
	}

	It "records <Scenario> and preserves the correct session gate" -ForEach @(
		@{ Scenario = 'entry point resolution failure'; ExpectedStage = 'Failed'; ExpectedSession = 'Ready'; GateExists = $false; Message = 'Entry point not found' }
		@{ Scenario = 'uncertain process cleanup'; ExpectedStage = 'Interrupted'; ExpectedSession = 'Interrupted'; GateExists = $true; Message = 'access denied' }
	) {
		$runId = [guid]::NewGuid()
		$runDir = Join-Path $TestDrive $runId.ToString()
		$base = Join-Path $TestDrive 'WorkerProgramData'
		$runs = Join-Path $base 'IntuneAppSandbox\Runs'
		$stateDir = Join-Path $base 'IntuneAppSandbox\State'
		$null = New-Item -ItemType Directory -Path $runDir, $runs, $stateDir -Force
		$session = [pscustomobject]@{ SessionId = [guid]::NewGuid().ToString(); Stage = 'Ready'
			OriginalRoot = $TestDrive; LastRunId = $null }
		Write-SandboxJson (Join-Path $runs 'Active.json') $runId.ToString()
		Write-SandboxJson (Join-Path $runDir 'request.json') @{
			SessionId = $session.SessionId; RunId = $runId.ToString(); Action = 'Install'
			Source = 'Original'; Initial = $false
		}
		Write-SandboxJson (Join-Path $runDir 'status.json') @{ Stage = 'Scheduled' }
		Mock Get-SandboxRunPath { $runDir }
		Mock Get-SandboxSession { $session }
		Mock Resolve-SandboxOperation {
			if ($Scenario -eq 'entry point resolution failure') { throw 'Entry point not found' }
			[pscustomobject]@{ Entry = 'Install.ps1'; Root = $TestDrive }
		}
		Mock New-SandboxEntryCommand { [pscustomobject]@{ FilePath = 'fixture'; ArgumentList = '' } }
		Mock Invoke-SandboxProcess {
			[pscustomobject]@{ Cancelled = $true; Interrupted = $false; CleanupUncertain = $true
				Error = 'access denied'; ExitCode = $null }
		}
		Mock Get-ItemProperty { throw 'Inventory unavailable in test' }
		$workerPath = Join-Path $PSScriptRoot '..\Intune-App-Sandbox\Configuration\Runtime\Invoke-SandboxOperation.ps1'
		$worker = [IO.File]::ReadAllText($workerPath) -replace "(?m)^Import-Module .*?\r?\n", ''
		$oldProgramData = $env:ProgramData
		try {
			$env:ProgramData = $base
			& ([scriptblock]::Create($worker)) -RunId $runId
			$result = Read-SandboxJson (Join-Path $runDir 'result.json')
			$result.Stage | Should -Be $ExpectedStage
			$result.Error | Should -Match $Message
			(Read-SandboxJson (Join-Path $stateDir 'Session.json')).Stage | Should -Be $ExpectedSession
			Test-Path -LiteralPath (Join-Path $runs 'Active.json') | Should -Be $GateExists
		} finally { $env:ProgramData = $oldProgramData }
	}

	It "atomically replaces run records and loads XAML without code-behind" {
		$record = Join-Path $TestDrive 'result.json'
		Write-SandboxJson $record @{ Stage = 'Running' }
		Write-SandboxJson $record @{ Stage = 'Completed' }
		(Read-SandboxJson $record).Stage | Should -Be 'Completed'

		$xaml = Join-Path $PSScriptRoot '..\Intune-App-Sandbox\Configuration\Companion\MainWindow.xaml'
		[xml]$document = Get-Content -LiteralPath $xaml -Raw
		$document.Window.GetAttribute('x:Class') | Should -Be ''
		$document.OuterXml | Should -Match 'AutomationId="InstallButton"'
		$document.OuterXml | Should -Match 'AutomationId="UninstallButton"'
		$document.OuterXml | Should -Match 'TextWrapping="Wrap"'
		$document.OuterXml | Should -Match 'HorizontalScrollBarVisibility="Disabled"'
	}

	It "keeps run logs across actions and clears or reloads only the live view" {
		$launcher = Join-Path $PSScriptRoot '..\Intune-App-Sandbox\Configuration\Companion\Start-Companion.ps1'
		$tokens = $null
		$errors = $null
		$ast = [System.Management.Automation.Language.Parser]::ParseFile($launcher, [ref]$tokens, [ref]$errors)
		$errors | Should -BeNullOrEmpty
		$first = [guid]::NewGuid()
		$second = [guid]::NewGuid()
		$firstDir = Join-Path $TestDrive $first.ToString()
		$secondDir = Join-Path $TestDrive $second.ToString()
		$null = New-Item -ItemType Directory -Path $firstDir, $secondDir
		$firstLog = Join-Path $firstDir 'stdout.log'
		$secondLog = Join-Path $secondDir 'stderr.log'
		[IO.File]::WriteAllText($firstLog, "install line`r`n")
		$runtimeModule = Get-Module SandboxOperations
		$originalRuns = & $runtimeModule { $script:Runs }
		& $runtimeModule { param($root) $script:Runs = $root } $TestDrive
		$state = @{ LogRuns = (New-Object System.Collections.ArrayList); LogContents = @{}; ClearedLogs = @{}; Output = ''
			LogOffsets = @{}; LogDecoders = @{}; CompletedLogs = @{}; LogsDirty = $false }
		$setLogOutput = { param([string]$Text) $state.Output = $Text }.GetNewClosure()
		foreach ($name in 'updateLogs','clearLogs','reloadLogs') {
			$assignment = $ast.Find({
				param($node)
				$node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
					$node.Left.Extent.Text -eq "`$$name"
			}, $true)
			Invoke-Expression $assignment.Extent.Text
		}

		try {
			[void]$state.LogRuns.Add($first)
			& $updateLogs
			$state.Output | Should -Match 'install line'
			[void]$state.LogRuns.Add($second)
			[IO.File]::WriteAllText($secondLog, "uninstall error`r`n")
			& $updateLogs
			$state.Output | Should -Match 'install line'
			$state.Output | Should -Match 'uninstall error'
			$state.Output | Should -Match 'stderr\.log'

			& $clearLogs
			& $updateLogs
			$state.Output | Should -Be ''
			[IO.File]::AppendAllText($secondLog, "new error`r`n")
			& $updateLogs
			$state.Output | Should -Match 'new error'
			$state.Output | Should -Not -Match 'uninstall error'
			$third = [guid]::NewGuid()
			$thirdDir = Join-Path $TestDrive $third.ToString()
			$null = New-Item -ItemType Directory -Path $thirdDir
			[IO.File]::WriteAllText((Join-Path $thirdDir 'stdout.log'), "next install`r`n")
			[void]$state.LogRuns.Add($third)
			& $updateLogs
			$state.Output | Should -Match 'new error'
			$state.Output | Should -Match 'next install'
			$state.Output | Should -Not -Match 'install line'
			& $reloadLogs
			$state.Output | Should -Match 'install line'
			$state.Output | Should -Match 'uninstall error'
			$state.Output | Should -Match 'new error'
			$state.Output | Should -Match 'next install'
			[IO.File]::ReadAllText($firstLog) | Should -Be "install line`r`n"
			[IO.File]::ReadAllText($secondLog) | Should -Be "uninstall error`r`nnew error`r`n"

			$writer = [IO.StreamWriter]::new($firstLog, $true, [Text.UTF8Encoding]::new($true))
			try {
				$writer.WriteLine('appended while open')
				$writer.Flush()
				& $updateLogs
				$state.Output | Should -Match 'install line\r\nappended while open'
			} finally { $writer.Dispose() }
			[IO.File]::WriteAllText((Join-Path $firstDir 'result.json'), '{}')
			& $updateLogs
			[IO.File]::AppendAllText($firstLog, "after completion`r`n")
			& $updateLogs
			$state.Output | Should -Not -Match 'after completion'
		} finally {
			& $runtimeModule { param($root) $script:Runs = $root } $originalRuns
		}
	}
}

Describe "WINDOWS SANDBOX STARTUP" {
	BeforeAll {
		$ConfigFolder = Join-Path $PSScriptRoot '..\Intune-App-Sandbox\Configuration'
		. (Join-Path $ConfigFolder 'New-WSBConfig.ps1')
		. (Join-Path $ConfigFolder 'New-PreLogonScriptContent.ps1')
		. (Join-Path $ConfigFolder 'New-LogonScriptContent.ps1')

		function Invoke-TestBootstrap {
			param([string]$Command, [string]$TempFolder)

			$Process = [System.Diagnostics.ProcessStartInfo]::new()
			$Process.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
			$Process.Arguments = $Command -replace '^powershell\.exe ', ''
			$Process.UseShellExecute = $false
			$Process.RedirectStandardError = $true
			$Process.RedirectStandardOutput = $true
			$Process.EnvironmentVariables['TEMP'] = $TempFolder
			$Process.EnvironmentVariables['TMP'] = $TempFolder
			$Child = [System.Diagnostics.Process]::Start($Process)
			$stdout = $Child.StandardOutput.ReadToEndAsync()
			$stderr = $Child.StandardError.ReadToEndAsync()
			try {
				if (!$Child.WaitForExit(60000)) {
					Stop-Process -Id $Child.Id
					throw 'The generated launcher did not finish within 60 seconds.'
				}
				[pscustomobject]@{
					ExitCode = $Child.ExitCode
					Stdout = $stdout.GetAwaiter().GetResult()
					Stderr = $stderr.GetAwaiter().GetResult()
				}
			}
			finally {
				$Child.Dispose()
			}
		}

		function New-TestSandboxStartupFixture {
			param([string]$Root, [switch]$FailProvisioning)

			$desktop = Join-Path $Root 'Desktop'
			$bin = Join-Path $desktop 'bin'
			$work = Join-Path $desktop 'work'
			$source = Join-Path $Root 'DecodedFixture'
			$temp = Join-Path $Root 'Temp'
			$packageFolder = Join-Path $desktop 'Install-App'
			foreach ($directory in $bin, $work, $source, $temp, $packageFolder) {
				$null = [IO.Directory]::CreateDirectory($directory)
			}
			$package = Join-Path $packageFolder 'Install-App.intunewin'
			[IO.File]::WriteAllText($package, 'fixture')
			[IO.File]::WriteAllText((Join-Path $source 'Install-App.ps1'), 'exit 0')
			Add-Type -AssemblyName System.IO.Compression.FileSystem
			[IO.Compression.ZipFile]::CreateFromDirectory($source, (Join-Path $work 'Install-App.intunewin.decoded'))

			$helper = @'
$fixtureWork = Join-Path (Split-Path -Parent $PSScriptRoot) 'work'
function New-ToastNotification {}
function Start-Process {
    [CmdletBinding()]
    param($FilePath, $ArgumentList, [switch]$NoNewWindow, [switch]$PassThru, [switch]$Wait, $WindowStyle)
    if ($PassThru) { return [pscustomobject]@{ ExitCode = 0 } }
    [IO.File]::WriteAllText((Join-Path $fixtureWork 'companion-started.txt'), '')
}
function Import-Module {}
function Read-SandboxJson { [pscustomobject]@{ DecodedRoot = $fixtureWork; Stage = 'Provisioning' } }
function Resolve-SandboxPath($Root, $Path) { Join-Path $Root $Path }
function Write-SandboxJson {}
function Start-SandboxOperation {
    param($Action, $Source, [switch]$Initial)
    if ($Action -ne 'Install' -or $Source -ne 'Decoded' -or !$Initial) { throw 'Unexpected operation request.' }
    [IO.File]::WriteAllText((Join-Path $fixtureWork 'initial-scheduled.txt'), '')
    'fixture-run'
}
function New-ScheduledTaskAction { [pscustomobject]@{} }
function New-ScheduledTaskTrigger { [pscustomobject]@{} }
function New-ScheduledTaskPrincipal { [pscustomobject]@{} }
function New-ScheduledTaskSettingsSet { [pscustomobject]@{} }
function Register-ScheduledTask {}
function Start-ScheduledTask {
    [IO.File]::WriteAllText((Join-Path $fixtureWork 'fallback-scheduled.txt'), '')
    Write-Host 'fallback scheduled'
}
'@
			Set-Content -LiteralPath (Join-Path $bin 'New-ToastNotification.ps1') -Value $helper -Encoding UTF8
			$initializer = if ($FailProvisioning) { "throw 'provisioning fixture failure'" } else { '' }
			Set-Content -LiteralPath (Join-Path $bin 'Initialize-SandboxCompanion.ps1') -Value $initializer -Encoding UTF8
			$params = @{
				ToastNotificationPath = $bin
				ToastTitle = 'Intune App Sandbox'
				SandboxTempFolder = $work
				FullStartupPath = $package
				SandboxDesktopPath = $desktop
				FileName = 'Install-App.intunewin'
				FileNameZIP = 'Install-App.zip'
				FileNameRun = 'Install-App.ps1'
				PackageFolderName = 'Install-App'
				SessionContextPath = 'Install-App_Session.json'
				RunAsUser = $false
			}
			$preLogonPath = Join-Path $bin 'Install-App_PreLogonCommand.ps1'
			Set-Content -LiteralPath $preLogonPath -Value (New-PreLogonScriptContent -SandboxDesktopPath $desktop -PackageFolderName 'Install-App') -Encoding UTF8
			Set-Content -LiteralPath (Join-Path $bin 'Install-App_LogonCommand.ps1') -Value (New-LogonScriptContent -Params $params) -Encoding UTF8
			[pscustomobject]@{
				Desktop = $desktop
				Work = $work
				Temp = $temp
				Command = ('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $preLogonPath)
			}
		}
	}

	It "creates a quoted launcher and Companion session for both execution contexts" {
		$folderName = "Install Bob's App & Tools [QA]"
		$fixture = Join-Path $TestDrive 'HostFixture'
		$packageFolder = Join-Path $fixture $folderName
		$packagePath = Join-Path $packageFolder "$folderName.intunewin"
		$operatingFolder = Join-Path $fixture 'SandboxEnvironment'
		$bin = Join-Path $operatingFolder 'bin'
		$null = [IO.Directory]::CreateDirectory($packageFolder)
		$null = [IO.Directory]::CreateDirectory($fixture)
		$null = [IO.Directory]::CreateDirectory($bin)
		[IO.File]::WriteAllText($packagePath, '')
		[IO.File]::WriteAllText((Join-Path $bin 'IntuneAppSandbox.ModuleVersion.txt'), '1.4.0')
		foreach ($name in 'New-WSBConfig.ps1', 'New-LogonScriptContent.ps1', 'New-PreLogonScriptContent.ps1') {
			Copy-Item -LiteralPath (Join-Path $ConfigFolder $name) -Destination $fixture
		}
		$script = [IO.File]::ReadAllText((Join-Path $ConfigFolder 'Invoke-Test.ps1'))
		$script = $script.Replace("'C:\SandboxEnvironment'", "'$($operatingFolder.Replace("'", "''"))'")
		$fixtureScript = Join-Path $fixture 'Invoke-Test.ps1'
		[IO.File]::WriteAllText($fixtureScript, $script)
		Mock Start-Process {}

		foreach ($runAsUser in $false, $true) {
			& $fixtureScript -PackagePath $packagePath -RunAsUser:$runAsUser
			$wsbPath = Join-Path $operatingFolder "$folderName.wsb"
			$config = [xml](Get-Content -LiteralPath $wsbPath -Raw)
			$config.Configuration.LogonCommand.Command | Should -Be "powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"C:\Users\WDAGUtilityAccount\Desktop\bin\${folderName}_PreLogonCommand.ps1`""
			$context = Get-Content -LiteralPath (Join-Path $bin "${folderName}_Session.json") -Raw | ConvertFrom-Json
			$context.PackageFolder | Should -Be $folderName
			$context.Setup | Should -Be "$folderName.ps1"
			$context.Identity | Should -Be $(if ($runAsUser) { 'WDAGUtilityAccount' } else { 'SYSTEM' })
			$logon = Get-Content -LiteralPath (Join-Path $bin "${folderName}_LogonCommand.ps1") -Raw
			$logon | Should -Match 'Initialize-SandboxCompanion\.ps1'
			$logon | Should -Match 'Start-SandboxOperation -Action Install -Source Decoded -Initial'
		}
		Should -Invoke Start-Process -Times 2 -Exactly -ParameterFilter { $FilePath -eq $wsbPath }
	}

	It "does not create or remove a desktop error log after successful startup" {
		$desktop = Join-Path $TestDrive "Success's Desktop"
		$bin = Join-Path $desktop 'bin'
		$temp = Join-Path $TestDrive 'SuccessTemp'
		$null = [IO.Directory]::CreateDirectory($bin)
		$null = [IO.Directory]::CreateDirectory($temp)
		$preLogonPath = Join-Path $bin 'Success_PreLogonCommand.ps1'
		$logonPath = Join-Path $bin 'Success_LogonCommand.ps1'
		$desktopLog = Join-Path $desktop 'Intune-App-Sandbox-startup.log'
		Set-Content -LiteralPath $preLogonPath -Value (New-PreLogonScriptContent -SandboxDesktopPath $desktop -PackageFolderName 'Success') -Encoding UTF8
		Set-Content -LiteralPath (Join-Path $bin 'New-ToastNotification.ps1') -Value 'function New-ToastNotification {}'
		Set-Content -LiteralPath $logonPath -Value 'Write-Host "startup complete"'
		$command = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $preLogonPath

		$result = Invoke-TestBootstrap -Command $command -TempFolder $temp
		$result.ExitCode | Should -Be 0
		$result.Stdout | Should -Match 'startup complete'
		Test-Path -LiteralPath $desktopLog | Should -BeFalse
		@(Get-ChildItem -LiteralPath $temp -Filter 'Intune-App-Sandbox-startup-*.log').Count | Should -Be 0

		Set-Content -LiteralPath $desktopLog -Value 'previous diagnostic'
		$result = Invoke-TestBootstrap -Command $command -TempFolder $temp
		$result.ExitCode | Should -Be 0
		(Get-Content -LiteralPath $desktopLog -Raw).Trim() | Should -Be 'previous diagnostic'
	}

	It "launches the bootstrap for a package folder containing spaces and punctuation" {
		$FolderName = 'Install Bob''s App & Tools [QA]'
		$BinFolder = Join-Path $TestDrive 'bin'
		$PackageFolder = Join-Path $TestDrive $FolderName
		New-Item -Path $BinFolder, $PackageFolder -ItemType Directory | Out-Null
		$TempFolder = Join-Path $TestDrive 'FailureTemp'
		$null = [IO.Directory]::CreateDirectory($TempFolder)
		$PreLogonPath = Join-Path $BinFolder "${FolderName}_PreLogonCommand.ps1"
		$LogonPath = Join-Path $BinFolder "${FolderName}_LogonCommand.ps1"

		$WsbPath = Join-Path $TestDrive "$FolderName.wsb"
		New-WSBConfig -OutputPath $WsbPath -HostFolder $PackageFolder -BinFolder $BinFolder -PreLogonScriptPath $PreLogonPath | Out-Null
		$Config = [xml](Get-Content -LiteralPath $WsbPath -Raw)
		$PreLogonCommand = $Config.Configuration.LogonCommand.Command

		# Run the generated launcher with harmless stand-ins for the guest-only commands.
		$PreLogon = New-PreLogonScriptContent -SandboxDesktopPath $TestDrive -PackageFolderName $FolderName
		Set-Content -LiteralPath $PreLogonPath -Value $PreLogon -Encoding UTF8
		Set-Content -LiteralPath (Join-Path $BinFolder 'New-ToastNotification.ps1') -Value 'function New-ToastNotification { Write-Host "toast helper reached" }'
		Set-Content -LiteralPath $LogonPath -Value 'New-ToastNotification; throw "logon error recorded"'

		$Result = Invoke-TestBootstrap -Command $PreLogonCommand -TempFolder $TempFolder
		$Result.ExitCode | Should -Not -Be 0
		$Result.Stdout | Should -Match 'toast helper reached'
		$Result.Stderr | Should -Match 'logon error recorded'

		$Transcript = Get-Content -LiteralPath (Join-Path $TestDrive 'Intune-App-Sandbox-startup.log') -Raw
		$Transcript | Should -Match 'toast helper reached'
		$Transcript | Should -Match 'logon error recorded'
		@(Get-ChildItem -LiteralPath $TempFolder -Filter 'Intune-App-Sandbox-startup-*.log').Count | Should -Be 0
	}

	It "writes a desktop error if the startup transcript cannot be started" {
		$desktop = Join-Path $TestDrive 'TranscriptFailureDesktop'
		$bin = Join-Path $desktop 'bin'
		$null = [IO.Directory]::CreateDirectory($bin)
		$invalidTemp = Join-Path $TestDrive 'NotADirectory'
		[IO.File]::WriteAllText($invalidTemp, 'fixture')
		$preLogonPath = Join-Path $bin 'Failure_PreLogonCommand.ps1'
		Set-Content -LiteralPath $preLogonPath -Value (New-PreLogonScriptContent -SandboxDesktopPath $desktop -PackageFolderName 'Failure') -Encoding UTF8
		Set-Content -LiteralPath (Join-Path $bin 'New-ToastNotification.ps1') -Value 'function New-ToastNotification {}'
		Set-Content -LiteralPath (Join-Path $bin 'Failure_LogonCommand.ps1') -Value 'Write-Host "unexpected startup"'
		$command = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $preLogonPath

		$result = Invoke-TestBootstrap -Command $command -TempFolder $invalidTemp
		$result.ExitCode | Should -Not -Be 0
		$result.Stdout | Should -Not -Match 'unexpected startup' -Because $result.Stderr
		$desktopLog = Join-Path $desktop 'Intune-App-Sandbox-startup.log'
		Test-Path -LiteralPath $desktopLog -PathType Leaf | Should -BeTrue
		Get-Content -LiteralPath $desktopLog -Raw | Should -Not -BeNullOrEmpty
	}

	It "starts the Companion and initial operation without creating a desktop error log" {
		$fixture = New-TestSandboxStartupFixture -Root (Join-Path $TestDrive 'CompanionSuccess')
		$result = Invoke-TestBootstrap -Command $fixture.Command -TempFolder $fixture.Temp
		$result.ExitCode | Should -Be 0 -Because $result.Stderr
		Test-Path -LiteralPath (Join-Path $fixture.Work 'initial-scheduled.txt') | Should -BeTrue
		Test-Path -LiteralPath (Join-Path $fixture.Work 'companion-started.txt') | Should -BeTrue
		Test-Path -LiteralPath (Join-Path $fixture.Desktop 'Intune-App-Sandbox-startup.log') | Should -BeFalse
		@(Get-ChildItem -LiteralPath $fixture.Temp -Filter 'Intune-App-Sandbox-startup-*.log').Count | Should -Be 0
	}

	It "reports Companion provisioning failure while continuing the fallback installation" {
		$fixture = New-TestSandboxStartupFixture -Root (Join-Path $TestDrive 'CompanionFailure') -FailProvisioning
		$result = Invoke-TestBootstrap -Command $fixture.Command -TempFolder $fixture.Temp
		$result.ExitCode | Should -Be 0
		$result.Stdout | Should -Match 'fallback scheduled'
		Test-Path -LiteralPath (Join-Path $fixture.Work 'fallback-scheduled.txt') | Should -BeTrue
		$transcript = Get-Content -LiteralPath (Join-Path $fixture.Desktop 'Intune-App-Sandbox-startup.log') -Raw
		$transcript | Should -Match 'provisioning fixture failure'
		$transcript | Should -Match 'fallback scheduled'
		Get-Content -LiteralPath (Join-Path $fixture.Work 'CompanionProvisioning.log') -Raw | Should -Match 'provisioning fixture failure'
		@(Get-ChildItem -LiteralPath $fixture.Temp -Filter 'Intune-App-Sandbox-startup-*.log').Count | Should -Be 0
	}
}

Describe "VS CODE EXTENSION COMPATIBILITY" {
	It "accepts the extension's package path and user-context arguments" {
		$ScriptPath = Join-Path $PSScriptRoot '..\Intune-App-Sandbox\Configuration\Invoke-Test.ps1'
		$Tokens = $null
		$ParseErrors = $null
		$Ast = [System.Management.Automation.Language.Parser]::ParseFile($ScriptPath, [ref]$Tokens, [ref]$ParseErrors)
		$ParseErrors | Should -BeNullOrEmpty

		$ParameterNames = @($Ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
		$ParameterNames | Should -Contain 'PackagePath'
		$ParameterNames | Should -Contain 'RunAsUser'
	}
}