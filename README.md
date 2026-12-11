# Intune-App-Sandbox

[![PowerShell Gallery Version](https://img.shields.io/powershellgallery/v/Intune-App-Sandbox)](https://www.powershellgallery.com/packages/Intune-App-Sandbox)
[![PowerShell Gallery Downloads](https://img.shields.io/powershellgallery/dt/Intune-App-Sandbox)](https://www.powershellgallery.com/packages/Intune-App-Sandbox)
[![License](https://img.shields.io/github/license/UniverseCitiz3n/Intune-App-Sandbox)](LICENSE)

Test Intune Win32 app packages on your own machine before you upload them to Intune.

Intune-App-Sandbox adds two right-click actions to File Explorer:

- **Pack with IntunewinUtil**: turns a folder into an `.intunewin` package.
- **Run test in Sandbox**: opens a clean Windows Sandbox, unpacks the `.intunewin` file, and runs its installer as SYSTEM or as a standard user.

While the test runs, a small window in the Sandbox shows the installer output. You can use it to run the install again or test the uninstall. Installer logs are copied to your package folder as they are written, so you still have them after the Sandbox closes.

## Contents

- [Requirements](#requirements)
- [Install](#install)
- [Quick start](#quick-start)
- [Prepare a package](#prepare-a-package)
- [Test a package](#test-a-package)
- [Use the Companion window](#use-the-companion-window)
- [Find results and logs](#find-results-and-logs)
- [Update](#update)
- [Troubleshooting](#troubleshooting)
- [How it works](#how-it-works)

## Requirements

- Windows 10 or 11 Pro, Enterprise, or Education. Windows Sandbox is not available on Home editions.
- Windows PowerShell 5.1 or later.
- An elevated (Run as administrator) PowerShell session for setup and updates.
- Internet access during setup, to download Microsoft's `IntuneWinAppUtil.exe`.

Setup enables the Windows Sandbox feature if it is turned off. Windows may ask you to restart afterwards.

## Install

Open PowerShell as administrator and run:

```powershell
Install-Module -Name Intune-App-Sandbox
Add-SandboxShell
```

`Add-SandboxShell` does the following:

1. Enables Windows Sandbox, if needed.
2. Copies the module's scripts to `C:\SandboxEnvironment\bin`.
3. Downloads the latest `IntuneWinAppUtil.exe` from [Microsoft's GitHub repository](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool).
4. Asks which right-click actions you want:

| Choice | What you get |
|--------|--------------|
| `1` | **Run test in Sandbox (SYSTEM)** and **Run test in Sandbox (User)** on `.intunewin` files |
| `2` | **Pack with IntunewinUtil** on folders |
| `3` | All of the above (recommended) |

## Quick start

1. Create a folder and put an install script with the same name inside it, for example `Install-VSCode\Install-VSCode.ps1`.
2. Right-click the folder and select **Pack with IntunewinUtil**.
3. Right-click the new `.intunewin` file and select **Run test in Sandbox (SYSTEM)**.
4. Watch the install in the Companion window that opens inside the Sandbox.

![Packing a folder](packintuneutil.gif)

## Prepare a package

Put everything the installer needs in one folder. **The folder name must match the name of your install script.**

```text
Install-VSCode\
    Install-VSCode.ps1      <- runs during the test
    VSCodeSetup.exe
    config.json
```

The packer creates `Install-VSCode.intunewin` in the same folder.

### PSADT packages

[PowerShell App Deployment Toolkit](https://psappdeploytoolkit.com/) packages use a different entry point. To pack them, end the folder name with `PSADT` or `PSADTv4`:

| Toolkit | Folder name ends with | Packed setup file | What the test runs |
|---------|-----------------------|-------------------|--------------------|
| PSADT v3 | `PSADT` (for example `VSCode-PSADT`) | `Deploy-Application.exe` | `Deploy-Application.exe` |
| PSADT v4 | `PSADTv4` (for example `VSCode-PSADTv4`) | `Invoke-AppDeployToolkit.exe` | `Invoke-AppDeployToolkit.ps1` |
| Standard | Anything else | `<FolderName>.ps1` | `<FolderName>.ps1` |

The test chooses the entry point from the `.intunewin` file name. A file named `Deploy-Application*.intunewin` is treated as PSADT v3, and `Invoke-AppDeployToolkit*.intunewin` as PSADT v4. The packer names the file this way for you.

## Test a package

Right-click an `.intunewin` file and select one of these actions:

| Action | Runs the installer as |
|--------|-----------------------|
| **Run test in Sandbox (SYSTEM)** | `SYSTEM`, the account Intune uses for device-context apps |
| **Run test in Sandbox (User)** | `WDAGUtilityAccount`, the signed-in Sandbox user |

Windows Sandbox then:

1. Decodes the `.intunewin` file and extracts it to `C:\Temp`.
2. Starts copying logs to your package folder (see [Live log copies](#live-log-copies)).
3. Opens the Companion window and adds a shortcut to it on the Sandbox desktop.
4. Runs the installer and shows progress in toast notifications.

The Sandbox has network access. Everything you change inside it is discarded when you close it, **except changes to your package folder** (see the warning below).

![Testing a package](testsandbox.gif)

> [!WARNING]
> Your package folder is mapped into the Sandbox **with write access**. Anything the Sandbox writes there also changes the folder on your computer. Test with a copy of the package, not a shared or production folder.

### Run a test from the command line

You can also start a test without File Explorer, for example from VS Code or a script:

```powershell
C:\SandboxEnvironment\bin\Invoke-Test.ps1 -PackagePath 'C:\Packages\Install-VSCode\Install-VSCode.intunewin'
C:\SandboxEnvironment\bin\Invoke-Test.ps1 -PackagePath 'C:\Packages\Install-VSCode\Install-VSCode.intunewin' -RunAsUser
```

## Use the Companion window

The Companion is a desktop window inside the Sandbox. It opens on its own when the test starts. If you close it, open it again from the desktop shortcut.

| Control | What it does |
|---------|--------------|
| **Sources** | Choose where the installer runs from. **Decoded files (C:\Temp)** is the default. **Original mapped folder** runs straight from your package folder on the host and shows a warning, because changes there affect your computer. |
| **Run installation again** | Repeats the installation. |
| **Run uninstall** | Runs an uninstall. See [Uninstall rules](#uninstall-rules). |
| **Request stop** | Tries to stop the running installer and the processes it started. |
| **Clear live view** | Hides the current output. Log files are not deleted, and new output keeps appearing. |
| **Reload logs** | Shows the output of all runs seen in this window again. |
| **Open C:\Temp**, **Open IME logs**, **Open PSADT logs**, **Open current run** | Open those folders. A folder that does not exist is reported as unavailable. |

The output view follows new lines only while you are scrolled to the bottom, so you can scroll up and read without being interrupted. When you reopen the Companion, it shows the active run or, if none is running, the most recent one.

### Uninstall rules

- **Standard packages:** select a `.ps1` uninstall script from inside the package.
- **PSADT v3 and v4:** uninstall is offered only if the toolkit script (`Deploy-Application.ps1` or `Invoke-AppDeployToolkit.ps1`) has a `DeploymentType` parameter.
- The Companion never runs `UninstallString` values from the registry.

### Stopping a run

**Request stop** interrupts the installer. It does not undo anything the installer already changed. Processes started outside the installer's process tree might keep running. After you stop a run, close the Sandbox and start a new test. If the stop cannot be confirmed, the Companion reports an error and blocks new runs.

## Find results and logs

All of these paths are in your package folder on the host, unless noted otherwise.

| What | Where |
|------|-------|
| Exit code of the first installation | An empty file named after the code, for example `0.code` |
| Installed apps found in the registry after the first installation | `detection.csv` |
| Results of runs started from the Companion | `Test artefacts\IntuneAppSandboxResults\<UTC time>_<action>\`, for example `20261208-123456-789_Install` |
| Live copies of installer logs | `Test artefacts\IntuneAppSandboxLogs\<start time>_<session id>\` |
| Output of every run, including the first installation | `Test artefacts\IntuneAppSandboxLogs\<start time>_<session id>\CompanionRuns\` |
| Startup errors | `Intune-App-Sandbox-startup.log` on the **Sandbox** desktop |
| Full run history | `C:\ProgramData\IntuneAppSandbox\Runs` **inside the Sandbox** |

> [!NOTE]
> An exit code of `0` and an entry in `detection.csv` are useful signals, but they do not prove that the app installed correctly or that your Intune detection rule will find it. Check the app and your detection rule yourself.

### Live log copies

About once a second, the Sandbox copies new log content to the `Test artefacts` folder in your package folder. You can open the logs on your computer while the test is still running. Each test gets its own folder, so earlier results are never overwritten.

```text
Test artefacts\
    IntuneAppSandboxLogs\
        20240101-120000_1a2b3c4d\        <start time>_<session id>
            PSADT-WindowsLogsSoftware\   C:\Windows\Logs\Software (*.log, *.lo_)
            PSADT-ProgramData\           C:\ProgramData\PSAppDeployToolkit\Logs (*.log, *.lo_)
            PSADT-Package\               C:\Temp\Logs (*.log, *.lo_)
            PSADT-OriginalPackage\       Logs folder in your package folder (*.log, *.lo_)
            IME\                         Intune Management Extension logs (*.log)
            WindowsTemp\                 C:\Windows\Temp\*.log
            UserTemp\                    The Sandbox user's %TEMP%\*.log
            CompanionRuns\
                Companion.log            Timeline of every run in this Sandbox session
                <run id>\
                    stdout.log           Output of this run
                    stderr.log           Errors of this run
            _LogSync\                    manifest.json and the copier's own LogSync.log
    IntuneAppSandboxResults\
        20261208-123456-789_Install\     Results of one Companion run
```

Folders are searched recursively, except the two `Temp` folders. A source folder that does not exist yet is picked up when it appears. `_LogSync\manifest.json` lists where each copied file came from.

`CompanionRuns\Companion.log` records each run's action, source, entry point, account, stop requests, and outcome. Each run's output and errors are copied separately under `CompanionRuns\<run id>\`.

> [!CAUTION]
> Installer output can contain sensitive data, such as license keys or account names. Protect the package folder accordingly.

Log copying is best-effort. If it cannot start, the test still runs and `Intune-App-Sandbox-startup.log` on the Sandbox desktop says `Log streaming is unavailable`.

<details>
<summary>How log copying handles special cases</summary>

- **Encoding:** bytes are copied unchanged, so UTF-8 and UTF-16 logs keep their encoding.
- **Truncated or recreated logs:** the existing copy is kept. New content goes to a new file, such as `Setup.gen2.log`.
- **Renamed logs:** if a log is renamed (for example, PSADT rotating `.log` to `.lo_`), content is still added to the original copy, and the manifest records the new name. A new file at the old path gets a new `.genN` file.
- **Locked logs:** files locked by another process are retried with growing delays of up to 30 seconds.
- **Before results are written:** the installer asks the copier to catch up and waits up to 5 seconds. If that times out, the copy is at most about one second behind.
- **Closing the Sandbox:** closing the window stops the Sandbox at once. The last second or so of log output might be missing.
- **Skipped files:** hard-linked files, and folders reached through junctions or symbolic links, are skipped. A file whose path on the host is too long fails on its own, and the error is recorded in the manifest.

</details>

> [!IMPORTANT]
> **Clean up before you repack.** IntuneWinAppUtil packs the whole folder. Before packing again, delete or move the `Test artefacts` folder, the `.code` file, and `detection.csv`.

## Update

Open PowerShell as administrator and run:

```powershell
Update-Module -Name Intune-App-Sandbox
Update-SandboxShell
```

`Update-SandboxShell` refreshes the scripts in `C:\SandboxEnvironment\bin` and downloads the latest `IntuneWinAppUtil.exe`. You do not need to repack your packages. Start a new test to use the updated version.

## Troubleshooting

| Problem | What to try |
|---------|-------------|
| The right-click actions are missing | Run `Add-SandboxShell` from an elevated PowerShell session. |
| Windows Sandbox does not start | Check that the Windows Sandbox feature is turned on, and restart Windows if setup just enabled it. |
| The Sandbox opens, but the Companion or installation does not start | Look for `Intune-App-Sandbox-startup.log` on the Sandbox desktop. It is created only when startup fails, so a missing file does not prove success. Check run results in `C:\ProgramData\IntuneAppSandbox\Runs` inside the Sandbox. |
| `Required Companion file is missing: Companion\Start-Companion.ps1` | The files in `C:\SandboxEnvironment\bin` are incomplete or out of date. The Companion belongs in `bin\Companion` and the worker in `bin\Runtime`. Run `Update-SandboxShell` as administrator, then start a new test. |
| `Test artefacts\IntuneAppSandboxLogs` is empty or stops growing | Check `Intune-App-Sandbox-startup.log` on the Sandbox desktop, `_LogSync\LogSync.log` in the session folder, and `C:\ProgramData\IntuneAppSandbox\LogSync\LogSync.log` inside the Sandbox. Errors for individual files are listed in `_LogSync\manifest.json`. |
| The package does not decode | Repack the folder. The `.intunewin` file might be damaged. |
| The install script does not run | Check that the folder name matches the script name exactly. |

## How it works

### What runs where

On your computer, `Invoke-Test.ps1` writes a Windows Sandbox configuration file (`.wsb`) and a startup script, then opens the Sandbox.

Inside the Sandbox, the startup script:

1. Decodes the package with `IntuneWinAppUtilDecoder.exe` and extracts it to `C:\Temp`.
2. Starts the log copier as a SYSTEM scheduled task named `IntuneAppSandbox-LogSync`.
3. Copies the Companion to `C:\ProgramData` inside the Sandbox and creates its desktop shortcut.
4. Schedules the first installation as SYSTEM or as the Sandbox user.

The first installation and every Companion request use the same background worker. Each run keeps its exit code, output, errors, registry snapshot, and timestamps under `C:\ProgramData\IntuneAppSandbox\Runs`. All runs in a session also add their events to `Runs\Companion.log`.

For PowerShell scripts, the exit code is taken in this order:

1. The value passed to `exit` in the script.
2. The last `$LASTEXITCODE` from a native program.
3. `0` if the script succeeded, or `1` if it failed.

### Sandbox configuration

The generated `.wsb` file looks like this:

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

Your package folder is writable. The `bin` folder with the module's scripts is read-only.

### Files on your computer

```text
C:\SandboxEnvironment\
    <package>.wsb                        Generated for each test
    bin\
        IntuneWinAppUtil.exe             Microsoft packer, downloaded during setup
        IntuneWinAppUtilDecoder.exe      Unpacks .intunewin files inside the Sandbox
        Invoke-IntunewinUtil.ps1         Packs a folder
        Invoke-Test.ps1                  Starts a test
        New-WSBConfig.ps1                Writes the .wsb file
        New-LogonScriptContent.ps1       Writes the Sandbox startup scripts
        New-PreLogonScriptContent.ps1
        Initialize-SandboxCompanion.ps1  Installs the Companion inside the Sandbox
        Register-SandboxLogSync.ps1      Starts the log copier
        New-ToastNotification.ps1        Shows toast notifications
        toast.xml
        Companion\                       Companion window
        Runtime\                         Background worker and log copier
```

## Contributing

Contributions are welcome. Please open an issue or a pull request.

## License

MIT. See [LICENSE](LICENSE).

## Author

Maciej Horbacz ([@UniverseCitiz3n](https://github.com/UniverseCitiz3n))
