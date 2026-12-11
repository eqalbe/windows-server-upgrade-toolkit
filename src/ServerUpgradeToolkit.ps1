#Requires -Version 5.1
<#
    Windows Server Upgrade & Decommission Toolkit
    https://github.com/eqalbe/windows-server-upgrade-toolkit

    A WinForms front end for running read-only pre-checks, health checks, config
    snapshots, post-upgrade validation and decommission verification across many
    Windows servers at once.

    Run on an admin workstation. Needs WinRM to the target servers, and the RSAT
    ActiveDirectory module for the decommission checks.
    Every check is read-only. Nothing on the target servers is changed.
#>

Add-Type -AssemblyName System.Windows.Forms, System.Drawing, Microsoft.VisualBasic
[System.Windows.Forms.Application]::EnableVisualStyles()

$AppVersion = '2.2'
$Root = $PSScriptRoot
if (-not $Root) { $Root = (Get-Location).Path }
$OutRoot      = Join-Path $Root 'Output'
$ServerFile   = Join-Path $Root 'servers.csv'
$SettingsFile = Join-Path $Root 'settings.json'
New-Item $OutRoot -ItemType Directory -Force | Out-Null

# ---------------------------------------------------------------- settings
$Defaults = [ordered]@{
    OrgName      = 'My Organization'
    SourceOS     = '2016'
    TargetOS     = '2022'
    MinFreeGB    = 40
    EndOfSupport = '2027-01-12'
    ShowOpenFileNames = $false
}
if (-not (Test-Path $SettingsFile)) { [pscustomobject]$Defaults | ConvertTo-Json | Set-Content $SettingsFile -Encoding UTF8 }
try { $Cfg = Get-Content $SettingsFile -Raw | ConvertFrom-Json } catch { $Cfg = [pscustomobject]$Defaults }
foreach ($k in $Defaults.Keys) { if (-not $Cfg.$k) { $Cfg | Add-Member -NotePropertyName $k -NotePropertyValue $Defaults[$k] -Force } }

$Stages  = @('Not started','Pre-check','Ready (Go)','No-Go','Upgrading','Monitoring (72h)',
             'Shut down - observing','Closed out','On Hold','Done')
$Actions = @('Upgrade','Decom','Decom (last)','Unassigned')

# ---------------------------------------------------------------- server list
if (-not (Test-Path $ServerFile)) { 'Server,Action,Hold,Stage,IP,Notes' | Set-Content -Path $ServerFile -Encoding UTF8 }
$script:Servers = @(Import-Csv $ServerFile)

# ================================================================= CHECKS
# ---- 1. Pre-upgrade check (upgrade checklist sections 2-3)
$SB_PreCheck = {
    param($MinFreeGB = 40, $SourceOS = '2016')
    $fail = New-Object System.Collections.Generic.List[string]
    $warn = New-Object System.Collections.Generic.List[string]
    $os  = Get-CimInstance Win32_OperatingSystem
    $cs  = Get-CimInstance Win32_ComputerSystem
    $cv  = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $c   = Get-Volume -DriveLetter C
    $freeGB = [math]::Round($c.SizeRemaining/1GB,1)
    $pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
               (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    try { $sc = Test-ComputerSecureChannel -ErrorAction Stop } catch { $sc = $false }
    $lic = Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL" -ErrorAction SilentlyContinue | Select-Object -First 1
    $activated = ($lic.LicenseStatus -eq 1)
    $svc = Get-CimInstance Win32_Service
    function Agent($pattern) { $s = $svc | Where-Object { $_.DisplayName -match $pattern } | Select-Object -First 1; if ($s) { [string]$s.State } else { 'Missing' } }
    $crowd = Agent 'CrowdStrike|Falcon'; $rubrik = Agent 'Rubrik'; $atera = Agent 'Atera'
    $pdq = Agent 'PDQ'; $ngt = Agent 'Nutanix Guest'
    $apps = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
            Where-Object DisplayName | Select-Object -ExpandProperty DisplayName | Sort-Object -Unique

    if ($os.Caption -notmatch $SourceOS) { $warn.Add("OS is $($os.Caption)") }
    if ($freeGB -lt $MinFreeGB) { $fail.Add("C: only $freeGB GB free (need $MinFreeGB)") }
    if ($pending)         { $fail.Add('Pending reboot') }
    if (-not $sc)         { $fail.Add('Domain secure channel failed') }
    if (-not $activated)  { $fail.Add('Windows not activated') }
    if ($cv.InstallationType -ne 'Server') { $warn.Add("Install type $($cv.InstallationType) - target media must match") }
    if ($crowd -ne 'Running')  { $warn.Add("CrowdStrike: $crowd") }
    if ($ngt -ne 'Running')    { $warn.Add("Nutanix Guest Tools: $ngt") }
    if ($cs.DomainRole -ge 4)  { $fail.Add('DOMAIN CONTROLLER - build/promote/migrate, do not in-place upgrade') }
    if ($apps -match 'SQL Server \d{4}') { $warn.Add('SQL Server present - separate upgrade plan') }

    $result = if ($fail.Count) { 'FAIL' } elseif ($warn.Count) { 'WARN' } else { 'PASS' }
    [pscustomobject]@{
        Server        = $env:COMPUTERNAME
        Result        = $result
        Issues        = (@($fail) + @($warn)) -join '; '
        OS            = $os.Caption
        Build         = $os.BuildNumber
        InstallType   = $cv.InstallationType
        LangCode      = $os.OSLanguage
        C_FreeGB      = $freeGB
        RAM_GB        = [math]::Round($os.TotalVisibleMemorySize/1MB,1)
        vCPU          = $cs.NumberOfLogicalProcessors
        LastBoot      = $os.LastBootUpTime
        PendingReboot = $pending
        SecureChannel = $sc
        Activated     = $activated
        CrowdStrike   = $crowd
        Rubrik        = $rubrik
        Atera         = $atera
        PDQ           = $pdq
        NutanixGT     = $ngt
        Roles         = (Get-WindowsFeature | Where-Object { $_.Installed -and $_.FeatureType -eq 'Role' }).Name -join '; '
        Shares        = (Get-SmbShare | Where-Object { $_.Name -notmatch '\$$' }).Name -join '; '
        SmbClients    = (Get-SmbSession -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ClientComputerName -Unique) -join '; '
        ThirdPartySvc = ($svc | Where-Object { $_.StartMode -eq 'Auto' -and $_.PathName -and $_.PathName -notmatch '\\Windows\\' }).DisplayName -join '; '
        Apps          = $apps -join '; '
    }
}

# ---- 2. Deep health (upgrade checklist section 3 - slow)
$SB_DeepHealth = {
    $fail = New-Object System.Collections.Generic.List[string]
    $dism = [string](Repair-WindowsImage -Online -ScanHealth -ErrorAction SilentlyContinue).ImageHealthState
    $sfcOut = ((& sfc.exe /verifyonly) -join ' ') -replace "`0",''
    $sfcOk = $sfcOut -match 'did not find any integrity violations'
    & chkdsk.exe C: /scan | Out-Null
    $chk = $LASTEXITCODE
    $since = (Get-Date).AddDays(-7)
    $sysErr = @(Get-WinEvent -FilterHashtable @{LogName='System';Level=1,2;StartTime=$since} -ErrorAction SilentlyContinue).Count
    $appErr = @(Get-WinEvent -FilterHashtable @{LogName='Application';Level=1,2;StartTime=$since} -ErrorAction SilentlyContinue).Count
    $stopped = (Get-CimInstance Win32_Service -Filter "StartMode='Auto' AND State<>'Running'").DisplayName -join '; '
    if ($dism -ne 'Healthy') { $fail.Add("DISM: $dism") }
    if (-not $sfcOk)         { $fail.Add('SFC found problems') }
    if ($chk -ne 0)          { $fail.Add("chkdsk exit $chk") }
    [pscustomobject]@{
        Server          = $env:COMPUTERNAME
        Result          = $(if ($fail.Count) { 'FAIL' } else { 'PASS' })
        Issues          = $fail -join '; '
        DISM            = $dism
        SFC             = $(if ($sfcOk) { 'OK' } else { 'Problems' })
        ChkdskExit      = $chk
        SystemErrors7d  = $sysErr
        AppErrors7d     = $appErr
        StoppedAutoSvc  = $stopped
    }
}

# ---- 3. Config export (upgrade checklist section 4)
$SB_Config = {
    $cs = Get-CimInstance Win32_ComputerSystem
    $os = Get-CimInstance Win32_OperatingSystem
    $cpu = (Get-Counter '\Processor(_Total)\% Processor Time' -SampleInterval 2 -MaxSamples 3 -ErrorAction SilentlyContinue).CounterSamples.CookedValue |
           Measure-Object -Average
    $shares = Get-SmbShare | Where-Object { $_.Name -notmatch '\$$' }
    [pscustomobject]@{
        Server   = $env:COMPUTERNAME
        System   = [pscustomobject]@{ Hostname=$env:COMPUTERNAME; Domain=$cs.Domain; OS=$os.Caption; Build=$os.BuildNumber
                                      vCPU=$cs.NumberOfLogicalProcessors; RAM_GB=[math]::Round($os.TotalVisibleMemorySize/1MB,1)
                                      CPU_Avg_Pct=[math]::Round($cpu.Average,1)
                                      Mem_Used_Pct=[math]::Round((1 - $os.FreePhysicalMemory/$os.TotalVisibleMemorySize)*100,1)
                                      Captured=(Get-Date) }
        IP       = Get-NetIPAddress -AddressFamily IPv4 | Where-Object IPAddress -ne '127.0.0.1' |
                   Select-Object InterfaceAlias,IPAddress,PrefixLength,@{n='Origin';e={[string]$_.PrefixOrigin}}
        Gateway  = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Select-Object InterfaceAlias,NextHop,RouteMetric
        DNS      = Get-DnsClientServerAddress -AddressFamily IPv4 | Where-Object ServerAddresses |
                   Select-Object InterfaceAlias,@{n='DnsServers';e={$_.ServerAddresses -join ', '}}
        Volumes  = Get-Volume | Where-Object DriveLetter |
                   Select-Object DriveLetter,FileSystemLabel,FileSystem,@{n='SizeGB';e={[math]::Round($_.Size/1GB,1)}},@{n='FreeGB';e={[math]::Round($_.SizeRemaining/1GB,1)}}
        Features = Get-WindowsFeature | Where-Object Installed | Select-Object Name,DisplayName,@{n='Type';e={[string]$_.FeatureType}}
        Services = Get-CimInstance Win32_Service | Select-Object Name,DisplayName,StartMode,State,StartName,PathName
        Tasks    = Get-ScheduledTask | Where-Object { $_.TaskPath -notlike '\Microsoft\*' } |
                   Select-Object TaskPath,TaskName,@{n='State';e={[string]$_.State}},@{n='RunAs';e={$_.Principal.UserId}},
                                 @{n='Actions';e={($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' | '}}
        Shares   = $shares | Select-Object Name,Path,Description
        ShareAccess = $shares | ForEach-Object { Get-SmbShareAccess -Name $_.Name } |
                   Select-Object Name,AccountName,@{n='Type';e={[string]$_.AccessControlType}},@{n='Right';e={[string]$_.AccessRight}}
        NTFS     = $(foreach ($s in $shares) { if ($s.Path -and (Test-Path $s.Path)) {
                       (Get-Acl $s.Path).Access | Select-Object @{n='Share';e={$s.Name}},@{n='Path';e={$s.Path}},
                           @{n='Identity';e={[string]$_.IdentityReference}},@{n='Rights';e={[string]$_.FileSystemRights}},
                           @{n='Type';e={[string]$_.AccessControlType}},IsInherited } })
        Firewall = Get-NetFirewallRule -Enabled True |
                   Select-Object DisplayName,DisplayGroup,@{n='Direction';e={[string]$_.Direction}},@{n='Action';e={[string]$_.Action}},@{n='Profile';e={[string]$_.Profile}}
        Certs    = Get-ChildItem Cert:\LocalMachine\My | Select-Object Subject,FriendlyName,Issuer,NotAfter,Thumbprint
        Apps     = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                                    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
                   Where-Object DisplayName | Select-Object DisplayName,DisplayVersion,Publisher
    }
}
$Post_Config = {
    param($data)
    $stamp = Get-Date -Format 'yyyyMMdd_HHmm'
    $sections = 'System','IP','Gateway','DNS','Volumes','Features','Services','Tasks','Shares','ShareAccess','NTFS','Firewall','Certs','Apps'
    foreach ($d in $data) {
        $dir = Join-Path $OutRoot "Config\$($d.Server)_$stamp"
        New-Item $dir -ItemType Directory -Force | Out-Null
        foreach ($s in $sections) {
            @($d.$s) | Where-Object { $_ } | Select-Object * -ExcludeProperty PSComputerName,RunspaceId,PSShowComputerName |
                Export-Csv (Join-Path $dir "$s.csv") -NoTypeInformation
        }
        [pscustomobject]@{
            Server   = $d.Server
            Result   = 'SAVED'
            Folder   = $dir
            Services = @($d.Services).Count
            Tasks    = @($d.Tasks).Count
            Shares   = @($d.Shares).Count
            Certs    = @($d.Certs).Count
            FwRules  = @($d.Firewall).Count
        }
    }
}

# ---- 4. Post-upgrade validation (upgrade checklist sections 8-9)
$SB_PostUpgrade = {
    param($TargetOS = '2022')
    $fail = New-Object System.Collections.Generic.List[string]
    $warn = New-Object System.Collections.Generic.List[string]
    $os = Get-CimInstance Win32_OperatingSystem
    try { $sc = Test-ComputerSecureChannel -ErrorAction Stop } catch { $sc = $false }
    $lic = Get-CimInstance SoftwareLicensingProduct -Filter "ApplicationID='55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL" -ErrorAction SilentlyContinue | Select-Object -First 1
    $activated = ($lic.LicenseStatus -eq 1)
    $pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
               (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    $dnsOk = [bool](Resolve-DnsName $env:COMPUTERNAME -ErrorAction SilentlyContinue)
    $timeSrc = ((& w32tm.exe /query /source) -join ' ').Trim()
    $rdp = (Get-ItemProperty 'HKLM:\System\CurrentControlSet\Control\Terminal Server').fDenyTSConnections -eq 0
    $fwOff = (Get-NetFirewallProfile | Where-Object { -not $_.Enabled }).Name -join ', '
    $svc = Get-CimInstance Win32_Service
    function Agent($pattern) { $s = $svc | Where-Object { $_.DisplayName -match $pattern } | Select-Object -First 1; if ($s) { [string]$s.State } else { 'Missing' } }
    $crowd = Agent 'CrowdStrike|Falcon'; $rubrik = Agent 'Rubrik'; $atera = Agent 'Atera'; $ngt = Agent 'Nutanix Guest'
    $stopped = ($svc | Where-Object { $_.StartMode -eq 'Auto' -and $_.State -ne 'Running' }).DisplayName -join '; '
    $sysErr = @(Get-WinEvent -FilterHashtable @{LogName='System';Level=1,2;StartTime=$os.LastBootUpTime} -ErrorAction SilentlyContinue).Count

    if ($os.Caption -notmatch $TargetOS) { $fail.Add("OS is $($os.Caption)") }
    if (-not $activated) { $fail.Add('Not activated') }
    if (-not $sc)        { $fail.Add('Secure channel failed') }
    if (-not $dnsOk)     { $fail.Add('DNS self-resolution failed') }
    if ($crowd -ne 'Running')  { $fail.Add("CrowdStrike: $crowd") }
    if ($atera -ne 'Running')  { $warn.Add("Atera: $atera") }
    if ($ngt -ne 'Running')    { $warn.Add("Nutanix Guest Tools: $ngt") }
    if ($pending)        { $warn.Add('Pending reboot') }
    if (-not $rdp)       { $warn.Add('RDP disabled') }
    if ($fwOff)          { $warn.Add("Firewall off: $fwOff") }
    if ($timeSrc -match 'Local CMOS|Free-running') { $warn.Add("Time source: $timeSrc") }

    [pscustomobject]@{
        Server        = $env:COMPUTERNAME
        Result        = $(if ($fail.Count) { 'FAIL' } elseif ($warn.Count) { 'WARN' } else { 'PASS' })
        Issues        = (@($fail) + @($warn)) -join '; '
        OS            = $os.Caption
        Build         = $os.BuildNumber
        Activated     = $activated
        SecureChannel = $sc
        DNS           = $dnsOk
        TimeSource    = $timeSrc
        RDP           = $rdp
        CrowdStrike   = $crowd
        Rubrik        = $rubrik
        Atera         = $atera
        NutanixGT     = $ngt
        SysErrorsSinceBoot = $sysErr
        StoppedAutoSvc = $stopped
    }
}

# ---- 5. Decom pre-check (decommission checklist section 1) - runs locally
$LB_DecomPre = {
    param([string[]]$List, [pscredential]$Cred)
    $cs = @{}; if ($Cred) { $cs.Credential = $Cred }
    Import-Module ActiveDirectory -ErrorAction SilentlyContinue
    $hasAD = [bool](Get-Module ActiveDirectory)
    $remote = @(Invoke-Command -ComputerName $List @cs -ErrorAction SilentlyContinue -ScriptBlock {
        [pscustomobject]@{
            SmbClients = (Get-SmbSession -ErrorAction SilentlyContinue | Select-Object -ExpandProperty ClientComputerName -Unique) -join '; '
            OpenFiles  = @(Get-SmbOpenFile -ErrorAction SilentlyContinue).Count
            Shares     = (Get-SmbShare | Where-Object { $_.Name -notmatch '\$$' }).Name -join '; '
            CARole     = [bool](Get-WindowsFeature ADCS-Cert-Authority -ErrorAction SilentlyContinue).Installed
            Tasks      = (Get-ScheduledTask | Where-Object { $_.TaskPath -notlike '\Microsoft\*' }).TaskName -join '; '
            ThirdPartySvc = (Get-CimInstance Win32_Service | Where-Object { $_.StartMode -eq 'Auto' -and $_.PathName -and $_.PathName -notmatch '\\Windows\\' }).DisplayName -join '; '
            Roles      = (Get-WindowsFeature | Where-Object { $_.Installed -and $_.FeatureType -eq 'Role' }).Name -join '; '
            LastBoot   = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime
        }
    })
    foreach ($s in $List) {
        $ad = $null
        if ($hasAD) { try { $ad = Get-ADComputer $s -Properties IPv4Address,OperatingSystem,LastLogonDate @cs -ErrorAction Stop } catch { } }
        $a  = Resolve-DnsName $s -Type A -DnsOnly -ErrorAction SilentlyContinue | Where-Object Type -eq 'A'
        $ip = ($a | Select-Object -First 1).IPAddress
        if (-not $ip -and $ad) { $ip = $ad.IPv4Address }
        $ptr = ''
        if ($ip) { $ptr = (Resolve-DnsName $ip -Type PTR -DnsOnly -ErrorAction SilentlyContinue | Where-Object Type -eq 'PTR').NameHost -join '; ' }
        $ping = Test-Connection $s -Count 1 -Quiet
        $r = $remote | Where-Object { $_.PSComputerName -eq $s } | Select-Object -First 1

        $warn = New-Object System.Collections.Generic.List[string]
        if (-not $hasAD) { $warn.Add('AD module missing on this PC') }
        if (-not $r)     { $warn.Add('Remote query failed') }
        else {
            if ($r.SmbClients)    { $warn.Add("Active SMB clients: $($r.SmbClients)") }
            if ($r.OpenFiles -gt 0) { $warn.Add("$($r.OpenFiles) open files") }
            if ($r.CARole)        { $warn.Add('Hosts a CA - check cert/CRL publication') }
            if ($r.Tasks)         { $warn.Add('Non-Microsoft scheduled tasks') }
            if ($r.Shares)        { $warn.Add('Has shares') }
        }
        [pscustomobject]@{
            Server       = $s
            Result       = $(if ($warn.Count) { 'REVIEW' } else { 'PASS' })
            Issues       = $warn -join '; '
            IP           = $ip
            DNS_A        = [bool]$a
            PTR          = $ptr
            Ping         = $ping
            AD_Object    = $(if ($ad) { $ad.DistinguishedName } else { '' })
            AD_LastLogon = $(if ($ad) { $ad.LastLogonDate } else { '' })
            SmbClients   = $r.SmbClients
            OpenFiles    = $r.OpenFiles
            Shares       = $r.Shares
            CARole       = $r.CARole
            Tasks        = $r.Tasks
            Roles        = $r.Roles
            ThirdPartySvc = $r.ThirdPartySvc
            LastBoot     = $r.LastBoot
        }
    }
}
$Post_DecomPre = {
    param($data)
    foreach ($d in $data) {
        if (-not $d.IP) { continue }
        foreach ($row in $grid.Rows) { if ([string]$row.Cells['Server'].Value -eq $d.Server) { $row.Cells['IP'].Value = [string]$d.IP } }
    }
    Save-Servers
    $data
}

# ---- 6. Decom closeout verify (decommission checklist section 3) - runs locally
$LB_DecomClose = {
    param([string[]]$List, [hashtable]$IPs, [pscredential]$Cred)
    $cs = @{}; if ($Cred) { $cs.Credential = $Cred }
    Clear-DnsClientCache -ErrorAction SilentlyContinue
    Import-Module ActiveDirectory -ErrorAction SilentlyContinue
    $hasAD = [bool](Get-Module ActiveDirectory)
    foreach ($s in $List) {
        $fail = New-Object System.Collections.Generic.List[string]
        $adPresent = $null
        if ($hasAD) {
            $adPresent = [bool](Get-ADComputer -Filter "Name -eq '$s'" @cs -ErrorAction SilentlyContinue)
            if ($adPresent) { $fail.Add('AD computer object still exists') }
        } else { $fail.Add('AD module missing - cannot verify') }
        $a = Resolve-DnsName $s -Type A -DnsOnly -ErrorAction SilentlyContinue | Where-Object Type -eq 'A'
        if ($a) { $fail.Add("DNS A still exists ($(($a.IPAddress) -join ', '))") }
        $ip = $IPs[$s]; $ptr = ''
        if ($ip) {
            $ptr = (Resolve-DnsName $ip -Type PTR -DnsOnly -ErrorAction SilentlyContinue | Where-Object Type -eq 'PTR').NameHost -join '; '
            if ($ptr) { $fail.Add("PTR still exists: $ptr") }
        }
        $ping = if ($ip) { Test-Connection $ip -Count 1 -Quiet } else { Test-Connection $s -Count 1 -Quiet }
        if ($ping) { $fail.Add('Still responds to ping - VM should be powered off') }
        [pscustomobject]@{
            Server    = $s
            Result    = $(if ($fail.Count) { 'FAIL' } else { 'PASS' })
            Issues    = $fail -join '; '
            AD_Present = $adPresent
            DNS_A     = [bool]$a
            IP_Checked = $ip
            PTR       = $(if ($ip) { $ptr } else { 'No IP on file - run Decom Pre-Check first' })
            Ping      = $ping
            Manual    = 'Prism powered-off + UUID, Rubrik retention, Texas replica, Atera/PDQ/InvGate/CrowdStrike/monitoring/IPAM cleanup'
        }
    }
}

# ---- 7. Who's connected (before a window)
$SB_Sessions = {
    param($ShowNames = $false)
    $sess  = @(Get-SmbSession -ErrorAction SilentlyContinue)
    $users = @($sess | Where-Object { $_.ClientUserName -notlike '*$' })
    $docs  = @(Get-SmbOpenFile -ErrorAction SilentlyContinue |
               Where-Object { $_.ClientUserName -notlike '*$' -and $_.Path -match '\.\w{2,5}$' })
    [pscustomobject]@{
        Server       = $env:COMPUTERNAME
        Result       = $(if ($docs.Count) { 'REVIEW' } else { 'PASS' })
        Issues       = $(if ($docs.Count) { "$($docs.Count) document(s) open - warn users before restarting" } else { '' })
        Sessions     = $sess.Count
        UserSessions = $users.Count
        OpenDocs     = $docs.Count
        DocsOpenBy   = $(if ($ShowNames) { ($docs | ForEach-Object { "$($_.ClientUserName.Split('\')[-1]): $(Split-Path $_.Path -Leaf)" }) -join '; ' }
                         else { ($docs | Group-Object { $_.ClientUserName.Split('\')[-1] } | Sort-Object Count -Descending | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join '; ' })
    }
}

# ---- 8. Leftover software (VMware / Symantec / old Nutanix tools)
$SB_Leftovers = {
    $warn = New-Object System.Collections.Generic.List[string]
    $apps = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                            'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
            Where-Object DisplayName
    $vmTools = $apps | Where-Object { $_.DisplayName -match 'VMware Tools' } | Select-Object -First 1
    $sym     = $apps | Where-Object { $_.DisplayName -match 'Symantec Endpoint' } | Select-Object -First 1
    $ngt     = $apps | Where-Object { $_.DisplayName -eq 'Nutanix Guest Tools' } | Select-Object -First 1
    $virtio  = $apps | Where-Object { $_.DisplayName -eq 'Nutanix VirtIO' } | Select-Object -First 1
    $vmSvc   = @(Get-Service | Where-Object DisplayName -match 'VMware').Count
    $symTask = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskName -match 'Norton|Symantec' }).Count
    $vssVm   = [bool](((& vssadmin.exe list providers) -join ' ') -match 'VMware')
    if ($vmTools) { $warn.Add("VMware Tools $($vmTools.DisplayVersion) installed - remove before upgrade") }
    if ($vmSvc)   { $warn.Add("$vmSvc VMware service(s)") }
    if ($vssVm)   { $warn.Add('VMware VSS provider registered') }
    if ($sym)     { $warn.Add("Symantec Endpoint $($sym.DisplayVersion) installed") }
    [pscustomobject]@{
        Server        = $env:COMPUTERNAME
        Result        = $(if ($warn.Count) { 'WARN' } else { 'PASS' })
        Issues        = $warn -join '; '
        VMwareTools   = $(if ($vmTools) { $vmTools.DisplayVersion } else { 'None' })
        VMwareSvc     = $vmSvc
        VMwareVSS     = $vssVm
        Symantec      = $(if ($sym) { $sym.DisplayVersion } else { 'None' })
        SymantecTasks = $symTask
        NGT           = $(if ($ngt) { $ngt.DisplayVersion } else { 'Missing' })
        VirtIO        = $(if ($virtio) { $virtio.DisplayVersion } else { 'Missing' })
    }
}

# ---- 9. Boot check (after any restart)
$SB_BootCheck = {
    $fail = New-Object System.Collections.Generic.List[string]
    $warn = New-Object System.Collections.Generic.List[string]
    $os   = Get-CimInstance Win32_OperatingSystem
    $boot = $os.LastBootUpTime
    $svc  = foreach ($n in 'LanmanWorkstation','LanmanServer','Netlogon','Dfs','DFSR') { Get-Service $n -ErrorAction SilentlyContinue }
    $down = @($svc | Where-Object { $_.StartType -eq 'Automatic' -and $_.Status -ne 'Running' })
    $scm  = @(Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Service Control Manager'; Level=2; StartTime=$boot} -ErrorAction SilentlyContinue)
    $pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
               (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
    $ns = @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Dfs\Roots\domainV2','HKLM:\SOFTWARE\Microsoft\Dfs\Roots\Standalone' -ErrorAction SilentlyContinue)
    foreach ($d in $down) { $fail.Add("$($d.Name) not running") }
    if ($scm.Count) { $warn.Add("$($scm.Count) service startup error(s) since boot") }
    if ($pending)   { $warn.Add('Pending reboot') }
    [pscustomobject]@{
        Server        = $env:COMPUTERNAME
        Result        = $(if ($fail.Count) { 'FAIL' } elseif ($warn.Count) { 'WARN' } else { 'PASS' })
        Issues        = (@($fail) + @($warn)) -join '; '
        OS            = $os.Caption
        LastBoot      = $boot
        Services      = ($svc | ForEach-Object { "$($_.Name)=$($_.Status)" }) -join '; '
        StartupErrors = $scm.Count
        FirstError    = $(if ($scm.Count) { (($scm | Select-Object -Last 1).Message -split "`n")[0] } else { '' })
        Namespaces    = $ns.Count
        Shares        = @(Get-SmbShare | Where-Object { $_.Name -notmatch '\$$' }).Count
        PendingReboot = $pending
    }
}

# ---- 10. Top event-log errors
$SB_TopErrors = {
    $since = (Get-Date).AddDays(-7)
    $top = {
        param($log)
        @(Get-WinEvent -FilterHashtable @{LogName=$log; Level=1,2; StartTime=$since} -ErrorAction SilentlyContinue |
          Group-Object ProviderName | Sort-Object Count -Descending)
    }
    $app = & $top 'Application'; $sys = & $top 'System'
    $noisy = @(@($app) + @($sys) | Where-Object { $_.Count -ge 500 })
    [pscustomobject]@{
        Server      = $env:COMPUTERNAME
        Result      = $(if ($noisy.Count) { 'REVIEW' } else { 'PASS' })
        Issues      = ($noisy | ForEach-Object { "$($_.Name): $($_.Count) errors in 7 days" }) -join '; '
        AppErrors7d = ($app | Measure-Object Count -Sum).Sum
        TopApp      = ($app | Select-Object -First 3 | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join '; '
        SysErrors7d = ($sys | Measure-Object Count -Sum).Sum
        TopSystem   = ($sys | Select-Object -First 3 | ForEach-Object { "$($_.Name) ($($_.Count))" }) -join '; '
    }
}

# ---- 11. Restore compare (snapshot disks attached with Nutanix SSR vs live drives)
$SB_RestoreCompare = {
    param([string]$Pairs)
    foreach ($pair in ($Pairs -split '[,;\s]+' | Where-Object { $_ -match '=' })) {
        $snap, $live = $pair.Split('=') | ForEach-Object { $_.Trim().TrimEnd(':').ToUpper().Substring(0,1) }
        $issues = New-Object System.Collections.Generic.List[string]
        if (-not (Test-Path "$($snap):\")) {
            [pscustomobject]@{ Server = $env:COMPUTERNAME; Result = 'FAIL'; Issues = "Drive $($snap): not found - attach the snapshot disk first"; Pair = "$($snap): vs $($live):" }
            continue
        }
        $a = @(Get-ChildItem "$($snap):\" -Force -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        $b = @(Get-ChildItem "$($live):\" -Force -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        $diff = if ($a.Count -and $b.Count) { @(Compare-Object $a $b).Count } else { [math]::Abs($a.Count - $b.Count) }
        if ($diff) { $issues.Add("$diff top-level difference(s)") }
        $files = @(Get-ChildItem "$($snap):\" -Recurse -File -Depth 3 -ErrorAction SilentlyContinue |
                   Where-Object { $_.Length -gt 10KB -and $_.Length -lt 20MB -and $_.Extension -match '\.(docx|xlsx|pdf|doc|xls)$' } |
                   Select-Object -First 5)
        $match = 0
        foreach ($f in $files) {
            $lf = $f.FullName -replace "^$($snap):", "$($live):"
            if ((Get-FileHash $f.FullName).Hash -eq (Get-FileHash $lf -ErrorAction SilentlyContinue).Hash) { $match++ }
        }
        if (-not $files.Count) { $issues.Add('No sample documents found to hash') }
        elseif ($match -lt $files.Count) { $issues.Add("$($files.Count - $match) of $($files.Count) sample files differ (may be edited since the snapshot)") }
        [pscustomobject]@{
            Server       = $env:COMPUTERNAME
            Result       = $(if ($diff -or ($files.Count -and $match -eq 0)) { 'FAIL' } elseif ($issues.Count) { 'WARN' } else { 'PASS' })
            Issues       = $issues -join '; '
            Pair         = "$($snap): (snapshot) vs $($live): (live)"
            SnapItems    = $a.Count
            LiveItems    = $b.Count
            FilesHashed  = $files.Count
            FilesMatch   = $match
        }
    }
}

# ================================================================= ACTIONS (these change the server)
# ---- Remove VMware Tools (no restart)
$SB_RemoveVMwareTools = {
    $e = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                         'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
         Where-Object { $_.DisplayName -match '^VMware Tools' } | Select-Object -First 1
    if (-not $e) { return [pscustomobject]@{ Server = $env:COMPUTERNAME; Result = 'PASS'; Issues = 'VMware Tools is not installed'; ExitCode = '' } }
    New-Item C:\Temp -ItemType Directory -Force | Out-Null
    $log = 'C:\Temp\vmtools_uninstall.log'
    $p = Start-Process msiexec.exe -ArgumentList "/x $($e.PSChildName) /qn /norestart /l*v $log" -Wait -PassThru
    $ec = $p.ExitCode
    $why = ''
    if ($ec -notin 0, 3010) {
        $hit = Select-String -Path $log -Pattern 'Return value 3' -Context 6,0 -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit) { $why = ($hit.Context.PreContext | ForEach-Object { $_.Trim() }) -join ' | ' }
    }
    [pscustomobject]@{
        Server   = $env:COMPUTERNAME
        Result   = $(if ($ec -in 0, 3010) { 'PASS' } else { 'FAIL' })
        Issues   = $(switch ($ec) { 0 { 'Removed' } 3010 { 'Removed - restart needed' } default { "msiexec exit $ec. See $log. $why" } })
        Version  = $e.DisplayVersion
        ExitCode = $ec
    }
}

# ---- Start DFS services that should be running
$SB_StartDfs = {
    $out = foreach ($n in 'Dfs','DFSR') {
        $s = Get-Service $n -ErrorAction SilentlyContinue
        if (-not $s) { continue }
        if ($s.StartType -eq 'Automatic' -and $s.Status -ne 'Running') {
            try { Start-Service $n -ErrorAction Stop; Start-Sleep 5 } catch { }
            $s = Get-Service $n
        }
        $s
    }
    $bad = @($out | Where-Object { $_.StartType -eq 'Automatic' -and $_.Status -ne 'Running' })
    [pscustomobject]@{
        Server     = $env:COMPUTERNAME
        Result     = $(if (-not $out) { 'PASS' } elseif ($bad.Count) { 'FAIL' } else { 'PASS' })
        Issues     = $(if (-not $out) { 'DFS not installed' } elseif ($bad.Count) { "Could not start: $(($bad.Name) -join ', ')" } else { '' })
        Services   = ($out | ForEach-Object { "$($_.Name)=$($_.Status)" }) -join '; '
        Namespaces = @(Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Dfs\Roots\domainV2','HKLM:\SOFTWARE\Microsoft\Dfs\Roots\Standalone' -ErrorAction SilentlyContinue).Count
    }
}

# ---- Activate with a MAK
$SB_ActivateMak = {
    param([string]$Key)
    $slmgr = "$env:windir\System32\slmgr.vbs"
    $dlvInfo = {
        $d = & cscript.exe //nologo $slmgr /dlv
        [pscustomobject]@{
            Channel = (($d -match '^Description') -replace '.*, ','') -join ''
            Partial = (($d -match '^Partial Product Key') -replace '.*: ','') -join ''
            Status  = (($d -match '^License Status') -replace '.*: ','') -join ''
        }
    }
    $ipk = ((& cscript.exe //nologo $slmgr /ipk $Key) -join ' ').Trim()
    Start-Sleep 15
    $i = & $dlvInfo
    $ato = ''
    if ($i.Status -ne 'Licensed') { $ato = ((& cscript.exe //nologo $slmgr /ato) -join ' ').Trim(); Start-Sleep 10; $i = & $dlvInfo }
    [pscustomobject]@{
        Server     = $env:COMPUTERNAME
        Result     = $(if ($i.Status -eq 'Licensed') { 'PASS' } else { 'FAIL' })
        Issues     = $(if ($i.Status -eq 'Licensed') { '' } else { "$ipk $ato".Trim() })
        Channel    = $i.Channel
        PartialKey = $i.Partial
        Status     = $i.Status
    }
}

# ---- Restart and wait, then Boot Check (runs locally)
$LB_Restart = {
    param([string[]]$List, [string]$CheckText, [pscredential]$Cred)
    $cs = @{}; if ($Cred) { $cs.Credential = $Cred }
    $start = Get-Date
    $err = ''
    try { Restart-Computer -ComputerName $List -Force -Wait -For PowerShell -Timeout 3600 -Delay 10 @cs -ErrorAction Stop }
    catch { $err = $_.Exception.Message }
    Start-Sleep 60
    $mins = [math]::Round(((Get-Date) - $start).TotalMinutes, 1)
    $res = @(Invoke-Command -ComputerName $List -ScriptBlock ([scriptblock]::Create($CheckText)) @cs -ErrorAction SilentlyContinue)
    foreach ($s in $List) {
        $r = $res | Where-Object { $_.PSComputerName -eq $s } | Select-Object -First 1
        if ($r) { $r | Add-Member -NotePropertyName RestartMinutes -NotePropertyValue $mins -PassThru }
        else { [pscustomobject]@{ Server = $s; Result = 'FAIL'; Issues = "Not back after $mins min. $err".Trim(); RestartMinutes = $mins } }
    }
}

# ================================================================= HELPERS
function Write-Log([string]$msg) {
    $logBox.AppendText("[$(Get-Date -Format HH:mm:ss)] $msg`r`n")
}

function ConvertTo-DataTable($Rows) {
    $dt = New-Object System.Data.DataTable
    $rows = @($Rows | Where-Object { $_ })
    $skip = 'PSComputerName','RunspaceId','PSShowComputerName'
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($r in $rows) { foreach ($p in $r.PSObject.Properties) { if ($p.Name -notin $skip -and -not $names.Contains($p.Name)) { $names.Add($p.Name) } } }
    foreach ($n in $names) { [void]$dt.Columns.Add($n) }
    foreach ($r in $rows) {
        $dr = $dt.NewRow()
        foreach ($n in $names) {
            $v = $r.$n
            if ($null -ne $v) {
                if ($v -is [System.Collections.IEnumerable] -and $v -isnot [string]) { $v = @($v) -join '; ' }
                $dr[$n] = [string]$v
            }
        }
        $dt.Rows.Add($dr)
    }
    return ,$dt
}

function Update-Summary {
    $up = 0; $upDone = 0; $upReady = 0; $upHold = 0; $dc = 0; $dcDone = 0
    foreach ($row in $grid.Rows) {
        $a = [string]$row.Cells['Action'].Value; $st = [string]$row.Cells['Stage'].Value
        if ($a -match 'Upgrade') {
            $up++
            if ($st -in 'Done','Monitoring (72h)') { $upDone++ }
            elseif ($st -eq 'Ready (Go)') { $upReady++ }
            elseif ($st -eq 'On Hold') { $upHold++ }
        } elseif ($a -match 'Decom') {
            $dc++
            if ($st -in 'Closed out','Done') { $dcDone++ }
        }
    }
    $days = [math]::Max(0, ([datetime]$Cfg.EndOfSupport - (Get-Date).Date).Days)
    $summary.Text = "Upgrades: $upDone of $up done   |   $upReady ready   |   $upHold on hold          Decoms: $dcDone of $dc closed out          Server $($Cfg.SourceOS) end of support: $(([datetime]$Cfg.EndOfSupport).ToString('MMM d, yyyy')) ($days days)"
}

function New-Report {
    Sync-FromGrid
    $checks = [ordered]@{
        'Pre-Check' = 'Pre_Check'; 'Deep Health' = 'Deep_Health'; 'Leftover Software' = 'Leftover_Software'
        "Who's Connected" = 'Who_s_Connected'; 'Post-Upgrade Check' = 'Post_Upgrade_Check'
        'Boot Check' = 'Boot_Check'; 'Compare Config' = 'Compare_Config'; 'Activate (MAK)' = 'Activate_MAK_'
        'Decom Pre-Check' = 'Decom_Pre_Check'; 'Decom Closeout Verify' = 'Decom_Closeout_Verify'
    }
    $latest = [ordered]@{}
    foreach ($k in $checks.Keys) {
        $f = Get-ChildItem $OutRoot -Filter "$($checks[$k])_*.csv" -File -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($f) { $latest[$k] = [pscustomobject]@{ File = $f; Rows = @(Import-Csv $f.FullName) } }
    }
    function Enc($t) { [System.Net.WebUtility]::HtmlEncode([string]$t) }
    function Badge($r) {
        if (-not $r) { return "<span class='b none'>-</span>" }
        $c = switch -Regex ([string]$r) { '^(PASS|SAVED)' { 'pass'; break } '^(WARN|REVIEW)' { 'warn'; break } '^(FAIL|UNREACH)' { 'fail'; break } default { 'none' } }
        "<span class='b $c'>$(Enc $r)</span>"
    }
    function StageClass($st) {
        switch ([string]$st) { 'Done' {'pass'} 'Monitoring (72h)' {'pass'} 'Closed out' {'pass'} 'Ready (Go)' {'ready'}
                               'No-Go' {'fail'} 'Upgrading' {'warn'} 'Shut down - observing' {'warn'} default {'none'} }
    }
    $sv = $script:Servers
    $up = @($sv | Where-Object { $_.Action -match 'Upgrade' }); $dc = @($sv | Where-Object { $_.Action -match 'Decom' })
    $card = {
        param($label, $value, $sub)
        "<div class='card'><div class='v'>$value</div><div class='l'>$label</div><div class='s'>$sub</div></div>"
    }
    $days = [math]::Max(0, ([datetime]$Cfg.EndOfSupport - (Get-Date).Date).Days)
    $cards  = & $card 'Upgrades done' "$(@($up | Where-Object { $_.Stage -in 'Done','Monitoring (72h)' }).Count) / $($up.Count)" "Server $($Cfg.SourceOS) to $($Cfg.TargetOS) in place"
    $cards += & $card 'Ready to upgrade' @($up | Where-Object Stage -eq 'Ready (Go)').Count 'all pre-checks passed'
    $cards += & $card 'On hold' @($up | Where-Object Stage -eq 'On Hold').Count 'waiting on dependencies'
    $cards += & $card 'Decoms closed out' "$(@($dc | Where-Object { $_.Stage -in 'Closed out','Done' }).Count) / $($dc.Count)" 'VM retained powered off'
    $cards += & $card 'Days to end of support' $days (([datetime]$Cfg.EndOfSupport).ToString('MMM d, yyyy'))

    $cols = 'Pre-Check','Deep Health','Leftover Software','Post-Upgrade Check','Activate (MAK)','Boot Check','Compare Config','Decom Pre-Check','Decom Closeout Verify'
    $head = ($cols | ForEach-Object { "<th>$_</th>" }) -join ''
    $body = foreach ($s in $sv) {
        $cells = foreach ($c in $cols) {
            $r = $null; if ($latest.Contains($c)) { $r = ($latest[$c].Rows | Where-Object Server -eq $s.Server | Select-Object -First 1).Result }
            "<td>$(Badge $r)</td>"
        }
        "<tr><td class='srv'>$(Enc $s.Server)</td><td>$(Enc $s.Action)</td><td><span class='b $(StageClass $s.Stage)'>$(Enc $s.Stage)</span></td>$($cells -join '')<td class='notes'>$(Enc $s.LastActivity)</td><td class='notes'>$(Enc $s.Notes)</td></tr>"
    }
    $details = foreach ($k in $latest.Keys) {
        $L = $latest[$k]
        $rows = foreach ($r in $L.Rows) { "<tr><td class='srv'>$(Enc $r.Server)</td><td>$(Badge $r.Result)</td><td>$(Enc $r.Issues)</td></tr>" }
        "<h3>$(Enc $k) <span class='when'>as of $($L.File.LastWriteTime.ToString('MMM d, yyyy h:mm tt'))</span></h3><table><tr><th>Server</th><th>Result</th><th>Issues</th></tr>$($rows -join '')</table>"
    }
    $html = @"
<!DOCTYPE html><html><head><meta charset='utf-8'><title>$($Cfg.OrgName) - Server $($Cfg.SourceOS) Project Status</title>
<style>
body{font-family:'Segoe UI',Arial,sans-serif;margin:0;background:#f4f6f9;color:#1f2933}
header{background:#1f3864;color:#fff;padding:22px 32px}
header h1{margin:0;font-size:22px} header p{margin:4px 0 0;opacity:.8;font-size:13px}
main{padding:24px 32px}
.cards{display:flex;gap:14px;flex-wrap:wrap;margin-bottom:24px}
.card{background:#fff;border-radius:8px;padding:14px 18px;min-width:160px;box-shadow:0 1px 3px rgba(0,0,0,.08)}
.card .v{font-size:26px;font-weight:600;color:#1f3864}.card .l{font-size:13px;font-weight:600}.card .s{font-size:12px;color:#6b7785}
table{border-collapse:collapse;width:100%;background:#fff;border-radius:8px;overflow:hidden;box-shadow:0 1px 3px rgba(0,0,0,.08);margin-bottom:22px;font-size:13px}
th{background:#e9edf3;text-align:left;padding:8px 10px;font-weight:600}td{padding:7px 10px;border-top:1px solid #eef1f5;vertical-align:top}
.srv{font-weight:600;white-space:nowrap}.notes{color:#52606d;font-size:12px}
.b{display:inline-block;padding:2px 8px;border-radius:10px;font-size:12px;font-weight:600;white-space:nowrap}
.pass{background:#d4edda;color:#155724}.warn{background:#fff3cd;color:#856404}.fail{background:#f8d7da;color:#721c24}
.ready{background:#d6e9f8;color:#0b4a75}.none{background:#eef1f5;color:#6b7785}
h2{font-size:16px;margin:8px 0 10px}h3{font-size:14px;margin:18px 0 8px}.when{font-weight:400;color:#6b7785;font-size:12px}
footer{padding:0 32px 24px;font-size:11px;color:#6b7785}
</style></head><body>
<header><h1>$($Cfg.OrgName) - Windows Server $($Cfg.SourceOS) Upgrade &amp; Decommission</h1>
<p>Status report generated $(Get-Date -Format 'MMMM d, yyyy h:mm tt') by $env:USERNAME</p></header>
<main><div class='cards'>$cards</div>
<h2>Servers</h2><table><tr><th>Server</th><th>Action</th><th>Stage</th>$head<th>Last activity</th><th>Notes</th></tr>$($body -join '')</table>
<h2>Latest check results</h2>$($details -join '')</main>
<footer>Generated by Windows Server Upgrade &amp; Decommission Toolkit v$AppVersion. All checks are read-only.</footer>
</body></html>
"@
    $file = Join-Path $OutRoot "Status_Report_$(Get-Date -Format yyyyMMdd_HHmm).html"
    $html | Out-File $file -Encoding UTF8
    Write-Log "Report saved: $file"
    Start-Process $file
}

function Refresh-ServerGrid {
    $grid.Rows.Clear()
    foreach ($s in $script:Servers) {
        if ($s.Stage -and -not $colStage.Items.Contains($s.Stage))   { [void]$colStage.Items.Add($s.Stage) }
        if ($s.Action -and -not $colAction.Items.Contains($s.Action)) { [void]$colAction.Items.Add($s.Action) }
        $stage  = if ($s.Stage)  { $s.Stage }  else { 'Not started' }
        $action = if ($s.Action) { $s.Action } else { 'Upgrade' }
        $hold   = if ($s.Hold -eq 'Yes') { 'Yes' } else { 'No' }
        [void]$grid.Rows.Add($false, $s.Server, $action, $hold, $stage, $s.IP, $s.LastActivity, $s.Notes)
    }
    Update-Summary
}

function Sync-FromGrid {
    $grid.EndEdit() | Out-Null
    $list = foreach ($row in $grid.Rows) {
        [pscustomobject]@{
            Server = [string]$row.Cells['Server'].Value
            Action = [string]$row.Cells['Action'].Value
            Hold   = [string]$row.Cells['Hold'].Value
            Stage  = [string]$row.Cells['Stage'].Value
            IP     = [string]$row.Cells['IP'].Value
            LastActivity = [string]$row.Cells['LastActivity'].Value
            Notes  = [string]$row.Cells['Notes'].Value
        }
    }
    $script:Servers = @($list)
}

function Save-Servers {
    Sync-FromGrid
    $script:Servers | Export-Csv $ServerFile -NoTypeInformation -Encoding UTF8
    Update-Summary
}

$script:Dirty = $false
$HistoryFile = Join-Path $OutRoot 'history.csv'
function Record-Results($rows, [string]$name) {
    $now = Get-Date
    $runAs = if ($script:Cred) { $script:Cred.UserName } else { "$env:USERDOMAIN\$env:USERNAME" }
    foreach ($r in @($rows | Where-Object { $_ -and $_.Server })) {
        [pscustomobject]@{ Time = $now.ToString('yyyy-MM-dd HH:mm:ss'); Server = $r.Server; Task = $name; Result = $r.Result; Issues = $r.Issues; RunAs = $runAs } |
            Export-Csv $HistoryFile -Append -NoTypeInformation
        foreach ($row in $grid.Rows) {
            if ([string]$row.Cells['Server'].Value -ne [string]$r.Server) { continue }
            $row.Cells['LastActivity'].Value = "$($name): $($r.Result) $($now.ToString('MM/dd HH:mm'))"
            $stage = [string]$row.Cells['Stage'].Value
            $new = $null
            if ($name -eq 'Pre-Check' -and $r.Result -in 'PASS','WARN' -and $stage -eq 'Not started') { $new = 'Pre-check' }
            if ($name -eq 'Post-Upgrade Check' -and [string]$r.OS -match $Cfg.TargetOS -and
                $stage -in 'Not started','Pre-check','Ready (Go)','No-Go','Upgrading') { $new = 'Monitoring (72h)' }
            if ($name -eq 'Decom Closeout Verify' -and $r.Result -eq 'PASS') { $new = 'Closed out' }
            if ($new) { $row.Cells['Stage'].Value = $new; Write-Log "$($r.Server): Stage set to '$new'" }
        }
    }
    $script:Dirty = $true
}

function Compare-ConfigSnapshots([string[]]$Servers) {
    $spec = [ordered]@{
        Shares = 'Name','Path'; ShareAccess = 'Name','AccountName','Right'; NTFS = 'Share','Identity','Rights','Type'
        IP = 'IPAddress','PrefixLength'; Volumes = 'DriveLetter','FileSystemLabel'; DNS = 'InterfaceAlias','DnsServers'
    }
    $critical = 'Shares','ShareAccess','NTFS','IP'
    foreach ($s in $Servers) {
        $dirs = @(Get-ChildItem (Join-Path $OutRoot 'Config') -Directory -Filter "$($s)_*" -ErrorAction SilentlyContinue | Sort-Object Name)
        if ($dirs.Count -lt 2) {
            [pscustomobject]@{ Server = $s; Result = 'WARN'; Issues = "Need two Export Config runs (before and after) - found $($dirs.Count)" }
            continue
        }
        $o = [ordered]@{ Server = $s; Result = ''; Issues = ''; Before = $dirs[0].Name; After = $dirs[-1].Name }
        $fail = @(); $warn = @()
        foreach ($k in $spec.Keys) {
            $load = {
                param($dir)
                $f = Join-Path $dir "$k.csv"
                $rows = @(if (Test-Path $f) { Import-Csv $f })
                if ($k -eq 'Volumes') { $rows = @($rows | Where-Object { $_.FileSystem -notin 'UDF','CDFS' -and [double]$_.SizeGB -gt 0 }) }
                if ($k -eq 'DNS')     { $rows = @($rows | Where-Object { $_.InterfaceAlias -notlike 'isatap*' }) }
                ,$rows
            }
            $b = & $load $dirs[0].FullName; $a = & $load $dirs[-1].FullName
            $n = if ($b.Count -and $a.Count) { @(Compare-Object $b $a -Property $spec[$k]).Count } else { [math]::Abs($b.Count - $a.Count) }
            $o[$k] = "$($b.Count) -> $($a.Count)$(if ($n) { " ($n diff)" })"
            if ($n) { if ($k -in $critical) { $fail += "$($k): $n difference(s)" } else { $warn += "$($k): $n difference(s)" } }
        }
        $o.Result = if ($fail.Count) { 'FAIL' } elseif ($warn.Count) { 'WARN' } else { 'PASS' }
        $o.Issues = (@($fail) + @($warn)) -join '; '
        [pscustomobject]$o
    }
}

function Confirm-Change([string]$Title, [string]$Text) {
    ([Windows.Forms.MessageBox]::Show($Text, $Title, 'YesNo', 'Warning')) -eq 'Yes'
}

function Get-SelectedServers {
    $grid.EndEdit() | Out-Null
    @(foreach ($row in $grid.Rows) { if ($row.Cells['Sel'].Value -eq $true) { [string]$row.Cells['Server'].Value } })
}

function Set-Busy([bool]$busy) {
    foreach ($b in $taskButtons) { $b.Enabled = -not $busy }
    $btnStop.Enabled = $busy
}

$script:Cred = $null; $script:Job = $null; $script:Post = $null; $script:TaskName = ''; $script:Sel = @(); $script:IsRemote = $false
function Start-Task {
    param([string]$Name, [scriptblock]$Remote, [object[]]$RemoteArgs = @(), [scriptblock]$Local, [object[]]$LocalArgs = @(), [scriptblock]$Post)
    if ($script:Job) { [void][Windows.Forms.MessageBox]::Show('A check is already running.'); return }
    $sel = Get-SelectedServers
    if (-not $sel.Count) { [void][Windows.Forms.MessageBox]::Show('Tick at least one server first.'); return }
    $script:TaskName = $Name; $script:Post = $Post; $script:Sel = $sel; $script:IsRemote = [bool]$Remote
    Write-Log "$Name started: $($sel -join ', ')"
    if ($Remote) {
        $cs = @{}; if ($script:Cred) { $cs.Credential = $script:Cred }
        $script:Job = Invoke-Command -ComputerName $sel -ScriptBlock $Remote -ArgumentList $RemoteArgs -AsJob -ThrottleLimit 16 @cs
    } else {
        $al = New-Object System.Collections.ArrayList
        [void]$al.Add([string[]]$sel)
        foreach ($a in $LocalArgs) { [void]$al.Add($a) }
        [void]$al.Add($script:Cred)
        $script:Job = Start-Job -ScriptBlock $Local -ArgumentList $al.ToArray()
    }
    Set-Busy $true
}

function Show-Results($rows, [string]$name) {
    $dt = ConvertTo-DataTable $rows
    $results.DataSource = $dt
    $results.AutoResizeColumns([Windows.Forms.DataGridViewAutoSizeColumnsMode]::DisplayedCells)
    foreach ($c in $results.Columns) { if ($c.Width -gt 380) { $c.Width = 380 } }
    $tabLabel.Text = "Results: $name  ($($dt.Rows.Count) rows)   - double-click a row for full details"
    if ($dt.Rows.Count) {
        $safe = $name -replace '[^A-Za-z0-9]+','_'
        $file = Join-Path $OutRoot "$($safe)_$(Get-Date -Format yyyyMMdd_HHmm).csv"
        @($rows | Where-Object { $_ }) | Select-Object * -ExcludeProperty PSComputerName,RunspaceId,PSShowComputerName |
            Export-Csv $file -NoTypeInformation
        Write-Log "Saved $file"
    }
}

# ================================================================= UI
$font = New-Object Drawing.Font('Segoe UI', 9)
$form = New-Object Windows.Forms.Form
$form.Text = "Server Upgrade & Decom Toolkit  v$AppVersion"
$form.Size = New-Object Drawing.Size(1450, 900)
$form.StartPosition = 'CenterScreen'
$form.Font = $font

# --- header
$header = New-Object Windows.Forms.Panel
$header.Dock = 'Top'; $header.Height = 58; $header.BackColor = [Drawing.Color]::FromArgb(31,56,100)
$hTitle = New-Object Windows.Forms.Label
$hTitle.Text = "$($Cfg.OrgName)  |  Windows Server $($Cfg.SourceOS) Upgrade & Decommission"
$hTitle.ForeColor = [Drawing.Color]::White; $hTitle.Font = New-Object Drawing.Font('Segoe UI', 13, [Drawing.FontStyle]::Bold)
$hTitle.UseMnemonic = $false; $hTitle.AutoSize = $true; $hTitle.Location = New-Object Drawing.Point(12, 6)
$summary = New-Object Windows.Forms.Label
$summary.ForeColor = [Drawing.Color]::FromArgb(205,215,235); $summary.Font = New-Object Drawing.Font('Segoe UI', 9)
$summary.AutoSize = $true; $summary.Location = New-Object Drawing.Point(14, 34)
$header.Controls.Add($hTitle); $header.Controls.Add($summary)
$who = New-Object Windows.Forms.Label
$who.ForeColor = [Drawing.Color]::White; $who.Font = New-Object Drawing.Font('Segoe UI', 9)
$who.AutoSize = $false; $who.TextAlign = 'MiddleRight'; $who.Size = New-Object Drawing.Size(330, 20)
$who.Location = New-Object Drawing.Point(950, 8); $who.Anchor = 'Top,Right'
$btnSign = New-Object Windows.Forms.Button
$btnSign.Size = New-Object Drawing.Size(110, 26); $btnSign.Location = New-Object Drawing.Point(1285, 6); $btnSign.Anchor = 'Top,Right'
$btnSign.FlatStyle = 'Flat'; $btnSign.ForeColor = [Drawing.Color]::White; $btnSign.BackColor = [Drawing.Color]::FromArgb(47,84,150)
$header.Controls.Add($who); $header.Controls.Add($btnSign)

# --- toolbar
$bar = New-Object Windows.Forms.FlowLayoutPanel
$bar.Dock = 'Top'; $bar.AutoSize = $true; $bar.Padding = New-Object Windows.Forms.Padding(6,6,6,2); $bar.WrapContents = $true
function New-Btn($text, $w = 130) {
    $b = New-Object Windows.Forms.Button
    $b.Text = $text; $b.Width = $w; $b.Height = 30; $b.Margin = New-Object Windows.Forms.Padding(3)
    $bar.Controls.Add($b); $b
}
function New-Sep($text) {
    $l = New-Object Windows.Forms.Label
    $l.Text = $text; $l.AutoSize = $true; $l.Margin = New-Object Windows.Forms.Padding(12,10,3,3); $l.ForeColor = [Drawing.Color]::DimGray
    $l.Font = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)
    $bar.Controls.Add($l)
}
New-Sep 'Servers:'
$btnAdd = New-Btn 'Add servers' 95; $btnRemove = New-Btn 'Remove' 70
New-Sep 'Select:'
$btnAll = New-Btn 'All' 50; $btnNone = New-Btn 'None' 55; $btnUp = New-Btn 'Upgrade' 70; $btnDec = New-Btn 'Decom' 65
function New-ActBtn($text, $w = 130) {
    $b = New-Btn $text $w
    $b.BackColor = [Drawing.Color]::FromArgb(255,236,200); $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderColor = [Drawing.Color]::FromArgb(214,160,60)
    $tip.SetToolTip($b, 'Makes changes on the server - asks before running')
    $b
}
$tip = New-Object Windows.Forms.ToolTip
New-Sep 'Before:'
$btnPre     = New-Btn 'Pre-Check' 90
$btnLeft    = New-Btn 'Leftover Software'
$btnDeep    = New-Btn 'Deep Health (slow)'
$btnTop     = New-Btn 'Top Errors' 90
$btnCfg     = New-Btn 'Export Config' 110
$btnRestore = New-Btn 'Restore Compare' 120
New-Sep 'Window:'
$btnConn    = New-Btn "Who's Connected"
$btnVmw     = New-ActBtn 'Remove VMware Tools' 150
$btnRestart = New-ActBtn 'Restart + Verify'
New-Sep 'After:'
$btnPost    = New-Btn 'Post-Upgrade Check'
$btnDfs     = New-ActBtn 'Start DFS' 90
$btnMak     = New-ActBtn 'Activate (MAK)' 115
$btnBoot    = New-Btn 'Boot Check' 95
$btnCompare = New-Btn 'Compare Config' 120
New-Sep 'Decom:'
$btnDPre   = New-Btn 'Decom Pre-Check'
$btnDClose = New-Btn 'Closeout Verify'
New-Sep ' '
$btnStop   = New-Btn 'Stop' 60
$btnOpen   = New-Btn 'Open Output' 100
$btnReport = New-Btn 'Report' 80
$btnReport.BackColor = [Drawing.Color]::FromArgb(31,56,100); $btnReport.ForeColor = [Drawing.Color]::White
$taskButtons = @($btnPre,$btnLeft,$btnDeep,$btnTop,$btnCfg,$btnRestore,$btnConn,$btnVmw,$btnRestart,$btnPost,$btnDfs,$btnMak,$btnBoot,$btnCompare,$btnDPre,$btnDClose)
$btnStop.Enabled = $false

# --- server grid
$grid = New-Object Windows.Forms.DataGridView
$grid.Dock = 'Fill'; $grid.AllowUserToAddRows = $false; $grid.RowHeadersVisible = $false
$grid.SelectionMode = 'CellSelect'; $grid.BackgroundColor = [Drawing.Color]::White
$grid.AutoSizeColumnsMode = 'Fill'
$colSel = New-Object Windows.Forms.DataGridViewCheckBoxColumn
$colSel.Name = 'Sel'; $colSel.HeaderText = ''; $colSel.FillWeight = 12
[void]$grid.Columns.Add($colSel)
$colServer = New-Object Windows.Forms.DataGridViewTextBoxColumn
$colServer.Name = 'Server'; $colServer.HeaderText = 'Server'; $colServer.FillWeight = 45; $colServer.ReadOnly = $true
[void]$grid.Columns.Add($colServer)
$colAction = New-Object Windows.Forms.DataGridViewComboBoxColumn
$colAction.Name = 'Action'; $colAction.HeaderText = 'Action'; $colAction.FillWeight = 30; $colAction.FlatStyle = 'Flat'
$colAction.Items.AddRange([object[]]$Actions)
[void]$grid.Columns.Add($colAction)
$colHold = New-Object Windows.Forms.DataGridViewComboBoxColumn
$colHold.Name = 'Hold'; $colHold.HeaderText = 'Hold'; $colHold.FillWeight = 18; $colHold.FlatStyle = 'Flat'
$colHold.Items.AddRange([object[]]@('No','Yes'))
[void]$grid.Columns.Add($colHold)
$colStage = New-Object Windows.Forms.DataGridViewComboBoxColumn
$colStage.Name = 'Stage'; $colStage.HeaderText = 'Stage'; $colStage.FillWeight = 40; $colStage.FlatStyle = 'Flat'
$colStage.Items.AddRange([object[]]$Stages)
[void]$grid.Columns.Add($colStage)
foreach ($c in @(@('IP',30,$false), @('LastActivity',55,$true), @('Notes',110,$false))) {
    $col = New-Object Windows.Forms.DataGridViewTextBoxColumn
    $col.Name = $c[0]; $col.HeaderText = $c[0]; $col.FillWeight = $c[1]; $col.ReadOnly = $c[2]
    [void]$grid.Columns.Add($col)
}
$grid.Add_CurrentCellDirtyStateChanged({ if ($grid.IsCurrentCellDirty) { [void]$grid.CommitEdit('CurrentCellChange') } })
$grid.Add_DataError({ $_.ThrowException = $false })
$grid.Add_CellValueChanged({ Update-Summary; $script:Dirty = $true })
$grid.Add_CellFormatting({
    param($s, $e)
    if ($e.RowIndex -lt 0 -or $grid.Columns[$e.ColumnIndex].Name -ne 'Stage') { return }
    $e.CellStyle.BackColor = switch ([string]$e.Value) {
        'Done'                  { [Drawing.Color]::FromArgb(212,237,218) }
        'Monitoring (72h)'      { [Drawing.Color]::FromArgb(212,237,218) }
        'Closed out'            { [Drawing.Color]::FromArgb(212,237,218) }
        'Ready (Go)'            { [Drawing.Color]::FromArgb(214,233,248) }
        'No-Go'                 { [Drawing.Color]::FromArgb(248,215,218) }
        'Upgrading'             { [Drawing.Color]::FromArgb(255,243,205) }
        'Shut down - observing' { [Drawing.Color]::FromArgb(255,243,205) }
        'On Hold'               { [Drawing.Color]::FromArgb(233,236,239) }
        default                 { [Drawing.Color]::White }
    }
})

# --- results grid + log
$results = New-Object Windows.Forms.DataGridView
$results.Dock = 'Fill'; $results.ReadOnly = $true; $results.AllowUserToAddRows = $false
$results.RowHeadersVisible = $false; $results.BackgroundColor = [Drawing.Color]::White
$results.ClipboardCopyMode = 'EnableWithAutoHeaderText'
$results.Add_DataBindingComplete({
    if (-not $results.Columns.Contains('Result')) { return }
    foreach ($row in $results.Rows) {
        $v = [string]$row.Cells['Result'].Value
        $row.DefaultCellStyle.BackColor = switch -Regex ($v) {
            '^(PASS|SAVED)'   { [Drawing.Color]::FromArgb(212,237,218); break }
            '^(WARN|REVIEW)'  { [Drawing.Color]::FromArgb(255,243,205); break }
            '^(FAIL|UNREACH)' { [Drawing.Color]::FromArgb(248,215,218); break }
            default           { [Drawing.Color]::White }
        }
    }
})
$results.Add_CellDoubleClick({
    param($s, $e)
    if ($e.RowIndex -lt 0) { return }
    $row = $results.Rows[$e.RowIndex]
    $txt = ($results.Columns | ForEach-Object { "$($_.Name): $($row.Cells[$_.Name].Value)" }) -join "`r`n`r`n"
    $f = New-Object Windows.Forms.Form
    $f.Text = 'Details'; $f.Size = New-Object Drawing.Size(800, 600); $f.StartPosition = 'CenterParent'
    $t = New-Object Windows.Forms.TextBox
    $t.Multiline = $true; $t.ReadOnly = $true; $t.ScrollBars = 'Both'; $t.Dock = 'Fill'
    $t.Font = New-Object Drawing.Font('Consolas', 9); $t.Text = $txt
    $f.Controls.Add($t); [void]$f.ShowDialog($form)
})
$tabLabel = New-Object Windows.Forms.Label
$tabLabel.Dock = 'Top'; $tabLabel.Height = 22; $tabLabel.Text = 'Results'; $tabLabel.Padding = New-Object Windows.Forms.Padding(4,4,0,0)
$tabLabel.Font = New-Object Drawing.Font('Segoe UI', 9, [Drawing.FontStyle]::Bold)

$logBox = New-Object Windows.Forms.TextBox
$logBox.Multiline = $true; $logBox.ReadOnly = $true; $logBox.ScrollBars = 'Vertical'; $logBox.Dock = 'Fill'
$logBox.Font = New-Object Drawing.Font('Consolas', 9); $logBox.BackColor = [Drawing.Color]::FromArgb(250,250,250)

$split2 = New-Object Windows.Forms.SplitContainer
$split2.Dock = 'Fill'; $split2.Orientation = 'Horizontal'
$split2.Panel1.Controls.Add($results); $split2.Panel1.Controls.Add($tabLabel)
$split2.Panel2.Controls.Add($logBox)

$split = New-Object Windows.Forms.SplitContainer
$split.Dock = 'Fill'; $split.Orientation = 'Horizontal'
$split.Panel1.Controls.Add($grid)
$split.Panel2.Controls.Add($split2)

$statusStrip = New-Object Windows.Forms.StatusStrip
$status = New-Object Windows.Forms.ToolStripStatusLabel
$status.Text = "Ready"
[void]$statusStrip.Items.Add($status)
$spring = New-Object Windows.Forms.ToolStripStatusLabel; $spring.Spring = $true
$saved = New-Object Windows.Forms.ToolStripStatusLabel; $saved.Text = 'Changes save automatically'; $saved.ForeColor = [Drawing.Color]::DimGray
[void]$statusStrip.Items.Add($spring); [void]$statusStrip.Items.Add($saved)

$form.Controls.Add($split)
$form.Controls.Add($bar)
$form.Controls.Add($header)
$form.Controls.Add($statusStrip)

# ================================================================= EVENTS
$btnAll.Add_Click({  foreach ($r in $grid.Rows) { $r.Cells['Sel'].Value = $true } })
$btnNone.Add_Click({ foreach ($r in $grid.Rows) { $r.Cells['Sel'].Value = $false } })
$btnUp.Add_Click({   foreach ($r in $grid.Rows) { $r.Cells['Sel'].Value = ([string]$r.Cells['Action'].Value -match 'Upgrade') } })
$btnDec.Add_Click({  foreach ($r in $grid.Rows) { $r.Cells['Sel'].Value = ([string]$r.Cells['Action'].Value -match 'Decom') } })

$btnPre.Add_Click({    Start-Task -Name 'Pre-Check'           -Remote $SB_PreCheck -RemoteArgs @([int]$Cfg.MinFreeGB, [string]$Cfg.SourceOS) })
$btnDeep.Add_Click({   Start-Task -Name 'Deep Health'         -Remote $SB_DeepHealth })
$btnCfg.Add_Click({    Start-Task -Name 'Config Export'       -Remote $SB_Config -Post $Post_Config })
$btnPost.Add_Click({   Start-Task -Name 'Post-Upgrade Check'  -Remote $SB_PostUpgrade -RemoteArgs @([string]$Cfg.TargetOS) })
$btnConn.Add_Click({   Start-Task -Name "Who's Connected"     -Remote $SB_Sessions -RemoteArgs @([bool]$Cfg.ShowOpenFileNames) })
$btnTop.Add_Click({    Start-Task -Name 'Top Errors'          -Remote $SB_TopErrors })
$btnBoot.Add_Click({   Start-Task -Name 'Boot Check'          -Remote $SB_BootCheck })
$btnRestore.Add_Click({
    $p = [Microsoft.VisualBasic.Interaction]::InputBox("Attach the snapshot disk(s) first (on the server: ngtcli > ssr attach-disk).`n`nThen enter snapshot drive = live drive, for example:`n   Z=D`n   Z=D, G=F", 'Restore Compare', 'Z=D')
    if ($p -notmatch '=') { return }
    Start-Task -Name 'Restore Compare' -Remote $SB_RestoreCompare -RemoteArgs @($p)
})
$btnCompare.Add_Click({
    $sel = Get-SelectedServers
    if (-not $sel.Count) { [void][Windows.Forms.MessageBox]::Show('Tick at least one server first.'); return }
    $rows = @(Compare-ConfigSnapshots $sel)
    Show-Results $rows 'Compare Config'; Record-Results $rows 'Compare Config'
    Write-Log "Compare Config finished (oldest vs newest Export Config per server)"
})
$btnVmw.Add_Click({
    $sel = Get-SelectedServers
    if (-not $sel.Count) { [void][Windows.Forms.MessageBox]::Show('Tick at least one server first.'); return }
    if (Confirm-Change 'Remove VMware Tools' "Uninstall VMware Tools from:`n`n$($sel -join "`n")`n`nThe server is NOT restarted. Users are not affected until it restarts.`nContinue?") {
        Start-Task -Name 'Remove VMware Tools' -Remote $SB_RemoveVMwareTools
    }
})
$btnRestart.Add_Click({
    $sel = Get-SelectedServers
    if (-not $sel.Count) { [void][Windows.Forms.MessageBox]::Show('Tick at least one server first.'); return }
    $status.Text = 'Checking open documents...'; [Windows.Forms.Application]::DoEvents()
    $cs = @{}; if ($script:Cred) { $cs.Credential = $script:Cred }
    $counts = @(Invoke-Command -ComputerName $sel @cs -ErrorAction SilentlyContinue -ScriptBlock {
        [pscustomobject]@{
            Docs  = @(Get-SmbOpenFile -ErrorAction SilentlyContinue | Where-Object { $_.ClientUserName -notlike '*$' -and $_.Path -match '\.\w{2,5}$' }).Count
            Users = @(Get-SmbSession -ErrorAction SilentlyContinue | Where-Object { $_.ClientUserName -notlike '*$' }).Count
        }
    })
    $status.Text = 'Ready'
    $lines = foreach ($s in $sel) {
        $c = $counts | Where-Object { $_.PSComputerName -eq $s } | Select-Object -First 1
        if ($c) { "$s :  $($c.Docs) open document(s), $($c.Users) user session(s)" } else { "$s :  could not check" }
    }
    if (Confirm-Change 'Restart servers' "RESTART these servers now?`n`n$($lines -join "`n")`n`nUsers lose unsaved work in open documents.`nThe app waits for each server to come back (up to 60 min), then runs Boot Check.") {
        Start-Task -Name 'Restart + Verify' -Local $LB_Restart -LocalArgs @($SB_BootCheck.ToString())
    }
})
$btnDfs.Add_Click({
    $sel = Get-SelectedServers
    if (-not $sel.Count) { [void][Windows.Forms.MessageBox]::Show('Tick at least one server first.'); return }
    if (Confirm-Change 'Start DFS' "Start the DFS Namespace and DFS Replication services (only if they are set to Automatic and stopped) on:`n`n$($sel -join "`n")`n`nContinue?") {
        Start-Task -Name 'Start DFS' -Remote $SB_StartDfs
    }
})
$btnMak.Add_Click({
    $sel = Get-SelectedServers
    if (-not $sel.Count) { [void][Windows.Forms.MessageBox]::Show('Tick at least one server first.'); return }
    $k = [Microsoft.VisualBasic.Interaction]::InputBox("Install this MAK and activate:`n`n$($sel -join "`n")`n`nKey (XXXXX-XXXXX-XXXXX-XXXXX-XXXXX). It is not saved anywhere.", 'Activate (MAK)', '')
    $k = $k.Trim().ToUpper()
    if (-not $k) { return }
    if ($k -notmatch '^([A-Z0-9]{5}-){4}[A-Z0-9]{5}$') { [void][Windows.Forms.MessageBox]::Show('That does not look like a product key (5 groups of 5).'); return }
    Start-Task -Name 'Activate (MAK)' -Remote $SB_ActivateMak -RemoteArgs @($k)
    $k = $null
})
$btnLeft.Add_Click({   Start-Task -Name 'Leftover Software'   -Remote $SB_Leftovers })
$btnReport.Add_Click({ try { New-Report } catch { Write-Log "Report error: $_" } })
$btnDPre.Add_Click({   Start-Task -Name 'Decom Pre-Check'     -Local $LB_DecomPre -Post $Post_DecomPre })
$btnDClose.Add_Click({
    Sync-FromGrid
    $ips = @{}; foreach ($s in $script:Servers) { if ($s.IP) { $ips[$s.Server] = $s.IP } }
    Start-Task -Name 'Decom Closeout Verify' -Local $LB_DecomClose -LocalArgs @($ips)
})
$btnStop.Add_Click({
    if ($script:Job) { Stop-Job $script:Job; Write-Log "$($script:TaskName) stopped by user" }
})
$btnAdd.Add_Click({
    $in = [Microsoft.VisualBasic.Interaction]::InputBox("Server names to add (separate with commas, spaces or new lines):", 'Add servers', '')
    $names = @($in -split '[,;\s]+' | Where-Object { $_ } | ForEach-Object { $_.Trim().ToUpper() })
    if (-not $names.Count) { return }
    $existing = @(foreach ($r in $grid.Rows) { [string]$r.Cells['Server'].Value })
    $added = 0
    foreach ($n in $names) {
        if ($n -in $existing) { Write-Log "$n is already in the list"; continue }
        [void]$grid.Rows.Add($false, $n, 'Upgrade', 'No', 'Not started', '', '', ''); $existing += $n; $added++
    }
    Save-Servers; Write-Log "Added $added server(s). Set the Action column for each one."
})
$btnRemove.Add_Click({
    $sel = Get-SelectedServers
    if (-not $sel.Count) { [void][Windows.Forms.MessageBox]::Show('Tick the servers to remove first.'); return }
    $ok = [Windows.Forms.MessageBox]::Show("Remove $($sel.Count) server(s) from the list?`n`n$($sel -join ', ')`n`nThis only edits the list. Saved results stay in the Output folder.", 'Remove servers', 'YesNo', 'Question')
    if ($ok -ne 'Yes') { return }
    for ($i = $grid.Rows.Count - 1; $i -ge 0; $i--) { if ($grid.Rows[$i].Cells['Sel'].Value -eq $true) { $grid.Rows.RemoveAt($i) } }
    Save-Servers; Write-Log "Removed: $($sel -join ', ')"
})
function Update-Who {
    if ($script:Cred) { $who.Text = "Running checks as: $($script:Cred.UserName)"; $btnSign.Text = 'Sign out' }
    else { $who.Text = "Running checks as: $env:USERDOMAIN\$env:USERNAME (Windows login)"; $btnSign.Text = 'Sign in...' }
}
$btnSign.Add_Click({
    if ($script:Cred) { $script:Cred = $null; Write-Log 'Signed out - checks run as your Windows login'; Update-Who; return }
    $c = $null
    try { $c = Get-Credential -Message 'Account to run checks as (DOMAIN\username), e.g. a service or admin account' } catch { }
    if (-not $c) { return }
    $nc = $c.GetNetworkCredential(); $valid = $null
    try {
        Add-Type -AssemblyName System.DirectoryServices.AccountManagement
        $ctx = New-Object System.DirectoryServices.AccountManagement.PrincipalContext('Domain', $(if ($nc.Domain) { $nc.Domain } else { $env:USERDNSDOMAIN }))
        $valid = $ctx.ValidateCredentials($nc.UserName, $nc.Password)
    } catch { $valid = $null }
    if ($valid -eq $false) { [void][Windows.Forms.MessageBox]::Show('The domain rejected that username or password.', 'Sign in failed'); return }
    $script:Cred = $c
    Write-Log "Signed in as $($c.UserName)$(if ($valid -eq $null) { ' (could not verify with the domain - checks will show if it fails)' })"
    Update-Who
})
$btnOpen.Add_Click({ Start-Process explorer.exe $OutRoot })

$timer = New-Object Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
    if ($script:Dirty -and -not $grid.IsCurrentCellInEditMode) {
        $script:Dirty = $false
        try { Save-Servers; $saved.Text = "All changes saved $(Get-Date -Format 'h:mm:ss tt')" } catch { $saved.Text = "Save failed: $_"; $script:Dirty = $true }
    }
    if (-not $script:Job) { return }
    $j = $script:Job
    $kids = @($j.ChildJobs)
    $done = @($kids | Where-Object { $_.State -in 'Completed','Failed','Stopped' }).Count
    $status.Text = "$($script:TaskName): $done of $($kids.Count) finished..."
    if ($j.State -in 'Running','NotStarted') { return }

    foreach ($k in $kids) { if ($k.State -eq 'Failed') { Write-Log "FAILED $($k.Location): $($k.JobStateInfo.Reason.Message)" } }
    $jerr = $null
    $data = @(Receive-Job $j -ErrorAction SilentlyContinue -ErrorVariable jerr)
    foreach ($e in @($jerr)) { if ($e) { Write-Log "ERROR: $e" } }
    Remove-Job $j -Force
    $script:Job = $null

    $rows = @()
    try {
        if ($script:Post) { $rows = @(& $script:Post $data) } else { $rows = $data }
    } catch { Write-Log "Post-processing error: $_" }

    if ($script:IsRemote) {
        $got = @($data | ForEach-Object { $_.PSComputerName })
        foreach ($m in $script:Sel) {
            if ($m -notin $got) { $rows += [pscustomobject]@{ Server = $m; Result = 'UNREACHABLE'; Issues = 'WinRM failed - see log' } }
        }
    }
    Show-Results $rows $script:TaskName
    Record-Results $rows $script:TaskName
    Write-Log "$($script:TaskName) finished"
    $status.Text = "Ready - last run: $($script:TaskName) at $(Get-Date -Format HH:mm)"
    Set-Busy $false
})

$form.Add_Shown({
    $split.SplitterDistance = 300
    $split2.SplitterDistance = [int]($split2.Height * 0.72)
    Refresh-ServerGrid
    Update-Who
    Write-Log "Server list: $ServerFile"
    Write-Log "Settings: $SettingsFile (organization, OS versions, free-space minimum)"
    if (-not $grid.Rows.Count) { Write-Log 'Server list is empty - click Add servers to get started.' }
    Write-Log "Output folder: $OutRoot"
    if (-not (Get-Module -ListAvailable ActiveDirectory)) { Write-Log 'WARNING: RSAT ActiveDirectory module not found - decom checks will be limited.' }
    $timer.Start()
})
$form.Add_FormClosing({
    $timer.Stop()
    if ($script:Job) { Stop-Job $script:Job -ErrorAction SilentlyContinue; Remove-Job $script:Job -Force -ErrorAction SilentlyContinue }
    Save-Servers
})

[void]$form.ShowDialog()
