$ErrorActionPreference = 'Stop'
$script:Utf8 = [Text.UTF8Encoding]::new($false)
$script:EventLogLimit = 1MB
$script:FullEventLogs = @{}
$script:MaxGenerations = 64

if (!('IntuneAppSandbox.LogSyncFile' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;
namespace IntuneAppSandbox {
    public sealed class LogSyncFileInfo {
        public string Id;
        public long Length;
        public DateTime LastWriteTimeUtc;
        public uint Attributes;
        public uint Links;
    }

    public sealed class LogSyncReader : IDisposable {
        public FileStream Stream;
        public LogSyncFileInfo Info;
        public void Dispose() {
            if (Stream != null) { Stream.Dispose(); Stream = null; }
        }
    }

    public static class LogSyncFile {
        [StructLayout(LayoutKind.Sequential)]
        struct HandleInfo {
            public uint Attributes;
            public uint CreationLow, CreationHigh, AccessLow, AccessHigh, WriteLow, WriteHigh;
            public uint VolumeSerial, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct AttributeTagInfo { public uint Attributes, Tag; }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security, uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle handle, out HandleInfo info);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandleEx(SafeFileHandle handle, int infoClass, out AttributeTagInfo info, uint size);

        // Returns null when the file or its directory no longer exists.
        static SafeFileHandle Open(string path, uint access, uint flags) {
            SafeFileHandle handle = CreateFileW(path, access, 7, IntPtr.Zero, 3, flags, IntPtr.Zero);
            if (!handle.IsInvalid) { return handle; }
            int error = Marshal.GetLastWin32Error();
            handle.Dispose();
            if (error == 2 || error == 3) { return null; }
            throw new IOException(new System.ComponentModel.Win32Exception(error).Message + " (" + path + ")", error);
        }

        static LogSyncFileInfo Describe(SafeFileHandle handle) {
            HandleInfo raw;
            if (!GetFileInformationByHandle(handle, out raw)) { throw new System.ComponentModel.Win32Exception(); }
            ulong index = ((ulong)raw.IndexHigh << 32) | raw.IndexLow;
            LogSyncFileInfo info = new LogSyncFileInfo();
            info.Id = raw.VolumeSerial.ToString("X8") + "-" + index.ToString("X16");
            info.Length = (long)(((ulong)raw.SizeHigh << 32) | raw.SizeLow);
            info.LastWriteTimeUtc = DateTime.FromFileTimeUtc((long)(((ulong)raw.WriteHigh << 32) | raw.WriteLow));
            info.Attributes = raw.Attributes;
            info.Links = raw.Links;
            return info;
        }

        public static LogSyncFileInfo Get(string path) {
            SafeFileHandle handle = Open(path, 0x80, 0);
            if (handle == null) { return null; }
            using (handle) { return Describe(handle); }
        }

        public static uint GetReparseTag(string path) {
            SafeFileHandle handle = Open(path, 0x80, 0x02200000);
            if (handle == null) { return 0; }
            using (handle) {
                AttributeTagInfo info;
                if (!GetFileInformationByHandleEx(handle, 9, out info, (uint)Marshal.SizeOf(typeof(AttributeTagInfo)))) {
                    throw new System.ComponentModel.Win32Exception();
                }
                return (info.Attributes & 0x400) != 0 ? info.Tag : 0;
            }
        }

        // Name surrogates (junctions, symbolic links) can leave the source tree or form cycles.
        // Windows Sandbox container links (WCI_LINK) back ordinary base-image paths and stay traversable.
        public static bool IsBlockedReparsePoint(string path) {
            uint tag = GetReparseTag(path);
            if ((tag & 0x20000000) == 0) { return false; }
            return (tag & 0xFFFF0FFF) != 0xA0000027;
        }

        public static LogSyncReader OpenRead(string path) {
            SafeFileHandle handle = Open(path, 0x80000000, 0x08000000);
            if (handle == null) { return null; }
            try {
                LogSyncReader reader = new LogSyncReader();
                reader.Info = Describe(handle);
                reader.Stream = new FileStream(handle, FileAccess.Read, 65536);
                return reader;
            } catch {
                handle.Dispose();
                throw;
            }
        }

        static byte[] ReadAt(Stream stream, long offset, int count) {
            byte[] buffer = new byte[count];
            stream.Position = offset;
            int read = 0;
            while (read < count) {
                int chunk = stream.Read(buffer, read, count - read);
                if (chunk <= 0) { return null; }
                read += chunk;
            }
            return buffer;
        }

        static bool Same(Stream left, Stream right, long offset, int count) {
            byte[] a = ReadAt(left, offset, count);
            byte[] b = ReadAt(right, offset, count);
            if (a == null || b == null) { return false; }
            for (int i = 0; i < count; i++) { if (a[i] != b[i]) { return false; } }
            return true;
        }

        // The destination is a valid prefix when the source is at least as long and both ends of the copy match.
        public static bool IsPrefix(Stream destination, Stream source, int window) {
            long length = destination.Length;
            if (length == 0) { return true; }
            if (source.Length < length) { return false; }
            int count = (int)Math.Min((long)window, length);
            return Same(destination, source, 0, count) && Same(destination, source, length - count, count);
        }

        public static long Copy(Stream source, Stream destination, long count, int bufferSize) {
            source.Position = destination.Length;
            destination.Seek(0, SeekOrigin.End);
            byte[] buffer = new byte[bufferSize];
            long total = 0;
            while (total < count) {
                int read = source.Read(buffer, 0, (int)Math.Min((long)bufferSize, count - total));
                if (read <= 0) { break; }
                destination.Write(buffer, 0, read);
                total += read;
            }
            FileStream file = destination as FileStream;
            if (file != null) { file.Flush(true); } else { destination.Flush(); }
            return total;
        }
    }

    public static class LogSyncShutdown {
        delegate bool ControlHandler(uint controlType);
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetConsoleCtrlHandler(ControlHandler handler, bool add);
        static ControlHandler handler;
        static ManualResetEvent stopRequested;
        static ManualResetEvent stopped;
        static int waitMilliseconds;

        public static bool Register(ManualResetEvent requested, ManualResetEvent completed, int wait) {
            stopRequested = requested;
            stopped = completed;
            waitMilliseconds = wait;
            if (handler != null) { return true; }
            handler = new ControlHandler(OnControl);
            return SetConsoleCtrlHandler(handler, true);
        }

        static bool OnControl(uint controlType) {
            if (controlType != 0 && controlType != 1 && controlType != 2 && controlType != 6) { return false; }
            ManualResetEvent requested = stopRequested;
            ManualResetEvent completed = stopped;
            if (requested != null) { requested.Set(); }
            if (completed != null) { completed.WaitOne(waitMilliseconds); }
            return true;
        }
    }
}
'@
}

function ConvertTo-LogSyncHashtable {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
        $table = @{}
        foreach ($property in $InputObject.PSObject.Properties) {
            $table[$property.Name] = ConvertTo-LogSyncHashtable $property.Value
        }
        return $table
    }
    if ($InputObject -is [Collections.IList]) {
        return , @(foreach ($item in $InputObject) { ConvertTo-LogSyncHashtable $item })
    }
    # PowerShell 7 parses ISO 8601 strings as dates; keep the stored text form.
    if ($InputObject -is [datetime]) { return $InputObject.ToUniversalTime().ToString('o', [Globalization.CultureInfo]::InvariantCulture) }
    $InputObject
}

function Read-LogSyncJson([string]$Path) {
    $json = [IO.File]::ReadAllText($Path)
    if ($json.Length -gt 0 -and $json[0] -eq [char]0xFEFF) { $json = $json.Substring(1) }
    ConvertTo-LogSyncHashtable ($json | ConvertFrom-Json -ErrorAction Stop)
}

function Write-LogSyncJson([string]$Path, $Value, [switch]$AllowDirectWrite) {
    $json = ConvertTo-Json -InputObject $Value -Depth 8
    $directory = [IO.Path]::GetDirectoryName($Path)
    if ($directory) { $null = [IO.Directory]::CreateDirectory($directory) }
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temp, $json, $script:Utf8)
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($temp, $Path, [System.Management.Automation.Language.NullString]::Value)
        } else {
            [IO.File]::Move($temp, $Path)
        }
    } catch {
        # Some redirected file systems (such as Sandbox mapped folders) reject ReplaceFile.
        if (!$AllowDirectWrite) { throw }
        [IO.File]::WriteAllText($Path, $json, $script:Utf8)
    } finally {
        if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) }
    }
}

function Test-LogSyncAbsolutePath([string]$Path) {
    ![string]::IsNullOrWhiteSpace($Path) -and $Path -match '^([A-Za-z]:\\|\\\\[^\\]+\\[^\\]+)' -and $Path.IndexOfAny([IO.Path]::GetInvalidPathChars()) -lt 0
}

function Get-LogSyncUtcNow { [datetime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture) }

function Write-SandboxLogSyncEvent {
    [CmdletBinding()]
    param(
        [string]$LogPath,
        [ValidateSet('Info', 'Warning', 'Error')][string]$Level = 'Info',
        [Parameter(Mandatory)][string]$Message
    )
    if ([string]::IsNullOrWhiteSpace($LogPath) -or $script:FullEventLogs.ContainsKey($LogPath)) { return }
    try {
        $limit = $script:EventLogLimit - 4KB
        $length = 0L
        if ([IO.File]::Exists($LogPath)) { $length = ([IO.FileInfo]::new($LogPath)).Length }
        if ($length -ge $limit) { $script:FullEventLogs[$LogPath] = $true; return }
        $stamp = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
        $text = $Message -replace '[\r\n]+', ' '
        if ($text.Length -gt 1000) { $text = $text.Substring(0, 1000) + '...' }
        $line = '{0} [{1}] {2}' -f $stamp, $Level, $text
        if ($length + $script:Utf8.GetByteCount($line) + 2 -ge $limit) {
            $line = '{0} [Warning] The log sync event log reached its size limit; later events are discarded.' -f $stamp
            $script:FullEventLogs[$LogPath] = $true
        }
        [IO.File]::AppendAllText($LogPath, $line + "`r`n", $script:Utf8)
    } catch {
        Write-Verbose "Log sync event could not be written: $($_.Exception.Message)"
    }
}

function Read-SandboxLogSyncConfig {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)
    $config = Read-LogSyncJson $Path
    if ($config -isnot [hashtable] -or $config.SchemaVersion -ne 1) {
        throw "The log sync configuration is invalid: $Path"
    }
    foreach ($key in 'DestinationRoot', 'StatePath', 'LogPath', 'InstallRoot') {
        if (!(Test-LogSyncAbsolutePath ([string]$config[$key]))) { throw "The log sync configuration value '$key' must be an absolute path." }
    }
    foreach ($key in 'DecodedRoot', 'OriginalRoot', 'UserTemp') {
        if (![string]::IsNullOrWhiteSpace([string]$config[$key]) -and !(Test-LogSyncAbsolutePath ([string]$config[$key]))) {
            throw "The log sync configuration value '$key' must be an absolute path."
        }
    }
    $config
}

function Get-SandboxLogSyncSource {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Config)
    $definitions = $Config['Sources']
    if ($null -eq $definitions) {
        $windows = [Environment]::GetFolderPath('Windows')
        $programData = [Environment]::GetFolderPath('CommonApplicationData')
        $psadt = @('*.log', '*.lo_')
        $definitions = @(
            @{ Label = 'PSADT-WindowsLogsSoftware'; Path = Join-Path $windows 'Logs\Software'; Include = $psadt; Recurse = $true }
            @{ Label = 'PSADT-ProgramData'; Path = Join-Path $programData 'PSAppDeployToolkit\Logs'; Include = $psadt; Recurse = $true }
            @{ Label = 'PSADT-Package'; Path = $(if ($Config['DecodedRoot']) { Join-Path $Config['DecodedRoot'] 'Logs' }); Include = $psadt; Recurse = $true }
            @{ Label = 'PSADT-OriginalPackage'; Path = $(if ($Config['OriginalRoot']) { Join-Path $Config['OriginalRoot'] 'Logs' }); Include = $psadt; Recurse = $true }
            @{ Label = 'IME'; Path = Join-Path $programData 'Microsoft\IntuneManagementExtension\Logs'; Include = @('*.log'); Recurse = $true }
            @{ Label = 'WindowsTemp'; Path = Join-Path $windows 'Temp'; Include = @('*.log'); Recurse = $false }
            @{ Label = 'UserTemp'; Path = $Config['UserTemp']; Include = @('*.log'); Recurse = $false }
            @{ Label = 'CompanionRuns'; Path = Join-Path $programData 'IntuneAppSandbox\Runs'; Include = @('operation.log', 'stop.log', 'stdout.log', 'stderr.log'); Recurse = $true }
            @{ Label = '_LogSync'; Path = $Config['InstallRoot']; Include = @('LogSync.log'); Recurse = $false }
        )
    }
    $paths = @{}
    foreach ($definition in @($definitions)) {
        $path = [string]$definition['Path']
        $label = [string]$definition['Label']
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        if ($label -notmatch '^[\w.-]+$') { throw "The log sync source label '$label' is invalid." }
        if (!(Test-LogSyncAbsolutePath $path)) { throw "The log sync source '$label' must use an absolute path." }
        $path = [IO.Path]::GetFullPath($path).TrimEnd('\')
        if ($paths.ContainsKey($path)) { continue }
        $paths[$path] = $true
        @{
            Label   = $label
            Path    = $path
            Include = @($definition['Include'] | Where-Object { ![string]::IsNullOrWhiteSpace($_) })
            Recurse = [bool]$definition['Recurse']
        }
    }
}

function New-SandboxLogSyncState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$DestinationRoot)
    @{ SchemaVersion = 1; DestinationRoot = $DestinationRoot; Entries = @{}; Updated = $null }
}

function New-LogSyncEntry([string]$Id, [string]$Label, [string]$Path, [string]$Base) {
    @{
        Id = $Id; Label = $Label; Path = $Path; Aliases = @(); Base = $Base
        Generation = 0; Generations = @(); Offset = 0L; Length = 0L; LastWrite = 0L; Copied = 0L
        Missing = $false; Errors = 0; NextAttempt = 0L; LastError = $null
        Discovered = Get-LogSyncUtcNow; Synced = $null
    }
}

function Read-SandboxLogSyncState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$DestinationRoot
    )
    if (![IO.File]::Exists($Path)) { return New-SandboxLogSyncState -DestinationRoot $DestinationRoot }
    try {
        $saved = Read-LogSyncJson $Path
        if ($saved -isnot [hashtable] -or $saved.SchemaVersion -ne 1 -or
            [string]$saved.DestinationRoot -ne $DestinationRoot -or ($null -ne $saved.Entries -and $saved.Entries -isnot [hashtable])) {
            return New-SandboxLogSyncState -DestinationRoot $DestinationRoot
        }
        $state = New-SandboxLogSyncState -DestinationRoot $DestinationRoot
        if ($null -eq $saved.Entries) { return $state }
        foreach ($id in @($saved.Entries.Keys)) {
            $item = $saved.Entries[$id]
            if ($item -isnot [hashtable] -or [string]::IsNullOrWhiteSpace([string]$item.Path) -or [string]::IsNullOrWhiteSpace([string]$item.Base)) { continue }
            $entry = New-LogSyncEntry $id ([string]$item.Label) ([string]$item.Path) ([string]$item.Base)
            $entry.Aliases = @($item.Aliases | Where-Object { $_ })
            $entry.Generation = [int]$item.Generation
            $entry.Generations = @($item.Generations | ForEach-Object { [int]$_ })
            foreach ($key in 'Offset', 'Length', 'LastWrite', 'Copied', 'NextAttempt') { $entry[$key] = [long]$item[$key] }
            $entry.Errors = [int]$item.Errors
            $entry.Missing = [bool]$item.Missing
            $entry.LastError = $item.LastError
            if ($item.Discovered) { $entry.Discovered = [string]$item.Discovered }
            $entry.Synced = $item.Synced
            $state.Entries[$id] = $entry
        }
        $state
    } catch {
        New-SandboxLogSyncState -DestinationRoot $DestinationRoot
    }
}

function Save-SandboxLogSyncState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][string]$Path
    )
    $State.Updated = Get-LogSyncUtcNow
    Write-LogSyncJson $Path $State
}

function Get-LogSyncRelativePath([string]$Base, [int]$Generation) {
    if ($Generation -lt 2) { return $Base }
    $directory = [IO.Path]::GetDirectoryName($Base)
    $leaf = '{0}.gen{1}{2}' -f [IO.Path]::GetFileNameWithoutExtension($Base), $Generation, [IO.Path]::GetExtension($Base)
    if ($directory) { return Join-Path $directory $leaf }
    $leaf
}

function Get-SandboxLogSyncDestinationPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$DestinationRoot,
        [Parameter(Mandatory)][string]$Base,
        [ValidateRange(1, 2147483647)][int]$Generation = 1
    )
    Join-Path $DestinationRoot (Get-LogSyncRelativePath $Base $Generation)
}

function Find-LogSyncFile($Source, [int]$Limit = 2000, [int]$MaxDepth = 8) {
    $root = $Source.Path
    if (![IO.Directory]::Exists($root)) { return }
    $stack = [Collections.Generic.Stack[object]]::new()
    $stack.Push(@($root, 0))
    $count = 0
    while ($stack.Count -gt 0 -and $count -lt $Limit) {
        $item = $stack.Pop()
        try { $children = ([IO.DirectoryInfo]::new($item[0])).GetFileSystemInfos() } catch { continue }
        foreach ($child in $children) {
            if (($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                try { if ([IntuneAppSandbox.LogSyncFile]::IsBlockedReparsePoint($child.FullName)) { continue } } catch { continue }
            }
            if ($child -is [IO.DirectoryInfo]) {
                if ($Source.Recurse -and $item[1] -lt $MaxDepth) { $stack.Push(@($child.FullName, ($item[1] + 1))) }
                continue
            }
            $matched = $false
            foreach ($pattern in $Source.Include) { if ($child.Name -like $pattern) { $matched = $true; break } }
            if (!$matched) { continue }
            [pscustomobject]@{ Path = $child.FullName; Relative = $child.FullName.Substring($root.Length).TrimStart('\') }
            $count++
            if ($count -ge $Limit) { break }
        }
    }
}

function Update-LogSyncInventory([hashtable]$State, [object[]]$Sources, [string]$LogPath) {
    $changed = $false
    $seen = @{}
    foreach ($source in $Sources) {
        foreach ($file in @(Find-LogSyncFile $source)) {
            try { $info = [IntuneAppSandbox.LogSyncFile]::Get($file.Path) } catch { continue }
            if ($null -eq $info -or $info.Links -gt 1 -or ($info.Attributes -band 0x10) -ne 0 -or $seen.ContainsKey($info.Id)) { continue }
            $seen[$info.Id] = $true
            $entry = $State.Entries[$info.Id]
            if ($null -eq $entry) {
                $entry = New-LogSyncEntry $info.Id $source.Label $file.Path (Join-Path $source.Label $file.Relative)
                $State.Entries[$info.Id] = $entry
                $changed = $true
                Write-SandboxLogSyncEvent -LogPath $LogPath -Message "Discovered $($file.Path)."
            } elseif ($entry.Path -ne $file.Path) {
                if (@($entry.Aliases) -notcontains $entry.Path) { $entry.Aliases = @($entry.Aliases) + $entry.Path }
                Write-SandboxLogSyncEvent -LogPath $LogPath -Message "$($entry.Path) was renamed to $($file.Path); its copy continues in $($entry.Base)."
                $entry.Path = $file.Path
                $changed = $true
            }
            if ($entry.Missing) { $entry.Missing = $false; $changed = $true }
        }
    }
    foreach ($entry in @($State.Entries.Values)) {
        if (!$entry.Missing -and !$seen.ContainsKey($entry.Id)) { $entry.Missing = $true; $changed = $true }
    }
    $changed
}

function Test-LogSyncGenerationClaimed([hashtable]$State, [hashtable]$Entry, [int]$Generation) {
    foreach ($other in $State.Entries.Values) {
        if ($other.Id -eq $Entry.Id -or $other.Base -ne $Entry.Base) { continue }
        if ($other.Generation -eq $Generation -or @($other.Generations) -contains $Generation) { return $true }
    }
    $false
}

function Open-LogSyncDestination([hashtable]$State, [hashtable]$Entry, [string]$DestinationRoot, [IO.Stream]$Source, [string]$LogPath) {
    $generation = [Math]::Max(1, [int]$Entry.Generation)
    for ($attempt = 0; $attempt -lt $script:MaxGenerations; $attempt++, $generation++) {
        if (Test-LogSyncGenerationClaimed $State $Entry $generation) { continue }
        $path = Get-SandboxLogSyncDestinationPath -DestinationRoot $DestinationRoot -Base $Entry.Base -Generation $generation
        $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        $stream = [IO.FileStream]::new($path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]'ReadWrite, Delete')
        if ([IntuneAppSandbox.LogSyncFile]::IsPrefix($stream, $Source, 32)) {
            if ($Entry.Generation -ne $generation) {
                if ($Entry.Generation -ge 1) {
                    Write-SandboxLogSyncEvent -LogPath $LogPath -Level Warning -Message "$($Entry.Path) was truncated or replaced; copying continues in $(Get-LogSyncRelativePath $Entry.Base $generation)."
                }
                $Entry.Generation = $generation
                if (@($Entry.Generations) -notcontains $generation) { $Entry.Generations = @($Entry.Generations) + $generation }
            }
            return $stream
        }
        $stream.Dispose()
    }
    throw "No destination generation is available for $($Entry.Base)."
}

function Sync-LogSyncEntry([hashtable]$State, [hashtable]$Entry, [string]$DestinationRoot, [long]$Limit, [string]$LogPath) {
    $outcome = @{ Copied = 0L; Moved = $false; Remaining = $false; Changed = $false }
    $info = [IntuneAppSandbox.LogSyncFile]::Get($Entry.Path)
    if ($null -eq $info -or $info.Id -ne $Entry.Id) { $outcome.Moved = $true; return $outcome }
    if ($Entry.Generation -ge 1 -and $info.Length -eq $Entry.Offset -and $info.LastWriteTimeUtc.Ticks -eq $Entry.LastWrite) { return $outcome }
    $reader = [IntuneAppSandbox.LogSyncFile]::OpenRead($Entry.Path)
    if ($null -eq $reader) { $outcome.Moved = $true; return $outcome }
    try {
        if ($reader.Info.Id -ne $Entry.Id) { $outcome.Moved = $true; return $outcome }
        $generation = $Entry.Generation
        $destination = Open-LogSyncDestination $State $Entry $DestinationRoot $reader.Stream $LogPath
        try {
            $outcome.Changed = $generation -ne $Entry.Generation
            $length = $reader.Info.Length
            $offset = $destination.Length
            $count = [Math]::Min($length - $offset, $Limit)
            if ($count -gt 0) { $outcome.Copied = [IntuneAppSandbox.LogSyncFile]::Copy($reader.Stream, $destination, $count, 65536) }
            $Entry.Offset = $offset + $outcome.Copied
            $Entry.Length = $length
            $Entry.LastWrite = $reader.Info.LastWriteTimeUtc.Ticks
            if ($outcome.Copied -gt 0) {
                $Entry.Copied = [long]$Entry.Copied + $outcome.Copied
                $Entry.Synced = Get-LogSyncUtcNow
            }
            $outcome.Remaining = $Entry.Offset -lt $length
        } finally {
            $destination.Dispose()
        }
    } finally {
        $reader.Dispose()
    }
    $outcome
}

function Invoke-SandboxLogSyncCycle {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Sources,
        [Parameter(Mandatory)][string]$DestinationRoot,
        [switch]$Rescan,
        [switch]$Force,
        [string]$LogPath,
        [ValidateRange(1, [long]::MaxValue)][long]$MaxBytesPerCycle = 16MB,
        [ValidateRange(1, [long]::MaxValue)][long]$MaxBytesPerFile = 4MB,
        [ValidateRange(0, [int]::MaxValue)][int]$TimeLimitMilliseconds = 0
    )
    $result = @{ Copied = 0L; Pending = $false; Changed = $false; Errors = 0 }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    if ($Rescan -and (Update-LogSyncInventory $State $Sources $LogPath)) { $result.Changed = $true }
    $budget = $MaxBytesPerCycle
    $stopped = $false
    $remaining = $false
    for ($pass = 0; $pass -lt 2; $pass++) {
        $moved = $false
        foreach ($entry in @($State.Entries.Values | Sort-Object { $_.Base }, { $_.Id })) {
            if ($entry.Missing) { continue }
            if ($budget -le 0 -or ($TimeLimitMilliseconds -gt 0 -and $clock.ElapsedMilliseconds -ge $TimeLimitMilliseconds)) { $stopped = $true; break }
            if (!$Force -and [long]$entry.NextAttempt -gt [datetime]::UtcNow.Ticks) { continue }
            try {
                $outcome = Sync-LogSyncEntry $State $entry $DestinationRoot ([Math]::Min($MaxBytesPerFile, $budget)) $LogPath
                if ($entry.Errors -gt 0) {
                    Write-SandboxLogSyncEvent -LogPath $LogPath -Message "$($entry.Path) is readable again after $($entry.Errors) failed attempt(s)."
                    $entry.Errors = 0; $entry.NextAttempt = 0L; $entry.LastError = $null
                    $result.Changed = $true
                }
                if ($outcome.Moved) { $moved = $true; continue }
                if ($outcome.Changed) { $result.Changed = $true }
                $result.Copied += $outcome.Copied
                $budget -= $outcome.Copied
                if ($outcome.Remaining) { $remaining = $true }
            } catch {
                $message = $_.Exception.Message
                $entry.Errors = [int]$entry.Errors + 1
                $delay = [Math]::Min(30, [Math]::Pow(2, [Math]::Min(5, $entry.Errors - 1)))
                $entry.NextAttempt = [datetime]::UtcNow.AddSeconds($delay).Ticks
                $result.Errors++
                if ($entry.LastError -ne $message) {
                    Write-SandboxLogSyncEvent -LogPath $LogPath -Level Warning -Message "$($entry.Path) could not be copied: $message Retrying with backoff."
                    $entry.LastError = $message
                    $result.Changed = $true
                }
            }
        }
        if ($stopped -or !$moved) { break }
        if (Update-LogSyncInventory $State $Sources $LogPath) { $result.Changed = $true }
    }
    $result.Pending = $result.Copied -gt 0 -and ($stopped -or $remaining)
    $result
}

function Write-SandboxLogSyncManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [Parameter(Mandatory)][hashtable]$Config
    )
    $files = @(foreach ($entry in @($State.Entries.Values | Sort-Object { $_.Base }, { $_.Id })) {
            [ordered]@{
                Label        = $entry.Label
                Source       = $entry.Path
                Aliases      = @($entry.Aliases)
                Destination  = $(if ($entry.Generation -ge 1) { Get-LogSyncRelativePath $entry.Base $entry.Generation })
                Generation   = $entry.Generation
                Generations  = @($entry.Generations)
                Bytes        = $entry.Offset
                CopiedBytes  = $entry.Copied
                SourceLength = $entry.Length
                Missing      = $entry.Missing
                LastError    = $entry.LastError
                Synced       = $entry.Synced
            }
        })
    $manifest = [ordered]@{
        SchemaVersion   = 1
        SessionId       = $Config.SessionId
        DestinationRoot = $Config.DestinationRoot
        Started         = $Config.Created
        Updated         = Get-LogSyncUtcNow
        Files           = $files
    }
    Write-LogSyncJson (Join-Path $Config.DestinationRoot '_LogSync\manifest.json') $manifest -AllowDirectWrite
}

function New-SandboxLogSyncSignal {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidatePattern('^(Global|Local)\\[\w.-]+$')][string]$Name,
        [Threading.EventResetMode]$Mode = [Threading.EventResetMode]::AutoReset
    )
    $core = $PSVersionTable.PSEdition -eq 'Core'
    if ($core -and !('System.Threading.EventWaitHandleAcl' -as [type])) { Add-Type -AssemblyName System.Threading.AccessControl }
    $security = [Security.AccessControl.EventWaitHandleSecurity]::new()
    $full = [Security.AccessControl.EventWaitHandleRights]::FullControl
    $signal = [Security.AccessControl.EventWaitHandleRights]'Modify, Synchronize'
    foreach ($rule in @(@('S-1-5-18', $full), @('S-1-5-32-544', $full), @('S-1-5-11', $signal))) {
        $sid = [Security.Principal.SecurityIdentifier]::new($rule[0])
        $security.AddAccessRule([Security.AccessControl.EventWaitHandleAccessRule]::new($sid, $rule[1], [Security.AccessControl.AccessControlType]::Allow))
    }
    $createdNew = $false
    if ($core) {
        return [System.Threading.EventWaitHandleAcl]::Create($false, $Mode, $Name, [ref]$createdNew, $security)
    }
    [Threading.EventWaitHandle]::new($false, $Mode, $Name, [ref]$createdNew, $security)
}

function Register-SandboxLogSyncShutdown {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Threading.ManualResetEvent]$StopRequested,
        [Parameter(Mandatory)][Threading.ManualResetEvent]$Stopped,
        [ValidateRange(0, 30000)][int]$WaitMilliseconds = 2500
    )
    [IntuneAppSandbox.LogSyncShutdown]::Register($StopRequested, $Stopped, $WaitMilliseconds)
}

Export-ModuleMember -Function Get-SandboxLogSyncSource, Read-SandboxLogSyncConfig, New-SandboxLogSyncState,
Read-SandboxLogSyncState, Save-SandboxLogSyncState, Invoke-SandboxLogSyncCycle, Write-SandboxLogSyncManifest,
Write-SandboxLogSyncEvent, New-SandboxLogSyncSignal, Register-SandboxLogSyncShutdown, Get-SandboxLogSyncDestinationPath
