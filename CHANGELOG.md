# Changelog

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
