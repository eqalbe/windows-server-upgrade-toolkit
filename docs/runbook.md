# Runbook: In-place upgrade of a Windows Server 2016 file server to 2022 (Nutanix AHV)

This runbook comes from upgrading production file servers: the pilot had about 26 shares, DFS namespaces and roughly 80 connected users; the second had 15 shares, roaming profiles and 24/7 residential users. It covers what the checklist says and what actually happened.

Server names, IPs and keys are generic placeholders.

---

## 1. Assess

| Check | Tool button / command | Pass condition |
|---|---|---|
| Free space, pending reboot, trust, activation | **Pre-Check** | 40 GB+ free on C:, no pending reboot, secure channel OK |
| Image and disk health | **Deep Health** | DISM Healthy, SFC OK, chkdsk exit 0 |
| Leftover software | **Leftover Software** | No VMware Tools, no VMware VSS provider |
| Config snapshot | **Export Config** | Saved off the server |

### Lesson: high event-log error counts can point to leftover software
The pilot server logged about 2,000 Application errors a day. Grouping them by source:

```powershell
Invoke-Command -ComputerName FILESRV01 -ScriptBlock {
    Get-WinEvent -FilterHashtable @{LogName='Application';Level=1,2;StartTime=(Get-Date).AddDays(-7)} |
        Group-Object ProviderName | Sort-Object Count -Descending | Select-Object -First 5 Count, Name
}
```

All of them came from **vmStatsProvider**, part of VMware Tools. The VM had been migrated to Nutanix AHV with Nutanix Move years earlier, and VMware Tools was never removed. It also left the **VMware Snapshot Provider** registered, which is why Nutanix could only take crash-consistent recovery points even with VSS enabled.

**Remove VMware Tools before the upgrade.**

---

## 2. Prove the backup restores

The checklist rule: *a snapshot does not replace a verified recoverable backup.*

Find out what's actually protecting the VM. In this case:
- the VM's Recovery Points tab showed only hourly, local recovery points that expired after 24 hours
- there was no copy kept longer, and nothing replicated to the DR site

So I took my own recovery point (Prism: VM → More → Data Protection → Create Recovery Point, 7-day expiry) and tested it.

### Restore test without clone permissions: Nutanix Self Service Restore
My account could revert but not clone, and **Revert overwrites the live VM**, so it isn't a test. Self Service Restore mounts a recovery point's disks inside the guest, read-only.

1. Prism: VM → More → Guest Tools → **Manage NGT Applications** → Self Service Restore → **Enable All**. No reboot, no impact on users.
2. On the server, in an admin Command Prompt:
   ```cmd
   "C:\Program Files\Nutanix\ngtcli\ngtcli.cmd"
   ssr ls-snaps
   ssr attach-disk snapshot-id=<id> disk-label=scsi0:1
   ```
3. If the attached disk has no drive letter, assign one in Disk Management. Only touch the new disk.
4. Compare it with the live drive and hash a few files:
   ```powershell
   Compare-Object (Get-ChildItem D:\ -Force).Name (Get-ChildItem Z:\ -Force).Name
   (Get-FileHash Z:\path\file.pdf).Hash -eq (Get-FileHash D:\path\file.pdf).Hash
   ```
   Use an **elevated PowerShell**. File Explorer runs without admin rights, and on a drive root that only allows admins it shows "Access denied." **Do not** click "Continue" in Explorer: it rewrites permissions on the whole volume.
5. Detach, then turn SSR back off:
   ```
   ssr list-attached-disks
   ssr detach-disk attached-disk-label=scsi0:3
   ```

---

## 3. Upgrade window (after hours)

### Lesson: "after hours" isn't the same for every server
On the second server, **Who's Connected** at 10 PM showed 165 user sessions and 95 open documents, many with `~$` lock files, which means actively edited. It served 24/7 residential programs. For servers like that, announce the window 24 to 48 hours ahead, and run **Who's Connected** at a few times of day to find the quietest point.

The open-document list includes file names, which can contain client or patient information. Keep the `Output` folder private.

1. **Who's Connected.** Warn anyone with documents open. Idle mapped drives are fine.
2. Take a **fresh recovery point** right before you start.
3. **Remove VMware Tools:**
   ```cmd
   start /wait msiexec /x {VMWARE-TOOLS-PRODUCT-CODE} /qn /norestart /l*v C:\Temp\vmtools_uninstall.log
   echo %errorlevel%
   ```
   `3010` means it was removed and needs a restart. Restart, then run **Pre-Check** again.

   **Lesson: a pending update can fail on this restart.** On the second server, a cumulative update had been waiting for a restart for almost 4 weeks. On this restart it failed (0x800F0922) and rolled back ("We couldn't complete the updates, undoing changes"). That took about 30 minutes, but the server came back clean with no pending reboot, and the 2022 upgrade went ahead. Don't reset the VM during the rollback. 0x800F0922 often means the System Reserved partition is too full, so watch for partition warnings from 2022 Setup.
4. Attach the Server 2022 ISO (Prism: VM → Update → CD-ROM → Clone from Image).
5. Run `setup.exe` **from inside Windows**:
   - Updates: *Not right now*
   - **Product key: enter your organization's 2022 key here** (see the activation lesson)
   - Edition: Standard (Desktop Experience), matching the current install
   - **Keep files, settings, and apps.** If this option is missing, cancel.
6. Watch progress from the Prism console. Expect 45 to 90 minutes and several restarts. Don't reset the VM.

---

## 4. Validate

**Post-Upgrade Check**, then **Export Config** again, then compare the two exports:

```powershell
Compare-Object (Import-Csv before\Shares.csv)      (Import-Csv after\Shares.csv)      -Property Name, Path
Compare-Object (Import-Csv before\ShareAccess.csv) (Import-Csv after\ShareAccess.csv) -Property Name, AccountName, Right
Compare-Object (Import-Csv before\NTFS.csv)        (Import-Csv after\NTFS.csv)        -Property Share, Identity, Rights, Type
```

Result on the pilot: 26 shares, 48 share permissions and 232 NTFS entries were identical.

Expected, harmless differences:
- **The ISATAP adapter disappears.** Newer Windows removed it.
- **The ISO shows up as a volume** until you eject it.

### Lesson: DFS Namespace didn't start on first boot (both servers)
The Post-Upgrade Check listed **DFS Namespace** under stopped auto-start services on **both** upgraded servers. They hosted 9 and 7 domain-based namespaces, including one used for roaming profiles. The System log showed it failed during the upgrade's own final restarts, because the Workstation service it depends on wasn't ready yet:

```
7001  The Dfs service depends on the LanmanWorkstation service which failed to start...
```

The service configuration was correct. It was a one-time problem during the upgrade's own final restarts. **Treat this as a standard post-upgrade step:**

```powershell
Invoke-Command -ComputerName FILESRV01 -ScriptBlock { Start-Service Dfs }
```

Then **do a clean restart to prove it comes up on its own**:

```powershell
Get-Service LanmanWorkstation, LanmanServer, Dfs, DFSR, Netlogon
```

To see whether a server hosts namespaces:

```powershell
Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Dfs\Roots' -Recurse | Select-Object -ExpandProperty PSChildName
```

### Lesson: activation, KMS vs MAK
After the upgrade, Windows showed **Notification 0xC004F056 / 0xC004F074** (no KMS server could be contacted).

- The 2016 servers were activated with a **MAK** (`slmgr /dlv` → `VOLUME_MAK channel`), not KMS.
- Setup had been given the generic KMS client key, and the domain's `_vlmcs._tcp` SRV record pointed to a KMS server that no longer existed.
- Other 2022 servers in the domain already used a 2022 MAK. Compare partial keys with `slmgr /dlv`.

Fix:
```cmd
cscript //nologo %windir%\system32\slmgr.vbs /ipk <2022-MAK>
cscript //nologo %windir%\system32\slmgr.vbs /dlv
```
Run `/ipk` **on its own line**. A MAK activates automatically, so running `/ato` straight after can return `0xC004E028` (activation already in progress), which is harmless.

**Setup didn't keep the MAK.** On the second server the MAK was entered during setup, but after the upgrade `slmgr /dlv` still showed the generic KMS client key. **Plan on running `slmgr /ipk <MAK>` after every upgrade**, then confirm `VOLUME_MAK` and `Licensed` with `/dlv`.

### Firewall
The Post-Upgrade Check reported the firewall off on all profiles. Before changing it, compare with servers that weren't upgraded. In-place upgrades keep firewall settings, and turning it on during a change window can block SMB or DFS.

---

## Post-upgrade checklist (quick reference)

1. **Post-Upgrade Check**
2. If DFS Namespace is stopped: start it
3. `slmgr /ipk <MAK>` → `slmgr /dlv` shows Licensed
4. Clean restart → DFS, Workstation, Server and Netlogon all start on their own, no Service Control Manager errors
5. **Export Config**, then diff shares, share permissions, NTFS permissions and IP against the pre-upgrade export
6. Eject the ISO, test a share from a client, test scanning to the scan folders

## 5. Close out

- Monitor for 72 hours. Run **Post-Upgrade Check** daily.
- Eject the ISO.
- Let the manual recovery points expire after their retention period.
- Run **Report** to record the status.
