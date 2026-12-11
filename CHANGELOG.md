# Changelog

## 2.2
- **Every runbook step is a button.** No more pasting scripts.
  - Read-only checks: **Top Errors**, **Boot Check** (services, startup errors, DFS namespaces, shares after a restart), **Restore Compare** (snapshot vs live drive: folder list and file hashes), **Compare Config** (before/after Export Config diff, ignoring the ISO and the ISATAP adapter)
  - Actions, highlighted in amber, each asking for confirmation: **Remove VMware Tools**, **Restart + Verify** (shows open documents first, waits for the server to come back, then runs Boot Check), **Start DFS**, **Activate (MAK)** (the key is never saved)
- **Autosave.** Edits save within a second, and the Save button is gone.
- **Last Activity** column, plus `Output\history.csv` with every result, the time and who ran it
- The Stage moves forward automatically: Pre-Check passed → *Pre-check*, upgraded OS detected → *Monitoring (72h)*, Closeout Verify passed → *Closed out*
- **Who's Connected** shows open-document counts per user by default; set `ShowOpenFileNames` to show file names (file names can contain sensitive data)
- Toolbar grouped by phase: Before / Window / After / Decom

## 2.1
- Sign in with a different account (for example a service account) to run checks
- Add and remove servers from the app; Action and Hold are drop-downs
- Organization name, OS versions, free-space minimum and end-of-support date move to `settings.json`
- Server list starts empty instead of shipping with names

## 2.0
- Header with live progress counts and end-of-support countdown
- Colour-coded Stage column
- New checks: **Who's Connected** (open documents before a restart) and **Leftover Software** (VMware Tools, VMware VSS provider, Symantec, Nutanix tool versions)
- **Report** button: HTML status report with summary cards and latest results per server

## 1.0
- Pre-Check, Deep Health, Export Config, Post-Upgrade Check, Decom Pre-Check, Closeout Verify
- Parallel execution over WinRM, results grid, CSV export of every run
