# PC Scan - local app server.
# Serves the dashboard on http://localhost:<random port> and carries out the buttons you click.
# Safety:
#   - listens on localhost only, and every API call must carry this session's random token;
#   - the browser sends item ids, never paths: only what the current scan found can be acted on;
#   - "remove" always means the Recycle Bin, and protected places (Windows, Program Files, your
#     main folders, WSL, links) are refused even if asked.

function Send-Response($ctx, [int]$status, [string]$type, $body) {
    $res = $ctx.Response
    $res.StatusCode = $status
    $res.ContentType = $type
    $res.Headers['Cache-Control'] = 'no-store'
    $res.Headers['X-Content-Type-Options'] = 'nosniff'
    $res.Headers['X-Frame-Options'] = 'DENY'
    $bytes = if ($body -is [byte[]]) { $body } else { [Text.Encoding]::UTF8.GetBytes([string]$body) }
    $res.ContentLength64 = $bytes.Length
    $res.OutputStream.Write($bytes, 0, $bytes.Length)
    $res.OutputStream.Close()
}

function Send-Json($ctx, $obj, [int]$status = 200) {
    Send-Response $ctx $status 'application/json; charset=utf-8' (ConvertTo-Json -InputObject $obj -Depth 8 -Compress)
}

function Get-BinInfo {
    $b = [PcScan.Native]::RecycleBinInfo()
    return [ordered]@{ bytes = [int64]$b[0]; count = [int64]$b[1] }
}

function Get-DriveFree { return [int64](New-Object IO.DriveInfo ($script:Drive)).TotalFreeSpace }

function Get-Status {
    $S = $script:S
    return [ordered]@{
        running = [bool]$S.Sync.running; pct = $S.Sync.pct; stage = $S.Sync.stage; detail = $S.Sync.detail
        error = $S.Sync.error; scanId = $S.Sync.scanId; hasResult = [bool]$S.Model; startedAt = $S.Sync.startedAt
    }
}

# ---------- scanning in the background ----------
function Start-Scan {
    $S = $script:S
    if ($S.Ps) { return }
    $S.Sync.running = $true; $S.Sync.pct = 0; $S.Sync.stage = 'Starting'; $S.Sync.detail = ''
    $S.Sync.error = $null; $S.Sync.result = $null; $S.Sync.scanId++
    $S.Sync.startedAt = (Get-Date).ToString('s')
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'STA'
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
            param($appDir, $reportsDir, $sync)
            try {
                . (Join-Path $appDir 'Scanner.ps1')
                . (Join-Path $appDir 'Report.ps1')
                $sync.result = Invoke-PcScan -ReportsDir $reportsDir -Sync $sync
            }
            catch { $sync.error = "$($_.Exception.Message)" }
        }).AddArgument($S.AppDir).AddArgument($S.ReportsDir).AddArgument($S.Sync)
    $S.Handle = $ps.BeginInvoke()
    $S.Ps = $ps
}

function Update-Scan {
    $S = $script:S
    if (-not $S.Ps -or -not $S.Handle.IsCompleted) { return }
    try { [void]$S.Ps.EndInvoke($S.Handle) } catch { $S.Sync.error = $_.Exception.Message }
    $S.Ps.Runspace.Dispose(); $S.Ps.Dispose(); $S.Ps = $null
    if ($S.Sync.result) { Import-Model $S.Sync.result; $S.Sync.result = $null }
    elseif (-not $S.Sync.error) { $S.Sync.error = 'The scan stopped without a result.' }
    $S.Sync.running = $false
}

function Import-Model($m) {
    $S = $script:S
    $S.Model = $m
    $S.Items = @{}
    foreach ($it in $m.items) { $S.Items[$it.id] = $it }
    $S.Nodes = @{}; $S.NodeIds = @{}; $S.Kids = @{}
    foreach ($k in @($m.sizes.Keys)) {
        $p = Split-Path -Parent $k
        if ($p) {
            if (-not $S.Kids.ContainsKey($p)) { $S.Kids[$p] = New-Object System.Collections.ArrayList }
            [void]$S.Kids[$p].Add($k)
        }
    }
    $S.ScanFree = [int64]$m.drive.free
    $S.Moved = [int64]0
    $S.ClientJson = $null
}

function Get-ClientItem($it) {
    $o = [ordered]@{}
    foreach ($k in $it.Keys) { if ($k -ne 'targets' -and $k -ne 'measure') { $o[$k] = $it[$k] } }
    $o['targetCount'] = @($it.targets).Count
    return $o
}

function Get-Session {
    $S = $script:S
    $free = Get-DriveFree
    return [ordered]@{ moved = $S.Moved; freeNow = $free; freeDelta = $free - $S.ScanFree; bin = (Get-BinInfo) }
}

function Get-ClientJson {
    $S = $script:S
    if (-not $S.ClientJson) {
        $m = $S.Model
        $obj = [ordered]@{}
        foreach ($k in 'version', 'scannedAt', 'tookSec', 'drive', 'health', 'forecast', 'breakdown', 'totals', 'quickWins', 'changes', 'history', 'reportPath') { $obj[$k] = $m[$k] }
        $obj['items'] = @(foreach ($it in $m.items) { Get-ClientItem $it })
        $S.ClientJson = ConvertTo-Json -InputObject $obj -Depth 8 -Compress
    }
    return $S.ClientJson
}

# ---------- explorer, recycle bin ----------
function Open-InExplorer([string]$path, [string]$mode) {
    if ($mode -eq 'bin') { Start-Process explorer.exe 'shell:RecycleBinFolder'; return $true }
    $p = $path
    while ($p -and -not (Test-Path -LiteralPath $p)) { $p = Split-Path -Parent $p; $mode = 'inside' }
    if (-not $p) { return $false }
    $q = if ($p.Length -le 3) { $p } else { "`"$($p.TrimEnd('\'))`"" }
    if ($mode -eq 'inside' -and (Test-Path -LiteralPath $p -PathType Container)) { Start-Process explorer.exe -ArgumentList $q }
    else { Start-Process explorer.exe -ArgumentList "/select,$q" }
    return $true
}

function Test-Protected([string]$p) {
    try { $full = [IO.Path]::GetFullPath($p).TrimEnd('\') } catch { return $true }
    # Read attributes without opening the file (a file another program holds open must still be checkable).
    try { $attr = [IO.File]::GetAttributes($full) } catch { return $true }
    if (($attr -band [IO.FileAttributes]::Directory) -and [PcScan.Native]::IsLink($attr)) { return $true }   # never follow a folder link
    if (-not $full.StartsWith($script:Root, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    if ($full.Substring(3).Split('\').Count -lt 2) { return $true }   # never a top-level folder or a file in C:\
    $deny = @($env:WINDIR, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData, "$script:Local\wsl", "$script:Local\Claude-Data",
        (Join-Path $script:Root '$Recycle.Bin'), (Join-Path $script:Root 'System Volume Information'), (Join-Path $script:Root 'Recovery'))
    foreach ($d in $deny) {
        if (-not $d) { continue }
        $d = $d.TrimEnd('\')
        if ($full -eq $d -or $full.StartsWith("$d\", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $exact = @($script:HomeDir, "$script:HomeDir\AppData", $script:Local, $script:Roam, $script:Tmp, (Join-Path $script:Root 'Users'))
    foreach ($n in 'Desktop', 'Documents', 'Downloads', 'Pictures', 'Videos', 'Music', 'OneDrive', 'My Drive') { $exact += "$script:HomeDir\$n" }
    foreach ($e in $exact) { if ($full -eq $e.TrimEnd('\')) { return $true } }
    return $false
}

# Moves paths to the Recycle Bin in batches; anything in use is retried alone and then skipped.
function Move-ToRecycleBin([string[]]$paths) {
    $moved = 0; $skipped = 0; $cancelled = $false
    for ($i = 0; $i -lt $paths.Count; $i += 40) {
        $chunk = @($paths[$i..([math]::Min($i + 39, $paths.Count - 1))])
        $rc = [PcScan.Native]::Recycle(($chunk -join "`0"))
        if ($rc -eq -1) { $cancelled = $true }
        $left = @($chunk | Where-Object { Test-Path -LiteralPath $_ })
        if ($rc -ne 0 -and -not $cancelled -and $left.Count) {
            foreach ($p in $left) { if ([PcScan.Native]::Recycle($p) -eq -1) { $cancelled = $true; break } }
            $left = @($chunk | Where-Object { Test-Path -LiteralPath $_ })
        }
        $moved += $chunk.Count - $left.Count
        $skipped += $left.Count
        if ($cancelled) { break }
    }
    return @{ moved = $moved; skipped = $skipped; cancelled = $cancelled }
}

function Update-ItemSize($it) {
    $S = $script:S
    $before = [int64]$it.bytes
    if ($it.kind -eq 'bin') {
        $now = (Get-BinInfo).bytes
        $it.name = "Recycle Bin ($((Get-BinInfo).count) items)"
    }
    else { $now = Measure-Paths $it.measure }
    $gone = [math]::Max([int64]0, [int64]($before - $now))
    $it.bytes = [int64]$now
    if ($it.kind -ne 'bin') { $it.freed = [int64]$it.freed + $gone }
    $S.ClientJson = $null
    return $gone
}

function Invoke-Recycle($it) {
    $S = $script:S
    if (-not $it.recyclable) { return @{ ok = $false; error = 'This one can only be opened, not removed from here.' } }
    if ($it.section -eq 'dupe') {
        $others = @($S.Items.Values | Where-Object { $_.section -eq 'dupe' -and $_.group -eq $it.group -and $_.id -ne $it.id -and (Test-Path -LiteralPath $_.path) })
        if ($others.Count -eq 0) { return @{ ok = $false; error = 'This is the last remaining copy, so it was kept.' } }
    }
    $allowed = New-Object System.Collections.ArrayList
    $blocked = 0
    foreach ($t in $it.targets) {
        if (-not (Test-Path -LiteralPath $t)) { continue }
        if (Test-Protected $t) { $blocked++ } else { [void]$allowed.Add($t) }
    }
    $r = Move-ToRecycleBin ([string[]]$allowed.ToArray())
    $gone = Update-ItemSize $it
    $S.Moved += $gone
    return [ordered]@{ ok = $true; moved = $r.moved; skipped = $r.skipped; blocked = $blocked; cancelled = $r.cancelled; freed = $gone; item = (Get-ClientItem $it); session = (Get-Session) }
}

# ---------- folder explorer ----------
function Get-NodeId([string]$path) {
    $S = $script:S
    if ($S.NodeIds.ContainsKey($path)) { return $S.NodeIds[$path] }
    $S.NextNode++
    $id = "n$($S.NextNode)"
    $S.NodeIds[$path] = $id; $S.Nodes[$id] = $path
    return $id
}

function Get-NodeView([string]$path) {
    $S = $script:S
    $sizes = $S.Model.sizes
    if (-not $S.Kids.ContainsKey($path)) {
        $list = New-Object System.Collections.ArrayList
        foreach ($d in Get-SubFolders $path) { $sizes[$d.FullName] = [PcScan.Native]::DirBytes($d.FullName); [void]$list.Add($d.FullName) }
        $S.Kids[$path] = $list
    }
    $dirs = @(foreach ($k in $S.Kids[$path]) { if ($sizes.ContainsKey($k)) { [pscustomobject]@{ path = $k; bytes = [int64]$sizes[$k] } } }) | Sort-Object bytes -Descending
    $files = @(Get-ChildItem -LiteralPath $path -File -Force | Sort-Object Length -Descending)
    $filesBytes = [int64](($files | Measure-Object Length -Sum).Sum)
    $self = if ($sizes.ContainsKey($path)) { [int64]$sizes[$path] } else { [int64](($dirs | Measure-Object bytes -Sum).Sum) + $filesBytes }
    $chain = @(); $p = $path
    while ($p) { $chain = @($p) + $chain; if ($p -eq $S.Model.root) { break }; $p = Split-Path -Parent $p }
    $name = { param($x) if ($x.Length -le 3) { $x.TrimEnd('\') } else { Split-Path -Leaf $x } }
    return [ordered]@{
        id = Get-NodeId $path; path = $path; name = (& $name $path); bytes = $self
        crumbs = @($chain | ForEach-Object { [ordered]@{ id = Get-NodeId $_; name = (& $name $_) } })
        dirs = @($dirs | Select-Object -First 80 | ForEach-Object { [ordered]@{ id = Get-NodeId $_.path; name = (Split-Path -Leaf $_.path); bytes = $_.bytes } })
        files = @($files | Select-Object -First 15 | ForEach-Object { [ordered]@{ id = Get-NodeId $_.FullName; name = $_.Name; bytes = [int64]$_.Length; modified = $_.LastWriteTime.ToString('s') } })
        fileCount = $files.Count; filesBytes = $filesBytes; moreDirs = [math]::Max(0, @($dirs).Count - 80)
    }
}

# ---------- requests ----------
function Invoke-Request($ctx) {
    $S = $script:S
    $req = $ctx.Request
    $path = $req.Url.AbsolutePath
    $method = $req.HttpMethod
    if (@("localhost:$($S.Port)", "127.0.0.1:$($S.Port)") -notcontains $req.Headers['Host']) { Send-Response $ctx 403 'text/plain' 'Forbidden'; return }

    if ($method -eq 'GET' -and $path -eq '/') {
        if ($req.QueryString['t'] -ne $S.Token) {
            Send-Response $ctx 403 'text/html; charset=utf-8' '<!doctype html><meta charset="utf-8"><title>PC Scan</title><p style="font:16px Segoe UI;margin:40px">This PC Scan session has ended. Double-click <b>Scan my PC.cmd</b> to start a new one.</p>'
            return
        }
        $html = [IO.File]::ReadAllText((Join-Path $S.Ui 'index.html')).Replace('{{TOKEN}}', $S.Token)
        Send-Response $ctx 200 'text/html; charset=utf-8' $html
        return
    }
    $static = @{ '/app.js' = 'text/javascript; charset=utf-8'; '/app.css' = 'text/css; charset=utf-8' }
    if ($method -eq 'GET' -and $static.ContainsKey($path)) {
        Send-Response $ctx 200 $static[$path] ([IO.File]::ReadAllBytes((Join-Path $S.Ui $path.TrimStart('/'))))
        return
    }
    if (-not $path.StartsWith('/api/')) { Send-Response $ctx 404 'text/plain' 'Not found'; return }
    if ($req.Headers['X-PCScan-Token'] -ne $S.Token) { Send-Json $ctx @{ error = 'Session expired. Start PC Scan again.' } 403; return }
    $origin = $req.Headers['Origin']
    if ($origin -and $origin -ne "http://localhost:$($S.Port)") { Send-Json $ctx @{ error = 'Forbidden' } 403; return }
    $S.LastPing = Get-Date

    $body = $null
    if ($method -eq 'POST') {
        $raw = (New-Object IO.StreamReader($req.InputStream, [Text.Encoding]::UTF8)).ReadToEnd()
        if ($raw) { $body = $raw | ConvertFrom-Json }
    }
    $id = if ($body -and $body.id) { [string]$body.id } else { [string]$req.QueryString['id'] }
    $item = if ($id -and $S.Items.ContainsKey($id)) { $S.Items[$id] } else { $null }

    switch ("$method $path") {
        'GET /api/status' { Send-Json $ctx (Get-Status); return }
        'POST /api/ping' { Send-Json $ctx @{ ok = $true }; return }
        'POST /api/scan' { Start-Scan; Send-Json $ctx (Get-Status); return }
        'GET /api/result' {
            if (-not $S.Model) { Send-Json $ctx @{ error = 'No scan yet.' } 404; return }
            Send-Response $ctx 200 'application/json; charset=utf-8' (Get-ClientJson); return
        }
        'GET /api/session' { if ($S.Model) { Send-Json $ctx (Get-Session) } else { Send-Json $ctx @{ error = 'No scan yet.' } 404 }; return }
        'POST /api/open' {
            if ($body.what -eq 'bin') { Send-Json $ctx @{ ok = (Open-InExplorer '' 'bin') }; return }
            if ($item) {
                if ($body.what -eq 'settings') {
                    if ($item.settings -like 'ms-settings:*') { Start-Process $item.settings; Send-Json $ctx @{ ok = $true } }
                    else { Send-Json $ctx @{ error = 'No settings page for this item.' } 400 }
                    return
                }
                Send-Json $ctx @{ ok = (Open-InExplorer $item.path $item.open) }; return
            }
            if ($id -and $S.Nodes.ContainsKey($id)) { Send-Json $ctx @{ ok = (Open-InExplorer $S.Nodes[$id] 'inside') }; return }
            Send-Json $ctx @{ error = 'Unknown item. Rescan and try again.' } 404; return
        }
        'POST /api/recycle' {
            if (-not $item) { Send-Json $ctx @{ error = 'Unknown item. Rescan and try again.' } 404; return }
            $r = Invoke-Recycle $item
            if ($r.ok) { Send-Json $ctx $r } else { Send-Json $ctx $r 409 }
            return
        }
        'POST /api/remeasure' {
            if (-not $item) { Send-Json $ctx @{ error = 'Unknown item. Rescan and try again.' } 404; return }
            $gone = Update-ItemSize $item
            if ($item.kind -ne 'bin') { $S.Moved += $gone }
            Send-Json $ctx ([ordered]@{ ok = $true; freed = $gone; item = (Get-ClientItem $item); session = (Get-Session) }); return
        }
        'POST /api/empty-bin' {
            [void][PcScan.Native]::EmptyRecycleBin()
            foreach ($it in $S.Items.Values) { if ($it.kind -eq 'bin') { [void](Update-ItemSize $it) } }
            $S.ClientJson = $null
            Send-Json $ctx ([ordered]@{ ok = $true; session = (Get-Session) }); return
        }
        'GET /api/children' {
            if (-not $S.Model) { Send-Json $ctx @{ error = 'No scan yet.' } 404; return }
            $target = if (-not $id) { $S.Model.root } elseif ($S.Nodes.ContainsKey($id)) { $S.Nodes[$id] } else { $null }
            if (-not $target -or -not (Test-Path -LiteralPath $target -PathType Container)) { Send-Json $ctx @{ error = 'That folder is gone.' } 404; return }
            Send-Json $ctx (Get-NodeView $target); return
        }
        'POST /api/report' {
            if ($S.Model -and (Test-Path -LiteralPath $S.Model.reportPath)) { Invoke-Item -LiteralPath $S.Model.reportPath; Send-Json $ctx @{ ok = $true } }
            else { Send-Json $ctx @{ error = 'No saved report yet.' } 404 }
            return
        }
        'POST /api/quit' { $S.Quit = $true; Send-Json $ctx @{ ok = $true }; return }
    }
    Send-Json $ctx @{ error = 'Not found' } 404
}

function Start-PcScanApp {
    param([string]$AppDir, [string]$ReportsDir, [switch]$NoOpen)
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $buf = New-Object byte[] 24; $rng.GetBytes($buf)
    $token = ([BitConverter]::ToString($buf) -replace '-', '').ToLower()

    $probe = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $port = $probe.LocalEndpoint.Port; $probe.Stop()
    $listener = New-Object Net.HttpListener
    $listener.Prefixes.Add("http://localhost:$port/")
    $listener.Start()

    $script:S = @{
        AppDir = $AppDir; ReportsDir = $ReportsDir; Ui = (Join-Path $AppDir 'ui'); Token = $token; Port = $port
        Model = $null; Items = @{}; Nodes = @{}; NodeIds = @{}; Kids = @{}; NextNode = 0; ClientJson = $null
        Moved = [int64]0; ScanFree = [int64]0; LastPing = Get-Date; Quit = $false; Ps = $null; Handle = $null
        Sync = [hashtable]::Synchronized(@{ running = $false; pct = 0; stage = ''; detail = ''; error = $null; result = $null; scanId = 0; startedAt = $null })
    }
    Start-Scan

    $url = "http://localhost:$port/?t=$token"
    if (-not $NoOpen) { Start-Process $url }
    Write-Host ''
    Write-Host '  PC Scan is running in your browser.' -ForegroundColor Cyan
    Write-Host "  If it did not open, paste this address into your browser:"
    Write-Host "  $url"
    Write-Host ''
    Write-Host '  Keep this window open while you use PC Scan. Close it, or the browser tab, to quit.' -ForegroundColor DarkGray

    try {
        while (-not $script:S.Quit) {
            $pending = $listener.BeginGetContext($null, $null)
            while (-not $pending.AsyncWaitHandle.WaitOne(500)) {
                Update-Scan
                $idle = ((Get-Date) - $script:S.LastPing).TotalSeconds
                if ($idle -gt 150 -and -not $script:S.Ps) { $script:S.Quit = $true; break }
            }
            if ($script:S.Quit) { break }
            $ctx = $listener.EndGetContext($pending)
            Update-Scan
            try { Invoke-Request $ctx }
            catch { try { Send-Json $ctx @{ error = "$($_.Exception.Message)" } 500 } catch {} }
        }
    }
    finally {
        $listener.Stop(); $listener.Close()
        if ($script:S.Ps) { $script:S.Ps.Stop(); $script:S.Ps.Dispose() }
        Write-Host '  PC Scan closed.'
    }
}
