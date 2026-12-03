# PC Scan - scanner.
# Measures drive C: and works out what can be cleaned. It only reads: the one place it writes is
# the "reports" folder (history, snapshots, the saved report). Deleting happens only in Server.ps1,
# and only when you click "Move to Recycle Bin" and confirm.

$ErrorActionPreference = 'SilentlyContinue'

if (-not ('PcScan.Native' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace PcScan {
    public class FileHit {
        public string Path; public long Size; public DateTime Modified;
    }

    public static class Native {
        // Offline | RecallOnOpen | RecallOnDataAccess: cloud files that are not really on this disk.
        public static bool IsCloudOnly(FileAttributes a) { return ((int)a & 0x441000) != 0; }

        // A folder link (junction or symlink) as opposed to a cloud-sync folder such as OneDrive or
        // Dropbox, which is also a reparse point but holds real files. Cloud folders carry the
        // Pinned / Unpinned / Recall attributes; links do not.
        public static bool IsLink(FileAttributes a) {
            return (a & FileAttributes.ReparsePoint) != 0 && ((int)a & 0x5C0000) == 0;
        }

        public static long DirectFilesBytes(string path) {
            long total = 0;
            try { foreach (var f in new DirectoryInfo(path).EnumerateFiles()) { try { total += f.Length; } catch {} } } catch {}
            return total;
        }

        // Total size of a folder tree, skipping links (used for live drill-down).
        public static long DirBytes(string root) {
            long total = 0; var stack = new Stack<string>(); stack.Push(root);
            while (stack.Count > 0) {
                string cur = stack.Pop();
                try {
                    foreach (var e in new DirectoryInfo(cur).EnumerateFileSystemInfos()) {
                        if ((e.Attributes & FileAttributes.Directory) != 0) { if (!IsLink(e.Attributes)) stack.Push(e.FullName); }
                        else { try { total += ((FileInfo)e).Length; } catch {} }
                    }
                } catch {}
            }
            return total;
        }

        public static List<FileHit> FindFiles(string[] roots, long minSize, string[] skipNames) {
            var hits = new List<FileHit>();
            var skip = new HashSet<string>(skipNames, StringComparer.OrdinalIgnoreCase);
            var stack = new Stack<string>();
            foreach (var r in roots) if (Directory.Exists(r)) stack.Push(r);
            while (stack.Count > 0) {
                string cur = stack.Pop();
                try {
                    foreach (var e in new DirectoryInfo(cur).EnumerateFileSystemInfos()) {
                        if ((e.Attributes & FileAttributes.Directory) != 0) { if (!IsLink(e.Attributes) && !skip.Contains(e.Name)) stack.Push(e.FullName); continue; }
                        if (IsCloudOnly(e.Attributes)) continue;
                        long len; try { len = ((FileInfo)e).Length; } catch { continue; }
                        if (len >= minSize) hits.Add(new FileHit { Path = e.FullName, Size = len, Modified = e.LastWriteTime });
                    }
                } catch {}
            }
            return hits;
        }

        // Newest file change inside a project, ignoring build and dependency folders.
        public static DateTime NewestWrite(string root, string[] skipNames, int maxFiles) {
            DateTime newest = DateTime.MinValue; int seen = 0;
            var skip = new HashSet<string>(skipNames, StringComparer.OrdinalIgnoreCase);
            var stack = new Stack<string>(); stack.Push(root);
            while (stack.Count > 0 && seen < maxFiles) {
                string cur = stack.Pop();
                try {
                    foreach (var e in new DirectoryInfo(cur).EnumerateFileSystemInfos()) {
                        if ((e.Attributes & FileAttributes.Directory) != 0) { if (!IsLink(e.Attributes) && !skip.Contains(e.Name)) stack.Push(e.FullName); continue; }
                        seen++;
                        if (e.LastWriteTime > newest) newest = e.LastWriteTime;
                        if (seen >= maxFiles) break;
                    }
                } catch {}
            }
            return newest;
        }

        // Hash of three 1 MB samples (start, middle, end): a cheap first pass for duplicates.
        public static string SampleHash(string path) {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 16))
            using (var sha = SHA1.Create()) {
                long len = fs.Length; int chunk = 1 << 20; byte[] buf = new byte[chunk];
                long[] offsets = { 0, Math.Max(0, len / 2 - chunk / 2), Math.Max(0, len - chunk) };
                foreach (long off in offsets) {
                    fs.Seek(off, SeekOrigin.Begin);
                    int read = 0;
                    while (read < chunk) { int n = fs.Read(buf, read, chunk - read); if (n <= 0) break; read += n; }
                    sha.TransformBlock(buf, 0, read, null, 0);
                }
                sha.TransformFinalBlock(new byte[0], 0, 0);
                return BitConverter.ToString(sha.Hash).Replace("-", "");
            }
        }

        public static string FullHash(string path) {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1 << 20))
            using (var sha = SHA256.Create()) { return BitConverter.ToString(sha.ComputeHash(fs)).Replace("-", ""); }
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct SHFILEOPSTRUCT {
            public IntPtr hwnd; public uint wFunc;
            [MarshalAs(UnmanagedType.LPWStr)] public string pFrom;
            [MarshalAs(UnmanagedType.LPWStr)] public string pTo;
            public ushort fFlags;
            [MarshalAs(UnmanagedType.Bool)] public bool fAnyOperationsAborted;
            public IntPtr hNameMappings;
            [MarshalAs(UnmanagedType.LPWStr)] public string lpszProgressTitle;
        }
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)] static extern int SHFileOperation(ref SHFILEOPSTRUCT op);

        // Moves one file or folder to the Recycle Bin. 0 = done, -1 = cancelled, otherwise a shell error.
        // FOF_WANTNUKEWARNING makes Windows ask before anything would be deleted for good
        // (for example when it is too big for the Recycle Bin).
        public static int Recycle(string path) {
            var op = new SHFILEOPSTRUCT();
            op.wFunc = 3; // FO_DELETE
            op.pFrom = path + "\0\0";
            op.fFlags = 0x0004 | 0x0010 | 0x0040 | 0x0400 | 0x4000; // SILENT|NOCONFIRMATION|ALLOWUNDO|NOERRORUI|WANTNUKEWARNING
            int rc = SHFileOperation(ref op);
            if (rc == 0 && op.fAnyOperationsAborted) return -1;
            return rc;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct SHQUERYRBINFO { public int cbSize; public long i64Size; public long i64NumItems; }
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)] static extern int SHQueryRecycleBin(string root, ref SHQUERYRBINFO info);
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)] static extern int SHEmptyRecycleBin(IntPtr hwnd, string root, uint flags);

        public static long[] RecycleBinInfo() {
            var info = new SHQUERYRBINFO(); info.cbSize = Marshal.SizeOf(typeof(SHQUERYRBINFO));
            SHQueryRecycleBin(null, ref info);
            return new long[] { info.i64Size, info.i64NumItems };
        }

        public static int EmptyRecycleBin() { return SHEmptyRecycleBin(IntPtr.Zero, null, 0x1 | 0x2 | 0x4); }
    }
}
'@
}

# ---------- places ----------
$script:Drive = $env:SystemDrive
$script:Root = "$env:SystemDrive\"
$script:HomeDir = $env:USERPROFILE
$script:Local = $env:LOCALAPPDATA
$script:Roam = $env:APPDATA
$script:Tmp = Join-Path $env:LOCALAPPDATA 'Temp'
$script:SystemTop = @('Windows', '$Recycle.Bin', 'System Volume Information', 'Recovery', 'Config.Msi', 'PerfLogs',
    '$WinREAgent', '$SysReset', '$Windows.~BT', '$Windows.~WS', 'Windows.old', 'OneDriveTemp', '$GetCurrent', 'Boot')
$script:AppTop = @('Program Files', 'Program Files (x86)', 'ProgramData')
$script:Async = @{}
$script:Sizes = @{}

# ---------- helpers ----------
function Get-Bytes([string]$path) {
    if (-not (Test-Path -LiteralPath $path -PathType Container)) { return [int64]0 }
    $p = $path.TrimEnd('\'); if ($p.Length -eq 2) { $p += '\.' }
    # /L = list only. Nothing is copied and the destination is never created.
    $out = robocopy $p "$script:Drive\__pc_scan_list_only__" /L /E /NFL /NDL /NJH /BYTES /XJ /R:0 /W:0 /NP
    foreach ($line in $out) { if ($line -match '^\s*Bytes\s*:\s*(\d+)') { return [int64]$Matches[1] } }
    return [int64]0
}

# Same measurement, started in the background so slow folders (C:\Windows) overlap with other work.
function Start-BytesAsync([string]$path) {
    $psi = New-Object Diagnostics.ProcessStartInfo 'robocopy.exe'
    $psi.Arguments = "`"$path`" `"$script:Drive\__pc_scan_list_only__`" /L /E /NFL /NDL /NJH /BYTES /XJ /R:0 /W:0 /NP"
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.CreateNoWindow = $true
    $p = [Diagnostics.Process]::Start($psi)
    return @{ Process = $p; Output = $p.StandardOutput.ReadToEndAsync() }
}

function Receive-BytesAsync($job) {
    $text = $job.Output.Result
    $job.Process.WaitForExit()
    if ($text -match '(?m)^\s*Bytes\s*:\s*(\d+)') { return [int64]$Matches[1] }
    return [int64]0
}

function Get-SubFolders([string]$path) {
    Get-ChildItem -LiteralPath $path -Directory -Force |
        Where-Object { -not [PcScan.Native]::IsLink($_.Attributes) }
}

function Get-Children([string]$path) {
    @(Get-ChildItem -LiteralPath $path -Force |
            Where-Object { -not [PcScan.Native]::IsLink($_.Attributes) } |
            ForEach-Object { $_.FullName })
}

# Fresh measurement of files and folders (no cache). Used after cleaning.
function Measure-Paths($paths) {
    $total = [int64]0
    foreach ($p in @($paths)) {
        if (-not $p) { continue }
        if (Test-Path -LiteralPath $p -PathType Container) { $total += Get-Bytes $p }
        elseif (Test-Path -LiteralPath $p -PathType Leaf) { $total += [int64](Get-Item -LiteralPath $p -Force).Length }
    }
    return $total
}

function Get-SizeOf([string]$path) {
    if ($script:Sizes.ContainsKey($path)) { return [int64]$script:Sizes[$path] }
    return Measure-Paths @($path)
}

function Get-AgeText([datetime]$when) {
    $d = ((Get-Date) - $when).TotalDays
    if ($d -lt 1) { return 'today' }
    if ($d -lt 2) { return 'yesterday' }
    if ($d -lt 60) { return ('{0:N0} days ago' -f $d) }
    if ($d -lt 730) { return ('{0:N0} months ago' -f ($d / 30.4)) }
    return ('{0:N1} years ago' -f ($d / 365))
}

function Set-Progress([double]$pct, [string]$stage, [string]$detail) {
    if ($script:Sync) {
        if ($pct -ge 0) { $script:Sync.pct = [math]::Round([math]::Min(99.5, $pct), 1) }
        if ($stage) { $script:Sync.stage = $stage }
        $script:Sync.detail = $detail
    }
    elseif ($stage -and $stage -ne $script:LastStage) { Write-Host "  $stage..."; $script:LastStage = $stage }
}

function Add-ScanItem {
    param([string]$Section, [string]$Name, [string]$Category, [int64]$Bytes, [string]$Path, [string]$Why = '',
        [string]$Advice = '', $Targets = @(), $Measure = @(), [string]$Command = '', [string]$Settings = '',
        [string]$Open = 'select', [string]$Kind = '', [hashtable]$Extra = @{})
    $t = @(@($Targets) | Where-Object { $_ })
    $m = @(@($Measure) | Where-Object { $_ })
    if ($m.Count -eq 0) { $m = if ($t.Count) { $t } elseif ($Path -and $Open -ne 'bin') { @($Path) } else { @() } }
    $script:NextId++
    $item = [ordered]@{
        id = "i$($script:NextId)"; section = $Section; name = $Name; category = $Category; bytes = [int64]$Bytes
        path = $Path; why = $Why; advice = $Advice; command = $Command; settings = $Settings; open = $Open; kind = $Kind
        recyclable = ($t.Count -gt 0); targets = $t; measure = $m; freed = [int64]0
    }
    foreach ($k in $Extra.Keys) { $item[$k] = $Extra[$k] }
    [void]$script:Items.Add($item)
    return $item
}

# One cleanup entry for a whole folder whose contents can go.
function Add-FolderCheck {
    param([string]$Name, [string]$Category, [string]$Path, [string]$Why, [string]$Advice = '', [switch]$NoRecycle,
        [string]$Command = '', [string]$Settings = '', [string]$Kind = '')
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $bytes = Get-SizeOf $Path
    $targets = if ($NoRecycle) { @() } else { Get-Children $Path }
    [void](Add-ScanItem -Section cleanup -Name $Name -Category $Category -Bytes $bytes -Path $Path -Why $Why -Advice $Advice `
            -Targets $targets -Measure @($Path) -Command $Command -Settings $Settings -Open 'inside' -Kind $Kind)
}

# ---------- 1. measure the drive as a tree ----------
function Test-Expand([string]$path) {
    if ($path -eq $script:Root) { return $true }
    $parent = Split-Path -Parent $path
    if ($parent -eq $script:Root) { return ($script:SystemTop -notcontains (Split-Path -Leaf $path)) }
    if ($path -eq $script:HomeDir -or $parent -eq $script:HomeDir) { return $true }
    if ($parent -eq (Join-Path $script:HomeDir 'AppData')) { return $true }
    if ($path -eq $script:Tmp) { return $true }
    return $false
}

function Measure-Node([string]$path, [int]$depth) {
    $total = [int64]0
    $subs = $null
    if (Test-Expand $path) {
        $subs = @(Get-SubFolders $path)
        if ($subs.Count -gt 500 -and $path -ne $script:Tmp) { $subs = $null }
    }
    if ($null -ne $subs) {
        $total += [PcScan.Native]::DirectFilesBytes($path)
        foreach ($d in $subs) { $total += Measure-Node $d.FullName ($depth + 1) }
    }
    else {
        if ($depth -le 4) { Set-Progress (4 + 46 * [math]::Min(1.0, [double]$script:Measured / [math]::Max(1.0, [double]$script:UsedBytes))) 'Measuring folders' $path }
        # Temp holds thousands of small folders: sum them in-process instead of starting robocopy for each.
        $total = if ($script:Async.ContainsKey($path)) { Receive-BytesAsync $script:Async[$path] }
        elseif ((Split-Path -Parent $path) -eq $script:Tmp) { [PcScan.Native]::DirBytes($path) }
        else { Get-Bytes $path }
        $script:Measured += $total
    }
    $script:Sizes[$path] = [int64]$total
    return [int64]$total
}

# ---------- 2. known junk and caches ----------
function Find-Junk {
    $storage = 'ms-settings:storagesense'

    # Temp folder, split by what it is and how old it is.
    Set-Progress 52 'Checking temp folders and caches' $script:Tmp
    $cut = (Get-Date).AddDays(-7)
    $remo = @(); $auto = @(); $old = @(); $recent = @()
    $bRemo = [int64]0; $bAuto = [int64]0; $bOld = [int64]0; $bRecent = [int64]0
    foreach ($e in (Get-ChildItem -LiteralPath $script:Tmp -Force | Where-Object { -not [PcScan.Native]::IsLink($_.Attributes) })) {
        $b = if ($e.PSIsContainer) { Get-SizeOf $e.FullName } else { [int64]$e.Length }
        if ($e.PSIsContainer -and $e.Name -match '^(remotion-webpack-bundle-|remotion-v\d+\.)') { $remo += $e.FullName; $bRemo += $b }
        elseif ($e.Name -match '^(puppeteer_dev_chrome_profile-|pkchrome-|scoped_dir|playwright|edge-shot|chrome_drag|msedge_url_fetcher)') { $auto += $e.FullName; $bAuto += $b }
        elseif ($e.LastWriteTime -lt $cut) { $old += $e.FullName; $bOld += $b }
        else { $recent += $e.FullName; $bRecent += $b }
    }
    [void](Add-ScanItem -Section cleanup -Name "Video render leftovers (Remotion, $($remo.Count) folders)" -Category Safe -Bytes $bRemo -Path $script:Tmp `
            -Why 'Temporary bundles from video renders. Safe whenever no render is running.' -Command 'npm run clean:temp' -Targets $remo -Open inside -Kind temp)
    [void](Add-ScanItem -Section cleanup -Name "Test-browser profiles ($($auto.Count) folders)" -Category Safe -Bytes $bAuto -Path $script:Tmp `
            -Why 'Left behind by Puppeteer and Playwright runs. Nothing reuses them.' -Targets $auto -Open inside -Kind temp)
    [void](Add-ScanItem -Section cleanup -Name "Temp files older than 7 days ($($old.Count) items)" -Category Safe -Bytes $bOld -Path $script:Tmp `
            -Why 'Untouched for a week. Anything still in use is skipped automatically.' -Targets $old -Open inside -Kind temp)
    [void](Add-ScanItem -Section cleanup -Name "Recent temp files ($($recent.Count) items, last 7 days)" -Category Decide -Bytes $bRecent -Path $script:Tmp `
            -Why 'Programs may still be using these. They usually move to the group above next week.' -Measure $recent -Open inside -Kind temp)

    $wt = "$env:WINDIR\Temp"
    [void](Add-ScanItem -Section cleanup -Name 'Windows Temp' -Category Safe -Bytes (Get-Bytes $wt) -Path $wt -Open inside -Settings $storage `
            -Why 'Needs administrator rights. Windows clears it from Settings > Storage > Temporary files.')
    $wu = "$env:WINDIR\SoftwareDistribution\Download"
    [void](Add-ScanItem -Section cleanup -Name 'Windows Update downloads' -Category Safe -Bytes (Get-Bytes $wu) -Path $wu -Open inside -Settings $storage `
            -Why 'Already-installed updates. Clear them from Settings > Storage > Temporary files.')

    Add-FolderCheck -Name 'Crash dumps' -Category Safe -Path "$script:Local\CrashDumps" -Why 'Memory dumps from programs that crashed. Only useful for debugging.'
    Add-FolderCheck -Name 'Adobe installer leftovers' -Category Safe -Path "$script:Drive\adobeTemp" -Why 'Leftovers from Creative Cloud installs. Quit Creative Cloud first.'
    Add-FolderCheck -Name 'VS Code old extension installers' -Category Safe -Path "$script:Roam\Code\CachedExtensionVSIXs" -Why 'Copies of extensions VS Code already installed. Close VS Code first.'
    Add-FolderCheck -Name 'Cursor update downloads' -Category Safe -Path "$script:Local\cursor-updater" -Why 'Cursor updates that are already installed.'

    Set-Progress 56 'Checking browser and developer caches' ''
    foreach ($browser in @(@('Chrome', "$script:Local\Google\Chrome\User Data"), @('Edge', "$script:Local\Microsoft\Edge\User Data"))) {
        $profiles = @(Get-SubFolders $browser[1] | Where-Object { $_.Name -match '^(Default|Profile \d+)$' } | ForEach-Object { $_.FullName })
        $cacheDirs = @(foreach ($p in $profiles) { foreach ($c in 'Cache', 'Code Cache', 'GPUCache') { if (Test-Path -LiteralPath "$p\$c") { "$p\$c" } } })
        $targets = @(foreach ($c in $cacheDirs) { Get-Children $c })
        $first = if ($profiles.Count) { $profiles[0] } else { $browser[1] }
        [void](Add-ScanItem -Section cleanup -Name "$($browser[0]) cache" -Category Rebuilds -Bytes (Measure-Paths $cacheDirs) -Path $first -Open inside -Kind cache `
                -Targets $targets -Measure $cacheDirs -Why "Close $($browser[0]) first. Sites load a little slower once while it refills." `
                -Advice "Or: $($browser[0]) > Clear browsing data > Cached images and files.")
        $sw = @(foreach ($p in $profiles) { "$p\Service Worker" })
        [void](Add-ScanItem -Section cleanup -Name "$($browser[0]) offline site storage" -Category Decide -Bytes (Measure-Paths $sw) -Path $first -Open inside -Measure $sw `
                -Why 'Web apps saved for offline use. Removing a site signs you out of it.' -Advice "$($browser[0]) > Settings > Privacy > Site data.")
    }

    Add-FolderCheck -Name 'Python (pip) download cache' -Category Rebuilds -Path "$script:Local\pip\cache" -Kind cache -Command 'py -m pip cache purge' -Why 'pip downloads packages again when needed.'
    Add-FolderCheck -Name 'npm download cache' -Category Rebuilds -Path "$script:Local\npm-cache" -Kind cache -Command 'npm cache clean --force' -Why 'npm downloads packages again when needed.'
    Add-FolderCheck -Name 'Rust (cargo) download cache' -Category Rebuilds -Path "$script:HomeDir\.cargo\registry" -Kind cache -Why 'Rust downloads crates again on the next build. Close VS Code first.'
    Add-FolderCheck -Name 'Playwright test browsers' -Category Rebuilds -Path "$script:Local\ms-playwright" -Kind cache -Command 'npx playwright install' -Why 'Test browsers. The command brings them back if you need them.'
    Add-FolderCheck -Name 'NVIDIA shader cache' -Category Rebuilds -Path "$script:Local\NVIDIA\DXCache" -Kind cache -Why 'Games rebuild shaders; first launches may stutter briefly.'
    Add-FolderCheck -Name 'DirectX shader cache' -Category Rebuilds -Path "$script:Local\D3DSCache" -Kind cache -Why 'Rebuilt automatically by games and apps.'

    $bin = [PcScan.Native]::RecycleBinInfo()
    [void](Add-ScanItem -Section cleanup -Name "Recycle Bin ($($bin[1]) items)" -Category Decide -Bytes $bin[0] -Path 'Recycle Bin' -Open bin -Kind bin `
            -Why 'Deleted files still take space until the bin is emptied. Look through it first.')
    $wo = "$script:Drive\Windows.old"
    [void](Add-ScanItem -Section cleanup -Name 'Previous Windows version' -Category Decide -Bytes (Get-SizeOf $wo) -Path $wo -Open select -Settings $storage `
            -Why 'Lets you roll back the last Windows upgrade. Remove it from Settings once you are happy.')
    $hiber = Get-ChildItem $script:Root -File -Force | Where-Object Name -eq 'hiberfil.sys'
    [void](Add-ScanItem -Section cleanup -Name 'Hibernation file' -Category Decide -Bytes ([int64]$hiber.Length) -Path "$script:Drive\hiberfil.sys" -Open select `
            -Command 'powercfg /h off' -Why 'Powers Hibernate and Fast Startup. The command (as administrator) turns both off and removes it.')
    $wsl = [int64](Get-ChildItem "$script:Local\wsl" -Recurse -File -Filter *.vhdx -Force | Measure-Object Length -Sum).Sum
    [void](Add-ScanItem -Section cleanup -Name 'Linux (WSL) disk' -Category Decide -Bytes $wsl -Path "$script:Local\wsl" -Open inside `
            -Why 'Holds your Linux files. Clean up inside Linux or remove a distribution with wsl --unregister; never delete the file.')
    [void](Add-ScanItem -Section cleanup -Name 'Claude desktop data (mostly its virtual machine)' -Category Decide -Bytes (Get-SizeOf "$script:Local\Claude-Data") `
            -Path "$script:Local\Claude-Data" -Open inside -Why 'Used by Cowork in the Claude app. Keep it if you use Cowork.')
}

# ---------- 3. build folders inside your projects ----------
function Find-BuildFolders {
    Set-Progress 60 'Looking for project build folders' ''
    $skip = [string[]]@('node_modules', '.venv', 'venv', 'target', '.git', 'dist', 'build', '.next', 'out', '__pycache__', '.cache')
    $stack = New-Object System.Collections.Stack
    foreach ($r in "$script:HomeDir\Desktop", "$script:HomeDir\Documents", "$script:HomeDir\source", "$script:HomeDir\Projects", "$script:Drive\dev") {
        if (Test-Path $r) { $stack.Push($r) }
    }
    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        foreach ($dir in Get-SubFolders $cur) {
            $parent = $dir.Parent.FullName
            $restore = $null
            switch ($dir.Name) {
                'node_modules' { $restore = 'npm install' }
                '.next' { if (Test-Path -LiteralPath "$parent\package.json") { $restore = 'npm run build' } }
                'target' { if (Test-Path -LiteralPath "$parent\Cargo.toml") { $restore = 'cargo build' } }
                { $_ -in '.venv', 'venv' } { if (Test-Path -LiteralPath "$($dir.FullName)\pyvenv.cfg") { $restore = 'py -m venv .venv, then pip install -r requirements.txt' } }
            }
            if ($restore) {
                Set-Progress -1 '' $dir.FullName
                $bytes = Get-Bytes $dir.FullName
                if ($bytes -ge 100MB) {
                    $project = if ((Split-Path -Leaf $parent) -eq 'src-tauri') { Split-Path -Parent $parent } else { $parent }
                    $last = [PcScan.Native]::NewestWrite($project, $skip, 30000)
                    $days = if ($last -gt [datetime]::MinValue) { [int]((Get-Date) - $last).TotalDays } else { 9999 }
                    $stale = $days -gt 60
                    $why = if ($stale) { "Project untouched for $days days. Bring it back with: $restore" }
                    else { "Active project (last edited $(Get-AgeText $last)). Keep it while you work on it." }
                    [void](Add-ScanItem -Section cleanup -Name "$($dir.Name) in $(Split-Path -Leaf $project)" -Category Rebuilds -Bytes $bytes -Path $dir.FullName `
                            -Why $why -Command $restore -Targets @($dir.FullName) -Open select -Kind build -Extra @{ stale = $stale; idleDays = $days })
                }
            }
            elseif ($dir.Name -ne '.git') { $stack.Push($dir.FullName) }
        }
    }
}

# ---------- 4. large files, duplicates, old downloads ----------
function Get-FileType([string]$path) {
    switch -regex ([IO.Path]::GetExtension($path).ToLower()) {
        '^\.(mp4|mov|mkv|avi|wmv|m4v|mts|m2ts|webm|braw|r3d|mxf)$' { 'Video'; break }
        '^\.(iso|img|vhd|vhdx|vmdk|vdi|qcow2)$' { 'Disk image'; break }
        '^\.(zip|rar|7z|tar|gz|tgz|bz2|xz)$' { 'Archive'; break }
        '^\.(exe|msi|msix|appx|msixbundle)$' { 'Installer'; break }
        '^\.(psd|psb|tif|tiff|cr2|cr3|nef|arw|dng|raf|jpg|jpeg|png|heic)$' { 'Photo / design'; break }
        '^\.(wav|flac|aif|aiff|mp3|m4a)$' { 'Audio'; break }
        '^\.(prproj|aep|drp|veg|fcpbundle)$' { 'Video project'; break }
        '^\.(bak|tmp|log|dmp)$' { 'Backup / log'; break }
        default { 'File' }
    }
}

function Test-Synced([string]$path) { return ($path -match '\\(My Drive|Google Drive|OneDrive[^\\]*|Dropbox|iCloudDrive|Creative Cloud Files[^\\]*)\\') }

function Find-Files {
    Set-Progress 66 'Finding large files' ''
    $roots = New-Object System.Collections.ArrayList
    # Your own files only: skip app data and tool folders such as .vscode, .cargo, .rustup.
    foreach ($d in Get-SubFolders $script:HomeDir) { if ($d.Name -ne 'AppData' -and -not $d.Name.StartsWith('.')) { [void]$roots.Add($d.FullName) } }
    foreach ($d in Get-SubFolders $script:Root) {
        if ($script:SystemTop -notcontains $d.Name -and $script:AppTop -notcontains $d.Name -and $d.Name -ne 'Users') { [void]$roots.Add($d.FullName) }
    }
    $skip = [string[]]@('node_modules', '.git', '.venv', 'venv', 'target', '$RECYCLE.BIN')
    $hits = @([PcScan.Native]::FindFiles([string[]]$roots.ToArray(), 100MB, $skip))

    # Large files (1 GB and up)
    foreach ($h in ($hits | Where-Object { $_.Size -ge 1GB } | Sort-Object Size -Descending | Select-Object -First 40)) {
        $type = Get-FileType $h.Path
        $synced = Test-Synced $h.Path
        $why = "$type, last changed $(Get-AgeText $h.Modified)."
        if ($synced) { $why += ' In a synced folder: deleting it here deletes it in the cloud too.' }
        [void](Add-ScanItem -Section large -Name (Split-Path -Leaf $h.Path) -Category Decide -Bytes $h.Size -Path $h.Path -Why $why `
                -Targets @($h.Path) -Open select -Kind file -Extra @{ type = $type; modified = $h.Modified.ToString('s'); synced = $synced; idleDays = [int]((Get-Date) - $h.Modified).TotalDays })
    }

    # Duplicates (100 MB and up): same size, then same samples, then same full hash.
    Set-Progress 72 'Looking for duplicate files' ''
    $bySize = $hits | Group-Object Size | Where-Object Count -ge 2
    $groups = New-Object System.Collections.ArrayList
    $i = 0; $n = @($bySize).Count
    foreach ($g in $bySize) {
        $i++
        Set-Progress (72 + 8 * $i / [math]::Max(1, $n)) 'Looking for duplicate files' "Comparing $($g.Group[0].Path)"
        $bySample = $g.Group | ForEach-Object {
            $s = $null; try { $s = [PcScan.Native]::SampleHash($_.Path) } catch {}
            if ($s) { [pscustomobject]@{ Hit = $_; Key = $s } }
        } | Group-Object Key | Where-Object Count -ge 2
        foreach ($sg in $bySample) { [void]$groups.Add(@($sg.Group | ForEach-Object Hit)) }
    }
    $budget = [int64]40GB
    $dupGroups = New-Object System.Collections.ArrayList
    foreach ($grp in ($groups | Sort-Object { $_[0].Size * ($_.Count - 1) } -Descending)) {
        $size = $grp[0].Size
        $verified = $false
        if ($budget -ge $size * $grp.Count) {
            Set-Progress -1 'Confirming duplicates byte by byte' $grp[0].Path
            $budget -= $size * $grp.Count
            $full = $grp | ForEach-Object { $h = $null; try { $h = [PcScan.Native]::FullHash($_.Path) } catch {}; if ($h) { [pscustomobject]@{ Hit = $_; Key = $h } } } |
                Group-Object Key | Where-Object Count -ge 2 | Sort-Object Count -Descending | Select-Object -First 1
            if (-not $full) { continue }
            $grp = @($full.Group | ForEach-Object Hit); $verified = $true
        }
        [void]$dupGroups.Add([pscustomobject]@{ Hits = $grp; Verified = $verified })
        if ($dupGroups.Count -ge 30) { break }
    }
    $gi = 0
    foreach ($dg in $dupGroups) {
        $gi++
        $copies = @($dg.Hits | Sort-Object Modified)
        for ($c = 0; $c -lt $copies.Count; $c++) {
            $h = $copies[$c]
            $keep = ($c -eq 0)
            $why = if ($keep) { 'Oldest copy. Suggested to keep.' } else { "Extra copy of the file kept in $(Split-Path -Parent $copies[0].Path)." }
            if (Test-Synced $h.Path) { $why += ' In a synced folder.' }
            [void](Add-ScanItem -Section dupe -Name (Split-Path -Leaf $h.Path) -Category Decide -Bytes $h.Size -Path $h.Path -Why $why -Targets @($h.Path) `
                    -Open select -Kind file -Extra @{ group = "g$gi"; keep = $keep; verified = $dg.Verified; modified = $h.Modified.ToString('s'); copies = $copies.Count })
        }
    }

    # Old installers and archives in Downloads
    Set-Progress 82 'Checking Downloads' ''
    $dl = (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path
    if (-not $dl) { $dl = "$script:HomeDir\Downloads" }
    $cut = (Get-Date).AddDays(-30)
    $inst = @(); $arch = @(); $bInst = [int64]0; $bArch = [int64]0
    $files = @(Get-ChildItem -LiteralPath $dl -File -Force) + @(Get-SubFolders $dl | ForEach-Object { Get-ChildItem -LiteralPath $_.FullName -File -Force })
    foreach ($f in ($files | Where-Object { $_.LastWriteTime -lt $cut -and $_.Length -ge 1MB } | Sort-Object Length -Descending)) {
        $type = Get-FileType $f.FullName
        if ($type -notin 'Installer', 'Archive', 'Disk image') { continue }
        if ($type -eq 'Installer') { $inst += $f.FullName; $bInst += $f.Length } else { $arch += $f.FullName; $bArch += $f.Length }
        [void](Add-ScanItem -Section download -Name $f.Name -Category Decide -Bytes $f.Length -Path $f.FullName -Targets @($f.FullName) -Open select -Kind file `
                -Why "$type, downloaded $(Get-AgeText $f.LastWriteTime)." -Extra @{ type = $type; modified = $f.LastWriteTime.ToString('s') })
    }
    [void](Add-ScanItem -Section cleanup -Name "Old installers in Downloads ($($inst.Count) files)" -Category Safe -Bytes $bInst -Path $dl -Targets $inst -Open inside -Kind downloads `
            -Why 'Setup files older than 30 days. The programs are already installed; you can download them again.')
    [void](Add-ScanItem -Section cleanup -Name "Old archives and disk images in Downloads ($($arch.Count) files)" -Category Decide -Bytes $bArch -Path $dl -Targets $arch -Open inside -Kind downloads `
            -Why 'Zips and ISOs older than 30 days. Check you unpacked or saved what you need.')
}

# ---------- 5. history, growth, forecast, score ----------
function Read-Json([string]$file) { if (Test-Path -LiteralPath $file) { try { return (Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json) } catch {} } return $null }

function ConvertTo-Map($obj) {
    $map = @{}
    if ($obj) { foreach ($p in $obj.PSObject.Properties) { $map[$p.Name] = [int64]$p.Value } }
    return $map
}

function Get-History([string]$reportsDir) {
    $file = Join-Path $reportsDir 'history.json'
    $list = New-Object System.Collections.ArrayList
    $existing = Read-Json $file
    if ($existing) { foreach ($p in @($existing)) { [void]$list.Add([ordered]@{ at = [string]$p.at; total = [int64]$p.total; free = [int64]$p.free; reclaim = [int64]$p.reclaim }) } }
    else {
        # First run of this version: recover free space from the old HTML reports.
        foreach ($r in (Get-ChildItem -LiteralPath $reportsDir -Filter 'report-*.html' -File)) {
            $html = Get-Content -LiteralPath $r.FullName -Raw -Encoding UTF8
            if ($html -match '<p>(\d{1,2} \w+ \d{4}, \d{2}:\d{2})</p>' ) {
                $when = $null; try { $when = [datetime]::ParseExact($Matches[1], 'd MMMM yyyy, HH:mm', [Globalization.CultureInfo]::InvariantCulture) } catch {}
                if ($when -and $html -match '([\d.,]+) GB free</b> of ([\d.,]+) GB') {
                    $free = [double]::Parse(($Matches[1] -replace ',', ''), [Globalization.CultureInfo]::InvariantCulture)
                    $total = [double]::Parse(($Matches[2] -replace ',', ''), [Globalization.CultureInfo]::InvariantCulture)
                    [void]$list.Add([ordered]@{ at = $when.ToString('s'); total = [int64]($total * 1GB); free = [int64]($free * 1GB); reclaim = [int64]0 })
                }
            }
        }
    }
    return $list
}

function Get-Forecast($history, [int64]$total, [int64]$free) {
    $now = Get-Date
    $pts = @($history | Where-Object { ($now - [datetime]$_.at).TotalDays -le 90 })
    $res = [ordered]@{ trend = 'unknown'; gbPerWeek = 0; days = $null; fullDate = $null; points = $pts.Count }
    if ($pts.Count -lt 2) { return $res }
    $xs = @($pts | ForEach-Object { ([datetime]$_.at - $now).TotalDays })
    if (($xs | Measure-Object -Maximum -Minimum | ForEach-Object { $_.Maximum - $_.Minimum }) -lt 1) { return $res }
    $ys = @($pts | ForEach-Object { $_.free / 1GB })
    $n = $xs.Count; $mx = ($xs | Measure-Object -Average).Average; $my = ($ys | Measure-Object -Average).Average
    $sxy = 0; $sxx = 0
    for ($k = 0; $k -lt $n; $k++) { $sxy += ($xs[$k] - $mx) * ($ys[$k] - $my); $sxx += ($xs[$k] - $mx) * ($xs[$k] - $mx) }
    $slope = $sxy / $sxx   # GB per day
    $res.gbPerWeek = [math]::Round($slope * 7, 1)
    if ($slope -lt -0.05) {
        $res.trend = 'losing'
        $room = ($free - 0.05 * $total) / 1GB
        $d = [math]::Max(0, [int]($room / -$slope))
        $res.days = $d; $res.fullDate = $now.AddDays($d).ToString('yyyy-MM-dd')
    }
    elseif ($slope -gt 0.05) { $res.trend = 'gaining' }
    else { $res.trend = 'stable' }
    return $res
}

function Get-Changes($prev) {
    $result = [ordered]@{ since = $null; grew = @(); shrank = @() }
    if (-not $prev) { return $result }
    $result.since = [string]$prev.date
    $before = ConvertTo-Map $prev.folders
    $prevParents = @{}
    foreach ($k in $before.Keys) { $prevParents[(Split-Path -Parent $k)] = $true }
    $cands = New-Object System.Collections.ArrayList
    foreach ($e in $script:Sizes.GetEnumerator()) {
        $old = $null
        if ($before.ContainsKey($e.Key)) { $old = $before[$e.Key] }
        elseif ($prevParents.ContainsKey((Split-Path -Parent $e.Key))) { $old = [int64]0 }
        if ($null -eq $old) { continue }
        $delta = $e.Value - $old
        if ([math]::Abs($delta) -ge 500MB) { [void]$cands.Add([pscustomobject]@{ Path = $e.Key; Delta = $delta; Now = $e.Value; New = ($old -eq 0) }) }
    }
    # Hide a parent when one of its children explains most of the change.
    $keep = foreach ($c in $cands) {
        $explained = $false
        foreach ($d in $cands) {
            if ($d.Path.StartsWith($c.Path.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) -and
                [math]::Sign($d.Delta) -eq [math]::Sign($c.Delta) -and [math]::Abs($d.Delta) -ge 0.8 * [math]::Abs($c.Delta)) { $explained = $true; break }
        }
        if (-not $explained) { $c }
    }
    $grew = foreach ($c in ($keep | Where-Object Delta -gt 0 | Sort-Object Delta -Descending)) {
        $what = if ($c.New) { 'New folder' } else { 'Grew' }
        (Add-ScanItem -Section change -Name (Split-Path -Leaf $c.Path) -Category Decide -Bytes $c.Now -Path $c.Path -Open inside `
                -Why "$what since $($prev.date)" -Extra @{ delta = [int64]$c.Delta; isNew = $c.New }).id
    }
    $shrank = foreach ($c in ($keep | Where-Object Delta -lt 0 | Sort-Object Delta)) {
        (Add-ScanItem -Section change -Name (Split-Path -Leaf $c.Path) -Category Decide -Bytes $c.Now -Path $c.Path -Open inside `
                -Why "Shrank since $($prev.date)" -Extra @{ delta = [int64]$c.Delta; isNew = $false }).id
    }
    $result.grew = @($grew); $result.shrank = @($shrank)
    return $result
}

function Get-Breakdown([int64]$used) {
    $s = $script:Sizes
    $get = { param($p) if ($s.ContainsKey($p)) { [int64]$s[$p] } else { [int64]0 } }
    $appData = & $get "$script:HomeDir\AppData"
    $programs = & $get "$script:Local\Programs"
    $system = [PcScan.Native]::DirectFilesBytes($script:Root)
    $apps = $programs; $user = [int64]0
    foreach ($k in @($s.Keys)) {
        if ((Split-Path -Parent $k) -ne $script:Root) { continue }
        $leaf = Split-Path -Leaf $k
        if ($leaf -eq '$Recycle.Bin') { continue }
        elseif ($script:SystemTop -contains $leaf) { $system += $s[$k] }
        elseif ($script:AppTop -contains $leaf) { $apps += $s[$k] }
        elseif ($leaf -eq 'Users') { $user += $s[$k] - $appData }
        else { $user += $s[$k] }
    }
    $appData -= $programs
    $junk = [int64]0
    foreach ($it in $script:Items) {
        if ($it.section -ne 'cleanup' -or $it.kind -eq 'downloads') { continue }
        if ($it.category -eq 'Decide' -and $it.kind -ne 'bin') { continue }
        $junk += $it.bytes
        if ($it.kind -eq 'bin') { continue }
        if ($it.path -like "$script:HomeDir\AppData\*") { $appData -= $it.bytes }
        elseif ($it.path -like "$script:Drive\Windows*") { $system -= $it.bytes }
        else { $user -= $it.bytes }
    }
    $other = $used - ($system + $apps + $appData + $user + $junk)
    if ($other -lt 0) { $system = [math]::Max([int64]0, [int64]($system + $other)); $other = 0 }
    return @(
        [ordered]@{ key = 'user'; label = 'Your files'; bytes = [int64][math]::Max([int64]0, [int64]$user) }
        [ordered]@{ key = 'apps'; label = 'Programs'; bytes = [int64]$apps }
        [ordered]@{ key = 'appdata'; label = 'App data'; bytes = [int64][math]::Max([int64]0, [int64]$appData) }
        [ordered]@{ key = 'system'; label = 'Windows'; bytes = [int64]$system }
        [ordered]@{ key = 'junk'; label = 'Caches, junk & builds'; bytes = [int64]$junk }
        [ordered]@{ key = 'other'; label = 'Unreadable / other'; bytes = [int64]$other }
    )
}

function Get-Health([int64]$total, [int64]$free, [int64]$reclaim, $forecast) {
    $score = 100; $reasons = New-Object System.Collections.ArrayList
    $pct = 100 * $free / $total
    $gb = { param($b) '{0:N1} GB' -f ($b / 1GB) }
    if ($pct -lt 5) { $score -= 50; [void]$reasons.Add('Less than 5% of the drive is free. Windows and apps may misbehave.') }
    elseif ($pct -lt 10) { $score -= 35; [void]$reasons.Add('Less than 10% free. Windows updates may fail.') }
    elseif ($pct -lt 15) { $score -= 22; [void]$reasons.Add('Less than 15% free. Aim for 20% or more.') }
    elseif ($pct -lt 20) { $score -= 12; [void]$reasons.Add('Under 20% free. Aim for 20% or more.') }
    elseif ($pct -lt 25) { $score -= 5 }
    if ($reclaim -ge 1GB) {
        $score -= [math]::Min(15, [int]($reclaim / 1GB / 2))
        [void]$reasons.Add("$(& $gb $reclaim) can be cleared with the quick wins below.")
    }
    if ($forecast.trend -eq 'losing') {
        if ($forecast.days -lt 30) { $score -= 20 } elseif ($forecast.days -lt 90) { $score -= 12 } elseif ($forecast.days -lt 180) { $score -= 6 }
        [void]$reasons.Add("Losing about $([math]::Abs($forecast.gbPerWeek)) GB a week.")
    }
    $score = [math]::Max(5, [math]::Min(100, $score))
    $label = if ($score -ge 85) { 'Healthy' } elseif ($score -ge 65) { 'Fair' } elseif ($score -ge 45) { 'Needs attention' } else { 'Critical' }
    if ($reasons.Count -eq 0) { [void]$reasons.Add('Plenty of free space and little junk.') }
    return [ordered]@{ score = $score; label = $label; reasons = @($reasons) }
}

# ---------- the whole scan ----------
function Invoke-PcScan {
    param([string]$ReportsDir, $Sync = $null)
    $script:Sync = $Sync
    $script:Sizes = @{}
    $script:Items = New-Object System.Collections.ArrayList
    $script:NextId = 0
    $script:Measured = [int64]0
    $started = Get-Date

    $disk = Get-PSDrive ($script:Drive.TrimEnd(':'))
    $total = [int64]($disk.Free + $disk.Used)
    $script:UsedBytes = [int64]$disk.Used

    Set-Progress 2 'Measuring folders' $script:Root
    $script:Async = @{}
    $win = Join-Path $script:Root 'Windows'
    $script:Async[$win] = Start-BytesAsync $win
    [void](Measure-Node $script:Root 0)
    Find-Junk
    Find-BuildFolders
    Find-Files

    Set-Progress 90 'Comparing with earlier scans' ''
    $snapDir = Join-Path $ReportsDir 'snapshots'
    New-Item -ItemType Directory -Force $snapDir | Out-Null
    $legacy = Join-Path $ReportsDir 'last-scan.json'
    if (Test-Path -LiteralPath $legacy) {
        $l = Read-Json $legacy
        if ($l -and $l.date) { Move-Item -LiteralPath $legacy -Destination (Join-Path $snapDir "$($l.date).json") -Force } else { Remove-Item -LiteralPath $legacy }
    }
    $today = Get-Date -Format 'yyyy-MM-dd'
    $prevFile = Get-ChildItem -LiteralPath $snapDir -Filter '*.json' | Where-Object { $_.BaseName -lt $today } | Sort-Object BaseName -Descending | Select-Object -First 1
    $prev = if ($prevFile) { Read-Json $prevFile.FullName } else { $null }
    $changes = Get-Changes $prev

    # Hide tiny cleanup items, then rank the quick wins.
    $script:Items = [System.Collections.ArrayList]@($script:Items | Where-Object { ($_.section -ne 'cleanup') -or ($_.bytes -ge 50MB) -or ($_.kind -eq 'bin' -and $_.bytes -gt 0) })
    $wins = @($script:Items | Where-Object {
            $_.section -eq 'cleanup' -and $_.recyclable -and $_.bytes -ge 100MB -and
            ($_.category -eq 'Safe' -or $_.kind -eq 'cache' -or ($_.kind -eq 'build' -and $_.stale))
        } | Sort-Object { $_.bytes } -Descending | Select-Object -First 6)
    $winBytes = [int64](($wins | ForEach-Object { $_.bytes } | Measure-Object -Sum).Sum)
    $sumOf = { param($cat) [int64](($script:Items | Where-Object { $_.section -eq 'cleanup' -and $_.category -eq $cat } | ForEach-Object { $_.bytes } | Measure-Object -Sum).Sum) }

    $history = New-Object System.Collections.ArrayList
    foreach ($p in @(Get-History $ReportsDir)) { [void]$history.Add($p) }
    [void]$history.Add([ordered]@{ at = (Get-Date).ToString('s'); total = $total; free = [int64]$disk.Free; reclaim = $winBytes })
    $forecast = Get-Forecast $history $total ([int64]$disk.Free)
    $health = Get-Health $total ([int64]$disk.Free) $winBytes $forecast

    $model = [ordered]@{
        version   = 2
        scannedAt = (Get-Date).ToString('s')
        tookSec   = [int]((Get-Date) - $started).TotalSeconds
        drive     = [ordered]@{ letter = $script:Drive; total = $total; free = [int64]$disk.Free; used = [int64]$disk.Used; freePct = [math]::Round(100 * $disk.Free / $total, 1) }
        health    = $health
        forecast  = $forecast
        breakdown = Get-Breakdown ([int64]$disk.Used)
        totals    = [ordered]@{ safe = (& $sumOf 'Safe'); rebuilds = (& $sumOf 'Rebuilds'); decide = (& $sumOf 'Decide'); quickWin = $winBytes }
        quickWins = @($wins | ForEach-Object { $_.id })
        changes   = $changes
        history   = @($history)
        items     = @($script:Items)
        sizes     = $script:Sizes
        root      = $script:Root
        reportPath = ''
    }

    Set-Progress 96 'Saving the report' ''
    @{ date = $today; scannedAt = $model.scannedAt; folders = $script:Sizes } | ConvertTo-Json -Depth 3 -Compress |
        Set-Content -LiteralPath (Join-Path $snapDir "$today.json") -Encoding UTF8
    Get-ChildItem -LiteralPath $snapDir -Filter '*.json' | Sort-Object BaseName -Descending | Select-Object -Skip 12 | Remove-Item -Force
    $keepHistory = @($history | Select-Object -Last 400)
    ConvertTo-Json -InputObject $keepHistory -Depth 3 | Set-Content -LiteralPath (Join-Path $ReportsDir 'history.json') -Encoding UTF8
    $model.reportPath = Join-Path $ReportsDir ("report-{0}.html" -f $today)
    Write-StaticReport -Model $model -Path $model.reportPath
    Set-Progress 100 'Done' ''
    return $model
}
