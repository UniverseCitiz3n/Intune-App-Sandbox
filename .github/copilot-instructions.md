# Intune-App-Sandbox AI Coding Instructions

## Project Overview
PowerShell module for testing Intune Win32 app deployment packages locally using Windows Sandbox. The module is published to PSGallery as `Intune-App-Sandbox`.

## Architecture

- **Module root:** [Intune-App-Sandbox/](Intune-App-Sandbox/) contains the `.psd1` manifest and `.psm1` loader.
- **Public functions:** [Intune-App-Sandbox/Public/](Intune-App-Sandbox/Public/) contains exported setup/update cmdlets.
- **Configuration:** [Intune-App-Sandbox/Configuration/](Intune-App-Sandbox/Configuration/) is recursively copied to `C:\SandboxEnvironment\bin`.
- **Companion:** `Configuration/Companion/` contains the loose WPF launcher and XAML. `Configuration/Runtime/` contains the GUI-independent operation module and worker.

The module loader dot-sources Public scripts and exports their basenames:
```powershell
$Public = @(Get-ChildItem -Recurse -Path $PSScriptRoot\Public\*.ps1)
foreach ($import in $Public) { . $import.fullname }
Export-ModuleMember -Function $Public.Basename
```

## Critical Workflow

1. `Add-SandboxShell` stages configuration and records the module version; `Update-SandboxShell` refreshes staged files.
2. Right-click a folder and select **Pack with IntunewinUtil** to create an `.intunewin` package.
3. Right-click the package and select a SYSTEM or User Sandbox test. Keep `Invoke-Test.ps1 -PackagePath ... [-RunAsUser]` compatible for VS Code and CLI callers.
4. The generated guest logon script decodes the package, provisions the desktop Companion in guest-local ProgramData, then schedules the initial install through the shared runtime worker.
5. The Companion can retry installation or explicitly uninstall from decoded `C:\Temp` sources or the original mapped package folder.

## Package and Installer Conventions

- The package folder name must match the standard PowerShell install script name.
- PSADT v3 uses `Deploy-Application.exe`; validate the package-local `Deploy-Application.ps1` declares `DeploymentType` before offering uninstall.
- PSADT v4 uses `Invoke-AppDeployToolkit.ps1`; validate its `DeploymentType` parameter before offering uninstall.
- Standard-package uninstall requires a selected `.ps1` script contained in the selected source root. Never execute registry `UninstallString` values.
- Original package folders are writable mappings. Original-source operations and exported results can modify the host package directory; keep the warning visible.

## Sandbox Runtime

- `Initialize-SandboxCompanion.ps1` validates and copies the runtime assets, records the guest session context, and verifies a desktop shortcut.
- `Runtime/SandboxOperations.psm1` validates source paths and requests, serializes operation state, and enforces a single active run.
- `Runtime/Invoke-SandboxOperation.ps1` executes package entry points in a separate worker, captures output and exit status, and exports operation results.
- Do not move payload execution into WPF event handlers or start a nested Sandbox from inside the Companion.
- Treat cancellation as interruption, not rollback. Do not claim a zero exit code proves Intune detection or successful installation.
- Open optional IME/PSADT log folders only when they exist; do not imply this module installs or simulates IME.

## Windows Integration

- [New-WSBConfig.ps1](Intune-App-Sandbox/Configuration/New-WSBConfig.ps1) XML-escapes mapped paths and the logon command.
- The package source mapping is writable; the `bin` mapping is read-only.
- Context menu registry paths are under HKEY_CLASSES_ROOT. Existing setup uses a temporary `HKCR_SD:` registry drive.
- The decoder executable is required in the guest; the packer executable is downloaded separately during host setup/update.

## Testing and Documentation

- [tests/Unit.Tests.ps1](tests/Unit.Tests.ps1) verifies staged assets, generated script parsing, runtime path validation, explicit uninstall selection, and launcher argument compatibility.
- Run Pester with `Invoke-Pester .\tests\Unit.Tests.ps1`.
- Parse generated scripts with Windows PowerShell 5.1 as well as the current `pwsh` CI lane.
- Keep user documentation in [README.md](README.md) aligned with the actual WSB mapping permissions and guest runtime.

## Development

1. Edit scripts/assets under `Intune-App-Sandbox/`.
2. Import locally with `Import-Module .\Intune-App-Sandbox\Intune-App-Sandbox.psd1 -Force`.
3. Run focused Pester tests and AST parsing.
4. For a live package test, use a disposable package folder. Never use a shared host package directory for original-source tests.

## Common Gotchas

1. Setup/update operations require an elevated PowerShell session.
2. Windows Sandbox must be available; enabling the feature can require a restart.
3. Context-menu commands must quote `%V` paths containing spaces.
4. Do not assume the desktop Companion is usable until its guest-local payload and shortcut have been verified.
