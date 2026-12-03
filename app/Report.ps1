# PC Scan - saved report.
# Writes a self-contained HTML snapshot of a scan to the reports folder. The live app has the
# working buttons; this file is the record you can keep, compare or send.

function Format-GB([double]$bytes) {
    if ([math]::Abs($bytes) -lt 1GB) { return ('{0:N0} MB' -f ($bytes / 1MB)) }
    return ('{0:N1} GB' -f ($bytes / 1GB))
}
function ConvertTo-HtmlText([string]$text) { [System.Net.WebUtility]::HtmlEncode($text) }
function ConvertTo-FileUrl([string]$path) { try { return ([Uri]$path).AbsoluteUri } catch { return '#' } }

function Write-StaticReport {
    param($Model, [string]$Path)
    $h = { param($t) ConvertTo-HtmlText $t }
    $items = @{}; foreach ($it in $Model.items) { $items[$it.id] = $it }
    $labels = @{ Safe = 'Safe to delete'; Rebuilds = 'Comes back if needed'; Decide = 'Your decision' }

    $row = {
        param($it, [string]$extra = '')
        $loc = if ($it.open -eq 'bin') { & $h $it.path } else { "<a href='$(ConvertTo-FileUrl $it.path)'>$(& $h $it.path)</a>" }
        $cmd = if ($it.command) { "<div class='cmd'><code>$(& $h $it.command)</code></div>" } else { '' }
        "<tr><td class='n'>$(Format-GB $it.bytes)</td><td><b>$(& $h $it.name)</b>$extra<div class='why'>$(& $h $it.why)</div>$cmd<div class='path'>$loc</div></td></tr>"
    }

    $wins = foreach ($id in $Model.quickWins) { & $row $items[$id] }
    $cleanup = foreach ($cat in 'Safe', 'Rebuilds', 'Decide') {
        $rows = foreach ($it in ($Model.items | Where-Object { $_.section -eq 'cleanup' -and $_.category -eq $cat } | Sort-Object { $_.bytes } -Descending)) { & $row $it }
        if ($rows) { "<h3><span class='tag $cat'>$($labels[$cat])</span></h3><table>$($rows -join '')</table>" }
    }
    $large = foreach ($it in ($Model.items | Where-Object section -eq 'large')) { & $row $it }
    $dupes = foreach ($it in ($Model.items | Where-Object section -eq 'dupe')) {
        $tag = if ($it.keep) { " <span class='tag Safe'>keep</span>" } else { " <span class='tag Decide'>extra</span>" }
        & $row $it $tag
    }
    $downloads = foreach ($it in ($Model.items | Where-Object section -eq 'download')) { & $row $it }
    $changes = foreach ($id in @($Model.changes.grew) + @($Model.changes.shrank)) {
        if (-not $id) { continue }
        $it = $items[$id]; $sign = if ($it.delta -gt 0) { '+' } else { '' }
        "<tr><td class='n'>$sign$(Format-GB $it.delta)</td><td><b>$(& $h $it.name)</b> <small>now $(Format-GB $it.bytes)</small><div class='path'><a href='$(ConvertTo-FileUrl $it.path)'>$(& $h $it.path)</a></div></td></tr>"
    }
    $big = foreach ($e in ($Model.sizes.GetEnumerator() | Where-Object { $_.Value -ge 2GB -and $_.Key -ne $Model.root } | Sort-Object Value -Descending | Select-Object -First 40)) {
        "<tr><td class='n'>$(Format-GB $e.Value)</td><td><div class='path'><a href='$(ConvertTo-FileUrl $e.Key)'>$(& $h $e.Key)</a></div></td></tr>"
    }
    $bar = foreach ($b in $Model.breakdown) {
        if ($b.bytes -le 0) { continue }
        $w = [math]::Round(100 * $b.bytes / $Model.drive.total, 2)
        "<span class='seg $($b.key)' style='width:$w%' title='$(& $h $b.label): $(Format-GB $b.bytes)'></span>"
    }
    $legend = foreach ($b in $Model.breakdown) { if ($b.bytes -gt 0) { "<span><i class='$($b.key)'></i>$(& $h $b.label) $(Format-GB $b.bytes)</span>" } }
    $f = $Model.forecast
    $trend = switch ($f.trend) {
        'losing' { "Losing about $([math]::Abs($f.gbPerWeek)) GB a week. At this rate the drive is nearly full around $($f.fullDate)." }
        'gaining' { "Free space has been growing (+$($f.gbPerWeek) GB a week)." }
        'stable' { 'Free space has been stable.' }
        default { 'Run a few more scans over the coming days to see a trend.' }
    }
    $section = { param($title, $rows, $empty) if ($rows) { "<h2>$title</h2><table>$($rows -join '')</table>" } else { "<h2>$title</h2><p class='muted'>$empty</p>" } }
    $since = if ($Model.changes.since) { "What changed since $($Model.changes.since)" } else { 'What changed' }

    $page = @"
<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>PC Scan report $(([datetime]$Model.scannedAt).ToString('yyyy-MM-dd'))</title><style>
:root{color-scheme:light dark;--bg:#f6f5f2;--card:#fff;--ink:#1d1d1b;--muted:#6b6a66;--line:#e4e2dc;--safe:#2f7d4f;--reb:#a36a12;--dec:#5d6470;
--user:#3b6fd8;--apps:#8a5cd6;--appdata:#2f9bb3;--system:#7a7f88;--junk:#d9822b;--other:#c9c6bf}
@media(prefers-color-scheme:dark){:root{--bg:#161615;--card:#1f1f1e;--ink:#ecebe7;--muted:#9c9a94;--line:#33322f;--other:#4a4945}}
body{font:15px/1.5 "Segoe UI Variable Text","Segoe UI",system-ui,sans-serif;background:var(--bg);color:var(--ink);max-width:1040px;margin:0 auto;padding:32px 20px 64px}
h1{font-size:28px;margin:0 0 4px}h2{font-size:19px;margin:36px 0 10px}h3{margin:20px 0 8px;font-size:15px}
.muted,small{color:var(--muted)}.card{background:var(--card);border:1px solid var(--line);border-radius:12px;padding:18px 20px;margin-top:16px}
.big{font-size:34px;font-weight:650;font-variant-numeric:tabular-nums}.bar{display:flex;height:14px;border-radius:7px;overflow:hidden;background:var(--line);margin:12px 0 8px}
.seg{display:block;height:100%}.legend{display:flex;flex-wrap:wrap;gap:6px 16px;font-size:13px;color:var(--muted)}.legend i{display:inline-block;width:10px;height:10px;border-radius:3px;margin-right:6px}
.user{background:var(--user)}.apps{background:var(--apps)}.appdata{background:var(--appdata)}.system{background:var(--system)}.junk{background:var(--junk)}.other{background:var(--other)}
table{border-collapse:collapse;width:100%;background:var(--card);border:1px solid var(--line);border-radius:12px;overflow:hidden}
td{border-top:1px solid var(--line);padding:10px 14px;vertical-align:top}tr:first-child td{border-top:0}
.n{white-space:nowrap;font-weight:650;font-variant-numeric:tabular-nums;width:90px}.why{color:var(--muted);font-size:14px}
.path{font:12px/1.4 Consolas,monospace;color:var(--muted);overflow-wrap:anywhere;margin-top:2px}.path a{color:inherit}
.cmd code{font:12px Consolas,monospace;background:var(--bg);border:1px solid var(--line);border-radius:5px;padding:1px 6px}
.tag{font-size:12px;font-weight:600;color:#fff;border-radius:999px;padding:2px 10px}.Safe{background:var(--safe)}.Rebuilds{background:var(--reb)}.Decide{background:var(--dec)}
</style></head><body>
<h1>PC Scan report</h1><p class="muted">$(([datetime]$Model.scannedAt).ToString('d MMMM yyyy, HH:mm')) &middot; took $($Model.tookSec) s &middot; nothing was changed by this scan</p>
<div class="card"><div class="big">$(Format-GB $Model.drive.free) free</div>
<div class="muted">of $(Format-GB $Model.drive.total) on $($Model.drive.letter) ($($Model.drive.freePct)%) &middot; Health $($Model.health.score)/100, $(& $h $Model.health.label)</div>
<div class="bar">$($bar -join '')</div><div class="legend">$($legend -join '')</div>
<p>$(& $h $trend)<br>$(($Model.health.reasons | ForEach-Object { & $h $_ }) -join '<br>')</p></div>
$(& $section "Quick wins: $(Format-GB $Model.totals.quickWin) in $(@($Model.quickWins).Count) steps" $wins 'Nothing quick to clear right now.')
<h2>Everything that can be cleaned</h2>$($cleanup -join '')
$(& $section 'Large files (1 GB and up)' $large 'No files of 1 GB or more outside system folders.')
$(& $section 'Duplicate files' $dupes 'No duplicate files of 100 MB or more.')
$(& $section 'Old installers and archives in Downloads' $downloads 'Nothing older than 30 days.')
$(& $section $since $changes 'This is the first scan, or nothing changed by 0.5 GB or more.')
$(& $section 'Largest folders (2 GB and up)' $big '')
<p class="muted"><small>Folders overlap: a parent includes its children. Large does not mean junk. The scan ran without administrator rights, so some system folders may read smaller than they are.</small></p>
</body></html>
"@
    Set-Content -LiteralPath $Path -Value $page -Encoding UTF8
}
