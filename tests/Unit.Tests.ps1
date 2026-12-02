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
		$state = @{ LogRuns = (New-Object System.Collections.ArrayList); LogContents = @{}; ClearedLogs = @{}; Output = '' }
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
		} finally {
			& $runtimeModule { param($root) $script:Runs = $root } $originalRuns
		}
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