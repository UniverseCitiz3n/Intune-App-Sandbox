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
- Log streaming: the generated logon script calls `Register-SandboxLogSync.ps1` before Companion provisioning. It stages `Runtime/SandboxLogSync.psm1` and `Runtime/Start-SandboxLogSync.ps1` to `%ProgramData%\IntuneAppSandbox\LogSync` and starts the SYSTEM task `IntuneAppSandbox-LogSync`, which copies logs to `<package>\Test artefacts\IntuneAppSandboxLogs\<yyyyMMdd-HHmmss>_<id8>`. Companion result exports also live under `<package>\Test artefacts`. Registration failure must stay non-fatal for the installation.
- All Companion operations in a Sandbox session append their timestamped events and labelled output to the guest `Runs\Companion.log`, streamed as `CompanionRuns\Companion.log` without run-ID folders. Preserve guest-local per-run files for the live view and result exports.
- Log copies append from the destination length (the commit point), so restarts never duplicate or skip bytes. Truncation or recreation starts a `.genN` file; renames are followed by file ID. Never rewrite or delete an existing destination file.
- Publishers call `Request-SandboxLogSync` (worker) or the inline equivalent (fallback runner) before writing the `.code` marker, `detection.csv`, or result exports. A missing log sync engine must be a silent no-op.
- Do not move payload execution into WPF event handlers or start a nested Sandbox from inside the Companion.
- Treat cancellation as interruption, not rollback. Do not claim a zero exit code proves Intune detection or successful installation.
- Open optional IME/PSADT log folders only when they exist; do not imply this module installs or simulates IME.

## Windows Integration

- [New-WSBConfig.ps1](Intune-App-Sandbox/Configuration/New-WSBConfig.ps1) XML-escapes mapped paths and the logon command.
- The package source mapping is writable; the `bin` mapping is read-only.
- Context menu registry paths are under HKEY_CLASSES_ROOT. Existing setup uses a temporary `HKCR_SD:` registry drive.
- The decoder executable is required in the guest; the packer executable is downloaded separately during host setup/update.

## Testing and Documentation

- [tests/Unit.Tests.ps1](tests/Unit.Tests.ps1) verifies staged assets, generated script parsing, runtime path validation, explicit uninstall selection, launcher argument compatibility, and the log sync engine and registrar.
- Run Pester with `Invoke-Pester .\tests\Unit.Tests.ps1`.
- Parse generated scripts with Windows PowerShell 5.1 as well as the current `pwsh` CI lane.
- Keep user documentation in [README.md](README.md) aligned with the actual WSB mapping permissions and guest runtime.
- New files under `Configuration/` that CI must lint belong in the ScriptAnalyzer `$paths` list in [psgallery.yml](.github/workflows/psgallery.yml).

## Validation with the test harness

Unit tests run on the host and cannot prove Windows Sandbox behavior. Any change under `Configuration/` must also be validated with the sibling [Intune-App-Sandbox-test-harness](https://github.com/UniverseCitiz3n/Intune-App-Sandbox-test-harness) repository, checked out next to this one. This covers logon and pre-logon script generation, `Runtime/`, `Companion/`, WSB generation, and staged files. Every implementation plan for such a change must list these steps:

1. Run `Invoke-Pester .\tests\Unit.Tests.ps1` on Windows PowerShell 5.1 and `pwsh`, then PSScriptAnalyzer with the CI exclusions.
2. In the harness checkout, run `.\tests\Sandbox\Build.ps1 -ModuleSource <this repo>\Intune-App-Sandbox -Profile Core` (or `-Profile Companion` for Companion or runtime changes) and record the run ID.
3. Run the guest smoke scripts through sandbox-mcp as described in the harness `tests\Sandbox\README.md`: check status and start the sandbox with networking off, then copy in, `Smoke.ps1`, `CompanionSmoke.ps1` for the Companion profile, and feature smokes such as `LogSyncSmoke.ps1`. Finish with copy out, collect app errors, and stop the sandbox.
4. Run the harness `tests\Sandbox.Tests.ps1` with `$env:INTUNE_SANDBOX_MODULE_SOURCE` pointing at this repo's module folder.
5. For changes that affect real WSB, scheduled-task, or mapped-folder behavior, also run a manual `Invoke-Test.ps1` end-to-end test with a disposable package. It requires an elevated `Add-SandboxShell` from the branch, which changes `C:\SandboxEnvironment` and HKCR, so get explicit user consent first.

New runtime files must be added to the harness `Build.ps1` required-file lists in a paired harness pull request. Merge the module pull request first, because the harness lists fail against an older module.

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
