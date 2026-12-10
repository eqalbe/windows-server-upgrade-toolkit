# Windows Server Upgrade & Decommission Toolkit

A PowerShell desktop app for running a Windows Server end-of-life project across many servers at once. It covers the checks before an in-place upgrade, validation afterwards, and decommission verification, and produces a status report you can share.

Built while upgrading Windows Server 2016 file servers to 2022 on Nutanix AHV ahead of the January 2027 end-of-support date.

> **Every check is read-only.** The app reads from the servers over WinRM and never changes them.

## Why

An end-of-life project means running the same checklist on every server: disk space, pending reboots, backups, leftover agents, who is connected, and whether shares and permissions survived the upgrade. Doing that by pasting scripts one server at a time is slow and easy to get wrong. This toolkit puts each checklist step behind a button, runs it on every selected server in parallel, and keeps a record of every run.

## Features

| Area | What it does |
|---|---|
| **Pre-Check** | OS and edition, install type, free space on C: (configurable minimum), pending reboot, domain secure channel, activation, security and management agents. Flags domain controllers and SQL Server. |
| **Deep Health** | DISM ScanHealth, `sfc /verifyonly`, `chkdsk /scan`, event-log error counts, stopped auto-start services |
| **Export Config** | Snapshot of IP/DNS/gateway, volumes, roles, services and service accounts, scheduled tasks, shares, share and NTFS permissions, firewall rules, certificates, installed apps, CPU/memory baseline. Run it before and after to diff. |
| **Who's Connected** | SMB sessions and open documents, so you know who to warn before a restart |
| **Leftover Software** | VMware Tools and its VSS provider left over after a VMware to Nutanix migration, old antivirus, Nutanix Guest Tools and VirtIO versions |
| **Post-Upgrade Check** | Target OS, activation, domain trust, DNS, time source, RDP, firewall, agents, stopped services, errors since boot |
| **Decom Pre-Check** | AD object, DNS A/PTR records, ping, active SMB clients, open files, CA role, scheduled tasks |
| **Closeout Verify** | Confirms the AD object and DNS records are gone and the server no longer answers |
| **Report** | HTML status page with progress cards and the latest result for every server |
| **Sign in** | Run checks as a different account, such as a service account, without restarting the app |

Results are color-coded (PASS / WARN / FAIL / UNREACHABLE) and every run is saved as a CSV in `Output\`.

## Requirements

- Windows PowerShell 5.1 on an admin workstation
- WinRM (PowerShell Remoting) enabled on the target servers
- An account with local admin rights on the targets
- RSAT ActiveDirectory module for the decommission checks

## Quick start

1. Download or clone this repo and copy the `src` folder to your admin workstation.
2. Unblock the files:
   ```powershell
   Get-ChildItem .\src | Unblock-File
   ```
3. Double-click `src\Launch.cmd`.
4. Click **Add servers** and paste your server names.
5. Optional: click **Sign in...** to run checks as a service or admin account.
6. Tick servers and click a check.

On first run the app creates `settings.json` and `servers.csv` next to the script. Neither file is committed (see `.gitignore`).

### settings.json

```json
{
    "OrgName": "Contoso",
    "SourceOS": "2016",
    "TargetOS": "2022",
    "MinFreeGB": 40,
    "EndOfSupport": "2027-01-12"
}
```

## Suggested workflow

1. **Pre-Check**, then **Leftover Software**, on every server. Fix what fails.
2. **Deep Health** and **Export Config** on the pilot server.
3. Take a recovery point and **test that it restores** (see the [runbook](docs/runbook.md)).
4. Window: **Who's Connected** → recovery point → remove leftovers → restart → **Pre-Check** → in-place upgrade.
5. **Post-Upgrade Check**, **Export Config** again, and diff it against the first export.
6. **Report** to share status.

The full process, with the problems found on the pilot server and how they were solved, is in **[docs/runbook.md](docs/runbook.md)**.

## Project structure

```
src/
  ServerUpgradeToolkit.ps1   the app
  Launch.cmd                 launcher (STA, execution policy bypass)
  settings.example.json      example settings
  servers.example.csv        example server list
docs/
  runbook.md                 in-place upgrade runbook and lessons learned
```

## Roadmap

- Built-in before/after config diff
- Scheduled daily Post-Upgrade Check during the monitoring period
- Export the report to PDF

## License

MIT
