# Intune-App-Sandbox

[![PowerShell Gallery Version](https://img.shields.io/powershellgallery/v/Intune-App-Sandbox)](https://www.powershellgallery.com/packages/Intune-App-Sandbox)
[![PowerShell Gallery Downloads](https://img.shields.io/powershellgallery/dt/Intune-App-Sandbox)](https://www.powershellgallery.com/packages/Intune-App-Sandbox)
[![License](https://img.shields.io/github/license/UniverseCitiz3n/Intune-App-Sandbox)](LICENSE)

> 🧪 Test your Intune Win32 app deployment packages locally using Windows Sandbox before deploying to production.

A PowerShell module that enables you to pack and test [Win32 Content Prep Tool](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool) packages (`.intunewin`) in an isolated Windows Sandbox environment—no need to deploy to actual devices during development.

## ✨ Features

- **One-click packaging** — Right-click any folder to create `.intunewin` packages
- **Isolated testing** — Run packages in Windows Sandbox without affecting your system
- **SYSTEM and user-context execution** — Test packages as SYSTEM or as the Sandbox user
- **PSADT support** — Automatic detection of PowerShell App Deployment Toolkit (v3 & v4) packages
- **Exit code capture** — Retrieve `$LASTEXITCODE` from script execution for validation
- **Toast notifications** — Visual progress feedback inside the Sandbox
- **Sandbox desktop companion** — Retry installation, test an explicit uninstall, and inspect run logs
- **Real-time log streaming** — PSADT, Intune Management Extension, and temp logs are copied to the host package folder while the test runs

## 📋 Prerequisites

- Windows 10/11 Pro, Enterprise, or Education
- PowerShell 5.1 or later
- Administrator privileges
- Windows Sandbox feature (will be enabled automatically if not already)

## 🚀 Installation

### Install from PowerShell Gallery

```powershell
Install-Module -Name Intune-App-Sandbox
```

### Initial Setup

Run the setup wizard to configure context menu integration:

```powershell
Add-SandboxShell
```

This will:
1. Enable the Windows Sandbox feature (if needed)
2. Create the operating folder at `C:\SandboxEnvironment`
3. Download the latest `IntuneWinAppUtil.exe` from Microsoft
4. Add right-click context menu options

You can choose which context menu items to install:
| Option | Description |
|--------|-------------|
| **Run test in Sandbox (SYSTEM)** | Test `.intunewin` files as SYSTEM |
| **Run test in Sandbox (User)** | Test `.intunewin` files as `WDAGUtilityAccount` |
| **Pack with IntunewinUtil** | Package folders into `.intunewin` format |
| **Both** | Install both options (recommended) |

## 🔄 Updating

```powershell
Update-Module -Name Intune-App-Sandbox
Update-SandboxShell
```

If provisioning reports `Required Companion file is missing: Companion\Start-Companion.ps1`, check `C:\SandboxEnvironment\bin` on the host. The launcher belongs under `Companion` and the worker under `Runtime`, not directly in `bin`. From an elevated PowerShell session, run `Update-SandboxShell` with the corrected module loaded, then start a fresh Sandbox. No package rebuild is needed.

## 📖 Usage

### Packaging a Script

1. Create a folder with the **same name** as your install script:
   ```
   📁 Install-VSCode/
       📄 Install-VSCode.ps1
       📄 VSCodeSetup.exe
       📄 config.json
   ```

2. Right-click the folder → **Pack with IntunewinUtil**

3. The `.intunewin` file is created in the same folder

![Pack](packintuneutil.gif)

### Testing a Package

1. Right-click the `.intunewin` file → **Run test in Sandbox (SYSTEM)** or **Run test in Sandbox (User)**

2. Windows Sandbox decodes the package, provisions the Companion, and starts the initial installation
3. The Companion opens automatically while the initial installation runs; use it to inspect live logs, repeat an installation, or run an uninstall

Extraction uses .NET's built-in ZIP support. You do not need to install the `Expand-Archive` cmdlet in the Sandbox.

The companion can run from **decoded files in `C:\Temp`** or from the **original mapped package folder**. Decoded files are selected by default. The original folder is writable from Sandbox, so changes made there also affect the host folder; the companion warns before using it.

For standard packages, uninstall requires you to select a package-local `.ps1` uninstall script. PSADT v3/v4 uninstall is offered only when the detected toolkit entry point declares its `DeploymentType` parameter. Registry `UninstallString` values are inventory data only and are never run automatically.

Runs are isolated under `C:\ProgramData\IntuneAppSandbox\Runs`. GUI run logs and results are exported under `Test artefacts` in the mapped package folder, with each result run in a single-level `IntuneAppSandboxResults\<yyyyMMdd-HHmmss-fff>_<action>` folder (UTC). The live log view wraps long lines and follows new output only while already scrolled to the bottom. The original automatic installation continues to export its numeric `.code` marker and `detection.csv`. Inventory is a snapshot of registry entries in the operation's execution context, not Intune detection or proof that an application installed correctly.

The live view keeps output from runs observed while the Companion is open. **Clear live view** hides existing output without deleting log files; new output continues to appear. **Reload logs** restores the observed runs from their saved logs. When the Companion is reopened, it initially shows the active or most recent run.

PowerShell package output is captured as plain text, including host messages, warnings, and errors, so stopping a run does not expose serialized CLIXML in the live view.

The companion can open `C:\Temp`, Intune Management Extension logs when installed, and a known PSADT log directory when present. Missing optional log folders are reported as unavailable. Stopping an operation attempts to terminate the package process and its observed descendants. Processes launched outside that tree may remain. Stop is not rollback; an interrupted run requires a fresh Sandbox before another test. If termination cannot be confirmed, the run remains gated and reports the error.

The VS Code extension can also launch `Invoke-Test.ps1` directly. Its `-PackagePath` parameter and optional `-RunAsUser` switch remain supported.

![Test](testsandbox.gif)

### Real-time log streaming

Before the Companion is provisioned, the Sandbox starts a background log copier as a SYSTEM scheduled task named `IntuneAppSandbox-LogSync`. About once per second it appends new log content to the mapped package folder on the host. You can follow installer logs in a host editor while the test runs, and they remain after the Sandbox closes.

Each Sandbox session writes to its own folder, so earlier sessions are never overwritten:

```
📁 <package folder>\Test artefacts\
    📁 IntuneAppSandboxLogs\
        📁 20240101-120000_1a2b3c4d\       # <start time>_<session id>
            📁 PSADT-WindowsLogsSoftware\  # C:\Windows\Logs\Software (*.log, *.lo_, recursive)
            📁 PSADT-ProgramData\          # C:\ProgramData\PSAppDeployToolkit\Logs (*.log, *.lo_, recursive)
            📁 PSADT-Package\               # C:\Temp\Logs in the decoded package (*.log, *.lo_, recursive)
            📁 PSADT-OriginalPackage\       # Logs in the original mapped package (*.log, *.lo_, recursive)
            📁 IME\                         # Intune Management Extension logs (*.log, recursive)
            📁 WindowsTemp\                 # C:\Windows\Temp\*.log
            📁 UserTemp\                    # The Sandbox user's %TEMP%\*.log
            📁 CompanionRuns\
                📄 Companion.log            # operation timeline for this Sandbox session
                📁 <run-id>\
                    📄 stdout.log            # captured output for this run
                    📄 stderr.log            # captured errors for this run
            📁 _LogSync\                    # manifest.json and the copier's own LogSync.log
    📁 IntuneAppSandboxResults\
        📁 20261208-123456-789_Install\
```

Source folders that do not exist are skipped, and they are picked up if they appear later. `_LogSync\manifest.json` lists the source and destination of every copied file.
All Companion runs in one Sandbox session append operation events to `CompanionRuns\Companion.log`. Timestamped entries identify each run's action, source, entry point, execution context, stop requests, and outcome. Captured stdout and stderr are streamed separately under `CompanionRuns\<run-id>\`, including for the initial install. The Companion uses the guest-local run files for its live view, and result exports retain their per-run diagnostic copies. Other run records, including request data and inventory files, are not streamed. Installer and IME logs remain separate byte-exact copies. Logs may contain sensitive installer output; protect the mapped package folder accordingly.

- **Exact copies.** Bytes are appended unchanged, so UTF-8 and UTF-16 logs keep their encoding.
- **Truncated or recreated logs.** If a log is truncated, overwritten, or deleted and recreated, the existing copy is kept unchanged and the new content goes to a new generation file such as `Setup.gen2.log`.
- **Rotated logs.** When a log is renamed (for example a PSADT `.log` rotated to `.lo_`), the rest of its content is still appended to the original copy and the manifest records the new name. A new file at the original path gets a new generation file.
- **Locked logs.** Files opened exclusively by a writer are retried with increasing delay (up to 30 seconds) and catch up once they can be read.
- **Before results are published.** The installation worker asks the copier to flush and waits up to 5 seconds before it writes the `.code` marker, `detection.csv`, and the `Test artefacts\IntuneAppSandboxResults` export. A missed flush only means the copy lags behind by up to one poll interval.
- **Closing the Sandbox.** The final copy is best-effort. Closing the window stops the virtual machine immediately, so content written in the last second or so may be missing.
- **Skipped files.** Hard-linked files and folders reached through junctions or symbolic links are skipped. A file whose host destination path exceeds the Windows path limit fails on its own without stopping other files; its error is recorded in the manifest.

Log streaming is best-effort and never blocks the test. If it cannot start, the installation continues and `Intune-App-Sandbox-startup.log` on the Sandbox desktop reports `Log streaming is unavailable`.

> **Before repacking:** IntuneWinAppUtil packs the whole folder. Delete or move `Test artefacts`, the `.code` marker, and `detection.csv` from the package folder before you pack it again.

### PSADT Package Support

The module automatically detects PowerShell App Deployment Toolkit packages:

| Package Type | Detection | Setup File |
|--------------|-----------|------------|
| **PSADT v3** | Folder name contains `PSADT` | `Deploy-Application.exe` |
| **PSADT v4** | Package contains `Invoke-AppDeployToolkit.ps1` | `Invoke-AppDeployToolkit.ps1` |
| **Standard** | Any other folder | `<FolderName>.ps1` |

## ⚙️ How It Works

### Architecture Overview

```
┌─────────────────────────────────────────────────────────────────┐
│                        HOST MACHINE                             │
├─────────────────────────────────────────────────────────────────┤
│  Right-click .intunewin                                         │
│         │                                                       │
│         ▼                                                       │
│  ┌─────────────────┐    ┌──────────────────────────────────┐   │
│  │ Invoke-Test.ps1 │───▶│ Generate .wsb configuration file │   │
│  └─────────────────┘    └──────────────────────────────────┘   │
│                                    │                            │
│         ┌──────────────────────────┘                            │
│         ▼                                                       │
│  ┌─────────────────────────────────────────────────────────────┐│
│  │                    WINDOWS SANDBOX                          ││
│  │  ┌───────────────────────────────────────────────────────┐  ││
│  │  │ 1. Decode .intunewin using IntuneWinAppUtilDecoder    │  ││
│  │  │ 2. Extract package contents to C:\Temp                │  ││
│  │  │ 3. Copy the companion to guest-local ProgramData       │  ││
│  │  │ 4. Schedule the initial install in the selected context│  ││
│  │  │ 5. Capture operation results and create a desktop link │  ││
│  │  │ 6. Run later GUI requests through the same worker      │  ││
│  │  └───────────────────────────────────────────────────────┘  ││
│  └─────────────────────────────────────────────────────────────┘│
└─────────────────────────────────────────────────────────────────┘
```

### Sandbox Configuration

A `.wsb` file is dynamically generated with:

```xml
<Configuration>
  <VGpu>Enable</VGpu>
  <Networking>Enable</Networking>
  <MappedFolders>
    <MappedFolder>
      <HostFolder>C:\Path\To\Your\Package</HostFolder>
      <ReadOnly>false</ReadOnly>
    </MappedFolder>
    <MappedFolder>
      <HostFolder>C:\SandboxEnvironment\bin</HostFolder>
      <ReadOnly>true</ReadOnly>
    </MappedFolder>
  </MappedFolders>
  <LogonCommand>
    <Command>powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "C:\Users\WDAGUtilityAccount\Desktop\bin\My Package_PreLogonCommand.ps1"</Command>
  </LogonCommand>
</Configuration>
```

### Operation results

Operations use a guest-local worker and retain their exit code, output, error stream, registry inventory snapshot, and timestamps under `C:\ProgramData\IntuneAppSandbox`. For PowerShell entry points the exit code is the script's explicit `exit` code, otherwise the last native `$LASTEXITCODE`, otherwise 0 or 1 depending on whether the script succeeded. Initial-install results also keep the existing numeric `.code` marker and `detection.csv` in the mapped package folder. A zero exit code alone is not proof of successful Intune detection.

## 📁 File Structure

```
C:\SandboxEnvironment\
└── bin\
    ├── IntuneWinAppUtil.exe        # Microsoft Win32 Content Prep Tool
    ├── IntuneWinAppUtilDecoder.exe # Package decoder for Sandbox
    ├── Invoke-IntunewinUtil.ps1    # Packing script
    ├── Invoke-Test.ps1             # Test orchestration script
    ├── New-WSBConfig.ps1           # Sandbox config generator
    ├── New-LogonScriptContent.ps1  # Logon script generator
    ├── Initialize-SandboxCompanion.ps1
    ├── Register-SandboxLogSync.ps1 # Starts real-time log streaming
    ├── Companion\                  # WPF window and launcher
    ├── Runtime\                    # Shared guest operation runner and log copier
    ├── New-ToastNotification.ps1   # Toast notification helper
    └── toast.xml                   # Toast notification template
```

## 🐛 Troubleshooting

| Issue | Solution |
|-------|----------|
| Context menu not appearing | Run `Add-SandboxShell` as Administrator |
| Sandbox won't start | Ensure Windows Sandbox feature is enabled |
| Sandbox opens but the Companion or initial install does not start | Once the bootstrap runs, startup and Companion provisioning errors produce `Intune-App-Sandbox-startup.log` on the desktop; successful startup does not. A missing log does not prove success. Check installer results separately under `C:\ProgramData\IntuneAppSandbox\Runs`. After updating the scripts, start a new test from the context menu to regenerate the `.wsb` file. |
| `IntuneAppSandboxLogs` is empty or stops growing | Check `Intune-App-Sandbox-startup.log` on the Sandbox desktop for `Log streaming is unavailable`, `_LogSync\LogSync.log` in the session folder, and `C:\ProgramData\IntuneAppSandbox\LogSync\LogSync.log` inside the Sandbox. Per-file errors such as locked or over-long paths are listed in `_LogSync\manifest.json`. |
| Package fails to decode | Verify the `.intunewin` file is not corrupted |
| Script not executing | Check that folder name matches script name |

## 🤝 Contributing

Contributions are welcome! Please feel free to submit a Pull Request.

## 📄 License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.

## 👤 Author

**Maciej Horbacz** ([@UniverseCitiz3n](https://github.com/UniverseCitiz3n))

---

⭐ If this project helps you, consider giving it a star!
