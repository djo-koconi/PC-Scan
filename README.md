# PC Scan

A small Windows app that finds what is filling up drive C: and helps you clean it up. It runs on your own PC, opens a dashboard in your browser, and needs nothing installed. It uses only the PowerShell that comes with Windows.

## Start it

Double-click **`Scan my PC.cmd`**.

1. A console window opens. Keep it open while you use PC Scan.
2. Your browser opens a dashboard and shows the scan as it runs. A scan takes about a minute.
3. To quit, close the console window. PC Scan also closes itself about 2½ minutes after you close the browser tab.

To scan without the dashboard, for example on a schedule, run this. It saves the report to the `reports` folder and exits:

```powershell
powershell -ExecutionPolicy RemoteSigned -File pc-scan.ps1 -Headless -NoOpen
```

## What you see

- **Free space** and how the drive is used: your files, programs, app data, Windows, and junk and caches.
- **Drive health:** a score from 0 to 100, with the reasons behind it.
- **Trend:** how much space you lose each week, and roughly when the drive will be nearly full. The forecast needs a few scans spread over several days.
- **Quick wins:** the largest items that are safe to remove or come back on their own, plus a **Clean all** button.
- **Everything that can be cleaned**, in three groups:
  - *Safe to delete:* junk nothing needs, such as old temp files and leftover installers.
  - *Comes back if needed:* caches and project build folders (`node_modules`, `target`, `.venv`, `.next`). Each build folder is marked active or idle, based on when you last edited the project.
  - *Your decision:* things that could matter to you, such as the hibernation file, WSL disks, browser site data and the Recycle Bin.
- **Tabs:**
  - Large files of 1 GB or more
  - Duplicate files, checked byte by byte
  - Old installers and archives in Downloads
  - What changed since the last scan
  - A folder explorer you can drill into
  - Free-space history

## Cleaning

Each item has these buttons:

- **Open folder / Show in folder** opens the item in File Explorer, so you can delete things yourself. When you switch back to the browser, PC Scan re-measures the item and shows what you freed.
- **Recycle** moves the item to the **Recycle Bin**, after you confirm. Files a program is still using are skipped. If something is too big for the Recycle Bin, Windows asks before deleting it for good.
- **Copy command** and **Settings** appear on items that are cleared with a command or from Windows Settings.

Space is only freed once the Recycle Bin is emptied. The bar at the bottom of the dashboard shows what is waiting in the bin, with a button to empty it.

## Safety

- The scan only reads your files. Nothing is changed until you click a button and confirm.
- Recycle always moves things to the Recycle Bin. It never deletes them permanently.
- Some places can never be removed from the app: Windows, Program Files, ProgramData, your main user folders, WSL disks, and folder links.
- The app only acts on items the current scan found. The browser sends item IDs, never file paths.
- The server listens only on `localhost`. Each session has its own random token, and requests from other sites are refused.
- When it finds the last copy of a duplicate file, PC Scan keeps it.

## Files

| Path | What it is |
|---|---|
| `Scan my PC.cmd` | Starts the app |
| `pc-scan.ps1` | Entry point (app or `-Headless`) |
| `app/Scanner.ps1` | Measuring and analysis |
| `app/Server.ps1` | Local web server and the cleaning actions |
| `app/Report.ps1` | The saved HTML report |
| `app/ui/` | The dashboard (HTML, CSS, JavaScript) |
| `reports/` | Reports, history and snapshots from your scans. Created on first run and not tracked by git. |

## Requirements

Windows 10 or 11 with Windows PowerShell 5.1, which comes with Windows, and a modern browser. Administrator rights aren't needed. Without them, some system folders may read smaller than they really are.
