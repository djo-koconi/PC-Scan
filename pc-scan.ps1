# PC Scan: measures drive C:, finds what can be cleaned, and helps you clean it.
#   Double-click "Scan my PC.cmd" to open the app in your browser.
#   powershell -File pc-scan.ps1 -Headless [-NoOpen]   scans, saves the report and exits (for scheduled runs).
# The scan itself only reads. Files are moved to the Recycle Bin only when you click the button and confirm.
param([switch]$Headless, [switch]$NoOpen)

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$app = Join-Path $here 'app'
$reports = Join-Path $here 'reports'
New-Item -ItemType Directory -Force $reports | Out-Null

. (Join-Path $app 'Scanner.ps1')
. (Join-Path $app 'Report.ps1')

if ($Headless) {
    Write-Host 'PC Scan: scanning drive C: (this takes a minute or two)...'
    $model = Invoke-PcScan -ReportsDir $reports
    Write-Host ("Done in {0} s. Free: {1}. Quick wins: {2}. Health: {3}/100." -f $model.tookSec, (Format-GB $model.drive.free), (Format-GB $model.totals.quickWin), $model.health.score)
    Write-Host "Report: $($model.reportPath)"
    if (-not $NoOpen) { Invoke-Item -LiteralPath $model.reportPath }
    exit 0
}

. (Join-Path $app 'Server.ps1')
Start-PcScanApp -AppDir $app -ReportsDir $reports -NoOpen:$NoOpen
exit 0
