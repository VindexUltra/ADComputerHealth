#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only health report for the computer objects in the domain.

.DESCRIPTION
    Phase 1: this script only reads. It changes nothing in AD or on the machines.
    Checks run in order: AD, DNS, network, remote. All settings are in config.psd1.
    See README.md for the status reference.

.PARAMETER ComputerName
    Check only these computers (test mode).

.PARAMETER SearchBase
    Check only this OU (distinguished name). Overrides SearchBase in the config.

.PARAMETER MockData
    Path to a JSON file with ready results (see tests\mock-computers.json). No AD, DNS,
    ping, port or Invoke-Command call is made and no mail is sent. Every decision still
    runs through the normal code. Report files get _MOCK_ in their name.

.PARAMETER ConfigPath
    Path to the configuration file. Default: config.psd1 next to the script.

.PARAMETER Inventory
    Also read the installed software of every machine (registry Uninstall keys, in the same
    remote session) and write Reports\Software_<stamp>.csv. The HTML report gets one line only.

.PARAMETER FindSoftware
    Program names to look for, for example 'AnyDesk','TeamViewer','IObit*'. Case does not matter;
    * is a wildcard, without * the name only has to contain the text. Writes
    Reports\FindSoftware_<stamp>.csv and the section "Found software" of the HTML report: for
    every name each machine is found, missing or not checked (with the reason).

.PARAMETER SoftwareOnly
    Only AD, ping and WinRM, then the software: the other checks are skipped. Works only with
    -Inventory or -FindSoftware.

.NOTES
    Run from a Windows PowerShell 5.1 console. With powershell.exe -File a comma list
    such as "A, B" is not an array, so use the -Command form from other shells.

.EXAMPLE
    .\ADComputerHealth.ps1 -ComputerName PC-001, PC-002

.EXAMPLE
    .\ADComputerHealth.ps1 -SearchBase "OU=Office1,DC=corp,DC=example,DC=local"

.EXAMPLE
    powershell.exe -NoProfile -Command "& .\ADComputerHealth.ps1 -ComputerName PC-001, PC-002"

.EXAMPLE
    .\ADComputerHealth.ps1 -FindSoftware 'AnyDesk' -SoftwareOnly
#>
[CmdletBinding(DefaultParameterSetName = 'All')]
param(
    [Parameter(ParameterSetName = 'ByName', Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string[]]$ComputerName,

    [Parameter(ParameterSetName = 'ByOU', Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$SearchBase,

    [Parameter(ParameterSetName = 'Mock', Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$MockData,

    [string]$ConfigPath,

    # 2.2.0: installed software, in every parameter set.
    [switch]$Inventory,

    [string[]]$FindSoftware,

    [switch]$SoftwareOnly
)

# Resolved here, not in param(): $PSScriptRoot is empty there under powershell.exe -File.
$script:ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Definition
if (-not $ConfigPath) { $ConfigPath = Join-Path $script:ScriptRoot 'config.psd1' }

# Version 1 only: AD objects may omit empty attributes, which must not stop a run.
Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Stop'

# Raise the version and the date with every change that goes to the work copy. The first
# log line and every report show them, so it is clear which version ran.
$script:ScriptVersion = '2.2.1'
$script:ScriptDate = '2026-12-23'
$script:VersionText = '{0} ({1})' -f $script:ScriptVersion, $script:ScriptDate

$script:LogFile = $null
# 1.2.1: the machine that runs the script (name and IPv4 addresses), set in Invoke-HealthCheck.
$script:ScriptHostName = ''
$script:ScriptHostIps = @()
# 1.3.1: one remote job per pass (first pass and second try); all are cleaned up at the end.
$script:RemoteJobs = New-Object System.Collections.Generic.List[object]
# 1.3.1: counts of the second tries and of the RPC/SMB check, for the log and the HTML report.
$script:RetryStats = $null
$script:DcJob = $null
$script:ReportColumns = @(
    'Status', 'Name', 'OS', 'OU', 'DaysSincePwdSet', 'DaysSinceLogon', 'IP', 'VerifiedBy', 'Confidence', 'Evidence',
    'LastGpoSuccess', 'GpoDC', 'GpoErrors', 'SecureChannel', 'SecureChannelDC', 'TimeOffsetSec', 'LastBoot', 'UptimeDays', 'Details', 'Verify', 'VerifyHint'
)
# 1.2.2: LastBoot and UptimeDays in the action report too. 2.0.0: Evidence.
$script:ActionColumns = @('Status', 'Name', 'IP', 'OU', 'Confidence', 'Evidence', 'LastBoot', 'UptimeDays', 'Reason', 'Action', 'New', 'Verify', 'VerifyHint')
# 1.2.2: the "servers without a restart" section of the full HTML report.
$script:NoRestartColumns = @('Name', 'OS', 'OU', 'IP', 'Status', 'LastBoot', 'UptimeDays')
# 2.0.0 (stage 5): HTML column titles from the labels (Bulgarian in actions.json).
$script:HtmlColumnLabels = @{
    Status = 'ColStatus'; Name = 'ColName'; IP = 'ColIp'; OU = 'ColOffice'; Confidence = 'ColLevel'; Reason = 'ColReason'
    Evidence = 'ColEvidence'; Action = 'ColAction'; LastBoot = 'ColLastBoot'; UptimeDays = 'ColUptime'; New = 'ColNew'
    OS = 'ColOs'; LastGpoSuccess = 'ColLastGpo'; Note = 'ColNote'
}
# 1.3.0: machine tables inside the expandable status rows of the HTML reports.
$script:HtmlMachineColumns = @('Name', 'IP', 'OU', 'Confidence', 'Reason', 'Evidence', 'Action', 'LastBoot', 'UptimeDays')
# 2.0.0: Confidence is how well the VERDICT (the status) is proven, by rules per status
# (Get-VerdictEvidence, README "Confidence rules"). Every piece of evidence names its method
# (AD, network, nltest, GPO log, GPO registry, WinRM name, RDP, shared IP, PTR, Kerberos, SNTP,
# RPC/SMB). Confirmed: at least two different methods support the status and nothing speaks
# against it. Likely: one method, nothing against. Unverified: something speaks against it, or
# nothing supports it. VerifiedBy still says who confirmed the identity of the machine.
# Phase 2 may repair or delete only on Confirmed.
$script:ConfidenceLevels = @('Confirmed', 'Likely', 'Unverified')
# Settings for Set-Confidence when it is called without a config (tests); the same values as
# the defaults in config.psd1.
$script:EvidenceDefaults = @{
    MachinePasswordAgeDays = 30; PwdDays = 35; GpoStaleHours = 24; TimeOffsetFailSec = 300
    WinRmPort = 5985; HourOffsetToleranceSec = 60; GpoRegistryMatchSec = 60; LogonSyncDays = 14
}
$script:CleanupColumns = @('Name', 'Status', 'Section', 'ManualReason', 'OS', 'OU', 'Enabled', 'LastLogonDate', 'PwdLastSetDate', 'DaysSinceLogon', 'DaysSincePwdSet', 'IP', 'Description', 'Action')
$script:CleanupStatuses = @('DEAD', 'NO_AD_CONTACT_OFFLINE')
# Fixed names for Reason labels in actions.json, besides error codes.
$script:ReasonNames = @(
    'timeout', 'SharedIpProof', 'SharedIpNote', 'AnswersAs', 'PtrPoints', 'StaleDns',
    'PwdAge', 'NoLogon', 'NoLogonDate', 'NoPwdDate', 'NoNetResult', 'NoWinRm', 'NoPing', 'NoPtr',
    'SecureChannelBroken', 'SecureChannelCheck', 'ClockOffset', 'ClockCheck',
    'GpoWarnings', 'GpoOlderErrors', 'GpoLog', 'GpoErrors', 'NoGpoSuccess', 'LastGpoSuccess',
    'WokeUp', 'Started', 'AwakeUnknown', 'DuplicateSpn', 'RdpSelf', 'RdpOther', 'Unconfirmed', 'ScriptHostIp', 'NoRestart',
    'KerberosSkew', 'DurationMinutes', 'DurationHours', 'DurationDays',
    'WinRmSlow', 'WinRmNoAnswer', 'WinRmRetryTimeout', 'WinRmRetryNotRun', 'WinRmRetryFailed', 'WinRmNoRetry',
    'RpcService', 'RpcServiceUnread', 'RpcNone', 'RpcNoResult', 'GpoRegistry', 'GpoRegistryFailed',
    'GpoRecurring', 'GpoEmptyCycle', 'GpoRegistryEmpty', 'GpoBootTransient', 'GpoLogRpc', 'RpcServiceDenied', 'BrokenTrustSelf',
    # 2.0.0: language independent Reason (codes instead of exception texts).
    'ClockNoAnswer', 'LogonAge', 'ClockClosed', 'ClockUnsync', 'ClockNoDc', 'ErrorCode', 'RemoteNoCode', 'DnsTimeout', 'DnsNotResolved', 'DnsNoIpv4', 'GpoEmptyRun',
    # 2.0.1
    'GpoUserErrors'
)
# 2.0.0: names of the evidence items, with labels in the "evidence" section of actions.json.
# {0}, {1} take the values of the machine. EvBut and EvAnd join the parts of the Evidence text.
$script:EvidenceNames = @(
    'EvBut', 'EvAnd',
    'EvNltestBroken', 'EvNltestOk', 'EvGpoRecent', 'EvGpoOld', 'EvGpoNone', 'EvGpoLastFailed', 'EvGpoLogUnread',
    'EvRegOld', 'EvRegRecent', 'EvRegFailed', 'EvRegEmpty', 'EvRegAfterError',
    'EvPwdRecent', 'EvPwdOld', 'EvLogonRecent', 'EvNoLogon', 'EvNoAnswer', 'EvNoDns', 'EvAnswers', 'EvNoNet',
    'EvNoPingClosed', 'EvPortClosed',
    'EvSelfWinRm', 'EvSelfRdp', 'EvOtherWinRm', 'EvOtherRdp', 'EvSharedIpProof', 'EvPtrOther', 'EvScriptHost',
    'EvSharedIpNote', 'EvSubnet', 'EvUnconfirmed', 'EvKerberosSkew', 'EvClockOffset', 'EvClockOk', 'EvHourOffset',
    'EvWinRmFailed', 'EvWinRmFailedTwice', 'EvTimeout', 'EvWrongPrincipal', 'EvBrokenTrust',
    'EvRpcNone', 'EvRpcUnread', 'EvRpcService', 'EvGrace',
    # 2.1.1: the short items of NO_AD_CONTACT_OFFLINE (its Reason already says the long ones).
    'EvPwdOldShort', 'EvLogonRecentShort'
)
# 1.2.2: Kerberos refused the ticket because of the clock (SEC_E_TIME_SKEW). The hex code is
# in the WinRM message; 1398 (ERROR_TIME_SKEW) is the same cause as a plain error code.
$script:KerberosSkewCodes = @('0x80090324', '1398')
# 2.2.1: Kerberos "wrong principal" (SEC_E_WRONG_PRINCIPAL): no second try, see Test-RemoteRetry.
$script:KerberosPrincipalCode = '0x80090322'
# 1.3.1: WinRM gave no answer in time (ERROR_WINRM_OPERATION_TIMEOUT, 0x80338126 = -2144108250).
$script:WinRmNoAnswerCodes = @('-2144108250', '0x80338126')
# 2.1.0: the keys of the labels section of actions.json. Every text for a person is in
# actions.json, one per language (Import-ActionTexts); the code holds no text of its own.
$script:ActionLabelKeys = @(
    'NewValue', 'NewMarker', 'ActionTitle', 'MoreRows', 'CheckTitle', 'VerifiedNone',
    'NoRestartTitle', 'SummaryTitle', 'ColStatus', 'ColCount', 'ColMeaning', 'TotalLabel',
    'DcCheckTitle', 'AllTitle', 'FastStartupNote', 'DcColName', 'DcColHere', 'DcColOthers',
    'DcColLastBoot', 'DcColUptime', 'DcColNote', 'DcYes', 'DcNo', 'DcNotChecked', 'DcNoResult',
    'DcNoRemote', 'DcBlocked', 'DcClosedAll', 'DcClosedFrom', 'DcUptimeOver', 'DcBootUnknown',
    'DcNoData', 'DcFailed', 'TombstoneNotSet', 'TombstoneLow', 'TombstoneOk', 'TombstoneUnknown',
    'RetrySummary', 'ConfConfirmed', 'ConfLikely', 'ConfUnverified', 'VerifyWhatToDo',
    'VerifyHowToCheck', 'VerifyCopy', 'VerifyCopied', 'VerifyNoCommand', 'VerifyWarnUnverified',
    'VerifyConfirms', 'VerifyRefutes', 'VerifyNoAnswer', 'VerifyScriptLine', 'ColReason',
    'ColEvidence', 'ColIp', 'ColLastBoot', 'CleanupAuto', 'CleanupManual', 'CleanupManualServer',
    'CleanupManualCluster', 'CleanupManualDcName', 'SubnetTitle', 'SubnetAlert', 'SubnetMachines',
    'SubnetUnreachable', 'GpoBootPattern',
    'FastStartupLegend', 'ColName', 'ColOffice', 'ColOu', 'ColLevel', 'ColAction', 'ColUptime',
    'ColLastGpo', 'ColNote', 'ColNew', 'ColOs', 'SearchLabel', 'FilterAll', 'SearchShown',
    'PromoText', 'PromoButtonText', 'PwdChangeDisabledNotice', 'CleanupManualDcFlag',
    'CleanupManualRodcFlag', 'CleanupManualDcGroup', 'CleanupActionAuto', 'CleanupActionManual',
    'CleanupKeptInUse', 'CleanupKeptOverdue', 'CleanupKeptAction', 'ServersTitle',
    'WorkstationsTitle', 'NoProblems', 'DnsAdvice', 'DnsAdviceLink', 'MachinePwdNote',
    'PwdPolicyTitle', 'PwdPolicyMachine', 'PwdPolicyMachineOff', 'PwdPolicyUser',
    'PwdPolicyUserNever', 'ReportTitle', 'MetaLine', 'NoRestartOver', 'ScopeComputers', 'ScopeOu',
    'ScopeDomain', 'ScopeMock', 'ScopeMore', 'MailSubject',
    # 2.2.0: installed software.
    'SoftwareOnlyTitle', 'SoftwareOnlyNotice', 'SoftwareInventoryLine', 'SoftwareFindTitle', 'SoftwareFindCount',
    'SoftwareFindNone', 'SoftwareNotCheckedNote', 'SoftwareNotCheckedTitle', 'SoftwareDenyTitle', 'SoftwareDenyFile',
    'SoftwareDenyNone', 'ColSearched', 'ColMachineCount', 'ColMachines', 'ColDenyEntry', 'ColFoundPrograms',
    'SwSkipDead', 'SwSkipNoDns', 'SwSkipOffline', 'SwSkipNoWinRm', 'SwSkipFailed', 'SwSkipOtherHost', 'SwSkipReadError',
    # 2.2.1: found, missing or not checked.
    'SwSkipKerberos', 'SwSkipPartial', 'SwResultFound', 'SwResultMissing', 'SwResultNotChecked', 'ColSwResult', 'ColFoundOn', 'ColMissingOn',
    'SoftwareMissingCount', 'SoftwareUncheckedCount', 'SoftwarePartialNote', 'SoftwareProfilesNote'
)
# 2.0.2: labels that take a value of the run ({Name}, filled when the report is written) besides
# the config keys; any other {Name} in a label is a typo and stops the run.
$script:LabelRuntimePlaceholders = @{ DnsAdvice = @('Count'); PwdPolicyUser = @('UserMaxPwdAgeDays') }
# 2.0.2: labels allowed to be longer than 200 characters.
$script:LabelMaxChars = @{ DnsAdvice = 600; SoftwareOnlyNotice = 400 }
# 2.0.2: tombstoneLifetime when the attribute is not set (the legacy default) and the value
# below which the DC check warns (the default since Windows Server 2003 SP1). Facts of AD,
# passed into the labels as {0} and {1}.
$script:TombstoneDefaultDays = 60
$script:TombstoneRecommendedDays = 180
$script:RequiredStatuses = @(
    'NO_AD_CONTACT_ONLINE', 'NO_AD_CONTACT_UNVERIFIED', 'NO_AD_CONTACT_OFFLINE', 'SECURE_CHANNEL_BROKEN', 'ACCESS_ERROR', 'DNS_MISMATCH', 'TIME_SKEW',
    'GPO_ERROR', 'GPO_STALE', 'NO_WINRM', 'NO_DNS', 'OFFLINE', 'DEAD', 'OK'
)

# --- Worker: DNS, ping and port check. Runs in a runspace, one machine at a time. ---
$script:NetworkWork = {
    param($Item, $Opt)

    $result = [pscustomobject]@{
        Key = $Item.Key; Resolved = $false; DnsError = ''; Ips = @(); Ip = ''; Ping = $false; Port = $false
        PortRetried = $false; PortRescued = $false
    }

    $testPort = {
        param([string]$Address, [int]$TimeoutMs)
        $open = $false
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            $connect = $tcp.BeginConnect($Address, [int]$Opt.WinRmPort, $null, $null)
            if ($connect.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
                $tcp.EndConnect($connect)
                $open = $tcp.Connected
            }
        } catch {
            $open = $false
        } finally {
            $tcp.Close()
        }
        return $open
    }

    $addresses = @()
    try {
        $task = [System.Net.Dns]::GetHostAddressesAsync([string]$Item.DnsName)
        if ($task.Wait([int]$Opt.DnsTimeoutMs)) {
            $addresses = @($task.Result)
        } else {
            $result.DnsError = 'DNS timeout'
        }
    } catch {
        $result.DnsError = 'not resolved in DNS'
    }

    $ips = @($addresses |
        Where-Object { $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork } |
        ForEach-Object { $_.IPAddressToString })

    if ($ips.Count -eq 0) {
        if (-not $result.DnsError) { $result.DnsError = 'no IPv4 address in DNS' }
        return $result
    }

    $result.Resolved = $true
    $result.Ips = $ips
    $result.Ip = $ips[0]

    # A machine may have several A records and only one of them current.
    $pinged = New-Object System.Collections.Generic.List[string]
    foreach ($ip in $ips) {
        $pingOk = $false
        $pinger = New-Object System.Net.NetworkInformation.Ping
        try {
            $reply = $pinger.Send($ip, [int]$Opt.PingTimeoutMs)
            $pingOk = ($reply.Status -eq [System.Net.NetworkInformation.IPStatus]::Success)
        } catch {
            $pingOk = $false
        } finally {
            $pinger.Dispose()
        }

        $portOk = & $testPort $ip ([int]$Opt.PortTimeoutMs)

        if ($pingOk) { $pinged.Add($ip) }
        if ($pingOk -and -not $result.Ping) {
            $result.Ping = $true
            $result.Ip = $ip
        }
        if ($portOk) {
            $result.Port = $true
            $result.Ip = $ip
            break
        }
    }

    # 1.2.0: ping without the port was often a slow link, not a closed port.
    # One more try on the addresses that answered ping; 1.3.1: with PortRetryTimeoutMs.
    if ($result.Ping -and -not $result.Port) {
        $result.PortRetried = $true
        foreach ($ip in $pinged) {
            if (& $testPort $ip ([int]$Opt.PortRetryTimeoutMs)) {
                $result.Port = $true
                $result.PortRescued = $true
                $result.Ip = $ip
                break
            }
        }
    }

    return $result
}

# --- Worker: 1.3.1, the independent check by another path. Read-only: TCP connects to the RPC
# and SMB ports of the address, and the state of the WinRM service through the service control
# manager over RPC (ServiceController: the same on PowerShell 5.1 and 7, where Get-Service has no
# -ComputerName). Nothing is started or changed. 2.0.0: the Win32 error code, not the text. ---
$script:RpcWork = {
    param($Item, $Opt)

    $result = [pscustomobject]@{ Key = $Item.Key; Rpc = $false; Smb = $false; Service = ''; ServiceError = ''; ServiceErrorId = ''; ServiceErrorCode = '' }
    $testPort = {
        param([string]$Address, [int]$Port, [int]$TimeoutMs)
        $open = $false
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            $connect = $tcp.BeginConnect($Address, $Port, $null, $null)
            if ($connect.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
                $tcp.EndConnect($connect)
                $open = $tcp.Connected
            }
        } catch {
            $open = $false
        } finally {
            $tcp.Close()
        }
        return $open
    }
    if (-not $Item.Ip) { return $result }
    $result.Rpc = & $testPort ([string]$Item.Ip) ([int]$Opt.RpcPort) ([int]$Opt.TimeoutMs)
    $result.Smb = & $testPort ([string]$Item.Ip) ([int]$Opt.SmbPort) ([int]$Opt.TimeoutMs)
    if ($result.Rpc -or $result.Smb) {
        try {
            Add-Type -AssemblyName System.ServiceProcess
            $service = [System.ServiceProcess.ServiceController]::new('WinRM', [string]$Item.DnsName)
            try {
                $state = [string]$service.Status
                $start = ''
                try { $start = [string]$service.StartType } catch { $start = '' }
                $result.Service = if ($start) { '{0}, {1}' -f $state, $start } else { $state }
            } finally {
                $service.Dispose()
            }
        } catch {
            $result.ServiceError = $_.Exception.Message
            $result.ServiceErrorId = [string]$_.FullyQualifiedErrorId
            $inner = $_.Exception
            while (($null -ne $inner) -and ($inner -isnot [System.ComponentModel.Win32Exception])) { $inner = $inner.InnerException }
            if ($null -ne $inner) { $result.ServiceErrorCode = [string]$inner.NativeErrorCode }
        }
    }
    return $result
}

# --- Worker: reverse DNS for all addresses of one machine. Runs in a runspace. ---
$script:PtrWork = {
    param($Item, $Opt)

    $names = New-Object System.Collections.Generic.List[string]
    foreach ($ip in @($Item.Ips)) {
        try {
            $task = [System.Net.Dns]::GetHostEntryAsync([string]$ip)
            if ($task.Wait([int]$Opt.DnsTimeoutMs)) {
                $entry = $task.Result
                foreach ($candidate in (@($entry.HostName) + @($entry.Aliases))) {
                    if ($candidate -and $candidate -ne $ip) { $names.Add([string]$candidate) }
                }
            }
        } catch {
            continue
        }
    }

    return [pscustomobject]@{ Key = $Item.Key; Names = @($names) }
}

# --- Worker: RDP certificate for all addresses of one machine. Runs in a runspace. ---
# Read only and no logon: X.224 Connection Request with RDP_NEG_REQ (TLS or CredSSP), then a
# TLS handshake that accepts any certificate, and the connection is closed. No credentials
# are sent, so the target writes no logon event. The certificate subject is the name of the
# machine that holds the address. Each step has its own limit, RdpTimeoutMs.
$script:RdpWork = {
    param($Item, $Opt)

    $items = New-Object System.Collections.Generic.List[object]
    foreach ($ip in @($Item.Ips)) {
        $entry = [pscustomobject]@{ Ip = [string]$ip; Connected = $false; Subject = ''; Error = '' }
        $tcp = New-Object System.Net.Sockets.TcpClient
        $ssl = $null
        try {
            $connect = $tcp.BeginConnect([string]$ip, [int]$Opt.RdpPort, $null, $null)
            if (-not $connect.AsyncWaitHandle.WaitOne([int]$Opt.RdpTimeoutMs, $false)) { throw 'no answer' }
            $tcp.EndConnect($connect)
            $entry.Connected = $true
            $stream = $tcp.GetStream()
            $stream.ReadTimeout = [int]$Opt.RdpTimeoutMs
            $stream.WriteTimeout = [int]$Opt.RdpTimeoutMs

            # TPKT (4) + X.224 CR (7) + RDP_NEG_REQ (8): requested protocols TLS | CredSSP.
            [byte[]]$request = 0x03, 0x00, 0x00, 0x13, 0x0E, 0xE0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x08, 0x00, 0x03, 0x00, 0x00, 0x00
            $stream.Write($request, 0, $request.Length)

            # TPKT header first: its length says how much follows (19 with RDP_NEG_RSP).
            $reply = New-Object byte[] 64
            $read = 0
            $need = 4
            while ($read -lt $need) {
                $n = $stream.Read($reply, $read, $need - $read)
                if ($n -le 0) { throw 'connection closed during RDP negotiation' }
                $read += $n
                if (($read -ge 4) -and ($need -eq 4)) {
                    if ($reply[0] -ne 0x03) { throw 'not an RDP answer' }
                    $need = ([int]$reply[2] * 256) + [int]$reply[3]
                    if (($need -lt 11) -or ($need -gt 64)) { throw 'not an RDP answer' }
                }
            }
            if ($reply[5] -ne 0xD0) { throw 'not an RDP answer' }
            if ($need -lt 19) { throw 'RDP without TLS (standard RDP security)' }
            if ($reply[11] -eq 0x03) { throw ('RDP negotiation failure code {0}' -f $reply[15]) }
            if ($reply[11] -ne 0x02) { throw 'not an RDP answer' }

            # Sync handshake on purpose: the callback is a script block and must run on this
            # thread, which has a runspace. It accepts any certificate: only its name is read.
            $accept = [System.Net.Security.RemoteCertificateValidationCallback] { param($s, $c, $ch, $e) $true }
            $ssl = New-Object System.Net.Security.SslStream($stream, $false, $accept)
            $protocols = [System.Security.Authentication.SslProtocols]'Tls, Tls11, Tls12'
            $ssl.AuthenticateAsClient([string]$ip, $null, $protocols, $false)
            if ($null -eq $ssl.RemoteCertificate) { throw 'no certificate' }
            $entry.Subject = [string]$ssl.RemoteCertificate.Subject
        } catch {
            $message = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
            $entry.Error = ([string]$message -replace '[\x00-\x1F\x7F]+', ' ').Trim()
            if (-not $entry.Error) { $entry.Error = 'RDP check failed' }
        } finally {
            if ($ssl) { $ssl.Dispose() }
            $tcp.Close()
        }
        $items.Add($entry)
    }
    return [pscustomobject]@{ Key = $Item.Key; Items = $items.ToArray() }
}

# --- TCP port check to a list of hosts. Runs here for "from this machine" and through
# Invoke-Command on each DC. Read only. Flat text for remoting: host 0x1F 1/0, joined by 0x1E. ---
$script:DcPortCheck = {
    param([string[]]$Targets, [int]$Port, [int]$TimeoutMs)
    $records = @()
    foreach ($target in $Targets) {
        $open = $false
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            $connect = $tcp.BeginConnect($target, $Port, $null, $null)
            if ($connect.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
                $tcp.EndConnect($connect)
                $open = $tcp.Connected
            }
        } catch {
            $open = $false
        } finally {
            $tcp.Close()
        }
        $records += ('{0}{1}{2}' -f $target, [char]0x1F, $(if ($open) { '1' } else { '0' }))
    }
    # 1.2.1: minutes since the last boot of this DC, by its own clock. Read only.
    $bootMinutes = $null
    $bootError = ''
    try {
        $boot = (Get-CimInstance -ClassName Win32_OperatingSystem -Property LastBootUpTime).LastBootUpTime
        if ($null -ne $boot) { $bootMinutes = [math]::Round(((Get-Date) - $boot).TotalMinutes, 0) } else { $bootError = 'no LastBootUpTime' }
    } catch {
        $bootError = $_.Exception.Message
    }
    New-Object PSObject -Property @{
        Hostname = $env:COMPUTERNAME; PortsText = ($records -join [string][char]0x1E)
        BootMinutes = $bootMinutes; BootError = $bootError
    }
}

# --- Remote check. Read-only. Stays compatible with older PowerShell on the targets. ---
$script:RemoteCheck = {
    param(
        [string]$LogName,
        [int[]]$SuccessIds,
        [int[]]$ErrorLevels,
        [int[]]$WarningLevels,
        [int]$ScanHours,
        [int]$MaxEvents,
        [string]$NtpServer,
        [int]$NtpPort,
        [int]$NtpTimeoutMs,
        [string]$Domain,
        [int]$ReadEvents,
        [int[]]$MarkerIds,
        [int]$WindowSec,
        # 2.2.0: the installed software, read in this same session. SoftwareMode 0: not read;
        # 1: every program (-Inventory); 2: only the names that match one of SoftwareLike (-like
        # patterns made by the admin side, which checks every match again). SoftwareOnly: nothing
        # else is read (-SoftwareOnly). SoftwareMax: at most so many programs (0 = no limit).
        # SoftwareEntries: only for the mock data and the tests, ready entries instead of the registry.
        [int]$SoftwareMode = 0,
        [string[]]$SoftwareLike = @(),
        [bool]$SoftwareOnly = $false,
        [int]$SoftwareMax = 0,
        [object[]]$SoftwareEntries = $null
    )

    $ErrorActionPreference = 'Stop'

    $out = @{
        Hostname       = $env:COMPUTERNAME
        LastSuccessUtc = $null
        EventsText     = ''
        SuccessText    = ''
        MarkersText    = ''
        LogError       = ''
        LogErrorCode   = ''
        LogFullRead    = $false
        NltestExit     = $null
        NltestOutput   = ''
        NltestError    = ''
        OffsetSec      = $null
        ClockError     = ''
        ClockErrorCode = ''
        AwakeMinutes   = $null
        AwakeSource    = ''
        AwakeError     = ''
        BootMinutes    = $null
        GpoDc          = ''
        GpoDcSource    = ''
        GpoDcError     = ''
        GpoRegistryUtc = $null
        GpoRegistryStatus = $null
        GpoRegistryError = ''
        GpoStateDc     = ''
        SoftwareRead   = $false
        SoftwareText   = ''
        SoftwareError  = ''
        SoftwareNotes  = ''
        SoftwareCount  = 0
        SoftwareTotal  = 0
        SoftwareTruncated = $false
        SoftwareMs     = 0
    }

    # 2.2.0: the installed software, from the Uninstall keys of the registry only (read only).
    # Never the WMI class of the Windows Installer products: it is slow and makes Windows
    # Installer check and repair every MSI program.
    # Machine: HKLM, 64 and 32 bit (WOW6432Node). User: the Uninstall key of every user profile
    # loaded now (HKEY_USERS\<SID>), with the account name. Left out: no DisplayName,
    # SystemComponent 1, updates (ParentKeyName, ReleaseType Update/Hotfix, KB numbers).
    # Flat text: records split by 0x1E, fields by 0x1F: scope (M or U), account, name, version,
    # publisher, install date, install location. Control characters in a value become spaces.
    if ($SoftwareMode -gt 0) {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $entries = New-Object System.Collections.Generic.List[object]
            $notes = New-Object System.Collections.Generic.List[string]
            if ($null -ne $SoftwareEntries) {
                foreach ($entry in $SoftwareEntries) { $entries.Add($entry) }
            } else {
                $sources = New-Object System.Collections.Generic.List[object]
                # Required: every Windows has this key (the second one: every 64-bit Windows). When it
                # is not there the software was not read in full, and that is said in the notes.
                $sources.Add(@{ Path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'M'; Account = ''; Required = $true })
                $sources.Add(@{ Path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'; Scope = 'M'; Account = ''; Required = [Environment]::Is64BitOperatingSystem })
                # Only the names of the loaded hives: opening every subkey of HKEY_USERS can be refused.
                foreach ($sid in @([Microsoft.Win32.Registry]::Users.GetSubKeyNames())) {
                    if ($sid -notmatch '^S-1-(5-21|12-1)(-\d+)+$') { continue }
                    $account = $sid
                    try {
                        $account = [string](New-Object System.Security.Principal.SecurityIdentifier($sid)).Translate([System.Security.Principal.NTAccount]).Value
                    } catch {
                        $account = $sid
                    }
                    $sources.Add(@{ Path = ('Registry::HKEY_USERS\{0}\Software\Microsoft\Windows\CurrentVersion\Uninstall' -f $sid); Scope = 'U'; Account = $account; Required = $false })
                }
                foreach ($source in $sources) {
                    if (-not (Test-Path -LiteralPath $source.Path)) {
                        if ($source.Required) { $notes.Add(('{0}: key not found' -f $source.Path)) }
                        continue
                    }
                    $readErrors = $null
                    $keys = @(Get-ChildItem -LiteralPath $source.Path -ErrorAction SilentlyContinue -ErrorVariable readErrors)
                    if (@($readErrors).Count -gt 0) { $notes.Add(('{0}: {1}' -f $source.Path, @($readErrors)[0].Exception.Message)) }
                    foreach ($key in $keys) {
                        $entries.Add(@{
                            Scope = $source.Scope; Account = $source.Account; KeyName = [string]$key.PSChildName
                            DisplayName = $key.GetValue('DisplayName'); DisplayVersion = $key.GetValue('DisplayVersion')
                            Publisher = $key.GetValue('Publisher'); InstallDate = $key.GetValue('InstallDate')
                            InstallLocation = $key.GetValue('InstallLocation'); SystemComponent = $key.GetValue('SystemComponent')
                            ParentKeyName = $key.GetValue('ParentKeyName'); ReleaseType = $key.GetValue('ReleaseType')
                        })
                    }
                }
            }
            $clean = {
                param($Value, [int]$Max)
                if ($null -eq $Value) { return '' }
                $text = ([string]$Value -replace '[\x00-\x1F\x7F]+', ' ').Trim()
                if ($text.Length -gt $Max) { $text = $text.Substring(0, $Max) }
                return $text
            }
            $seen = @{}
            $records = New-Object System.Collections.Generic.List[object]
            $total = 0
            foreach ($entry in $entries) {
                $name = & $clean $entry.DisplayName 256
                if (-not $name) { continue }
                $system = $entry.SystemComponent
                if (($null -ne $system) -and ("$system" -eq '1')) { continue }
                if (& $clean $entry.ParentKeyName 256) { continue }
                if ((& $clean $entry.ReleaseType 64) -match '^(Update|Security Update|Hotfix)$') { continue }
                if (($name -match '\bKB\d{6,8}\b') -or ([string]$entry.KeyName -match '^KB\d{6,8}\b')) { continue }
                $scope = if ([string]$entry.Scope -eq 'U') { 'U' } else { 'M' }
                $record = New-Object PSObject -Property @{
                    Scope = $scope; Account = $(if ($scope -eq 'U') { & $clean $entry.Account 256 } else { '' }); Name = $name
                    Version = & $clean $entry.DisplayVersion 64; Publisher = & $clean $entry.Publisher 256
                    Date = & $clean $entry.InstallDate 32; Location = & $clean $entry.InstallLocation 260
                }
                # The same program in the 64 and the 32 bit key is one program.
                $same = ($record.Scope, $record.Account, $record.Name, $record.Version, $record.Publisher) -join [string][char]0x1F
                $same = $same.ToLowerInvariant()
                if ($seen.ContainsKey($same)) { continue }
                $seen[$same] = $true
                $total++
                if ($SoftwareMode -eq 2) {
                    $hit = $false
                    foreach ($pattern in $SoftwareLike) { if ($name -like $pattern) { $hit = $true; break } }
                    if (-not $hit) { continue }
                }
                $records.Add($record)
            }
            $sorted = @($records | Sort-Object -Property Scope, Account, Name, Version)
            if (($SoftwareMax -gt 0) -and ($sorted.Count -gt $SoftwareMax)) {
                $sorted = @($sorted[0..($SoftwareMax - 1)])
                $out.SoftwareTruncated = $true
            }
            $lines = New-Object System.Collections.Generic.List[string]
            foreach ($record in $sorted) {
                $lines.Add((($record.Scope, $record.Account, $record.Name, $record.Version, $record.Publisher, $record.Date, $record.Location) -join [string][char]0x1F))
            }
            $out.SoftwareText = $lines.ToArray() -join [string][char]0x1E
            $out.SoftwareCount = $sorted.Count
            $out.SoftwareTotal = $total
            $noteText = (($notes.ToArray() -join ' | ') -replace '[\x00-\x1F\x7F]+', ' ').Trim()
            if ($noteText.Length -gt 1000) { $noteText = $noteText.Substring(0, 1000) }
            $out.SoftwareNotes = $noteText
            $out.SoftwareRead = $true
        } catch {
            $out.SoftwareError = $_.Exception.Message
        }
        $out.SoftwareMs = [long]$watch.ElapsedMilliseconds
    }
    # 2.2.0 (-SoftwareOnly): nothing else is read on the machine.
    if ($SoftwareOnly) { return (New-Object PSObject -Property $out) }

    # The DC of the last computer policy run. Registry value first (HKLM, read only), then
    # the newest GroupPolicy event 5308, whose first property is the DC name in any language.
    try {
        $historyKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\History'
        $dcName = $null
        try { $dcName = (Get-ItemProperty -LiteralPath $historyKey -Name 'DCName').DCName } catch { $dcName = $null }
        if ($dcName) {
            $out.GpoDc = [string]$dcName
            $out.GpoDcSource = 'registry'
        }
    } catch {
        $out.GpoDcError = $_.Exception.Message
    }

    # Minutes since the machine last started or woke up, all from its own clock, so clock
    # skew does not matter. Start: LastBootUpTime. Wake: System log, Power-Troubleshooter
    # event 1. The later one counts. Read only.
    try {
        $boot = $null
        try { $boot = (Get-CimInstance -ClassName Win32_OperatingSystem -Property LastBootUpTime).LastBootUpTime } catch { $boot = $null }
        $wake = $null
        try {
            $wake = (Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1 } -MaxEvents 1).TimeCreated
        } catch {
            $wake = $null
        }
        # 1.2.1: minutes since the last boot alone, for LastBoot and UptimeDays.
        if ($null -ne $boot) { $out.BootMinutes = [math]::Round(((Get-Date) - $boot).TotalMinutes, 0) }
        $since = $boot
        $out.AwakeSource = 'boot'
        if (($null -ne $wake) -and (($null -eq $boot) -or ($wake -gt $boot))) {
            $since = $wake
            $out.AwakeSource = 'wake'
        }
        if ($null -eq $since) {
            $out.AwakeSource = ''
            $out.AwakeError = 'no boot or wake time'
        } else {
            $out.AwakeMinutes = [math]::Round(((Get-Date) - $since).TotalMinutes, 0)
        }
    } catch {
        $out.AwakeSource = ''
        $out.AwakeError = $_.Exception.Message
    }

    # 1.3.2: the GroupPolicy log is read once, newest first, with -LogName and -MaxEvents, and
    # sorted here in memory. -FilterHashtable with an array of IDs returned "No events found" on
    # one machine while -LogName with Where-Object found the events, so no FilterHashtable on this log.
    # All event times come from the target's own clock, so clock skew cannot reorder them.
    # Flat text on purpose: nested objects may arrive as strings over remoting. Records are split
    # by 0x1E and fields by 0x1F.
    # - SuccessText: UTC ticks, id of every success event (8000/8004/8006) in the read.
    # - MarkersText: UTC ticks, id, code of the events in MarkerIds (7326, 7320, 7017) within
    #   WindowSec of a success event: they tell an empty run from a real one.
    # - EventsText: UTC ticks, level, id, code, message of the problems in the last ScanHours.
    # The code is the ErrorCode of the event data (as 0x..., language independent), else the
    # first 0x... in the message, else empty.
    $getCode = {
        param($LogEvent, [string]$Message)
        try {
            $xml = [xml]$LogEvent.ToXml()
            foreach ($data in @($xml.GetElementsByTagName('Data'))) {
                if ($data.GetAttribute('Name') -ne 'ErrorCode') { continue }
                $raw = ([string]$data.InnerText).Trim()
                $number = [uint32]0
                if ($raw -match '^0[xX]([0-9A-Fa-f]{1,8})$') { $number = [Convert]::ToUInt32($Matches[1], 16) }
                elseif (-not [uint32]::TryParse($raw, [ref]$number)) { continue }
                if ($number -ne 0) { return ('0x{0:X}' -f $number) }
                return ''
            }
        } catch { }
        if ($Message) {
            $hex = [regex]::Match($Message, '\b0[xX]([0-9A-Fa-f]{1,8})\b')
            if ($hex.Success) { return ('0x{0:X}' -f [Convert]::ToUInt32($hex.Groups[1].Value, 16)) }
        }
        return ''
    }
    $gpEvents = @()
    try {
        $gpEvents = @(Get-WinEvent -LogName $LogName -MaxEvents $ReadEvents)
        # No success event among the newest ReadEvents (a busy log, or no run for days): the
        # whole log once, so an older success is not missed. Only for such machines.
        if ($gpEvents.Count -ge $ReadEvents) {
            $hasSuccess = $false
            foreach ($logEvent in $gpEvents) { if ($SuccessIds -contains [int]$logEvent.Id) { $hasSuccess = $true; break } }
            if (-not $hasSuccess) {
                $gpEvents = @(Get-WinEvent -LogName $LogName)
                $out.LogFullRead = $true
            }
        }
    } catch {
        if ($_.FullyQualifiedErrorId -notmatch 'NoMatchingEventsFound') {
            $out.LogError = $_.Exception.Message
            $out.LogErrorCode = '0x{0:X8}' -f $_.Exception.HResult
            if ($_.Exception.InnerException) { $out.LogErrorCode += (' 0x{0:X8}' -f $_.Exception.InnerException.HResult) }
        }
    }
    if (-not $out.LogError) {
        try {
            $startTicks = (Get-Date).AddHours(-$ScanHours).ToUniversalTime().Ticks
            $levels = @($ErrorLevels) + @($WarningLevels)
            $successTicks = New-Object System.Collections.Generic.List[long]
            $successRecords = New-Object System.Collections.Generic.List[string]
            $markerEvents = New-Object System.Collections.Generic.List[object]
            $problemRecords = New-Object System.Collections.Generic.List[string]
            foreach ($logEvent in $gpEvents) {
                $id = [int]$logEvent.Id
                $ticks = $logEvent.TimeCreated.ToUniversalTime().Ticks
                if ($SuccessIds -contains $id) {
                    $successTicks.Add($ticks)
                    $successRecords.Add(('{0}{1}{2}' -f $ticks, [char]0x1F, $id))
                    if ($null -eq $out.LastSuccessUtc) { $out.LastSuccessUtc = $logEvent.TimeCreated.ToUniversalTime() }
                    continue
                }
                if ($MarkerIds -contains $id) { $markerEvents.Add($logEvent) }
                if (($ticks -ge $startTicks) -and ($problemRecords.Count -lt $MaxEvents) -and ($levels -contains [int]$logEvent.Level)) {
                    $text = ([string]$logEvent.Message -replace '[\x00-\x1F\x7F]+', ' ').Trim()
                    $code = & $getCode $logEvent $text
                    if ($text.Length -gt 120) { $text = $text.Substring(0, 120) }
                    $problemRecords.Add(('{0}{1}{2}{1}{3}{1}{4}{1}{5}' -f $ticks, [char]0x1F, [int]$logEvent.Level, $id, $code, $text))
                }
            }
            $window = [long]$WindowSec * 10000000
            $markerRecords = New-Object System.Collections.Generic.List[string]
            foreach ($logEvent in $markerEvents) {
                $ticks = $logEvent.TimeCreated.ToUniversalTime().Ticks
                $near = $false
                foreach ($successTick in $successTicks) {
                    if ([math]::Abs($successTick - $ticks) -le $window) { $near = $true; break }
                }
                if (-not $near) { continue }
                $code = & $getCode $logEvent ''
                $markerRecords.Add(('{0}{1}{2}{1}{3}' -f $ticks, [char]0x1F, [int]$logEvent.Id, $code))
            }
            $out.SuccessText = $successRecords -join [string][char]0x1E
            $out.MarkersText = $markerRecords -join [string][char]0x1E
            $out.EventsText = $problemRecords -join [string][char]0x1E
        } catch {
            $out.LogError = $_.Exception.Message
        }
    }

    # 1.3.1, read always from 1.3.2: the end of the last computer policy run from the registry,
    # the time gpresult shows. FILETIME in UTC, split in two DWORDs that PowerShell reads as
    # signed Int32. Status 0 is a success. The admin side uses it only without a real success
    # run in the log. 1.3.2: also DCName of Group Policy\State\Machine. Read only.
    try {
        $stateKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\State\Machine\Extension-List\{00000000-0000-0000-0000-000000000000}'
        $state = Get-ItemProperty -LiteralPath $stateKey
        if (($null -eq $state.EndTimeHi) -or ($null -eq $state.EndTimeLo)) { throw 'no EndTimeHi or EndTimeLo' }
        $high = ([int64]$state.EndTimeHi) -band [int64]4294967295
        $low = ([int64]$state.EndTimeLo) -band [int64]4294967295
        $fileTime = $high * [int64]4294967296 + $low
        if ($fileTime -le 0) { throw 'EndTime is zero' }
        $out.GpoRegistryUtc = [datetime]::FromFileTimeUtc($fileTime)
        if ($null -ne $state.Status) { $out.GpoRegistryStatus = ([int64]$state.Status) -band [int64]4294967295 }
    } catch {
        $out.GpoRegistryError = $_.Exception.Message
    }
    # 1.3.2: without DCName in the history, the newest event 5308 of the same read of the log.
    if ((-not $out.GpoDc) -and (-not $out.GpoDcError)) {
        try {
            $dcEvent = $null
            foreach ($logEvent in $gpEvents) { if ([int]$logEvent.Id -eq 5308) { $dcEvent = $logEvent; break } }
            if (($null -ne $dcEvent) -and (@($dcEvent.Properties).Count -gt 0) -and $dcEvent.Properties[0].Value) {
                $out.GpoDc = [string]$dcEvent.Properties[0].Value
                $out.GpoDcSource = 'event'
            } else {
                $out.GpoDcError = 'no DCName in the Group Policy history and no event 5308'
            }
        } catch {
            $out.GpoDcError = $_.Exception.Message
        }
    }
    $stateDc = $null
    try { $stateDc = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Group Policy\State\Machine' -Name 'DCName').DCName } catch { $stateDc = $null }
    if ($stateDc) { $out.GpoStateDc = [string]$stateDc }

    # nltest /sc_query only reports the NetLogon channel state. Never /sc_verify or /sc_reset:
    # those can remove and rebuild the channel. Test-ComputerSecureChannel is not used: in a
    # remote session it returned False on machines where the channel works.
    # Raw output only, records split by 0x1E; the admin side reads it without the text labels.
    try {
        $exe = Join-Path $env:SystemRoot 'System32\nltest.exe'
        if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { throw 'nltest.exe not found' }
        if (-not $Domain) { throw 'no domain name' }
        $previous = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'     # stderr of a native command must not throw
        try {
            $raw = @(& $exe ('/sc_query:' + $Domain) 2>&1)
            $out.NltestExit = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $previous
        }
        $lines = @($raw | ForEach-Object { ([string]$_ -replace '[\x00-\x1F\x7F]+', ' ').Trim() } | Where-Object { $_ })
        $text = $lines -join [string][char]0x1E
        if ($text.Length -gt 2000) { $text = $text.Substring(0, 2000) }
        $out.NltestOutput = $text
    } catch {
        $out.NltestError = $_.Exception.Message
    }

    # One SNTP query to the DC. Needs no credentials, so it avoids the double-hop problem.
    $udp = $null
    try {
        if (-not $NtpServer) { $out.ClockErrorCode = 'NoDc'; throw 'no reference DC' }
        $udp = New-Object System.Net.Sockets.UdpClient
        $udp.Client.ReceiveTimeout = $NtpTimeoutMs
        $udp.Connect($NtpServer, $NtpPort)

        $request = New-Object byte[] 48
        $request[0] = 0x23                                  # LI 0, version 4, client mode
        $token = [guid]::NewGuid().ToByteArray()
        [Array]::Copy($token, 0, $request, 40, 8)           # Echoed back by the server

        $t1 = [datetime]::UtcNow
        [void]$udp.Send($request, $request.Length)
        $peer = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
        $reply = $udp.Receive([ref]$peer)
        $t4 = [datetime]::UtcNow

        if ($reply.Length -lt 48) { $out.ClockErrorCode = 'Reply'; throw 'short NTP reply' }
        if (($reply[0] -band 0x07) -ne 4) { $out.ClockErrorCode = 'Reply'; throw 'unexpected NTP mode' }
        if (($reply[0] -band 0xC0) -eq 0xC0) { $out.ClockErrorCode = 'Unsync'; throw 'DC clock is not synchronized' }
        if ($reply[1] -eq 0) { $out.ClockErrorCode = 'Reply'; throw 'NTP request rejected' }
        for ($i = 0; $i -lt 8; $i++) {
            if ($reply[24 + $i] -ne $token[$i]) { $out.ClockErrorCode = 'Reply'; throw 'NTP reply does not match the request' }
        }

        $epoch = New-Object datetime 1900, 1, 1, 0, 0, 0, ([System.DateTimeKind]::Utc)
        $stamps = @()
        foreach ($offset in 32, 40) {
            $seconds = 0.0
            $fraction = 0.0
            for ($i = 0; $i -lt 4; $i++) {
                $seconds = ($seconds * 256) + $reply[$offset + $i]
                $fraction = ($fraction * 256) + $reply[$offset + 4 + $i]
            }
            $stamps += $epoch.AddSeconds($seconds + ($fraction / 4294967296.0))
        }

        # Positive result: this machine's clock is ahead of the DC.
        $serverAhead = ((($stamps[0] - $t1).TotalSeconds) + (($stamps[1] - $t4).TotalSeconds)) / 2
        $out.OffsetSec = [math]::Round(-$serverAhead, 1)
    } catch {
        $out.ClockError = $_.Exception.Message
        # 2.0.0: the socket error code (10060 no answer, 10054 port closed) for Reason.
        $socketError = $_.Exception
        while (($null -ne $socketError) -and ($socketError -isnot [System.Net.Sockets.SocketException])) { $socketError = $socketError.InnerException }
        if ($null -ne $socketError) { $out.ClockErrorCode = [string]$socketError.ErrorCode }
    } finally {
        if ($udp) { $udp.Close() }
    }

    New-Object PSObject -Property $out
}

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($script:LogFile) {
        try {
            Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
        } catch {
            Write-Warning 'Could not write to the log file.'
        }
    }
    switch ($Level) {
        'ERROR' { Write-Host $line -ForegroundColor Red }
        'WARN' { Write-Host $line -ForegroundColor Yellow }
        default { Write-Host $line }
    }
}

function Get-SingleLine {
    param([AllowNull()][object]$Text, [int]$MaxChars = 0)
    if ($null -eq $Text) { return '' }
    $clean = (([string]$Text) -replace '[\x00-\x1F\x7F]+', ' ').Trim()
    if (($MaxChars -gt 0) -and ($clean.Length -gt $MaxChars)) {
        $clean = $clean.Substring(0, $MaxChars)
    }
    return $clean
}

function Get-NameListText {
    # Short list for the log, the report header and the mail: the first Max names only.
    # 2.1.0: MoreFormat is the label ScopeMore for the reports; the log keeps the English one.
    param(
        [AllowEmptyCollection()][string[]]$Names,
        [Parameter(Mandatory = $true)][int]$Max,
        [string]$MoreFormat = '{0} ... and {1} more'
    )
    $list = @($Names)
    if ($list.Count -le $Max) { return ($list -join ', ') }
    return (Format-LabelText -Text $MoreFormat -Values @((($list[0..($Max - 1)]) -join ', '), [string]($list.Count - $Max)))
}

function Format-LabelText {
    # 2.1.0: {0}, {1} ... of a label take Values in one pass, so a value that holds "{1}" (names
    # and paths come from AD and the disk) is never replaced again. Other text stays as it is.
    param([AllowEmptyString()][string]$Text, [AllowEmptyCollection()][string[]]$Values = @())
    $evaluator = {
        param($Match)
        $index = [int]$Match.Groups[1].Value
        if ($index -lt $Values.Count) { return [string]$Values[$index] }
        return $Match.Value
    }.GetNewClosure()
    return [regex]::Replace($Text, '\{([0-9])\}', [System.Text.RegularExpressions.MatchEvaluator]$evaluator)
}

function Get-SafeSubPath {
    # Fails closed on anything that could leave the script folder.
    param([string]$Root, [string]$Relative, [string]$Setting)
    if (-not $Relative -or [System.IO.Path]::IsPathRooted($Relative) -or ($Relative -match '\.\.')) {
        throw "Config setting $Setting must be a relative path inside the script folder."
    }
    return (Join-Path $Root $Relative)
}

function Import-HealthConfig {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Config file not found: $Path"
    }
    $cfg = Import-PowerShellDataFile -LiteralPath $Path

    $required = @(
        'DomainFqdn', 'AdPageSize', 'ExcludedPrimaryGroupIds', 'ExcludedDnPatterns', 'PwdDays', 'DeadDays',
        'GpoStaleHours', 'GpoErrorHours', 'TimeOffsetWarnSec', 'TimeOffsetFailSec', 'GpoLogName',
        'GpoSuccessEventIds', 'GpoIgnoredEventIds', 'GpoUserEventIds', 'GpoUserMessagePattern', 'SecureChannelBrokenCodes', 'DuplicateSpnClasses', 'GpoErrorLevels', 'GpoWarningLevels', 'GpoScanMaxEvents',
        'GpoErrorMaxItems', 'GpoErrorMaxChars', 'NetworkThreads', 'NetworkStageTimeoutSec',
        'DnsTimeoutMs', 'PingTimeoutMs', 'PortTimeoutMs', 'WinRmPort', 'ThrottleLimit',
        'RemoteOpenTimeoutSec', 'RemoteOperationTimeoutSec', 'RemoteBatchTimeoutSec', 'MachineTimeoutSec',
        'PortRetryTimeoutMs', 'RetryThrottleLimit', 'RetryOpenTimeoutSec', 'RetryMachineTimeoutSec',
        'RpcPort', 'SmbPort', 'RpcStageTimeoutSec',
        'RemoteErrorSamples', 'RemoteErrorMaxChars', 'NtpPort', 'NtpTimeoutMs', 'ReportDir', 'LogDir', 'ReportFilePrefix', 'DetailsMaxChars', 'ScopeMaxNames', 'CsvDelimiter',
        'DisableQuickEdit', 'ActionStatuses', 'ActionsFile', 'ConsoleMaxPerStatus', 'CleanupDays',
        'CleanupRecentLogonDays', 'CleanupWaitDays', 'CleanupKeepWords', 'CleanupManualNamePatterns', 'CleanupClusterWords', 'CleanupClusterSpnClasses',
        'GpoGraceMinutes', 'ExcludedNames', 'ConsoleReasonMaxChars',
        'RdpPort', 'RdpTimeoutMs', 'LdapPort', 'DcCheckFromDcs', 'DcCheckTimeoutSec', 'UptimeWarnDays',
        'GpoLogReadEvents', 'GpoCycleWindowSec', 'GpoEmptyCycleEventIds', 'GpoEmptyCycleCodeEventIds', 'GpoEmptyCycleCodes',
        'GpoCodeEventIds', 'GpoRegistryMatchSec', 'MachinePasswordAgeDays', 'HourOffsetToleranceSec', 'LogonSyncDays',
        'StatusOrder', 'StatusColors', 'SmtpPort', 'MailRetries',
        'SubnetAlertMinCount', 'SubnetAlertMinPercent', 'ShowPromo', 'PromoUrl', 'Language',
        'GpoBootPatternMinCount', 'GpoBootPatternHours'
    )
    foreach ($key in $required) {
        if (-not $cfg.ContainsKey($key)) { throw "Config setting is missing: $key" }
    }
    if ($cfg.DisableQuickEdit -isnot [bool]) {
        throw 'DisableQuickEdit must be $true or $false.'
    }
    if ($cfg.DcCheckFromDcs -isnot [bool]) {
        throw 'DcCheckFromDcs must be $true or $false.'
    }
    # 2.0.0 (stage 5): the promo card at the end of the HTML reports. ShowPromo $false: no card at all.
    if ($cfg.ShowPromo -isnot [bool]) {
        throw 'ShowPromo must be $true or $false.'
    }
    # An https address without spaces, quotes or angle brackets (it goes into an HTML attribute,
    # encoded as well).
    if ([string]$cfg.PromoUrl -notmatch '^https://[A-Za-z0-9.-]+(/[A-Za-z0-9/._~%?&=+-]*)?$') {
        throw 'PromoUrl must be an https address (letters, digits and / . _ ~ % ? & = + - only).'
    }
    # 2.1.0: the language of the reports. 'auto' takes it from the Windows display language (the
    # "auto" map of actions.json); a code must be one of the languages of actions.json, which
    # Import-ActionTexts checks.
    if (($cfg.Language -isnot [string]) -or ($cfg.Language -cnotmatch '^(auto|[a-z]{2,3})$')) {
        throw "Language must be 'auto' or a language code of actions.json in small letters, such as 'bg' or 'en'."
    }

    $positive = @(
        'AdPageSize', 'DeadDays', 'GpoStaleHours', 'GpoErrorHours', 'TimeOffsetWarnSec', 'TimeOffsetFailSec',
        'GpoScanMaxEvents', 'GpoErrorMaxItems', 'GpoErrorMaxChars', 'NetworkThreads',
        'NetworkStageTimeoutSec', 'DnsTimeoutMs', 'PingTimeoutMs', 'PortTimeoutMs', 'WinRmPort',
        'ThrottleLimit', 'RemoteOpenTimeoutSec', 'RemoteOperationTimeoutSec', 'RemoteBatchTimeoutSec', 'MachineTimeoutSec',
        'PortRetryTimeoutMs', 'RetryThrottleLimit', 'RetryOpenTimeoutSec', 'RetryMachineTimeoutSec',
        'RpcPort', 'SmbPort', 'RpcStageTimeoutSec',
        'RemoteErrorSamples', 'RemoteErrorMaxChars', 'NtpPort', 'NtpTimeoutMs', 'DetailsMaxChars', 'ScopeMaxNames', 'SmtpPort', 'MailRetries',
        'ConsoleMaxPerStatus', 'CleanupDays', 'GpoGraceMinutes', 'ConsoleReasonMaxChars',
        'RdpPort', 'RdpTimeoutMs', 'LdapPort', 'DcCheckTimeoutSec', 'UptimeWarnDays',
        'GpoLogReadEvents', 'GpoCycleWindowSec', 'GpoRegistryMatchSec', 'HourOffsetToleranceSec', 'LogonSyncDays',
        'CleanupRecentLogonDays', 'CleanupWaitDays', 'SubnetAlertMinCount', 'SubnetAlertMinPercent',
        'GpoBootPatternMinCount', 'GpoBootPatternHours'
    )
    foreach ($key in $positive) {
        if (($cfg[$key] -isnot [int]) -or ($cfg[$key] -le 0)) {
            throw "Config setting must be a positive integer: $key"
        }
    }

    if ($cfg.SubnetAlertMinPercent -gt 100) { throw 'SubnetAlertMinPercent must be from 1 to 100.' }
    foreach ($key in 'GpoSuccessEventIds', 'SecureChannelBrokenCodes') {
        $values = @($cfg[$key])
        if ($values.Count -eq 0) { throw "$key must list at least one value." }
        foreach ($value in $values) {
            if (($value -isnot [int]) -or ($value -le 0)) { throw "$key must contain only positive integers." }
        }
    }
    # 1.2.2: may be empty. A success ID here would hide every success, so that is refused.
    foreach ($value in @($cfg.GpoIgnoredEventIds)) {
        if (($value -isnot [int]) -or ($value -le 0)) { throw 'GpoIgnoredEventIds must contain only positive integers.' }
        if (@($cfg.GpoSuccessEventIds) -contains $value) { throw "GpoIgnoredEventIds must not contain a success ID ($value)." }
    }
    # 2.0.1: errors of the user policy processing are a note, never GPO_ERROR. The
    # IDs may be empty, never a success ID; the pattern (on the event text) may be empty.
    foreach ($value in @($cfg.GpoUserEventIds)) {
        if (($value -isnot [int]) -or ($value -le 0)) { throw 'GpoUserEventIds must contain only positive integers.' }
        if (@($cfg.GpoSuccessEventIds) -contains $value) { throw "GpoUserEventIds must not contain a success ID ($value)." }
    }
    if ($cfg.GpoUserMessagePattern -isnot [string]) { throw 'GpoUserMessagePattern must be a string (may be empty).' }
    if ($cfg.GpoUserMessagePattern -notmatch '^[\x20-\x7E]{0,200}$') { throw 'GpoUserMessagePattern must be printable ASCII, up to 200 characters.' }
    if ($cfg.GpoUserMessagePattern) {
        try { [void][regex]::new([string]$cfg.GpoUserMessagePattern) } catch { throw 'GpoUserMessagePattern is not a valid regular expression.' }
    }
    # 1.3.2: empty runs and error codes. Positive integers, and never a success ID: that would
    # turn every success into an empty run. The lists may be empty (the check is then off).
    foreach ($key in 'GpoEmptyCycleEventIds', 'GpoEmptyCycleCodeEventIds', 'GpoEmptyCycleCodes', 'GpoCodeEventIds') {
        foreach ($value in @($cfg[$key])) {
            if (($value -isnot [int]) -or ($value -le 0)) { throw "$key must contain only positive integers." }
            if (($key -ne 'GpoEmptyCycleCodes') -and (@($cfg.GpoSuccessEventIds) -contains $value)) { throw "$key must not contain a success ID ($value)." }
        }
    }
    if ($cfg.GpoLogReadEvents -lt $cfg.GpoScanMaxEvents) {
        throw 'GpoLogReadEvents must not be less than GpoScanMaxEvents.'
    }
    $classes = @($cfg.DuplicateSpnClasses)
    if ($classes.Count -eq 0) { throw 'DuplicateSpnClasses must list at least one service class.' }
    foreach ($class in $classes) {
        if ([string]$class -notmatch '^[A-Za-z][A-Za-z0-9-]{0,30}$') { throw 'DuplicateSpnClasses must contain only service class names such as HOST.' }
    }
    foreach ($pattern in @($cfg.ExcludedNames)) {
        if ([string]$pattern -notmatch '^[A-Za-z0-9_*?-]{1,64}$') {
            throw 'ExcludedNames must contain only name patterns with letters, digits, _, -, * and ?.'
        }
    }
    if ($cfg.MachineTimeoutSec -gt $cfg.RemoteBatchTimeoutSec) {
        throw 'MachineTimeoutSec must not be greater than RemoteBatchTimeoutSec.'
    }
    if ($cfg.RetryMachineTimeoutSec -gt $cfg.RemoteBatchTimeoutSec) {
        throw 'RetryMachineTimeoutSec must not be greater than RemoteBatchTimeoutSec.'
    }
    # 2.0.0: 0 = machine password age + 5 (Resolve-MachinePasswordAge), else fixed days.
    if (($cfg.PwdDays -isnot [int]) -or ($cfg.PwdDays -lt 0) -or ($cfg.PwdDays -gt 9999)) {
        throw 'PwdDays must be 0 (machine password age + 5) or an integer from 1 to 9999.'
    }
    # 2.0.0: 0 = read from the domain member policy (Resolve-MachinePasswordAge), else fixed days.
    if (($cfg.MachinePasswordAgeDays -isnot [int]) -or ($cfg.MachinePasswordAgeDays -lt 0) -or ($cfg.MachinePasswordAgeDays -gt 999)) {
        throw 'MachinePasswordAgeDays must be 0 (read from the policy) or an integer from 1 to 999.'
    }
    # 2.0.0: Cleanup safety lists. Words are plain text (ASCII here; Cyrillic keep words are in
    # actions.json), patterns are name patterns, SPN classes are service class names.
    foreach ($key in 'CleanupKeepWords', 'CleanupClusterWords') {
        foreach ($word in @($cfg[$key])) {
            if (($word -isnot [string]) -or ($word -notmatch '^[A-Za-z0-9][A-Za-z0-9 ._''-]{0,49}$')) { throw "$key must contain only words of letters, digits, spaces, . _ ' and -, at most 50 characters." }
        }
    }
    foreach ($pattern in @($cfg.CleanupManualNamePatterns)) {
        if (($pattern -isnot [string]) -or ($pattern -notmatch '^[A-Za-z0-9_*?-]{1,64}$')) { throw 'CleanupManualNamePatterns must contain only name patterns with letters, digits, _, -, * and ?.' }
    }
    foreach ($class in @($cfg.CleanupClusterSpnClasses)) {
        if ([string]$class -notmatch '^[A-Za-z][A-Za-z0-9-]{0,40}$') { throw 'CleanupClusterSpnClasses must contain only service class names.' }
    }
    if ($cfg.PortRetryTimeoutMs -le $cfg.PortTimeoutMs) {
        throw 'PortRetryTimeoutMs must be greater than PortTimeoutMs.'
    }
    if ($cfg.TimeOffsetWarnSec -ge $cfg.TimeOffsetFailSec) {
        throw 'TimeOffsetWarnSec must be lower than TimeOffsetFailSec.'
    }
    # Goes to nltest on every machine as /sc_query:<DomainFqdn>.
    # 2.0.0: empty = the domain of the computer that runs the script (Resolve-HealthDomain).
    if (([string]$cfg.DomainFqdn -ne '') -and ([string]$cfg.DomainFqdn -notmatch '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$')) {
        throw 'DomainFqdn must be empty or a DNS domain name such as example.local.'
    }
    if ($cfg.ReportFilePrefix -notmatch '^[A-Za-z0-9_-]+$') {
        throw 'ReportFilePrefix may contain only letters, digits, underscore and hyphen.'
    }
    if ([string]$cfg.CsvDelimiter -notmatch '^[;,\t]$') {
        throw 'CsvDelimiter must be a semicolon, a comma or a tab.'
    }
    foreach ($status in $script:RequiredStatuses) {
        if (@($cfg.StatusOrder) -notcontains $status) { throw "StatusOrder is missing: $status" }
        if (-not $cfg.StatusColors.ContainsKey($status)) { throw "StatusColors is missing: $status" }
    }
    foreach ($status in @($cfg.StatusOrder)) {
        if ($script:RequiredStatuses -notcontains $status) { throw "Unknown status in StatusOrder: $status" }
    }
    if (@($cfg.ActionStatuses).Count -eq 0) { throw 'ActionStatuses must list at least one status.' }
    foreach ($status in @($cfg.ActionStatuses)) {
        if ($script:RequiredStatuses -cnotcontains [string]$status) { throw "Unknown status in ActionStatuses: $status" }
    }
    if ([string]$cfg.ActionsFile -notmatch '^[A-Za-z0-9_.-]+\.json$') {
        throw 'ActionsFile must be a .json file name in the script folder.'
    }
    foreach ($status in $cfg.StatusColors.Keys) {
        if ([string]$cfg.StatusColors[$status] -notmatch '^#[0-9A-Fa-f]{6}$') {
            throw "Invalid color for status: $status"
        }
    }
    if ($cfg.SmtpServer) {
        if (-not $cfg.MailFrom -or (@($cfg.MailTo).Count -eq 0)) {
            throw 'MailFrom and MailTo are required when SmtpServer is set.'
        }
    }

    return $cfg
}

function Test-InScope {
    # Returns the reason a computer is skipped, or an empty string when it is in scope.
    param([Parameter(Mandatory = $true)]$Computer, [Parameter(Mandatory = $true)]$Cfg)

    if (-not $Computer.Enabled) { return 'disabled in AD' }
    # 1.2.1: the machine that runs the script is not checked against itself.
    if ($script:ScriptHostName -and ([string]$Computer.Name -ieq $script:ScriptHostName)) {
        return 'this is the machine running the script'
    }
    if (@($Cfg.ExcludedPrimaryGroupIds) -contains [int]$Computer.PrimaryGroupID) {
        return 'domain controller'
    }
    foreach ($pattern in @($Cfg.ExcludedNames)) {
        if ($Computer.Name -like $pattern) { return "excluded name ($pattern)" }
    }
    foreach ($pattern in @($Cfg.ExcludedDnPatterns)) {
        if ($Computer.DistinguishedName -like $pattern) { return "excluded OU ($pattern)" }
    }
    return ''
}

function Select-InScopeComputers {
    param(
        [AllowEmptyCollection()][object[]]$Found,
        [Parameter(Mandatory = $true)]$Cfg,
        [switch]$ReportSkipped
    )
    $inScope = New-Object System.Collections.Generic.List[object]
    $skipped = 0
    foreach ($computer in $Found) {
        $reason = Test-InScope -Computer $computer -Cfg $Cfg
        if ($reason) {
            $skipped++
            if ($ReportSkipped -or ($reason -eq 'this is the machine running the script')) { Write-Log "Skipped $($computer.Name): $reason" 'WARN' }
        } else {
            $inScope.Add($computer)
        }
    }
    Write-Log "Found $(@($Found).Count) computers: $($inScope.Count) in scope, $skipped excluded."
    return , $inScope
}

function Get-MockAgoUtc {
    # 1.3.2: a time in the mock file, as HoursAgo or MinutesAgo (the second for runs a few
    # minutes apart). $null when neither is there.
    param([Parameter(Mandatory = $true)]$Item, [datetime]$NowUtc)
    if (($null -ne $Item.PSObject.Properties['MinutesAgo']) -and ($null -ne $Item.MinutesAgo)) { return $NowUtc.AddMinutes(-[double]$Item.MinutesAgo) }
    if (($null -ne $Item.PSObject.Properties['HoursAgo']) -and ($null -ne $Item.HoursAgo)) { return $NowUtc.AddHours(-[double]$Item.HoursAgo) }
    return $null
}

function ConvertTo-EventsText {
    # Builds the same flat text the remote check returns. Used by the mock data.
    # 1.3.2: five fields, with the error code ("Code" in the mock file, such as "0x54B").
    param([AllowNull()][object[]]$Events, [datetime]$NowUtc)
    $records = foreach ($item in @($Events | Where-Object { $null -ne $_ })) {
        $code = if ($null -ne $item.PSObject.Properties['Code']) { [string]$item.Code } else { '' }
        '{0}{1}{2}{1}{3}{1}{4}{1}{5}' -f (Get-MockAgoUtc -Item $item -NowUtc $NowUtc).Ticks,
            [char]0x1F, [int]$item.Level, [int]$item.Id, $code, (Get-SingleLine $item.Message 120)
    }
    return (@($records) -join [string][char]0x1E)
}

function ConvertTo-MockCycleText {
    # 1.3.2: SuccessText and MarkersText as the remote check returns them. Successes: the
    # "Successes" list ({HoursAgo|MinutesAgo, Id}) and the old LastSuccessHoursAgo/LastSuccessId,
    # only IDs from GpoSuccessEventIds, as the remote filter. Markers: the events of the marker
    # IDs (from "Events" and from "Markers") within the window of a success, as the remote block.
    param([Parameter(Mandatory = $true)]$Source, [datetime]$NowUtc, [AllowEmptyCollection()][int[]]$SuccessIds = @(),
        [AllowEmptyCollection()][int[]]$MarkerIds = @(), [int]$WindowSec = 5)
    $success = New-Object System.Collections.Generic.List[object]
    if ($null -ne $Source.LastSuccessHoursAgo) {
        $success.Add([pscustomobject]@{ Utc = $NowUtc.AddHours(-[double]$Source.LastSuccessHoursAgo); Id = [int]$Source.LastSuccessId })
    }
    if ($null -ne $Source.PSObject.Properties['Successes']) {
        foreach ($item in @($Source.Successes | Where-Object { $null -ne $_ })) {
            if ($null -eq $item.Id) { throw 'Id is missing in a mock success' }
            $success.Add([pscustomobject]@{ Utc = (Get-MockAgoUtc -Item $item -NowUtc $NowUtc); Id = [int]$item.Id })
        }
    }
    $kept = @($success | Where-Object { $SuccessIds -contains $_.Id } | Sort-Object -Property Utc -Descending)
    $markers = New-Object System.Collections.Generic.List[string]
    $window = [long]$WindowSec * 10000000
    $candidates = @(@($Source.Events) + @($Source.PSObject.Properties['Markers'] | ForEach-Object { $_.Value }) | Where-Object { $null -ne $_ })
    foreach ($item in $candidates) {
        if ($MarkerIds -notcontains [int]$item.Id) { continue }
        $ticks = (Get-MockAgoUtc -Item $item -NowUtc $NowUtc).Ticks
        $near = @($kept | Where-Object { [math]::Abs($_.Utc.Ticks - $ticks) -le $window }).Count -gt 0
        if (-not $near) { continue }
        $code = if ($null -ne $item.PSObject.Properties['Code']) { [string]$item.Code } else { '' }
        $markers.Add(('{0}{1}{2}{1}{3}' -f $ticks, [char]0x1F, [int]$item.Id, $code))
    }
    return [pscustomobject]@{
        SuccessText = (@($kept | ForEach-Object { '{0}{1}{2}' -f $_.Utc.Ticks, [char]0x1F, $_.Id }) -join [string][char]0x1E)
        MarkersText = ($markers -join [string][char]0x1E)
        LastSuccessUtc = $(if ($kept.Count -gt 0) { $kept[0].Utc })
    }
}

function ConvertTo-MockSoftwareEntries {
    # 2.2.0: the "Software" list of a mock machine: one Uninstall key each, with Scope Machine or
    # User, Bits 64 or 32 (where the key is: Uninstall or WOW6432Node\Uninstall), Account for User,
    # and the values of the key (DisplayName, DisplayVersion, Publisher, InstallDate,
    # InstallLocation, SystemComponent, ParentKeyName, ReleaseType, KeyName); a value may be absent.
    param([AllowNull()]$Entries, [Parameter(Mandatory = $true)][string]$Name)
    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($Entries)) {
        if ($null -eq $entry) { continue }
        $scope = switch ([string]$entry.Scope) { 'Machine' { 'M' } 'User' { 'U' } default { throw "Software.Scope must be Machine or User in mock data for $Name" } }
        if (($null -ne $entry.PSObject.Properties['Bits']) -and (@(32, 64) -notcontains [int]$entry.Bits)) { throw "Software.Bits must be 32 or 64 in mock data for $Name" }
        if (($scope -eq 'U') -and (-not [string]$entry.Account)) { throw "Software.Account is missing for a User entry in mock data for $Name" }
        $item = @{ Scope = $scope; Account = [string]$entry.Account; KeyName = [string]$entry.KeyName }
        foreach ($value in 'DisplayName', 'DisplayVersion', 'Publisher', 'InstallDate', 'InstallLocation', 'SystemComponent', 'ParentKeyName', 'ReleaseType') {
            $item[$value] = $(if ($null -ne $entry.PSObject.Properties[$value]) { $entry.$value } else { $null })
        }
        $list.Add($item)
    }
    return , $list.ToArray()
}

function ConvertFrom-MockRemote {
    # One remote outcome from the mock file, in the shape Get-RemoteOutcome returns.
    param(
        [Parameter(Mandatory = $true)]$Remote,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][datetime]$NowUtc,
        [AllowEmptyCollection()][int[]]$SuccessIds = @(),
        [AllowEmptyCollection()][int[]]$MarkerIds = @(),
        [int]$WindowSec = 5
    )
    $data = $null
    if ($Remote.Kind -eq 'Data') {
        $source = $Remote.Data
        # The success events with their IDs. Like the remote filter, only the IDs in
        # GpoSuccessEventIds count as a success.
        if (($null -ne $source.LastSuccessHoursAgo) -and ($null -eq $source.LastSuccessId)) { throw "LastSuccessId is missing in mock data for $Name" }
        $cycles = ConvertTo-MockCycleText -Source $source -NowUtc $NowUtc -SuccessIds $SuccessIds -MarkerIds $MarkerIds -WindowSec $WindowSec
        $lastSuccessUtc = $cycles.LastSuccessUtc
        # nltest output as the remote block returns it: lines joined by 0x1E.
        $nltest = $source.Nltest
        if ($null -eq $nltest) { throw "Nltest is missing in mock data for $Name" }
        $nltestLines = @($nltest.Output | Where-Object { $_ } | ForEach-Object { Get-SingleLine $_ })
        $data = [pscustomobject]@{
            Hostname       = [string]$source.Hostname
            LastSuccessUtc = $lastSuccessUtc
            EventsText     = ConvertTo-EventsText -Events $source.Events -NowUtc $NowUtc
            SuccessText    = $cycles.SuccessText
            MarkersText    = $cycles.MarkersText
            LogError       = [string]$source.LogError
            LogErrorCode   = [string]$source.LogErrorCode
            NltestExit     = $(if ($null -ne $nltest.ExitCode) { [int]$nltest.ExitCode })
            NltestOutput   = ($nltestLines -join [string][char]0x1E)
            NltestError    = [string]$nltest.Error
            OffsetSec      = $source.OffsetSec
            ClockError     = [string]$source.ClockError
            ClockErrorCode = $(if ($null -ne $source.PSObject.Properties['ClockErrorCode']) { [string]$source.ClockErrorCode } else { '' })
            AwakeMinutes   = $source.AwakeMinutes
            AwakeSource    = [string]$source.AwakeSource
            AwakeError     = [string]$source.AwakeError
            BootMinutes    = $source.BootMinutes
            GpoDc          = [string]$source.GpoDc
            GpoDcSource    = $(if ($source.GpoDc) { 'registry' } else { '' })
            GpoDcError     = [string]$source.GpoDcError
            # 1.3.1: the end of the last policy run in the registry. 1.3.2: read always, as the
            # remote block; GpoRegistryMinutesAgo for a run a few minutes ago.
            GpoRegistryUtc = $(if ($null -ne $source.GpoRegistryMinutesAgo) { $NowUtc.AddMinutes(-[double]$source.GpoRegistryMinutesAgo) }
                elseif ($null -ne $source.GpoRegistryHoursAgo) { $NowUtc.AddHours(-[double]$source.GpoRegistryHoursAgo) })
            GpoRegistryStatus = $source.GpoRegistryStatus
            GpoRegistryError = [string]$source.GpoRegistryError
            GpoStateDc     = [string]$source.GpoStateDc
            # 2.2.0: the Uninstall entries of the machine as the registry has them (Add-MockSoftware
            # runs them through the filter of the remote block) and a read error, both optional.
            MockSoftware   = ConvertTo-MockSoftwareEntries -Entries $source.Software -Name $Name
            MockSoftwareError = [string]$source.SoftwareError
            # 2.2.1: what could not be read (a machine read only in part), optional.
            MockSoftwareNotes = [string]$source.SoftwareNotes
        }
    } elseif (@('Failed', 'Timeout') -notcontains $Remote.Kind) {
        throw "Unknown Remote.Kind in mock data for $Name"
    }
    $timeoutKind = ''
    if ($Remote.Kind -eq 'Timeout') {
        $timeoutKind = if ($Remote.TimeoutKind -eq 'Stage') { 'Stage' } else { 'Machine' }
    }
    return [pscustomobject]@{
        Kind = [string]$Remote.Kind; Data = $data; Message = [string]$Remote.Message
        ErrorCode = $(if ($null -ne $Remote.ErrorCode) { [string]$Remote.ErrorCode } else { '' })
        TimeoutKind = $timeoutKind
    }
}

function Import-MockData {
    # Reads ready results. Ages are relative, so the file does not go stale.
    param([Parameter(Mandatory = $true)][string]$Path, [datetime]$Now, [Parameter(Mandatory = $true)]$Cfg)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Mock data file not found: $Path"
    }
    $successIds = @($Cfg.GpoSuccessEventIds)
    $markerIds = @(@($Cfg.GpoEmptyCycleEventIds) + @($Cfg.GpoEmptyCycleCodeEventIds))
    $parsed = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $entries = @($parsed.computers)
    if ($entries.Count -eq 0) { throw 'Mock data has no computers.' }

    $nowUtc = $Now.ToUniversalTime()
    $mock = @{ Found = @(); Network = @{}; Remote = @{}; Retry = @{}; Rpc = @{}; Ptr = @{}; Rdp = @{}; Dcs = @(); ScriptHost = [pscustomobject]@{ Name = ''; Ips = @() } }
    # tombstoneLifetime for the DC check: absent = not part of this mock, null = not set in AD.
    $mock.HasTombstone = ($null -ne $parsed.PSObject.Properties['TombstoneLifetime'])
    $mock.Tombstone = $(if ($mock.HasTombstone) { $parsed.TombstoneLifetime })
    # The machine that "runs" the mock: a name and IPv4 addresses, both optional.
    if ($null -ne $parsed.PSObject.Properties['ScriptHost']) {
        $hostName = [string]$parsed.ScriptHost.Name
        if ($hostName -and ($hostName -notmatch '^[A-Za-z0-9_-]{1,63}$')) { throw "Invalid ScriptHost.Name in mock data: $hostName" }
        $hostIps = @($parsed.ScriptHost.Ips | Where-Object { $_ } | ForEach-Object { [string]$_ })
        foreach ($ip in $hostIps) { if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { throw "Invalid ScriptHost.Ips in mock data: $ip" } }
        $mock.ScriptHost = [pscustomobject]@{ Name = $hostName; Ips = $hostIps }
    }

    foreach ($entry in $entries) {
        $name = [string]$entry.Name
        if ($name -notmatch '^[A-Za-z0-9_-]{1,63}$') { throw "Invalid computer name in mock data: $name" }
        if ($mock.Network.ContainsKey($name) -or (@($mock.Found | Where-Object { $_.Name -eq $name }).Count -gt 0)) {
            throw "Duplicate computer in mock data: $name"
        }

        $mock.Found += [pscustomobject]@{
            Name              = $name
            SamAccountName    = "$name$"
            DNSHostName       = [string]$entry.DNSHostName
            OperatingSystem   = [string]$entry.OperatingSystem
            DistinguishedName = [string]$entry.DistinguishedName
            PrimaryGroupID    = [int]$entry.PrimaryGroupID
            UserAccountControl = $(if ($null -ne $entry.PSObject.Properties['UserAccountControl']) { [int]$entry.UserAccountControl } else { 4096 })
            Enabled           = [bool]$entry.Enabled
            PasswordLastSet   = $(if ($null -ne $entry.PasswordLastSetDaysAgo) { $Now.AddDays(-[double]$entry.PasswordLastSetDaysAgo) })
            LastLogonDate     = $(if ($null -ne $entry.LastLogonDaysAgo) { $Now.AddDays(-[double]$entry.LastLogonDaysAgo) })
            whenCreated       = $(if ($null -ne $entry.WhenCreatedDaysAgo) { $Now.AddDays(-[double]$entry.WhenCreatedDaysAgo) })
            servicePrincipalName = @($entry.Spn | Where-Object { $_ } | ForEach-Object { [string]$_ })
            Description       = [string]$entry.Description
        }

        if ($null -ne $entry.Network) {
            $ips = @($entry.Network.Ips | Where-Object { $_ })
            $mock.Network[$name] = [pscustomobject]@{
                Key = $name; Resolved = [bool]$entry.Network.Resolved; DnsError = [string]$entry.Network.DnsError
                Ips = $ips; Ip = $(if ($ips.Count -gt 0) { [string]$ips[0] } else { '' })
                Ping = [bool]$entry.Network.Ping; Port = [bool]$entry.Network.Port
                PortRetried = [bool]$entry.Network.PortRetried; PortRescued = [bool]$entry.Network.PortRescued
            }
            if ($mock.Network[$name].PortRescued -and -not ($mock.Network[$name].PortRetried -and $mock.Network[$name].Port -and $mock.Network[$name].Ping)) {
                throw "PortRescued needs Ping, Port and PortRetried in mock data for $name"
            }
        }

        if ($null -ne $entry.Remote) {
            $mock.Remote[$name] = ConvertFrom-MockRemote -Remote $entry.Remote -Name $name -NowUtc $nowUtc -SuccessIds $successIds -MarkerIds $markerIds -WindowSec $Cfg.GpoCycleWindowSec
            # 1.3.1: the outcome of the second try. Missing: it fails the same way as the first.
            if ($null -ne $entry.Remote.PSObject.Properties['Retry']) {
                $mock.Retry[$name] = ConvertFrom-MockRemote -Remote $entry.Remote.Retry -Name $name -NowUtc $nowUtc -SuccessIds $successIds -MarkerIds $markerIds -WindowSec $Cfg.GpoCycleWindowSec
            }
        }

        # 1.3.1: the RPC/SMB check as the worker returns it. No Rpc: no result.
        if ($null -ne $entry.PSObject.Properties['Rpc']) {
            $mock.Rpc[$name] = [pscustomobject]@{
                Key = $name; Rpc = [bool]$entry.Rpc.Rpc; Smb = [bool]$entry.Rpc.Smb
                Service = [string]$entry.Rpc.Service; ServiceError = [string]$entry.Rpc.ServiceError; ServiceErrorId = [string]$entry.Rpc.ServiceErrorId; ServiceErrorCode = [string]$entry.Rpc.ServiceErrorCode
            }
        }

        $mock.Ptr[$name] = [pscustomobject]@{ Key = $name; Names = @($entry.Ptr | Where-Object { $_ }) }

        # RDP certificate per address, as the RDP worker returns it. No Rdp: no result.
        if ($null -ne $entry.PSObject.Properties['Rdp']) {
            $rdpItems = foreach ($answer in @($entry.Rdp)) {
                if ($null -eq $answer) { continue }
                if ([string]$answer.Ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$') { throw "Invalid Rdp.Ip in mock data for $name" }
                $connected = if ($null -ne $answer.Connected) { [bool]$answer.Connected } else { $true }
                [pscustomobject]@{ Ip = [string]$answer.Ip; Connected = $connected; Subject = [string]$answer.Subject; Error = [string]$answer.Error }
            }
            $mock.Rdp[$name] = [pscustomobject]@{ Key = $name; Items = @($rdpItems) }
        }
    }

    # Domain controllers for the DC check, in the shape Invoke-DcCheck builds.
    foreach ($dc in @($parsed.DomainControllers | Where-Object { $null -ne $_ })) {
        $dcName = [string]$dc.HostName
        if ($dcName -notmatch '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$') { throw "Invalid DC name in mock data: $dcName" }
        $remote = $null
        if ($null -ne $dc.FromDc) {
            $ports = @{}
            foreach ($target in @($dc.FromDc.Open | Where-Object { $_ })) { $ports[([string]$target).ToLowerInvariant()] = $true }
            foreach ($target in @($dc.FromDc.Closed | Where-Object { $_ })) { $ports[([string]$target).ToLowerInvariant()] = $false }
            $remote = [pscustomobject]@{
                Kind = [string]$dc.FromDc.Kind; Message = [string]$dc.FromDc.Message; Ports = $ports
                BootMinutes = $dc.FromDc.BootMinutes; BootError = [string]$dc.FromDc.BootError
            }
        }
        $mock.Dcs += [pscustomobject]@{ HostName = $dcName; Here = $(if ($null -ne $dc.FromHere) { [bool]$dc.FromHere }); Remote = $remote }
    }

    return $mock
}

function Get-TargetComputers {
    param(
        [AllowNull()][string[]]$Names,
        [AllowEmptyString()][string]$Base,
        [Parameter(Mandatory = $true)][string]$Server,
        [Parameter(Mandatory = $true)]$Cfg
    )

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    # Invariant culture: the log must not depend on the decimal separator of the machine.
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture

    if ($Names) {
        # A few names: one Get-ADComputer query per name, the ADComputer cost is small.
        $properties = @(
            'DNSHostName', 'OperatingSystem', 'PasswordLastSet', 'LastLogonDate',
            'whenCreated', 'PrimaryGroupID', 'Enabled', 'servicePrincipalName', 'Description', 'userAccountControl'
        )
        $found = @()
        $queries = 0
        foreach ($raw in $Names) {
            $text = $raw.Trim()
            # 1.2.0: an IPv4 address gave "Computer not found in AD: 10" (the first octet).
            # Now the name comes from the PTR record, or the run stops with a clear message.
            if ($text -match '^\d{1,3}(\.\d{1,3}){3}$') {
                $fromPtr = Resolve-IpComputerName -Ip $text -TimeoutMs ([int]$Cfg.DnsTimeoutMs)
                Write-Log "IP $text is $fromPtr by its PTR record; checked as $fromPtr. The identity checks show whether $fromPtr really holds this address."
                $text = $fromPtr
            }
            $short = ($text -split '\.')[0]
            if ($short -notmatch '^[A-Za-z0-9_-]{1,63}$') {
                Write-Log "Skipped invalid computer name: $(Get-SingleLine $raw 80)" 'WARN'
                continue
            }
            $match = @(Get-ADComputer -Filter "Name -eq '$short'" -Server $Server -Properties $properties)
            $queries++
            if ($match.Count -eq 0) {
                Write-Log "Computer not found in AD: $short" 'WARN'
                continue
            }
            $found += $match
        }
        $mark = $watch.Elapsed.TotalSeconds
        Write-Log ([string]::Format($invariant, 'AD: {0} queries returned {1} objects in {2:0.0} sec.', $queries, @($found).Count, $mark))
        $records = ConvertTo-ComputerRecords -Computers $found
        Write-Log ([string]::Format($invariant, 'AD: copied {0} objects in {1:0.0} sec.', $records.Count, ($watch.Elapsed.TotalSeconds - $mark)))
    } else {
        # Bug 6: reading thousands of ADComputer objects is very slow, whatever the
        # code did with them. One paged LDAP search returns plain values, and the copy is
        # made while the pages arrive, so query and copy are one number in the log.
        $records = Invoke-AdComputerSearch -Server $Server -Base $Base -Cfg $Cfg
        Write-Log ([string]::Format($invariant, 'AD: 1 LDAP query returned {0} objects in {1:0.0} sec, copy included.', $records.Count, $watch.Elapsed.TotalSeconds))
    }
    $mark = $watch.Elapsed.TotalSeconds

    $selected = Select-InScopeComputers -Found $records -Cfg $Cfg -ReportSkipped:([bool]$Names)
    Write-Log ([string]::Format($invariant, 'AD: scope filter took {0:0.0} sec.', ($watch.Elapsed.TotalSeconds - $mark)))
    # Found also holds the excluded objects: their SPNs count for the duplicate check.
    return [pscustomobject]@{ InScope = $selected; Found = $records }
}

function Get-PtrHostName {
    # The PTR host name of one address, or '' when there is none in TimeoutMs. Read only.
    param([Parameter(Mandatory = $true)][System.Net.IPAddress]$Address, [Parameter(Mandatory = $true)][int]$TimeoutMs)
    try {
        $task = [System.Net.Dns]::GetHostEntryAsync($Address)
        if ($task.Wait($TimeoutMs)) { return [string]$task.Result.HostName }
    } catch {
        return ''
    }
    return ''
}

function Resolve-IpComputerName {
    # -ComputerName with an IPv4 address: the short computer name from the PTR record.
    # Stops the run when there is no usable name: guessing would check the wrong machine.
    param([Parameter(Mandatory = $true)][string]$Ip, [Parameter(Mandatory = $true)][int]$TimeoutMs)
    $address = $null
    if (-not [System.Net.IPAddress]::TryParse($Ip, [ref]$address) -or
        ($address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) -or
        ($address.ToString() -ne $Ip)) {
        throw "-ComputerName: $Ip is not a valid IPv4 address."
    }
    $hostName = Get-PtrHostName -Address $address -TimeoutMs $TimeoutMs
    $short = ($hostName -split '\.')[0]
    if ((-not $hostName) -or ($hostName -eq $Ip) -or ($short -notmatch '^[A-Za-z0-9_-]{1,63}$')) {
        throw "-ComputerName: no PTR record with a computer name for IP $Ip. Give the computer name instead of the address."
    }
    return $short
}

function ConvertTo-ComputerRecords {
    # Bug 6: reading properties of ADComputer objects is slow, on plain
    # objects it is not. Each property is read here once, in
    # one loop without function calls, and the rest of the run uses the plain copies.
    param([AllowEmptyCollection()][object[]]$Computers)

    $records = New-Object 'System.Collections.Generic.List[object]' (@($Computers).Count)
    foreach ($c in $Computers) {
        if ($null -eq $c) { continue }
        $spns = [System.Collections.Generic.List[string]]::new()
        foreach ($spn in $c.servicePrincipalName) { if ($spn) { $spns.Add([string]$spn) } }
        $records.Add([pscustomobject]@{
            Name                 = [string]$c.Name
            SamAccountName       = [string]$c.SamAccountName
            DNSHostName          = [string]$c.DNSHostName
            OperatingSystem      = [string]$c.OperatingSystem
            DistinguishedName    = [string]$c.DistinguishedName
            PrimaryGroupID       = $c.PrimaryGroupID
            UserAccountControl   = $(if ($null -ne $c.userAccountControl) { [int]$c.userAccountControl } else { 0 })
            Enabled              = $c.Enabled
            PasswordLastSet      = $c.PasswordLastSet
            LastLogonDate        = $c.LastLogonDate
            whenCreated          = $c.whenCreated
            servicePrincipalName = $spns.ToArray()
            Description          = [string]$c.Description
        })
    }
    return , $records.ToArray()
}

# LDAP attributes for the domain search, in lower case as SearchResult keys them.
$script:AdSearchProperties = @(
    'name', 'samaccountname', 'dnshostname', 'operatingsystem', 'distinguishedname',
    'primarygroupid', 'useraccountcontrol', 'pwdlastset', 'lastlogontimestamp',
    'whencreated', 'serviceprincipalname', 'description'
)

function Get-DomainDn {
    param([Parameter(Mandatory = $true)][string]$Fqdn)
    return 'DC=' + (($Fqdn -split '\.') -join ',DC=')
}

function New-AdDirectoryEntry {
    # Bug 9: PowerShell turns $null into "" for a string parameter of a .NET method, so
    # DirectoryEntry($path, $null, $null, $auth) binds with an empty user name and password
    # and the search fails with "An operations error occurred". [NullString]::Value passes
    # a real null: the account that runs the script. No connection is made here.
    param([Parameter(Mandatory = $true)][string]$Path)
    Add-Type -AssemblyName System.DirectoryServices
    $auth = [System.DirectoryServices.AuthenticationTypes]'Secure, Signing, Sealing, ServerBind'
    return [System.DirectoryServices.DirectoryEntry]::new($Path, [NullString]::Value, [NullString]::Value, $auth)
}

function Invoke-AdComputerSearch {
    # One paged LDAP search for the enabled computer objects of the scope. Read only.
    # Same filter as Get-ADComputer -Filter 'Enabled -eq $true': objectClass=computer
    # without ACCOUNTDISABLE (0x2), so the object count can be compared with older runs.
    param(
        [Parameter(Mandatory = $true)][string]$Server,
        [AllowEmptyString()][string]$Base,
        [Parameter(Mandatory = $true)]$Cfg
    )

    # Both go into the LDAP path: fail closed on anything unexpected.
    if ($Server -notmatch '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$') {
        throw 'The domain controller name is not a valid DNS name.'
    }
    $domainDn = Get-DomainDn -Fqdn $Cfg.DomainFqdn
    if (-not $Base) { $Base = $domainDn }
    $inDomain = ($Base -ieq $domainDn) -or $Base.EndsWith(',' + $domainDn, [StringComparison]::OrdinalIgnoreCase)
    if ($Base -match '[\x00-\x1F]' -or $Base.Length -gt 1024 -or -not $inDomain) {
        throw 'SearchBase must be a distinguished name inside the configured domain.'
    }
    # A slash in a DN must be escaped in an ADsPath.
    $path = 'LDAP://' + $Server + '/' + $Base.Replace('/', '\/')

    $entry = $null
    $searcher = $null
    $results = $null
    try {
        $entry = New-AdDirectoryEntry -Path $path
        $searcher = [System.DirectoryServices.DirectorySearcher]::new($entry)
        $searcher.Filter = '(&(objectClass=computer)(!(userAccountControl:1.2.840.113556.1.4.803:=2)))'
        $searcher.SearchScope = [System.DirectoryServices.SearchScope]::Subtree
        $searcher.PageSize = [int]$Cfg.AdPageSize
        $searcher.SizeLimit = 0
        $searcher.CacheResults = $false
        $searcher.PropertiesToLoad.AddRange([string[]]$script:AdSearchProperties)
        $results = $searcher.FindAll()
        return , (ConvertFrom-AdSearchResults -Results $results)
    } finally {
        # $null checks only: a collection in an if would be enumerated, which searches again.
        if ($null -ne $results) { $results.Dispose() }
        if ($null -ne $searcher) { $searcher.Dispose() }
        # PSBase: the PowerShell adapter of DirectoryEntry binds to the server on any member
        # call, so a plain Dispose() fails when the DC is down and hides the real error.
        if ($null -ne $entry) { $entry.PSBase.Dispose() }
    }
}

function ConvertFrom-AdSearchResults {
    # Builds the same plain records as ConvertTo-ComputerRecords from LDAP search results.
    # Hot loop (thousands of objects, 11 attributes): no function call and no pipeline per item.
    # A missing attribute is an empty collection in a SearchResult and $null in the test
    # fakes; foreach with break reads the first value of either without an index error.
    param([AllowNull()]$Results)

    $records = [System.Collections.Generic.List[object]]::new()
    # pwdLastSet 0 means "change at next logon", 0x7FFFFFFFFFFFFFFF means "never": both
    # are no date, as in Get-ADComputer. One day of margin for the local time conversion.
    $maxFileTime = [DateTime]::MaxValue.AddDays(-1).ToFileTimeUtc()
    $localKind = [DateTimeKind]::Local
    $utcKind = [DateTimeKind]::Utc
    foreach ($r in $Results) {
        if ($null -eq $r) { continue }
        $p = $r.Properties
        $name = ''; foreach ($x in $p['name']) { $name = [string]$x; break }
        $sam = ''; foreach ($x in $p['samaccountname']) { $sam = [string]$x; break }
        $dns = ''; foreach ($x in $p['dnshostname']) { $dns = [string]$x; break }
        $os = ''; foreach ($x in $p['operatingsystem']) { $os = [string]$x; break }
        $dn = ''; foreach ($x in $p['distinguishedname']) { $dn = [string]$x; break }
        $desc = ''; foreach ($x in $p['description']) { $desc = [string]$x; break }
        $group = $null; foreach ($x in $p['primarygroupid']) { $group = [int]$x; break }
        $uac = 0; foreach ($x in $p['useraccountcontrol']) { $uac = [int]$x; break }
        $pwdSet = $null
        foreach ($x in $p['pwdlastset']) {
            $ft = [int64]$x
            if ($ft -gt 0 -and $ft -lt $maxFileTime) { $pwdSet = [DateTime]::FromFileTime($ft) }
            break
        }
        $logon = $null
        foreach ($x in $p['lastlogontimestamp']) {
            $ft = [int64]$x
            if ($ft -gt 0 -and $ft -lt $maxFileTime) { $logon = [DateTime]::FromFileTime($ft) }
            break
        }
        # whenCreated comes as UTC; Get-ADComputer gave local time.
        $created = $null
        foreach ($x in $p['whencreated']) {
            $d = [datetime]$x
            if ($d.Kind -eq $localKind) { $created = $d } else { $created = [DateTime]::SpecifyKind($d, $utcKind).ToLocalTime() }
            break
        }
        $spns = [System.Collections.Generic.List[string]]::new()
        foreach ($x in $p['serviceprincipalname']) { if ($x) { $spns.Add([string]$x) } }
        $records.Add([pscustomobject]@{
            Name                 = $name
            SamAccountName       = $sam
            DNSHostName          = $dns
            OperatingSystem      = $os
            DistinguishedName    = $dn
            PrimaryGroupID       = $group
            UserAccountControl   = $uac
            Enabled              = (($uac -band 2) -eq 0)
            PasswordLastSet      = $pwdSet
            LastLogonDate        = $logon
            whenCreated          = $created
            servicePrincipalName = $spns.ToArray()
            Description          = $desc
        })
    }
    return , $records.ToArray()
}

function Add-DuplicateSpnDetails {
    # Bug 5 c): a HOST/ or HTTP/ SPN on two computer objects makes Kerberos encrypt the
    # ticket for the wrong account (0x80090322). One AD query already has the SPNs; the
    # duplicates are found in memory. Details only: a duplicate SPN is not a DNS problem.
    # Only enabled computer objects of this run are seen, not users or disabled objects.
    param(
        [Parameter(Mandatory = $true)][object[]]$Rows,
        [AllowEmptyCollection()][object[]]$Computers,
        [Parameter(Mandatory = $true)]$Cfg
    )

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $spnRegex = Get-SpnRegex -Classes ([string[]]@($Cfg.DuplicateSpnClasses))

    # Hot loop (tens of thousands of SPNs): no pipeline, no function call and no New-Object per item,
    # each costs 0.1 to 1 ms in 5.1. A slow loop here takes half a minute in a large domain.
    # The key is "class/host" in lower case, without the port. The first holder of a key
    # is kept as DN only; a list is made only when a second object holds the same key.
    $first = [System.Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $nameByDn = [System.Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    $owners = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($computer in $Computers) {
        if ($null -eq $computer) { continue }
        $dn = [string]$computer.DistinguishedName
        $nameByDn[$dn] = [string]$computer.Name
        foreach ($spn in $computer.servicePrincipalName) {
            $match = $spnRegex.Match([string]$spn)
            if (-not $match.Success) { continue }
            $key = ($match.Groups[1].Value + '/' + $match.Groups[2].Value).ToLowerInvariant()
            $firstDn = $null
            if (-not $first.TryGetValue($key, [ref]$firstDn)) {
                $first.Add($key, $dn)
                continue
            }
            if ($firstDn -ieq $dn) { continue }
            $holders = $null
            if (-not $owners.TryGetValue($key, [ref]$holders)) {
                $holders = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                [void]$holders.Add($firstDn)
                $owners.Add($key, $holders)
            }
            [void]$holders.Add($dn)
        }
    }

    $duplicates = [System.Collections.Generic.List[string]]::new($owners.Keys)
    $duplicates.Sort([StringComparer]::Ordinal)
    $seconds = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:0.0}', $watch.Elapsed.TotalSeconds)
    if ($duplicates.Count -eq 0) {
        Write-Log "AD: no duplicate HOST or HTTP SPN among the computer objects read ($seconds sec)."
        return
    }
    $example = $duplicates[0]
    $exampleNames = foreach ($dn in $owners[$example]) { $nameByDn[$dn] }
    Write-Log ('AD: {0} SPNs are on more than one computer object, e.g. {1} ({2}). Check took {3} sec.' -f $duplicates.Count, $example,
        (Get-SingleLine (@($exampleNames) -join ', ') 200), $seconds) 'WARN'

    $byDn = @{}
    foreach ($row in $Rows) { if ($row._Dn) { $byDn[$row._Dn] = $row } }
    foreach ($key in $duplicates) {
        $holders = $owners[$key]
        foreach ($dn in $holders) {
            if (-not $byDn.ContainsKey($dn)) { continue }
            $row = $byDn[$dn]
            if ($row._SpnNoted) { continue }       # one note per machine is enough
            $others = [System.Collections.Generic.List[string]]::new()
            foreach ($otherDn in $holders) { if ($otherDn -ine $dn) { $others.Add($nameByDn[$otherDn]) } }
            $othersText = Get-SingleLine ($others -join ', ') 100
            Add-ReasonDetail -Row $row -Text ('SPN {0} is also on {1}' -f $key, $othersText) -Keys @('DuplicateSpn') -Values @($key, $othersText)
            $row._SpnNoted = $true
        }
    }
}

function Get-SpnRegex {
    # One compiled pattern for the configured service classes, built once per run.
    param([Parameter(Mandatory = $true)][string[]]$Classes)
    $names = foreach ($class in $Classes) { [regex]::Escape($class) }
    $options = [System.Text.RegularExpressions.RegexOptions]'IgnoreCase, CultureInvariant, Compiled'
    return New-Object System.Text.RegularExpressions.Regex ('^\s*(' + ($names -join '|') + ')/([^/:\s]+)'), $options
}


function Set-SharedIpResults {
    # Bug 5 a): DNS points to another machine. One IPv4 address in the A records of two
    # names: the name that answers over WinRM on that address as itself owns it, and a
    # connection failure on the other name is DNS_MISMATCH. Without such proof both only
    # get a note. Uses the addresses of the network stage, so no new network traffic.
    param([Parameter(Mandatory = $true)][object[]]$Rows)

    # Plain loops and .NET collections only, as in Add-DuplicateSpnDetails.
    $byIp = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    foreach ($row in $Rows) {
        foreach ($ip in $row._Ips) {
            if (-not $ip) { continue }
            $list = $null
            if (-not $byIp.TryGetValue($ip, [ref]$list)) {
                $list = [System.Collections.Generic.List[object]]::new()
                $byIp.Add($ip, $list)
            }
            $list.Add($row)
        }
    }
    # Objects that share one DNS name are not two names; the hostname check handles them.
    $shared = [System.Collections.Generic.List[string]]::new()
    foreach ($pair in $byIp.GetEnumerator()) {
        if ($pair.Value.Count -lt 2) { continue }
        $dnsNames = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($member in $pair.Value) { [void]$dnsNames.Add($member._DnsName) }
        if ($dnsNames.Count -gt 1) { $shared.Add($pair.Key) }
    }
    if ($shared.Count -eq 0) { return }
    $shared.Sort([StringComparer]::Ordinal)
    $example = $shared[0]
    $exampleNames = foreach ($member in $byIp[$example]) { $member.Name }
    Write-Log ('DNS: {0} IPv4 addresses are in the A records of more than one name, e.g. {1} ({2}).' -f $shared.Count, $example,
        (Get-SingleLine (@($exampleNames) -join ', ') 200)) 'WARN'

    $marked = 0
    $staleOffline = 0
    foreach ($row in $Rows) {
        if (-not $row._NeedsPtr -or -not $row.IP -or -not $byIp.ContainsKey($row.IP)) { continue }
        $others = [System.Collections.Generic.List[object]]::new()
        foreach ($member in $byIp[$row.IP]) { if ($member._DnsName -ine $row._DnsName) { $others.Add($member) } }
        if ($others.Count -eq 0) { continue }
        # Proof needs one A record on both sides: with more, WinRM may have used another address.
        $owner = $null
        if (@($row._Ips).Count -eq 1) {
            foreach ($member in $others) {
                if ($member._AnsweredAsSelf -and (@($member._Ips).Count -eq 1)) { $owner = $member; break }
            }
        }
        if ($null -ne $owner) {
            Add-ReasonDetail -Row $owner -Text ('IP {0} is also in DNS for {1}' -f $row.IP, $row.Name) -Keys @('SharedIpNote') -Values @($row.IP, $row.Name)
            if ($row._NoAdContact) {
                # Bug 8: the address belongs to the other machine, so this one is not online.
                # Old password plus a stale DNS record: the machine itself is offline.
                Add-ReasonDetail -Row $row -Text ('stale DNS: IP {0} answers as {1}' -f $row.IP, $owner.Name) -Keys @('StaleDns') -Values @($row.IP, $owner.Name) -Proof
                [void]$row._Proofs.Add('SharedIp')
                $row.Status = 'NO_AD_CONTACT_OFFLINE'
                $staleOffline++
            } else {
                Add-ReasonDetail -Row $row -Text ('IP {0} answers as {1}, which is also in DNS for this address' -f $row.IP, $owner.Name) `
                    -Keys @('SharedIpProof') -Values @($row.IP, $owner.Name) -Proof
                [void]$row._Proofs.Add('SharedIp')
                $row.Status = 'DNS_MISMATCH'
            }
            $row._NeedsPtr = $false
            $marked++
        } else {
            $names = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($member in $others) { [void]$names.Add($member.Name) }
            $namesText = Get-SingleLine (@($names) -join ', ') 100
            Add-ReasonDetail -Row $row -Text ('IP {0} is also in DNS for {1}' -f $row.IP, $namesText) -Keys @('SharedIpNote') -Values @($row.IP, $namesText)
        }
    }

    # Every machine on a shared address remembers the other names, for its Reason only:
    # a timeout keeps "timeout" in Details. Prefer the main IP of the machine.
    foreach ($ip in $shared) {
        foreach ($member in $byIp[$ip]) {
            if ($member._SharedIp -and ($member._SharedIp -eq $member.IP)) { continue }
            if ($member._SharedIp -and ($ip -ne $member.IP)) { continue }
            $names = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($other in $byIp[$ip]) { if ($other._DnsName -ine $member._DnsName) { [void]$names.Add($other.Name) } }
            if ($names.Count -eq 0) { continue }
            $member._SharedIp = $ip
            $member._SharedNames = Get-SingleLine (@($names) -join ', ') 100
        }
    }
    Write-Log "Shared IP check: $marked connection failures matched to the machine that owns the address ($staleOffline of them with an old password, now NO_AD_CONTACT_OFFLINE)."
}

function Get-AgeDays {
    param([AllowNull()]$Date, [AllowNull()]$Fallback, [datetime]$Now)
    $reference = if ($null -ne $Date) { $Date } else { $Fallback }
    if ($null -eq $reference) { return $null }
    return [int][math]::Floor(($Now - [datetime]$reference).TotalDays)
}

function Add-Detail {
    param([Parameter(Mandatory = $true)]$Row, [AllowEmptyString()][string]$Text)
    if ($Text) { $Row._Details.Add($Text) }
}

function Add-ReasonDetail {
    # Adds an English detail and remembers how Reason may say it: the first of Keys that has
    # a label in the "reasons" section of actions.json, with Values for {0}, {1}. Without a
    # label Reason keeps the English text. Proof: on DNS_MISMATCH Reason is only this item.
    param(
        [Parameter(Mandatory = $true)]$Row,
        [Parameter(Mandatory = $true)][string]$Text,
        [Parameter(Mandatory = $true)][string[]]$Keys,
        [AllowEmptyCollection()][object[]]$Values = @(),
        [switch]$Proof
    )
    $Row._Details.Add($Text)
    $Row._ReasonSubs[$Text] = [pscustomobject]@{ Keys = $Keys; Values = $Values }
    if ($Proof) { $Row._ProofItem = $Text }
}

function Add-NoteDetail {
    # A note for Details only: information, not a reason, so Reason leaves it out.
    param([Parameter(Mandatory = $true)]$Row, [Parameter(Mandatory = $true)][string]$Text)
    $Row._Details.Add($Text)
    [void]$Row._NoReason.Add($Text)
}

function Get-ErrorReasonKeys {
    # Label keys for a remote error, most specific first. A hex code in the message (such as
    # "errorcode 0x80090322") names the real cause; the transport ErrorCode (such as
    # -2144108387, "WinRM cannot process the request") is used only when there is none, so
    # a generic code never hides an inner code that has no label.
    param([AllowEmptyString()][string]$Message, [AllowEmptyString()][string]$ErrorCode)
    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($match in [regex]::Matches($Message, '\b0x[0-9A-Fa-f]{8}\b')) {
        $key = $match.Value.ToLowerInvariant()
        if (-not $keys.Contains($key)) { $keys.Add($key) }
    }
    if (($keys.Count -eq 0) -and $ErrorCode) { $keys.Add($ErrorCode) }
    return , $keys.ToArray()
}

function Complete-Row {
    # Sets the final status. A machine marked NO_AD_CONTACT always ends in one of the two
    # NO_AD_CONTACT statuses, whatever the later stages found.
    param(
        [Parameter(Mandatory = $true)]$Row,
        [Parameter(Mandatory = $true)][string]$Status,
        [Parameter(Mandatory = $true)][bool]$Alive
    )
    if ($Row._NoAdContact) {
        $Row.Status = if ($Alive) { 'NO_AD_CONTACT_ONLINE' } else { 'NO_AD_CONTACT_OFFLINE' }
    } else {
        $Row.Status = $Status
    }
    $Row._Done = $true
}

function New-HealthRow {
    # Stage 1: AD check. DEAD skips the remote stage (it still gets the network and RDP
    # checks, see Set-DeadNetworkResult), NO_AD_CONTACT is only marked and goes on.
    param([Parameter(Mandatory = $true)]$Computer, [Parameter(Mandatory = $true)]$Cfg, [datetime]$Now)

    $dn = [string]$Computer.DistinguishedName
    $ou = ($dn -replace '^CN=(?:\\.|[^,])+,', '') -replace ',?DC=.*$', ''
    $dnsName = [string]$Computer.DNSHostName
    if (-not $dnsName) { $dnsName = '{0}.{1}' -f $Computer.Name, $Cfg.DomainFqdn }

    $row = [pscustomobject]@{
        Status          = $null
        Name            = [string]$Computer.Name
        OS              = [string]$Computer.OperatingSystem
        OU              = $ou
        DaysSincePwdSet = Get-AgeDays -Date $Computer.PasswordLastSet -Fallback $Computer.whenCreated -Now $Now
        DaysSinceLogon  = Get-AgeDays -Date $Computer.LastLogonDate -Fallback $Computer.whenCreated -Now $Now
        IP              = ''
        VerifiedBy      = ''
        Confidence      = ''
        Evidence        = ''
        LastGpoSuccess  = ''
        GpoDC           = ''
        GpoErrors       = ''
        SecureChannel   = ''
        SecureChannelDC = ''
        TimeOffsetSec   = $null
        LastBoot        = ''
        UptimeDays      = $null
        Details         = ''
        Verify          = ''
        VerifyHint      = ''
        _Dead           = $false
        _Responds       = $false
        _RemoteFailed   = $false
        _WinRmRetried   = $false
        _WinRmRescued   = $false
        _RpcCheck       = $false
        _RdpSelf        = $false
        _NoReason       = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        _SamName        = ([string]$Computer.SamAccountName).TrimEnd('$')
        _Description    = [string]$Computer.Description
        _Enabled        = $Computer.Enabled
        _Uac            = $(if ($null -ne $Computer.PSObject.Properties['UserAccountControl']) { [int]$Computer.UserAccountControl } else { 0 })
        _PrimaryGroupId = $(if ($null -ne $Computer.PrimaryGroupID) { [int]$Computer.PrimaryGroupID } else { 0 })
        _LastLogonDate  = $Computer.LastLogonDate
        _PwdLastSet     = $Computer.PasswordLastSet
        _Spns           = $(if ($null -ne $Computer.servicePrincipalName) { @($Computer.servicePrincipalName) } else { @() })
        _ReasonSubs     = [System.Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
        _ProofItem      = ''
        _LeadItem       = ''
        _LastGpoTime    = $null
        _SharedIp       = ''
        _SharedNames    = ''
        _Dn             = $dn
        _AnsweredAsSelf = $false
        _SpnNoted       = $false
        _DnsName        = $dnsName
        _Ips            = @()
        _Details        = New-Object System.Collections.Generic.List[string]
        _NoAdContact    = $false
        _NeedsPtr       = $false
        _Done           = $false
        # 2.0.0: facts for the confidence rules (Get-VerdictEvidence). _Proofs: the methods
        # that proved another machine holds the address (WinRM, RDP, SharedIp, PTR, ScriptHost).
        _Proofs         = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        _Net            = $null
        _HasRemoteData  = $false
        _ScCodes        = ''
        _SubnetAlert    = $null
        _KerberosSkew   = $false
        _GpoFromRegistry = $false
        _GpoLogUnread   = $false
        _GpoFailTicks   = $null
        _RegUtc         = $null
        _RegStatus      = $null
        _RegEmpty       = $false
        _GraceMinutes   = $null
        _BootTime       = $null
        _RpcKind        = ''
        _RpcService     = ''
        _Evidence       = New-Object System.Collections.Generic.List[object]
        # 2.2.0: the installed software (Set-SoftwareOutcome, Set-SoftwareSkipped). _SwState: Read
        # or the reason why it was not read (one of SoftwareSkipKeys).
        _SwState        = ''
        _SwText         = ''
        _SwError        = ''
        _SwNotes        = ''
        _SwMs           = [long]0
        _SwTotal        = 0
        _SwTruncated    = $false
    }

    if ($null -eq $Computer.LastLogonDate) { Add-ReasonDetail -Row $row -Text 'LastLogonDate is empty, age taken from whenCreated' -Keys @('NoLogonDate') }
    if ($null -eq $Computer.PasswordLastSet) { Add-ReasonDetail -Row $row -Text 'PasswordLastSet is empty, age taken from whenCreated' -Keys @('NoPwdDate') }

    if (($null -ne $row.DaysSinceLogon) -and ($row.DaysSinceLogon -gt $Cfg.DeadDays)) {
        Add-ReasonDetail -Row $row -Text ("No logon for {0} days" -f $row.DaysSinceLogon) -Keys @('NoLogon') -Values @([string]$row.DaysSinceLogon)
        $row.Status = 'DEAD'
        $row._Dead = $true
        $row._Done = $true
        return $row
    }

    if (Test-NoAdContactAge -Row $row -Cfg $Cfg) { $row._NoAdContact = $true }

    return $row
}

function Set-NetworkResult {
    # Stages 2 and 3. Net is $null when the worker returned nothing.
    param([Parameter(Mandatory = $true)]$Row, [AllowNull()]$Net)

    if ($null -eq $Net) {
        Add-ReasonDetail -Row $Row -Text 'network check returned no result' -Keys @('NoNetResult')
        Complete-Row -Row $Row -Status 'ACCESS_ERROR' -Alive $false
        return
    }

    $Row._Net = $Net
    $Row.IP = [string]$Net.Ip
    $Row._Ips = @($Net.Ips)
    $Row._Responds = [bool]($Net.Resolved -and ($Net.Ping -or $Net.Port))

    if (-not $Net.Resolved) {
        # 2.0.0: the fixed DNS texts get labels, so Reason is not English.
        $dnsKey = switch -regex ([string]$Net.DnsError) { 'timeout' { 'DnsTimeout' } 'IPv4' { 'DnsNoIpv4' } default { 'DnsNotResolved' } }
        Add-ReasonDetail -Row $Row -Text ([string]$Net.DnsError) -Keys @($dnsKey)
        Complete-Row -Row $Row -Status 'NO_DNS' -Alive $false
    } elseif ($Net.Port) {
        if ($Net.PortRescued) {
            Add-NoteDetail -Row $Row -Text 'WinRM port answered on the second try'
        }
        return
    } elseif ($Net.Ping) {
        Add-ReasonDetail -Row $Row -Text 'responds to ping, WinRM port is closed' -Keys @('NoWinRm')
        # 1.3.1: the port gave no answer twice (PortRetryTimeoutMs); the RPC/SMB check says more.
        $Row._RpcCheck = $true
        Complete-Row -Row $Row -Status 'NO_WINRM' -Alive $true
    } else {
        Add-ReasonDetail -Row $Row -Text 'no ping, WinRM port is closed' -Keys @('NoPing')
        Complete-Row -Row $Row -Status 'OFFLINE' -Alive $false
    }
}

function Set-DeadNetworkResult {
    # 1.2.0: DEAD comes from AD alone (no logon for DeadDays), but a live machine with a broken
    # trust also stops logging on. The network result only says whether something answers on
    # the address: the status stays DEAD, a DEAD that answers is never a cleanup candidate,
    # and the RDP check may confirm that it is the machine itself (Set-RdpResult).
    param([Parameter(Mandatory = $true)]$Row, [AllowNull()]$Net)

    if ($null -eq $Net) {
        # Unknown is not "does not answer": fail closed for the cleanup list.
        $Row._Responds = $true
        Add-NoteDetail -Row $Row -Text 'network check returned no result: not a cleanup candidate'
        return
    }
    $Row._Net = $Net
    $Row.IP = [string]$Net.Ip
    $Row._Ips = @($Net.Ips)
    if (-not $Net.Resolved -or -not ($Net.Ping -or $Net.Port)) { return }
    $Row._Responds = $true
    $how = @()
    if ($Net.Ping) { $how += 'ping' }
    if ($Net.Port) { $how += 'WinRM port' }
    Add-NoteDetail -Row $Row -Text ('Answers on the network ({0}): not a cleanup candidate' -f ($how -join ', '))
}

function Get-LocalIPv4 {
    # The IPv4 addresses of this machine (interfaces that are up, no loopback). Read only.
    $list = New-Object System.Collections.Generic.List[string]
    foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }
        foreach ($unicast in $nic.GetIPProperties().UnicastAddresses) {
            $address = $unicast.Address
            if ($address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }
            if ([System.Net.IPAddress]::IsLoopback($address)) { continue }
            $text = $address.ToString()
            if (-not $list.Contains($text)) { $list.Add($text) }
        }
    }
    return , $list.ToArray()
}

function Write-ScriptHostLog {
    $ipsText = if (@($script:ScriptHostIps).Count -gt 0) { @($script:ScriptHostIps) -join ', ' } else { 'none read' }
    $nameText = if ($script:ScriptHostName) { $script:ScriptHostName } else { 'unknown' }
    Write-Log ('Script machine: {0}, IPv4 {1}. It is not checked; an object whose DNS has only these addresses is a stale record.' -f
        (Get-SingleLine $nameText 63), (Get-SingleLine $ipsText 200))
}

function Set-ScriptHostIpResults {
    # 1.2.1: an object whose DNS address is an address of the machine that runs the script
    # (an old object with the address of the admin machine). The script machine knows its own addresses
    # and its own name, so this is proof of a stale DNS record, without any network check.
    # All addresses of the object on this machine: like StaleDns (old password:
    # NO_AD_CONTACT_OFFLINE, otherwise DNS_MISMATCH; DEAD stays DEAD), no remote, RDP or PTR.
    # Only some of them: a note. Returns how many objects were marked.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows,
        [AllowEmptyString()][string]$HostName,
        [AllowEmptyCollection()][string[]]$HostIps
    )
    $local = @($HostIps | Where-Object { $_ })
    if ($local.Count -eq 0) { return 0 }
    $shownHost = if ($HostName) { Get-SingleLine $HostName 63 } else { 'this machine' }
    $marked = 0
    foreach ($row in $Rows) {
        $ips = @($row._Ips | Where-Object { $_ })
        if ($ips.Count -eq 0) { continue }
        $mine = @($ips | Where-Object { $local -contains $_ })
        if ($mine.Count -eq 0) { continue }
        $ip = [string]$mine[0]
        if ($mine.Count -lt $ips.Count) {
            Add-NoteDetail -Row $row -Text ('IP {0} is an address of the machine running the script ({1})' -f $ip, $shownHost)
            continue
        }
        Add-ReasonDetail -Row $row -Text ('IP {0} is the machine running the script ({1})' -f $ip, $shownHost) -Keys @('ScriptHostIp') `
            -Values @($ip, $shownHost) -Proof
        [void]$row._Proofs.Add('ScriptHost')
        $row.IP = $ip
        $row._NeedsPtr = $false
        if (-not $row._Dead) {
            $row.Status = if ($row._NoAdContact) { 'NO_AD_CONTACT_OFFLINE' } else { 'DNS_MISMATCH' }
            $row._Done = $true
        }
        $marked++
    }
    return $marked
}

function Test-SameHost {
    param([Parameter(Mandatory = $true)]$Row, [AllowEmptyString()][string]$HostName)
    $short = ($HostName -split '\.')[0]
    return (($short -ieq $Row.Name) -or ($short -ieq $Row._SamName))
}

function Set-RemoteFailure {
    # A connection failure goes to the PTR check. A timeout never does: it says nothing
    # about the identity of the host, and the Details text must stay "timeout".
    # 1.3.1: Key and Text, for the second try: Key is the Reason label that goes first, Text
    # the English detail in front of the error.
    param(
        [Parameter(Mandatory = $true)]$Row,
        [AllowEmptyString()][string]$Message,
        [AllowEmptyString()][string]$ErrorCode = '',
        [switch]$Timeout,
        [AllowEmptyString()][string]$Key = '',
        [AllowEmptyString()][string]$Text = ''
    )
    if ($Timeout) {
        $timeoutText = if ($Text) { $Text } else { 'timeout' }
        $timeoutKeys = if ($Key) { @($Key, 'timeout') } else { @('timeout') }
        Add-ReasonDetail -Row $Row -Text $timeoutText -Keys $timeoutKeys
    } else {
        $keys = Get-ErrorReasonKeys -Message $Message -ErrorCode $ErrorCode
        if (Test-KerberosSkew -Keys $keys -ErrorCode $ErrorCode) {
            # 1.2.2: Kerberos refused because of the clock (KRB_AP_ERR_SKEW, 0x80090324 or 1398).
            # The server checks the time only after it decrypted the ticket with the key of
            # this computer account, so this is the machine itself: TIME_SKEW, Likely, and no
            # PTR, shared IP or RDP check. With an old password the NO_AD_CONTACT rule wins.
            $allKeys = @('KerberosSkew') + @($keys)
            Add-ReasonDetail -Row $Row -Text ('[{0}] {1}' -f (@($keys) -join ' '), (Get-SingleLine $Message 160)) -Keys $allKeys -Proof
            $Row._KerberosSkew = $true
            $Row._RemoteFailed = $true
            Complete-Row -Row $Row -Status 'TIME_SKEW' -Alive $true
            return
        }
        $prefix = if ($Text) { $Text + ': ' } else { '' }
        $allKeys = if ($Key) { @($Key) + @($keys) } else { @($keys) }
        if ($keys.Count -gt 0) {
            # The code goes first: the message is cut at 160 characters, often before it.
            Add-ReasonDetail -Row $Row -Text ($prefix + ('[{0}] {1}' -f ($keys -join ' '), (Get-SingleLine $Message 160))) -Keys $allKeys
        } elseif ($Key) {
            Add-ReasonDetail -Row $Row -Text ($prefix + (Get-SingleLine $Message 160)) -Keys $allKeys
        } else {
            # 2.0.0: no code and no label: a fixed label in Reason, the text in Details.
            Add-ReasonDetail -Row $Row -Text (Get-SingleLine $Message 160) -Keys @('RemoteNoCode')
        }
        $Row._NeedsPtr = $true
        $Row._RemoteFailed = $true
    }
    Complete-Row -Row $Row -Status 'ACCESS_ERROR' -Alive $true
}

function Test-KerberosSkew {
    # 1.2.2: Kerberos refused because of the clock (0x80090324 in the message or 1398).
    param([AllowEmptyCollection()][string[]]$Keys = @(), [AllowEmptyString()][string]$ErrorCode = '')
    foreach ($code in $script:KerberosSkewCodes) {
        if ((@($Keys) -contains $code) -or ($ErrorCode -eq $code)) { return $true }
    }
    return $false
}

function Test-KerberosPrincipal {
    # 2.2.1: Kerberos refused the ticket as made for another account (0x80090322 in the message or
    # as the code). Only this code: the transport code -2144108387 alone says nothing about it.
    param([AllowNull()]$Outcome)
    if (($null -eq $Outcome) -or ($Outcome.Kind -ne 'Failed')) { return $false }
    $keys = Get-ErrorReasonKeys -Message ([string]$Outcome.Message) -ErrorCode ([string]$Outcome.ErrorCode)
    return (@($keys) -contains $script:KerberosPrincipalCode)
}

function Test-RemoteRetry {
    # 1.3.1: every failure of the first pass gets a second try (no verdict that
    # is not checked), except the Kerberos clock refusal, which is proof that this is the machine
    # itself. Data never: a wrong hostname is proof too. No outcome at all is a failure.
    # 2.2.1: a second exception: Kerberos 0x80090322. It is not
    # temporary: in a full scan every such machine failed on the second try too, and it cost minutes.
    param([AllowNull()]$Outcome)
    if ($null -eq $Outcome) { return $true }
    if ($Outcome.Kind -eq 'Data') { return $false }
    if ($Outcome.Kind -eq 'Failed') {
        $code = [string]$Outcome.ErrorCode
        $keys = Get-ErrorReasonKeys -Message ([string]$Outcome.Message) -ErrorCode $code
        if (Test-KerberosSkew -Keys $keys -ErrorCode $code) { return $false }
        if (Test-KerberosPrincipal -Outcome $Outcome) { return $false }
    }
    return $true
}

function Test-WinRmNoAnswer {
    # 1.3.1: the failure says WinRM did not answer in time (-2144108250 or 0x80338126).
    param([Parameter(Mandatory = $true)]$Outcome)
    $code = [string]$Outcome.ErrorCode
    if ($script:WinRmNoAnswerCodes -contains $code) { return $true }
    $keys = Get-ErrorReasonKeys -Message ([string]$Outcome.Message) -ErrorCode $code
    foreach ($key in $keys) { if ($script:WinRmNoAnswerCodes -contains $key) { return $true } }
    return $false
}

function Set-RetryOutcome {
    # 1.3.1: applies the outcome of the second try. Answered: the real status, with the note
    # that WinRM is slow. Failed again: ACCESS_ERROR that says what happened on the second try,
    # and the machine goes to the RPC/SMB check (unless Kerberos proved a clock problem).
    param(
        [Parameter(Mandatory = $true)]$Row,
        [AllowNull()]$Outcome,
        [Parameter(Mandatory = $true)]$Cfg,
        [datetime]$Now
    )
    $Row._WinRmRetried = $true
    if (($null -ne $Outcome) -and ($Outcome.Kind -eq 'Data')) {
        $Row._WinRmRescued = $true
        Set-RemoteResult -Row $Row -Data $Outcome.Data -Cfg $Cfg -Now $Now
        Add-ReasonDetail -Row $Row -Text ('WinRM slow: answered on the second try (OpenTimeout {0} sec)' -f $Cfg.RetryOpenTimeoutSec) -Keys @('WinRmSlow')
        return
    }
    $Row._RpcCheck = $true
    if ($null -eq $Outcome) {
        Set-RemoteFailure -Row $Row -Message 'no data returned on the second try' -Key 'WinRmRetryFailed' -Text 'second WinRM try'
        return
    }
    if ($Outcome.Kind -eq 'Timeout') {
        if (($null -ne $Outcome.PSObject.Properties['TimeoutKind']) -and ($Outcome.TimeoutKind -eq 'Stage')) {
            Set-RemoteFailure -Row $Row -Message '' -Timeout -Key 'WinRmRetryNotRun' `
                -Text ('timeout: the second try did not finish before the stage limit ({0} sec)' -f $Cfg.RemoteBatchTimeoutSec)
        } else {
            Set-RemoteFailure -Row $Row -Message '' -Timeout -Key 'WinRmRetryTimeout' `
                -Text ('timeout: did not finish within {0} sec on the second try either' -f $Cfg.RetryMachineTimeoutSec)
        }
        return
    }
    $code = [string]$Outcome.ErrorCode
    $keys = Get-ErrorReasonKeys -Message ([string]$Outcome.Message) -ErrorCode $code
    if (Test-KerberosSkew -Keys $keys -ErrorCode $code) {
        $Row._RpcCheck = $false
        Set-RemoteFailure -Row $Row -Message ([string]$Outcome.Message) -ErrorCode $code
        return
    }
    if (Test-WinRmNoAnswer -Outcome $Outcome) {
        Set-RemoteFailure -Row $Row -Message ([string]$Outcome.Message) -ErrorCode $code -Key 'WinRmNoAnswer' `
            -Text ('WinRM did not answer within {0} sec on the second try' -f $Cfg.RetryOpenTimeoutSec)
        return
    }
    Set-RemoteFailure -Row $Row -Message ([string]$Outcome.Message) -ErrorCode $code
    Add-ReasonDetail -Row $Row -Text 'the same failure on the second WinRM try' -Keys @('WinRmRetryFailed')
}

function Write-RetryLog {
    # 1.3.1: how many machines got the second WinRM try and how many answered on it.
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows, [Parameter(Mandatory = $true)]$Cfg)
    $retried = @($Rows | Where-Object { $_._WinRmRetried }).Count
    $rescued = @($Rows | Where-Object { $_._WinRmRescued }).Count
    if ($null -ne $script:RetryStats) {
        $script:RetryStats.WinRmRetried = $retried
        $script:RetryStats.WinRmRescued = $rescued
    }
    $level = if (($retried - $rescued) -gt 0) { 'WARN' } else { 'INFO' }
    Write-Log ('Remote retry: {0} machines got a second try (ThrottleLimit {1}, OpenTimeout {2} sec), {3} answered on it, {4} failed again.' -f
        $retried, $Cfg.RetryThrottleLimit, $Cfg.RetryOpenTimeoutSec, $rescued, ($retried - $rescued)) $level
}

function New-RetryStats {
    return [pscustomobject]@{
        WinRmRetried = 0; WinRmRescued = 0; PortRetried = 0; PortRescued = 0
        RpcChecked = 0; RpcAnswered = 0; RpcServiceRead = 0
    }
}

function Set-RpcResult {
    # 1.3.1: the result of the RPC/SMB check, in Details and Reason. Information only: the status
    # does not change (an open SMB port does not prove which machine holds the address).
    # Returns the kind: Service, Unread, None or NoResult.
    param([Parameter(Mandatory = $true)]$Row, [AllowNull()]$Result, [Parameter(Mandatory = $true)]$Cfg)
    # 2.0.0: the kind (and the service state) stay on the row for the confidence rules.
    if ($null -eq $Result) {
        Add-ReasonDetail -Row $Row -Text 'RPC/SMB check returned no result' -Keys @('RpcNoResult')
        $Row._RpcKind = 'NoResult'
        return 'NoResult'
    }
    $open = New-Object System.Collections.Generic.List[string]
    if ($Result.Rpc) { $open.Add([string]$Cfg.RpcPort) }
    if ($Result.Smb) { $open.Add([string]$Cfg.SmbPort) }
    if ($open.Count -eq 0) {
        Add-ReasonDetail -Row $Row -Text ('no answer on RPC/SMB either (TCP {0} and {1} closed)' -f $Cfg.RpcPort, $Cfg.SmbPort) -Keys @('RpcNone')
        $Row._RpcKind = 'None'
        return 'None'
    }
    $openText = $open -join ', '
    $service = [string]$Result.Service
    $Row._RpcKind = 'Unread'
    if ($service -and ($service -match '^[A-Za-z]{1,20}(, [A-Za-z]{1,20})?$')) {
        Add-ReasonDetail -Row $Row -Text ('RPC/SMB answer (TCP {0} open), WinRM service: {1}' -f $openText, $service) `
            -Keys @('RpcService') -Values @($service, $openText)
        $Row._RpcKind = 'Service'
        $Row._RpcService = $service
        return 'Service'
    }
    # 1.3.2: "Cannot find any service with service name 'WinRM'" (NoServiceFoundForGivenName):
    # WinRM is on every Windows, so the list of services was not readable, most likely no rights
    # or no trust. Its own label instead of the English text.
    # 2.0.0: ServiceController gives the Win32 code: 5 access denied, 1060 no such service
    # (WinRM is on every Windows, so the list was not readable). Both: no rights or no trust.
    $errorId = if ($null -ne $Result.PSObject.Properties['ServiceErrorId']) { [string]$Result.ServiceErrorId } else { '' }
    $errorCode = if ($null -ne $Result.PSObject.Properties['ServiceErrorCode']) { [string]$Result.ServiceErrorCode } else { '' }
    if ((-not $service) -and ((@('5', '1060') -contains $errorCode) -or ($errorId -match 'NoServiceFoundForGivenName') -or ([string]$Result.ServiceError -match '(?i)Cannot find any service'))) {
        Add-ReasonDetail -Row $Row -Text ('RPC/SMB answer (TCP {0} open), services not readable (probably no rights or no trust): {1}' -f $openText, (Get-SingleLine ([string]$Result.ServiceError) 100)) `
            -Keys @('RpcServiceDenied') -Values @($openText)
        return 'Unread'
    }
    $why = if ($service) { 'state not readable' } else { Get-SingleLine ([string]$Result.ServiceError) 100 }
    if (-not $why) { $why = 'no answer' }
    # 2.0.0: Reason shows the code (language independent), Details the text.
    $code = if ($errorCode) { $errorCode } elseif ($service) { 'state' } else { '?' }
    Add-ReasonDetail -Row $Row -Text ('RPC/SMB answer (TCP {0} open), WinRM service not read: {1}' -f $openText, $why) `
        -Keys @('RpcServiceUnread') -Values @($openText, $code)
    return 'Unread'
}

function Invoke-RpcStage {
    # 1.3.1: for the machines that failed the second WinRM try and the NO_WINRM ones. Skips the
    # machines with proof that another machine holds the address. Mock: results by name.
    param(
        [Parameter(Mandatory = $true)][object[]]$Rows,
        [Parameter(Mandatory = $true)]$Cfg,
        [AllowNull()]$Mock
    )
    $candidates = @(foreach ($row in $Rows) { if ($row._RpcCheck -and (-not $row._ProofItem)) { $row } })
    if ($candidates.Count -eq 0) {
        Write-Log 'RPC/SMB check: no machine needs it.'
        return
    }
    Write-Log ('RPC/SMB check (read-only): {0} machines, TCP {1} and {2} with {3} ms, then the WinRM service state through RPC.' -f
        $candidates.Count, $Cfg.RpcPort, $Cfg.SmbPort, $Cfg.PortRetryTimeoutMs)
    if ($null -ne $Mock) {
        $results = $Mock.Rpc
    } else {
        $items = @(foreach ($row in $candidates) { [pscustomobject]@{ Key = $row.Name; Ip = $row.IP; DnsName = $row._DnsName } })
        $options = @{ RpcPort = $Cfg.RpcPort; SmbPort = $Cfg.SmbPort; TimeoutMs = $Cfg.PortRetryTimeoutMs }
        $results = Invoke-ParallelWork -Items $items -Work $script:RpcWork -Options $options `
            -Threads $Cfg.NetworkThreads -TimeoutSec $Cfg.RpcStageTimeoutSec -Activity 'RPC/SMB checks'
    }
    $kinds = @{ Service = 0; Unread = 0; None = 0; NoResult = 0 }
    $states = @{}
    foreach ($row in $candidates) {
        $result = $null
        if ($results.ContainsKey($row.Name)) { $result = $results[$row.Name] }
        $kind = Set-RpcResult -Row $row -Result $result -Cfg $Cfg
        $kinds[$kind]++
        if ($kind -eq 'Service') {
            $state = ([string]$result.Service -split ',')[0]
            if ($states.ContainsKey($state)) { $states[$state]++ } else { $states[$state] = 1 }
        }
    }
    $stateText = (@($states.GetEnumerator() | Sort-Object -Property Key | ForEach-Object { '{0} {1}' -f $_.Key, $_.Value }) -join ', ')
    if (-not $stateText) { $stateText = 'none' }
    Write-Log ('RPC/SMB check: {0} machines, {1} answer on RPC or SMB (WinRM service read on {2}: {3}; not read on {4}), {5} answer on neither, {6} without a result.' -f
        $candidates.Count, ($kinds.Service + $kinds.Unread), $kinds.Service, $stateText, $kinds.Unread, $kinds.None, $kinds.NoResult)
    if ($null -ne $script:RetryStats) {
        $script:RetryStats.RpcChecked = $candidates.Count
        $script:RetryStats.RpcAnswered = $kinds.Service + $kinds.Unread
        $script:RetryStats.RpcServiceRead = $kinds.Service
    }
}

function ConvertTo-GpoCodeNumber {
    # 1.3.2: "0x54B" or "1355" as a number, $null when it is neither.
    param([AllowEmptyString()][string]$Code)
    $number = [uint32]0
    if ($Code -match '^0[xX]([0-9A-Fa-f]{1,8})$') { return [int64][Convert]::ToUInt32($Matches[1], 16) }
    if ([uint32]::TryParse($Code, [ref]$number)) { return [int64]$number }
    return $null
}

function Get-GpoCycles {
    # 1.3.2: the computer policy runs of the log. A run is a success event (8000, 8004, 8006).
    # It is empty, not a success, when within GpoCycleWindowSec of it there is an event from
    # GpoEmptyCycleEventIds (7326: no DC found) or one from GpoEmptyCycleCodeEventIds (7320,
    # 7017) with a code from GpoEmptyCycleCodes (0x54B). Example: 8004 "in 0 seconds"
    # with 7326 in the same second. Text as the remote block returns it (newest first or not).
    # Returns the newest real run (LastGoodUtc, UTC) and the newest run of any kind.
    param(
        [AllowEmptyString()][string]$SuccessText,
        [AllowEmptyString()][string]$MarkersText,
        [Parameter(Mandatory = $true)]$Cfg
    )
    $runs = New-Object System.Collections.Generic.List[object]
    if ($SuccessText) {
        foreach ($record in ($SuccessText -split [string][char]0x1E)) {
            $fields = $record -split [string][char]0x1F
            $ticks = 0L
            $id = 0
            if (($fields.Count -lt 2) -or (-not [long]::TryParse($fields[0], [ref]$ticks)) -or (-not [int]::TryParse($fields[1], [ref]$id))) { continue }
            $runs.Add([pscustomobject]@{ Ticks = $ticks; Id = $id; Empty = $false; Why = '' })
        }
    }
    $markers = New-Object System.Collections.Generic.List[object]
    if ($MarkersText) {
        foreach ($record in ($MarkersText -split [string][char]0x1E)) {
            $fields = $record -split [string][char]0x1F
            $ticks = 0L
            $id = 0
            if (($fields.Count -lt 2) -or (-not [long]::TryParse($fields[0], [ref]$ticks)) -or (-not [int]::TryParse($fields[1], [ref]$id))) { continue }
            $code = if ($fields.Count -ge 3) { [string]$fields[2] } else { '' }
            $markers.Add([pscustomobject]@{ Ticks = $ticks; Id = $id; Code = $code; Number = (ConvertTo-GpoCodeNumber -Code $code) })
        }
    }
    $window = [long]$Cfg.GpoCycleWindowSec * 10000000
    $emptyIds = @($Cfg.GpoEmptyCycleEventIds)
    $codeIds = @($Cfg.GpoEmptyCycleCodeEventIds)
    $emptyCodes = @($Cfg.GpoEmptyCycleCodes | ForEach-Object { [int64]$_ })
    foreach ($run in $runs) {
        foreach ($marker in $markers) {
            if ([math]::Abs($marker.Ticks - $run.Ticks) -gt $window) { continue }
            $hit = ($emptyIds -contains $marker.Id) -or
                (($codeIds -contains $marker.Id) -and ($null -ne $marker.Number) -and ($emptyCodes -contains $marker.Number))
            if ($hit) {
                $run.Empty = $true
                $run.Why = (('{0} {1}' -f $marker.Id, $marker.Code).Trim())
                break
            }
        }
    }
    $sorted = @($runs | Sort-Object -Property Ticks -Descending)
    $good = @($sorted | Where-Object { -not $_.Empty } | Select-Object -First 1)
    $newest = @($sorted | Select-Object -First 1)
    $lastGood = if ($good.Count -gt 0) { $good[0] } else { $null }
    $emptyAfter = @($sorted | Where-Object { $_.Empty -and (($null -eq $lastGood) -or ($_.Ticks -gt $lastGood.Ticks)) })
    return [pscustomobject]@{
        LastGoodUtc = $(if ($null -ne $lastGood) { [datetime]::new($lastGood.Ticks, [DateTimeKind]::Utc) })
        LastGoodId  = $(if ($null -ne $lastGood) { $lastGood.Id })
        Newest      = $(if ($newest.Count -gt 0) { $newest[0] })
        NewestEmpty = (($newest.Count -gt 0) -and $newest[0].Empty)
        EmptyAfter  = $emptyAfter.Count
        EmptyRuns   = @($sorted | Where-Object { $_.Empty })
        Runs        = $sorted.Count
    }
}

function Format-GpoErrorItem {
    # 1.3.2: one kind of error for the GpoErrors column and the notes. For the IDs in
    # GpoCodeEventIds (7016, 7017, 7320, 7326) the code instead of the message, which says
    # "Completed..." and misleads; for the others the code in front of the message.
    param([int]$Id, [AllowEmptyString()][string]$Code, [AllowEmptyString()][string]$Message, [int]$Count, [Parameter(Mandatory = $true)]$Cfg)
    if ($Code -and (@($Cfg.GpoCodeEventIds) -contains $Id)) { return ('{0} x{1} [{2}]' -f $Id, $Count, $Code) }
    if ($Code) { return ('{0} x{1} [{2}]: {3}' -f $Id, $Count, $Code, $Message) }
    return ('{0} x{1}: {2}' -f $Id, $Count, $Message)
}

function Group-GpoKind {
    # 2.0.0: groups by Kind in the order of first appearance. Group-Object sorts the groups on
    # PowerShell 7 but not on 5.1, and the order shows in GpoErrors and Reason.
    param([AllowEmptyCollection()][object[]]$Items)
    $groups = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $order = [System.Collections.Generic.List[string]]::new()
    foreach ($item in @($Items)) {
        if ($null -eq $item) { continue }
        $key = [string]$item.Kind
        if (-not $groups.ContainsKey($key)) { $groups[$key] = [System.Collections.Generic.List[object]]::new(); $order.Add($key) }
        $groups[$key].Add($item)
    }
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($key in $order) { $result.Add([pscustomobject]@{ Name = $key; Count = $groups[$key].Count; Group = [object[]]$groups[$key].ToArray() }) }
    # Unrolled on purpose: the callers pipe the groups (Select-Object, ForEach-Object).
    return $result.ToArray()
}

function Get-GpoClassification {
    # Sorts the scanned events against the last real computer policy run (Get-GpoCycles).
    # 1.3.2: GPO_ERROR only when no real run followed the error. An error
    # newer than the last real run whose kind (ID and code) also came before that run is
    # recurring: the policies still apply, so it is a note only ("Recurring", example:
    # 7320 0x5 every 15 min, 8004 runs between them). A new kind after the last real run counts.
    # 1.2.2: IDs in GpoIgnoredEventIds (normal behavior, such as Software Installation 6035
    # deferred and 6016 completed) are left out at any level: no warning, no error, no Details.
    param(
        [AllowNull()]$LastSuccessUtc,
        [AllowEmptyString()][string]$EventsText,
        [Parameter(Mandatory = $true)]$Cfg
    )

    $errors = New-Object System.Collections.Generic.List[object]
    $warnings = 0
    $ignored = 0
    $ignoredIds = @($Cfg.GpoIgnoredEventIds)
    # 2.0.1: the user policy processing (IDs in GpoUserEventIds, or the event text
    # matches GpoUserMessagePattern) is not the computer: its errors are a note only.
    $userIds = @($Cfg.GpoUserEventIds)
    $userPattern = [string]$Cfg.GpoUserMessagePattern
    $userErrors = New-Object System.Collections.Generic.List[object]
    if ($EventsText) {
        foreach ($record in ($EventsText -split [string][char]0x1E)) {
            # Five fields from 1.3.2 (ticks, level, id, code, message); four before.
            $fields = $record -split [string][char]0x1F, 5
            $ticks = 0L
            if (($fields.Count -lt 4) -or (-not [long]::TryParse($fields[0], [ref]$ticks))) { continue }
            $code = ''
            $message = $fields[3]
            if ($fields.Count -ge 5) {
                $code = $fields[3]
                $message = $fields[4]
                if ($code -and ($code -notmatch '^0x[0-9A-Fa-f]{1,8}$')) { $code = '' }
            }
            $id = 0
            if (-not [int]::TryParse($fields[2], [ref]$id)) { continue }
            if ($ignoredIds -contains $id) {
                $ignored++
                continue
            }
            $level = [int]$fields[1]
            if (@($Cfg.GpoErrorLevels) -contains $level) {
                if (($userIds -contains $id) -or ($userPattern -and ($message -match $userPattern))) {
                    $userErrors.Add([pscustomobject]@{ Ticks = $ticks; Id = $id; Code = $code; Message = $message; Kind = ('{0} {1}' -f $id, $code).Trim() })
                    continue
                }
                $errors.Add([pscustomobject]@{ Ticks = $ticks; Id = $id; Code = $code; Message = $message; Kind = ('{0} {1}' -f $id, $code).Trim() })
            } elseif (@($Cfg.GpoWarningLevels) -contains $level) {
                $warnings++
            }
        }
    }

    $lastTicks = $null
    if ($null -ne $LastSuccessUtc) { $lastTicks = ([datetime]$LastSuccessUtc).ToUniversalTime().Ticks }
    $beforeKinds = New-Object System.Collections.Generic.HashSet[string]
    $older = New-Object System.Collections.Generic.List[object]
    foreach ($item in $errors) {
        if (($null -ne $lastTicks) -and ($item.Ticks -le $lastTicks)) {
            [void]$beforeKinds.Add($item.Kind)
            $older.Add($item)
        }
    }
    $fresh = New-Object System.Collections.Generic.List[object]
    $recurring = New-Object System.Collections.Generic.List[object]
    foreach ($item in $errors) {
        if (($null -ne $lastTicks) -and ($item.Ticks -le $lastTicks)) { continue }
        if ($beforeKinds.Contains($item.Kind)) { $recurring.Add($item) } else { $fresh.Add($item) }
    }

    $summary = @()
    foreach ($group in @(Group-GpoKind -Items $fresh.ToArray() | Select-Object -First $Cfg.GpoErrorMaxItems)) {
        $first = $group.Group[0]
        $summary += (Format-GpoErrorItem -Id $first.Id -Code $first.Code -Message $first.Message -Count $group.Count -Cfg $Cfg)
    }
    # Recurring kinds: the count over the whole scan window, before and after the last run.
    $recurringKinds = @()
    foreach ($group in @(Group-GpoKind -Items $recurring.ToArray())) {
        $all = @($errors | Where-Object { $_.Kind -eq $group.Name }).Count
        $recurringKinds += [pscustomobject]@{ Kind = $group.Name; Count = $all }
    }
    $olderKinds = @(Group-GpoKind -Items $older.ToArray() | ForEach-Object { $_.Name })
    # Older errors of a recurring kind are already in the recurring note.
    $recurringSet = @($recurringKinds | ForEach-Object { $_.Kind })
    $olderOther = @($older | Where-Object { $recurringSet -notcontains $_.Kind }).Count

    # 2.0.0: the newest error that counts (UTC ticks), for the confidence rules.
    $freshNewest = $null
    foreach ($item in $fresh) { if (($null -eq $freshNewest) -or ($item.Ticks -gt $freshNewest)) { $freshNewest = $item.Ticks } }

    $userKinds = @()
    foreach ($group in @(Group-GpoKind -Items $userErrors.ToArray() | Select-Object -First $Cfg.GpoErrorMaxItems)) {
        $userKinds += [pscustomobject]@{ Kind = $group.Name; Count = $group.Count }
    }

    return [pscustomobject]@{
        ErrorCount = $fresh.Count; Summary = $summary; OlderErrors = $older.Count; OlderOther = $olderOther; OlderKinds = $olderKinds
        Recurring = $recurringKinds; Warnings = $warnings; Ignored = $ignored; FreshNewestTicks = $freshNewest; UserKinds = $userKinds
    }
}

function Test-RpcUnavailable {
    # 1.3.2: the event log of the machine did not answer: "The RPC server is unavailable"
    # (RPC_S_SERVER_UNAVAILABLE, 1722 = 0x800706BA). Not an access error.
    param([AllowEmptyString()][string]$Message, [AllowEmptyString()][string]$Code)
    if ($Code -match '(?i)\b0x800706BA\b') { return $true }
    return ($Message -match '(?i)RPC server is unavailable|0x800706BA')
}

function Get-SecureChannelState {
    # Reads nltest /sc_query without its text labels, which depend on the OS language.
    # Uses only the exit code, the hex codes of the "Status = <dec> 0x<hex>" lines and the
    # \\DC name. False only on proof of a broken trust: a code from BrokenCodes
    # (SecureChannelBrokenCodes). Any other non-zero code, such as 0x51f (no DC), and anything
    # unclear is Error, which goes to Details and never changes the status.
    param(
        [AllowNull()]$ExitCode,
        [AllowEmptyString()][string]$Output,
        [AllowEmptyString()][string]$RunError,
        [Parameter(Mandatory = $true)][int[]]$BrokenCodes
    )

    # Key and Values: the Reason label (SecureChannelBroken or SecureChannelCheck). Dc: the DC
    # named in the output (also when the check failed), for the SecureChannelDC column.
    $dc = ''
    if ($RunError) {
        $text = Get-SingleLine $RunError 100
        return [pscustomobject]@{ Value = 'Error'; Detail = 'Secure channel check: ' + $text; Key = 'SecureChannelCheck'; Values = @($text); Dc = $dc }
    }

    $codes = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($Output -split [string][char]0x1E)) {
        foreach ($match in [regex]::Matches($line, '=\s*-?\d+\s+0x([0-9A-Fa-f]{1,8})\b')) {
            $codes.Add('0x' + $match.Groups[1].Value.ToLowerInvariant())
        }
        if (-not $dc) {
            $name = [regex]::Match($line, '\\\\([A-Za-z0-9][A-Za-z0-9.-]{0,252})')
            if ($name.Success) { $dc = $name.Groups[1].Value }
        }
    }
    $exitText = if ($null -ne $ExitCode) { [string]$ExitCode } else { 'none' }
    $dcText = if ($dc) { ', DC ' + $dc } else { '' }

    if ($codes.Count -eq 0) {
        $text = 'nltest output not readable, exit {0}' -f $exitText
        return [pscustomobject]@{ Value = 'Error'; Detail = 'Secure channel check: ' + $text; Key = 'SecureChannelCheck'; Values = @($text); Dc = $dc }
    }
    $failed = @($codes | Where-Object { [Convert]::ToUInt32($_.Substring(2), 16) -ne 0 })
    $broken = @($failed | Where-Object { $BrokenCodes -contains [int64][Convert]::ToUInt32($_.Substring(2), 16) })
    if ($broken.Count -gt 0) {
        return [pscustomobject]@{
            Value  = 'False'
            Detail = ('Secure channel: nltest status {0}, exit {1}{2}' -f ($failed -join ' '), $exitText, $dcText)
            Key    = 'SecureChannelBroken'
            Values = @(($failed -join ' '), $exitText, $dcText)
            Dc     = $dc
        }
    }
    if ($failed.Count -gt 0) {
        # Not a broken trust by itself; a real effect shows up as GPO_STALE.
        $text = 'nltest status {0}, exit {1}{2}' -f ($failed -join ' '), $exitText, $dcText
        return [pscustomobject]@{ Value = 'Error'; Detail = 'Secure channel check: ' + $text; Key = 'SecureChannelCheck'; Values = @($text); Dc = $dc }
    }
    if (($null -eq $ExitCode) -or ([int]$ExitCode -ne 0)) {
        $text = 'nltest exit {0} with status 0x0{1}' -f $exitText, $dcText
        return [pscustomobject]@{ Value = 'Error'; Detail = 'Secure channel check: ' + $text; Key = 'SecureChannelCheck'; Values = @($text); Dc = $dc }
    }
    $okDetail = if ($dc) { 'Secure channel DC: ' + $dc } else { '' }
    return [pscustomobject]@{ Value = 'True'; Detail = $okDetail; Key = ''; Values = @(); Dc = $dc }
}

function Set-RemoteResult {
    # Stage 4: turns the data from one machine into a status.
    param(
        [Parameter(Mandatory = $true)]$Row,
        [Parameter(Mandatory = $true)]$Data,
        [Parameter(Mandatory = $true)]$Cfg,
        [datetime]$Now
    )

    $hostname = [string]$Data.Hostname
    $identityOk = Test-SameHost -Row $Row -HostName $hostname
    $Row._AnsweredAsSelf = $identityOk

    # 1.3.2: the last REAL computer policy run (Get-GpoCycles): an empty run (7326, or 7320/7017
    # with 0x54B, in the same seconds) is not a success. Data without SuccessText (older shape):
    # the newest success event counts as a real run.
    $cycles = $null
    if (($null -ne $Data.PSObject.Properties['SuccessText']) -and ($null -ne $Data.SuccessText)) {
        $markersText = if ($null -ne $Data.PSObject.Properties['MarkersText']) { [string]$Data.MarkersText } else { '' }
        $cycles = Get-GpoCycles -SuccessText ([string]$Data.SuccessText) -MarkersText $markersText -Cfg $Cfg
        $lastSuccessUtc = $cycles.LastGoodUtc
    } else {
        $lastSuccessUtc = $Data.LastSuccessUtc
    }
    $logError = [string]$Data.LogError
    $logErrorCode = if ($null -ne $Data.PSObject.Properties['LogErrorCode']) { [string]$Data.LogErrorCode } else { '' }
    # 1.3.2: the event log did not answer over RPC: its own label, and the registry
    # still tells when the policies last applied.
    $logRpc = $logError -and (Test-RpcUnavailable -Message $logError -Code $logErrorCode)

    # 2.0.0: the registry date and status are kept for the confidence rules, whatever the log
    # says: they are a second, independent record of the last computer policy run. A registry
    # date on an empty run of the log is that run (GpoRegistryMatchSec), not a success.
    $Row._HasRemoteData = $true
    $Row._GpoLogUnread = [bool]$logError
    if (($null -ne $Data.PSObject.Properties['GpoRegistryUtc']) -and ($null -ne $Data.GpoRegistryUtc) -and ("$($Data.GpoRegistryUtc)" -ne '')) {
        $Row._RegUtc = [datetime]$Data.GpoRegistryUtc
        if (($null -ne $Data.PSObject.Properties['GpoRegistryStatus']) -and ("$($Data.GpoRegistryStatus)" -ne '')) { $Row._RegStatus = [int64]$Data.GpoRegistryStatus }
        if ($null -ne $cycles) {
            $regTicks = ([datetime]$Row._RegUtc).ToUniversalTime().Ticks
            $windowTicks = [long]$Cfg.GpoRegistryMatchSec * 10000000
            foreach ($run in @($cycles.EmptyRuns)) {
                if ([math]::Abs($run.Ticks - $regTicks) -le $windowTicks) { $Row._RegEmpty = $true; break }
            }
        }
    }

    # 1.3.1: without a real run in the log, the end of the last computer policy run from the
    # registry (as gpresult). Only a run with Status 0 (or no Status) counts as a success.
    # 1.3.2: and not when its time is the time of an empty run in the log.
    $fromRegistry = $false
    if (($null -eq $lastSuccessUtc) -and ((-not $logError) -or $logRpc)) {
        $registryUtc = $null
        $registryStatus = $null
        $registryError = ''
        if ($null -ne $Data.PSObject.Properties['GpoRegistryUtc']) { $registryUtc = $Data.GpoRegistryUtc }
        if ($null -ne $Data.PSObject.Properties['GpoRegistryStatus']) { $registryStatus = $Data.GpoRegistryStatus }
        if ($null -ne $Data.PSObject.Properties['GpoRegistryError']) { $registryError = [string]$Data.GpoRegistryError }
        $emptyMatch = $null
        if (($null -ne $registryUtc) -and ($null -ne $cycles)) {
            $matchTicks = [long]$Cfg.GpoRegistryMatchSec * 10000000
            $registryTicks = ([datetime]$registryUtc).ToUniversalTime().Ticks
            foreach ($run in @($cycles.EmptyRuns)) {
                if ([math]::Abs($run.Ticks - $registryTicks) -le $matchTicks) { $emptyMatch = $run; break }
            }
        }
        if ($null -ne $emptyMatch) {
            $emptyLocal = [datetime]::new($emptyMatch.Ticks, [DateTimeKind]::Utc).ToLocalTime()
            Add-ReasonDetail -Row $Row -Text ('GPO registry: the last run ({0}) is an empty run in the log ({1}), not a success' -f $emptyLocal.ToString('yyyy-MM-dd HH:mm'), $emptyMatch.Why) `
                -Keys @('GpoRegistryEmpty') -Values @($emptyLocal, $emptyMatch.Why)
        } elseif ($null -ne $registryUtc) {
            if (($null -eq $registryStatus) -or ("$registryStatus" -eq '') -or ([int64]$registryStatus -eq 0)) {
                $lastSuccessUtc = [datetime]$registryUtc
                $fromRegistry = $true
            } else {
                $statusText = '0x{0:x}' -f ([int64]$registryStatus)
                Add-ReasonDetail -Row $Row -Text ('GPO registry: the last run ended with status {0}, not a success' -f $statusText) `
                    -Keys @('GpoRegistryFailed') -Values @($statusText)
            }
        } elseif ($registryError) {
            Add-NoteDetail -Row $Row -Text ('GPO registry: ' + (Get-SingleLine $registryError 100))
        }
    }

    # 2.0.1: the log has a real run, but the registry has a newer successful one
    # (Status 0, not an empty run of the log): the newer date counts, for the column and the
    # rules alike. The log date stays in Details.
    if (($null -ne $lastSuccessUtc) -and (-not $fromRegistry) -and ($null -ne $Row._RegUtc) -and (-not $Row._RegEmpty) -and
        (($null -eq $Row._RegStatus) -or ([int64]$Row._RegStatus -eq 0))) {
        $logUtc = ([datetime]$lastSuccessUtc).ToUniversalTime()
        $regUtc = ([datetime]$Row._RegUtc).ToUniversalTime()
        if (($regUtc - $logUtc).TotalSeconds -gt [double]$Cfg.GpoRegistryMatchSec) {
            Add-NoteDetail -Row $Row -Text ('Last GPO run from the registry ({0}), newer than the log ({1})' -f $regUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm'), $logUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm'))
            $lastSuccessUtc = $regUtc
        }
    }

    $lastSuccess = $null
    if ($null -ne $lastSuccessUtc) {
        $lastSuccess = ([datetime]$lastSuccessUtc).ToLocalTime()
        $Row.LastGpoSuccess = $lastSuccess.ToString('yyyy-MM-dd HH:mm')
        $Row._LastGpoTime = $lastSuccess
    }
    if ($fromRegistry) {
        Add-ReasonDetail -Row $Row -Text 'Last GPO run from the registry: no success event in the log' -Keys @('GpoRegistry')
        $Row._GpoFromRegistry = $true
    }
    # 1.3.2: DCName of Group Policy\State\Machine, information only.
    if ($null -ne $Data.PSObject.Properties['GpoStateDc']) {
        $stateDc = Get-GpoDcName -Raw ([string]$Data.GpoStateDc)
        if ($stateDc) { Add-NoteDetail -Row $Row -Text ('GPO state DC: ' + $stateDc) }
    }

    # The DC of the last computer policy run, short name. Information only, never a status.
    $gpoDc = Get-GpoDcName -Raw ([string]$Data.GpoDc)
    if ($gpoDc) {
        $Row.GpoDC = $gpoDc
    } elseif ($Data.GpoDc) {
        Add-NoteDetail -Row $Row -Text 'GPO DC: name not readable'
    } elseif ($Data.GpoDcError) {
        Add-NoteDetail -Row $Row -Text ('GPO DC: ' + (Get-SingleLine $Data.GpoDcError 100))
    }

    $gpo = Get-GpoClassification -LastSuccessUtc $lastSuccessUtc -EventsText ([string]$Data.EventsText) -Cfg $Cfg
    # 1.3.2: the newest run is empty and newer than the last real one: the last run failed.
    $emptyLast = $null
    if (($null -ne $cycles) -and $cycles.NewestEmpty) {
        $newestUtc = [datetime]::new($cycles.Newest.Ticks, [DateTimeKind]::Utc)
        if (($null -eq $lastSuccessUtc) -or ($newestUtc -gt ([datetime]$lastSuccessUtc).ToUniversalTime())) { $emptyLast = $cycles.Newest }
    }
    $errorItems = @($gpo.Summary)
    if ($null -ne $emptyLast) { $errorItems = @(('{0} empty run [{1}]' -f $emptyLast.Id, $emptyLast.Why)) + $errorItems }
    # 2.0.0: when the last failure happened (UTC ticks), for "the registry shows a success after it".
    $failTicks = $gpo.FreshNewestTicks
    if (($null -ne $emptyLast) -and (($null -eq $failTicks) -or ($emptyLast.Ticks -gt $failTicks))) { $failTicks = $emptyLast.Ticks }
    $Row._GpoFailTicks = $failTicks
    $Row.GpoErrors = Get-SingleLine ($errorItems -join ' | ') $Cfg.GpoErrorMaxChars

    $channel = Get-SecureChannelState -ExitCode $Data.NltestExit -Output ([string]$Data.NltestOutput) `
        -RunError ([string]$Data.NltestError) -BrokenCodes @($Cfg.SecureChannelBrokenCodes)
    $Row.SecureChannel = $channel.Value
    $Row.SecureChannelDC = Get-GpoDcName -Raw ([string]$channel.Dc)
    if ($channel.Value -eq 'False') { $Row._ScCodes = [string]@($channel.Values)[0] }
    if ($channel.Key) {
        Add-ReasonDetail -Row $Row -Text $channel.Detail -Keys @($channel.Key) -Values @($channel.Values)
    } else {
        Add-Detail $Row $channel.Detail
    }

    $absOffset = $null
    if ($null -ne $Data.OffsetSec) {
        $Row.TimeOffsetSec = [double]$Data.OffsetSec
        $absOffset = [math]::Abs($Row.TimeOffsetSec)
        if ($absOffset -gt $Cfg.TimeOffsetWarnSec) {
            Add-ReasonDetail -Row $Row -Text ('Clock offset {0} sec' -f $Row.TimeOffsetSec) -Keys @('ClockOffset') -Values @([string]$Row.TimeOffsetSec)
        }
    } else {
        $clockText = Get-SingleLine $Data.ClockError 100
        # 2.0.0: Reason by the code only; the exception text (in the language of Windows) stays
        # in Details. 10060: no answer on UDP; 10054: the port is closed; Unsync: the DC itself.
        $clockCode = if ($null -ne $Data.PSObject.Properties['ClockErrorCode']) { [string]$Data.ClockErrorCode } else { '' }
        $clockKeys = switch ($clockCode) { '10060' { @('ClockNoAnswer') } '10054' { @('ClockClosed') } 'Unsync' { @('ClockUnsync') } 'NoDc' { @('ClockNoDc') } default { @('ClockCheck') } }
        if (-not $clockCode) { $clockCode = '?' }
        Add-ReasonDetail -Row $Row -Text ('Clock check: ' + $clockText) -Keys $clockKeys -Values @($clockCode)
    }

    if ($gpo.Warnings -gt 0) {
        Add-ReasonDetail -Row $Row -Text ('GroupPolicy warnings in the last {0} h: {1}' -f $Cfg.GpoErrorHours, $gpo.Warnings) `
            -Keys @('GpoWarnings') -Values @([string]$Cfg.GpoErrorHours, [string]$gpo.Warnings)
    }
    # Started or woken up minutes ago, by the machine's own clock (GPO_STALE grace, boot errors).
    $awake = $null
    if (($null -ne $Data.AwakeMinutes) -and ("$($Data.AwakeMinutes)" -ne '')) { $awake = [double]$Data.AwakeMinutes }
    # 1.3.2: errors at the start (7326/0x54B before the network is ready) followed by a real run
    # are transient. Said once, in place of the count of older errors.
    $bootTransient = ($gpo.OlderErrors -gt 0) -and ($null -ne $lastSuccessUtc) -and ($null -ne $awake) -and
        ($awake -ge 0) -and ($awake -lt $Cfg.GpoGraceMinutes)
    if ($bootTransient) {
        $kinds = Get-SingleLine (@($gpo.OlderKinds) -join ', ') 100
        Add-ReasonDetail -Row $Row -Text ('Errors after the start {0:0} min ago ({1}), a successful run followed: transient' -f $awake, $kinds) `
            -Keys @('GpoBootTransient') -Values @((New-ReasonMinutes -Minutes $awake), $kinds)
    } elseif ($gpo.OlderOther -gt 0) {
        Add-ReasonDetail -Row $Row -Text ('Older GroupPolicy errors in the last {0} h: {1}' -f $Cfg.GpoErrorHours, $gpo.OlderOther) `
            -Keys @('GpoOlderErrors') -Values @([string]$Cfg.GpoErrorHours, [string]$gpo.OlderOther)
    }
    # 2.0.1: errors of the user policy processing: a note only.
    if (@($gpo.UserKinds).Count -gt 0) {
        $userText = (@($gpo.UserKinds | ForEach-Object { '{0} (x{1})' -f $_.Kind, $_.Count }) -join ', ')
        Add-ReasonDetail -Row $Row -Text ('User policy errors (not the computer, not GPO_ERROR): ' + $userText) -Keys @('GpoUserErrors') -Values @($userText)
    }
    # 1.3.2: recurring errors (the same ID and code came before the last real run too): a note.
    foreach ($item in @($gpo.Recurring)) {
        Add-ReasonDetail -Row $Row -Text ('Recurring GroupPolicy error {0} (x{1} in {2} h), policies still apply' -f $item.Kind, $item.Count, $Cfg.GpoErrorHours) `
            -Keys @('GpoRecurring') -Values @($item.Kind, [string]$item.Count)
    }
    if ($null -ne $emptyLast) {
        $emptyLocal = [datetime]::new($emptyLast.Ticks, [DateTimeKind]::Utc).ToLocalTime()
        Add-ReasonDetail -Row $Row -Text ('The last computer GPO run ({0}, {1}) was empty: {2}' -f $emptyLast.Id, $emptyLocal.ToString('yyyy-MM-dd HH:mm'), $emptyLast.Why) `
            -Keys @('GpoEmptyCycle') -Values @([string]$emptyLast.Id, $emptyLocal, $emptyLast.Why)
    }

    if (-not $identityOk) {
        $shown = Get-SingleLine $hostname 63
        Add-ReasonDetail -Row $Row -Text ('Answers as {0}' -f $shown) -Keys @('AnswersAs') -Values @($shown) -Proof
        [void]$Row._Proofs.Add('WinRM')
        # 1.2.0: another machine holds the address. With an old password this one is not
        # online (as in bug 8), so not alive: NO_AD_CONTACT_OFFLINE.
        Complete-Row -Row $Row -Status 'DNS_MISMATCH' -Alive $false
        return
    }
    # 1.2.1: last boot, only after the identity check (on the wrong host it is another
    # machine's boot). A note only for servers: with Fast Startup on Windows 10/11 a shutdown
    # does not reset LastBootUpTime, so a workstation may look up for months. Never a status.
    $bootInfo = Get-BootInfo -BootMinutes $Data.BootMinutes -Now $Now
    if ($null -ne $bootInfo) {
        $Row.LastBoot = $bootInfo.LastBoot
        $Row.UptimeDays = $bootInfo.UptimeDays
        if ($null -ne $bootInfo.PSObject.Properties['BootTime']) { $Row._BootTime = $bootInfo.BootTime }
        if (($bootInfo.UptimeDays -gt $Cfg.UptimeWarnDays) -and ($Row.OS -match 'Server')) {
            Add-ReasonDetail -Row $Row -Text ('No restart for {0} days (updates are probably missing)' -f $bootInfo.UptimeDays) `
                -Keys @('NoRestart') -Values @([string]$bootInfo.UptimeDays)
        }
    }
    # After the identity check: on the wrong host this result would say nothing about this one.
    if ($Row.SecureChannel -ieq 'False') {
        Complete-Row -Row $Row -Status 'SECURE_CHANNEL_BROKEN' -Alive $true
        return
    }
    if ($logRpc) {
        # 1.3.2: the event log does not answer (RPC). Not an access error: WinRM works. With a
        # date in the registry the GPO checks go on from it (errors are not visible).
        $logText = Get-SingleLine $logError 120
        Add-ReasonDetail -Row $Row -Text ('GroupPolicy log not readable, the event log does not answer (RPC): ' + $logText) -Keys @('GpoLogRpc')
        if ($null -eq $lastSuccess) {
            Complete-Row -Row $Row -Status 'ACCESS_ERROR' -Alive $true
            return
        }
    } elseif ($logError) {
        $logText = Get-SingleLine $logError 120
        Add-ReasonDetail -Row $Row -Text ('GroupPolicy log: ' + $logText) -Keys @('GpoLog') -Values @($logText)
        Complete-Row -Row $Row -Status 'ACCESS_ERROR' -Alive $true
        return
    }
    # Skew comes first: it is the likely cause of Kerberos and GPO failures on this machine.
    if (($null -ne $absOffset) -and ($absOffset -gt $Cfg.TimeOffsetFailSec)) {
        Complete-Row -Row $Row -Status 'TIME_SKEW' -Alive $true
        return
    }
    if (($null -eq $lastSuccess) -or (($Now - $lastSuccess).TotalHours -gt $Cfg.GpoStaleHours)) {
        if ($null -eq $lastSuccess) { Add-ReasonDetail -Row $Row -Text 'No successful computer GPO event in the log' -Keys @('NoGpoSuccess') }
        # Started or woken up a moment ago: the periodic GPO run is not due yet, so the old
        # success says nothing. OK with a note; the GPO errors still count below.
        $how = if ($Data.AwakeSource -eq 'wake') { 'woke up' } else { 'started' }
        $howKey = if ($Data.AwakeSource -eq 'wake') { 'WokeUp' } else { 'Started' }
        if (($null -ne $awake) -and ($awake -ge 0) -and ($awake -lt $Cfg.GpoGraceMinutes)) {
            Add-ReasonDetail -Row $Row -Text ('{0} {1:0} min ago, under GpoGraceMinutes ({2}): not GPO_STALE' -f $how, $awake, $Cfg.GpoGraceMinutes) `
                -Keys @($howKey) -Values @((New-ReasonMinutes -Minutes $awake))
            $Row._GraceMinutes = $awake
        } else {
            if ($null -ne $awake) {
                Add-ReasonDetail -Row $Row -Text ('{0} {1:0} min ago' -f $how, $awake) -Keys @($howKey) -Values @((New-ReasonMinutes -Minutes $awake))
            } elseif ($Data.AwakeError) {
                $awakeText = Get-SingleLine $Data.AwakeError 100
                Add-ReasonDetail -Row $Row -Text ('Boot and wake time: ' + $awakeText) -Keys @('AwakeUnknown') -Values @($awakeText)
            }
            Complete-Row -Row $Row -Status 'GPO_STALE' -Alive $true
            return
        }
    }
    if (($gpo.ErrorCount -gt 0) -or ($null -ne $emptyLast)) {
        Complete-Row -Row $Row -Status 'GPO_ERROR' -Alive $true
        return
    }
    Complete-Row -Row $Row -Status 'OK' -Alive $true
}

function Set-PtrResult {
    # Names is $null when the worker returned nothing.
    param([Parameter(Mandatory = $true)]$Row, [AllowNull()][string[]]$Names)

    $list = @($Names | Where-Object { $_ })
    if ($list.Count -eq 0) {
        Add-ReasonDetail -Row $Row -Text 'no PTR record' -Keys @('NoPtr')
        return
    }
    foreach ($name in $list) {
        if (Test-SameHost -Row $Row -HostName $name) { return }
    }
    $shown = Get-SingleLine $list[0] 100
    Add-ReasonDetail -Row $Row -Text ('PTR points to {0}' -f $shown) -Keys @('PtrPoints') -Values @($shown) -Proof
    [void]$Row._Proofs.Add('PTR')
    if (-not $Row._NoAdContact) { $Row.Status = 'DNS_MISMATCH' }
}

function Get-GpoDcName {
    # "\\DC03.domain" from the registry or the event: the short DC name, or '' when the
    # value is not a plain DNS name (fail closed, the text comes from the machine).
    param([AllowEmptyString()][string]$Raw)
    $name = $Raw.Trim().TrimStart('\')
    if ($name -notmatch '^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$') { return '' }
    return ($name -split '\.')[0]
}

function Get-RdpCertName {
    # The CN of an RDP certificate subject, such as "CN=PC-007.domain.local", or '' when it is
    # missing or not a plain host name. The value comes from the network: fail closed.
    param([AllowEmptyString()][string]$Subject)
    $match = [regex]::Match($Subject, '(?:^|,)\s*CN\s*=\s*([^,]+)', 'IgnoreCase')
    if (-not $match.Success) { return '' }
    $name = $match.Groups[1].Value.Trim().Trim('"')
    if ($name -notmatch '^[A-Za-z0-9_-]{1,63}(\.[A-Za-z0-9_-]{1,63})*$') { return '' }
    return $name
}

function Test-RdpCandidate {
    # The RDP check is for machines whose identity WinRM did not confirm and no other check
    # proved: remote failures (also timeouts), NO_WINRM and NO_AD_CONTACT_ONLINE.
    # 1.2.0: also DEAD machines that answer on the network.
    param([Parameter(Mandatory = $true)]$Row)
    if ($Row._AnsweredAsSelf -or $Row._ProofItem -or (@($Row._Ips).Count -eq 0)) { return $false }
    if ($Row.Status -eq 'DEAD') { return [bool]$Row._Responds }
    return (@('ACCESS_ERROR', 'NO_WINRM', 'NO_AD_CONTACT_ONLINE') -contains $Row.Status)
}

function Set-RdpResult {
    # Applies the RDP certificates of one machine. Returns Self, Other, Partial or None.
    # - a certificate with this name: the identity is confirmed, the status stays.
    # - every address answers with another name: stale DNS. Old password:
    #   NO_AD_CONTACT_OFFLINE, otherwise DNS_MISMATCH.
    # - no RDP, an error or an unreadable name: no status change, a note in Details only.
    param([Parameter(Mandatory = $true)]$Row, [AllowNull()]$Result, [Parameter(Mandatory = $true)]$Cfg)

    $items = @()
    if ($null -ne $Result) { $items = @($Result.Items | Where-Object { $null -ne $_ }) }
    if ($items.Count -eq 0) {
        Add-NoteDetail -Row $Row -Text 'RDP check returned no result'
        return 'None'
    }

    $self = $null
    $others = New-Object System.Collections.Generic.List[object]
    foreach ($item in $items) {
        $ip = Get-SingleLine $item.Ip 45
        if ((-not $item.Connected) -and $item.Error) {
            Add-NoteDetail -Row $Row -Text ('RDP on IP {0}: no answer on port {1}' -f $ip, $Cfg.RdpPort)
            continue
        }
        if ($item.Error) {
            Add-NoteDetail -Row $Row -Text ('RDP on IP {0}: {1}' -f $ip, (Get-SingleLine $item.Error 100))
            continue
        }
        $name = Get-RdpCertName -Subject ([string]$item.Subject)
        if (-not $name) {
            Add-NoteDetail -Row $Row -Text ('RDP on IP {0}: certificate name not readable' -f $ip)
            continue
        }
        if (Test-SameHost -Row $Row -HostName $name) {
            if ($null -eq $self) { $self = $ip }
        } else {
            $others.Add([pscustomobject]@{ Ip = $ip; Name = ($name -split '\.')[0] })
        }
    }

    # Proof only when every address of the machine answered with another name.
    $proof = ($null -eq $self) -and ($others.Count -gt 0) -and ($others.Count -eq $items.Count)
    foreach ($other in $others) {
        Add-ReasonDetail -Row $Row -Text ('IP {0} is {1} (RDP certificate)' -f $other.Ip, $other.Name) -Keys @('RdpOther') `
            -Values @($other.Ip, $other.Name) -Proof:$proof
    }
    if ($proof) { [void]$Row._Proofs.Add('RDP') }
    if ($null -ne $self) {
        Add-ReasonDetail -Row $Row -Text ('RDP confirms: IP {0} is the machine itself' -f $self) -Keys @('RdpSelf') -Values @($self)
        $Row._RdpSelf = $true
        # 1.3.2: Kerberos "wrong principal" (0x80090322) on the machine itself is not stale DNS:
        # the computer account and the machine disagree, a broken trust. The label of the error
        # detail changes; the status does not (no WinRM proof of the channel).
        foreach ($item in @($Row._Details)) {
            $sub = $null
            if (-not $Row._ReasonSubs.TryGetValue($item, [ref]$sub)) { continue }
            if (@($sub.Keys) -contains '0x80090322') {
                $Row._ReasonSubs[$item] = [pscustomobject]@{ Keys = @('BrokenTrustSelf') + @($sub.Keys); Values = @($sub.Values) }
            }
        }
        $Row._NeedsPtr = $false      # a stale PTR record says nothing against this proof
        if ($Row._Dead) { Set-DeadAlive -Row $Row -Cfg $Cfg }
        return 'Self'
    }
    # DEAD keeps its status: the machine itself was not found on the address.
    if ($Row._Dead) {
        if ($others.Count -gt 0) { return $(if ($proof) { 'Other' } else { 'Partial' }) }
        return 'None'
    }
    if ($proof) {
        $Row.Status = if ($Row._NoAdContact) { 'NO_AD_CONTACT_OFFLINE' } else { 'DNS_MISMATCH' }
        $Row._NeedsPtr = $false
        return 'Other'
    }
    if ($others.Count -gt 0) { return 'Partial' }
    return 'None'
}

function Set-DeadAlive {
    # 1.2.0: a DEAD machine whose RDP certificate carries its own name is alive. With an old
    # machine password that is a broken trust: NO_AD_CONTACT_ONLINE, Confirmed, out of the
    # cleanup list. With a fresh password the status stays DEAD with a note; it answers, so it
    # is not a cleanup candidate either.
    param([Parameter(Mandatory = $true)]$Row, [Parameter(Mandatory = $true)]$Cfg)
    if (Test-NoAdContactAge -Row $Row -Cfg $Cfg) {
        $Row._NoAdContact = $true
        $Row.Status = 'NO_AD_CONTACT_ONLINE'
    } else {
        Add-NoteDetail -Row $Row -Text 'alive by RDP, but the machine password is recent: status stays DEAD'
    }
}

function Invoke-RdpStage {
    # Identity by RDP certificate for the machines from Test-RdpCandidate, in parallel.
    # Mock: ready results by name; a machine without one gets "no result".
    param(
        [Parameter(Mandatory = $true)][object[]]$Rows,
        [Parameter(Mandatory = $true)]$Cfg,
        [AllowNull()]$Mock
    )
    $candidates = @(foreach ($row in $Rows) { if (Test-RdpCandidate -Row $row) { $row } })
    if ($candidates.Count -eq 0) {
        Write-Log 'RDP check: no machine needs it.'
        return
    }
    Write-Log ('RDP check: {0} machines, TCP {1}, limit {2} ms per step.' -f $candidates.Count, $Cfg.RdpPort, $Cfg.RdpTimeoutMs)
    if ($null -ne $Mock) {
        $results = $Mock.Rdp
    } else {
        $items = @(foreach ($row in $candidates) { [pscustomobject]@{ Key = $row.Name; Ips = @($row._Ips) } })
        $results = Invoke-ParallelWork -Items $items -Work $script:RdpWork -Options @{ RdpPort = $Cfg.RdpPort; RdpTimeoutMs = $Cfg.RdpTimeoutMs } `
            -Threads $Cfg.NetworkThreads -TimeoutSec $Cfg.NetworkStageTimeoutSec -Activity 'RDP certificate checks'
    }

    $counts = @{ Self = 0; Other = 0; Partial = 0; None = 0 }
    $changed = 0
    $dead = 0
    $deadSelf = 0
    $deadAlive = 0
    # 1.2.1: what became of the machines that answered as another one.
    $otherBefore = @{}
    $otherMoves = @{}
    $otherShared = 0
    foreach ($row in $candidates) {
        $before = $row.Status
        $result = $null
        if ($results.ContainsKey($row.Name)) { $result = $results[$row.Name] }
        $kind = Set-RdpResult -Row $row -Result $result -Cfg $Cfg
        $counts[$kind]++
        if ($row.Status -ne $before) { $changed++ }
        if ($kind -eq 'Other') {
            if ($otherBefore.ContainsKey($before)) { $otherBefore[$before]++ } else { $otherBefore[$before] = 1 }
            if ($row.Status -ne $before) {
                $move = '{0} -> {1}' -f $before, $row.Status
                if ($otherMoves.ContainsKey($move)) { $otherMoves[$move]++ } else { $otherMoves[$move] = 1 }
            }
            if ($row._SharedIp) { $otherShared++ }
        }
        if ($row._Dead) {
            $dead++
            if ($kind -eq 'Self') { $deadSelf++ }
            if ($row.Status -eq 'NO_AD_CONTACT_ONLINE') { $deadAlive++ }
        }
    }
    Write-Log ('RDP check: {0} checked, {1} confirmed as themselves, {2} answered as another machine, {3} partly, {4} without a name; {5} statuses changed.' -f
        $candidates.Count, $counts.Self, $counts.Other, $counts.Partial, $counts.None, $changed)
    if ($counts.Other -gt 0) {
        $beforeText = (@($otherBefore.GetEnumerator() | Sort-Object -Property Key | ForEach-Object { '{0} {1}' -f $_.Key, $_.Value }) -join ', ')
        $moved = 0
        foreach ($value in $otherMoves.Values) { $moved += $value }
        $movesText = if ($moved -gt 0) {
            ' (' + (@($otherMoves.GetEnumerator() | Sort-Object -Property Key | ForEach-Object { '{0} {1}' -f $_.Key, $_.Value }) -join ', ') + ')'
        } else { '' }
        $deadOther = if ($otherBefore.ContainsKey('DEAD')) { $otherBefore['DEAD'] } else { 0 }
        Write-Log ('RDP another machine, {0} in all: status before {1}; {2} changed{3}; {4} DEAD keep DEAD; {5} on an IP that is in DNS for another name too. Machines already proven by a shared IP are not RDP candidates.' -f
            $counts.Other, $beforeText, $moved, $movesText, $deadOther, $otherShared)
    }
    if ($dead -gt 0) {
        Write-Log ('RDP check of DEAD that answer on the network: {0} checked, {1} confirmed as themselves, {2} of them now NO_AD_CONTACT_ONLINE.' -f
            $dead, $deadSelf, $deadAlive)
    }
}

function Test-RowReasonKey {
    # True when one of the details of the row carries this label key (Add-ReasonDetail).
    param([Parameter(Mandatory = $true)]$Row, [Parameter(Mandatory = $true)][string]$Key)
    foreach ($sub in $Row._ReasonSubs.Values) {
        if (@($sub.Keys) -ccontains $Key) { return $true }
    }
    return $false
}

function Format-EvidenceTime {
    # A local time for Evidence: "HH:mm" on the same day as Now, otherwise "dd.MM.yyyy HH:mm".
    param([Parameter(Mandatory = $true)][datetime]$Time, [Parameter(Mandatory = $true)][datetime]$Now)
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    if ($Time.Date -eq $Now.Date) { return $Time.ToString('HH:mm', $culture) }
    return $Time.ToString('dd.MM.yyyy HH:mm', $culture)
}

function Get-VerdictEvidence {
    # 2.0.0: how well the status of a row is proven. Returns Level (Confirmed, Likely,
    # Unverified) and the evidence items: For (supports the status), Against (speaks against
    # it) and Notes (explains it, neutral). Every item names its method. The rules per status
    # are in README ("Confidence rules"): Confirmed needs two different methods for the status
    # and nothing against it, Likely one method and nothing against, anything against or
    # nothing for gives Unverified. Verdicts use only numbers, codes and event IDs.
    param([Parameter(Mandatory = $true)]$Row, [Parameter(Mandatory = $true)]$Cfg, [Parameter(Mandatory = $true)][datetime]$Now)

    $for = [System.Collections.Generic.List[object]]::new()
    $against = [System.Collections.Generic.List[object]]::new()
    $notes = [System.Collections.Generic.List[object]]::new()
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    $item = { param($Key, $Values, $Text) [pscustomobject]@{ Key = $Key; Values = $Values; Text = $Text } }
    $timeText = { param($Time) if ($Time.Date -eq $Now.Date) { $Time.ToString('HH:mm', $culture) } else { $Time.ToString('dd.MM.yyyy HH:mm', $culture) } }

    $status = [string]$Row.Status
    $pwdDays = $null
    if ($null -ne $Row.DaysSincePwdSet -and "$($Row.DaysSincePwdSet)" -ne '') { $pwdDays = [int]$Row.DaysSincePwdSet }
    $logonDays = $null
    if ($null -ne $Row.DaysSinceLogon -and "$($Row.DaysSinceLogon)" -ne '') { $logonDays = [int]$Row.DaysSinceLogon }
    # 2.0.0: with password changes disabled the password age is no evidence either way.
    $pwdOff = Test-PasswordAgeOff -Cfg $Cfg
    $pwdRecent = (-not $pwdOff) -and ($null -ne $pwdDays) -and ($pwdDays -lt (Get-MachinePasswordAgeDays -Cfg $Cfg))
    # A logon to the domain at a time when the password was already overdue (older than PwdDays):
    # the machine had contact with AD. lastLogonTimestamp lags by up to LogonSyncDays.
    # 2.0.1: and the logon is recent, under CleanupRecentLogonDays + LogonSyncDays; an
    # old logon (DEAD with a logon years ago) says nothing about the machine now.
    $logonRecent = Test-LogonAfterOverdue -LogonDays $logonDays -PwdDays $pwdDays -Cfg $Cfg

    # GPO: the last real run (log, or registry when the log had none).
    $gpoTime = $null
    if ($Row._LastGpoTime -is [datetime]) { $gpoTime = [datetime]$Row._LastGpoTime }
    $gpoRecent = $false
    if ($null -ne $gpoTime) { $gpoRecent = (($Now - $gpoTime).TotalHours -le [double]$Cfg.GpoStaleHours) }
    $gpoOldItem = $null
    if ($Row._HasRemoteData -and -not $Row._GpoLogUnread) {
        if ($null -eq $gpoTime) {
            $gpoOldItem = & $item 'EvGpoNone' @() 'no successful GPO run in the log'
        } elseif (-not $gpoRecent) {
            $text = & $timeText $gpoTime
            $gpoOldItem = & $item 'EvGpoOld' @($text) ('last successful GPO run at ' + $text)
        }
    }
    $gpoRecentItem = $null
    if ($gpoRecent) {
        $text = & $timeText $gpoTime
        $gpoRecentItem = & $item 'EvGpoRecent' @($text) ('GPO runs at ' + $text)
    }

    # Network.
    $net = $Row._Net
    $noDns = ($null -ne $net) -and (-not $net.Resolved)
    $noAnswer = ($null -ne $net) -and $net.Resolved -and (-not $net.Ping) -and (-not $net.Port)
    $answers = ($null -ne $net) -and $net.Resolved -and ($net.Ping -or $net.Port)
    $answerHow = @()
    if ($answers) {
        if ($net.Ping) { $answerHow += 'ping' }
        if ($net.Port) { $answerHow += ('TCP {0}' -f $Cfg.WinRmPort) }
    }

    # Proof that another machine holds the address, strongest first.
    $otherItems = [System.Collections.Generic.List[object]]::new()
    if ($Row._Proofs.Contains('WinRM')) { $otherItems.Add((& $item 'EvOtherWinRm' @() 'WinRM on the address answers as another machine')) }
    if ($Row._Proofs.Contains('RDP')) { $otherItems.Add((& $item 'EvOtherRdp' @() 'the RDP certificate is of another machine')) }
    if ($Row._Proofs.Contains('SharedIp')) { $otherItems.Add((& $item 'EvSharedIpProof' @() 'the address belongs to another machine (shared IP)')) }
    if ($Row._Proofs.Contains('ScriptHost')) { $otherItems.Add((& $item 'EvScriptHost' @() 'the address belongs to the machine that runs the script')) }
    $strongOther = $otherItems.Count -gt 0
    if ($Row._Proofs.Contains('PTR')) { $otherItems.Add((& $item 'EvPtrOther' @() 'PTR points to another name')) }

    $selfItem = $null
    if ($Row._AnsweredAsSelf) { $selfItem = & $item 'EvSelfWinRm' @() 'WinRM answers with the name of the machine' }
    elseif ($Row._RdpSelf) { $selfItem = & $item 'EvSelfRdp' @() 'the RDP certificate has the name of the machine' }

    $pwdOldItem = $null
    $needPwd = @('NO_AD_CONTACT_ONLINE', 'NO_AD_CONTACT_UNVERIFIED', 'NO_AD_CONTACT_OFFLINE', 'SECURE_CHANNEL_BROKEN', 'DEAD') -contains $status
    if ($needPwd -and $pwdOff) {
        # The old logon takes the place of the old password (not for DEAD: it has its own logon item).
        if (($status -ne 'DEAD') -and ($null -ne $logonDays)) { $pwdOldItem = & $item 'EvNoLogon' @([string]$logonDays) ('no logon for {0} days' -f $logonDays) }
    } elseif ($needPwd -and ($null -ne $pwdDays)) { $pwdOldItem = & $item 'EvPwdOld' @([string]$pwdDays) ('machine password is {0} days old' -f $pwdDays) }
    $pwdRecentItem = $null
    if ($needPwd -and $pwdRecent) { $pwdRecentItem = & $item 'EvPwdRecent' @([string]$pwdDays) ('the password was changed {0} days ago' -f $pwdDays) }
    $logonRecentItem = $null
    # The machine logs on but does not change its password.
    if ($needPwd -and $logonRecent) { $logonRecentItem = & $item 'EvLogonRecent' @([string]$pwdDays, [string]$logonDays) ('the machine logs on to the domain without changing its password (last change {0} days ago)' -f $pwdDays) }
    $nltestBrokenItem = $null
    if ($Row.SecureChannel -ieq 'False') {
        $codes = if ($Row._ScCodes) { [string]$Row._ScCodes } else { '?' }
        $nltestBrokenItem = & $item 'EvNltestBroken' @($codes) ('nltest ' + $codes)
    }
    $nltestOkItem = $null
    if ($Row.SecureChannel -ieq 'True') { $nltestOkItem = & $item 'EvNltestOk' @() 'nltest 0x0 (the channel works)' }

    $level = 'Unverified'
    $second = $false

    switch ($status) {
        'SECURE_CHANNEL_BROKEN' {
            if ($null -ne $nltestBrokenItem) { $for.Add($nltestBrokenItem) }
            if ($null -ne $gpoOldItem) { $for.Add($gpoOldItem); $second = $true }
            if ($null -ne $gpoRecentItem) { $against.Add($gpoRecentItem) }
            if ($null -ne $pwdRecentItem) { $against.Add($pwdRecentItem) }
            # 2.0.0 (stage 5): many machines of the same /24 cannot reach the DC: the broken channel
            # may be the network of the office.
            if ($null -ne $Row._SubnetAlert) {
                $sub = $Row._SubnetAlert
                $against.Add((& $item 'EvSubnet' @([string]$sub.Count, [string]$sub.Total, [string]$sub.Net) ('{0} of {1} machines in {2} cannot reach the DC (network?)' -f $sub.Count, $sub.Total, $sub.Net)))
            }
        }
        'NO_AD_CONTACT_ONLINE' {
            if ($null -ne $pwdOldItem) { $for.Add($pwdOldItem) }
            if ($null -ne $selfItem) { $for.Add($selfItem) }
            if ($null -ne $nltestBrokenItem) { $for.Add($nltestBrokenItem); $second = $true }
            if ($null -ne $gpoOldItem) { $for.Add($gpoOldItem); $second = $true }
            if (Test-RowReasonKey -Row $Row -Key 'BrokenTrustSelf') {
                $for.Add((& $item 'EvBrokenTrust' @() 'Kerberos refusal 0x80090322 with the name confirmed')); $second = $true
            }
            if ($null -ne $gpoRecentItem) { $against.Add($gpoRecentItem) }
            if ($null -ne $nltestOkItem) { $against.Add($nltestOkItem) }
            if ($null -ne $logonRecentItem) { $against.Add($logonRecentItem) }
        }
        'NO_AD_CONTACT_UNVERIFIED' {
            if ($null -ne $pwdOldItem) { $for.Add($pwdOldItem) }
            if ($Row._KerberosSkew) { $for.Add((& $item 'EvKerberosSkew' @() 'Kerberos refusal because of the clock')) }
            $ip = if ($Row.IP) { [string]$Row.IP } else { '?' }
            $against.Add((& $item 'EvUnconfirmed' @($ip) ('not confirmed that {0} is this machine' -f $ip)))
            if ($null -ne $logonRecentItem) { $against.Add($logonRecentItem) }
        }
        'NO_AD_CONTACT_OFFLINE' {
            # 2.1.1: Evidence is short, what confirms and what contradicts; Reason
            # already says the long texts (the password age with its note, the network check).
            if ($null -ne $pwdOldItem) {
                if ($pwdOldItem.Key -eq 'EvPwdOld') { $for.Add((& $item 'EvPwdOldShort' @([string]$pwdDays) ('old machine password ({0} days)' -f $pwdDays))) }
                else { $for.Add($pwdOldItem) }
            }
            if ($noDns) { $for.Add((& $item 'EvNoDns' @() 'no DNS record')); $second = $true }
            elseif ($noAnswer) { $for.Add((& $item 'EvNoAnswer' @() 'nothing answers on the address')); $second = $true }
            foreach ($other in $otherItems) { $for.Add($other) }
            if ($strongOther) { $second = $true }
            if ($null -ne $logonRecentItem) {
                $against.Add((& $item 'EvLogonRecentShort' @([string]$logonDays) ('logs on to the domain (last time {0} days ago)' -f $logonDays)))
            }
        }
        'DEAD' {
            if ($null -ne $logonDays) { $for.Add((& $item 'EvNoLogon' @([string]$logonDays) ('no logon for {0} days' -f $logonDays))) }
            if ($noDns) { $for.Add((& $item 'EvNoDns' @() 'no DNS record')); $second = $true }
            elseif ($noAnswer) { $for.Add((& $item 'EvNoAnswer' @() 'nothing answers on the address')); $second = $true }
            foreach ($other in $otherItems) { $for.Add($other) }
            if ($strongOther) { $second = $true }
            if ($null -ne $selfItem) { $against.Add($selfItem) }
            elseif ($answers -and -not $strongOther) {
                $how = $answerHow -join ', '
                $against.Add((& $item 'EvAnswers' @($how) ('the address answers ({0})' -f $how)))
            }
            if ($null -ne $pwdRecentItem) { $against.Add($pwdRecentItem) }
        }
        'DNS_MISMATCH' {
            foreach ($other in $otherItems) { $for.Add($other) }
            if ($otherItems.Count -ge 2) { $second = $true }
        }
        'TIME_SKEW' {
            $offset = $null
            if ($null -ne $Row.TimeOffsetSec -and "$($Row.TimeOffsetSec)" -ne '') { $offset = [double]$Row.TimeOffsetSec }
            $offsetText = if ($null -ne $offset) { $offset.ToString('0.#', $culture) } else { '' }
            $clockBig = ($null -ne $offset) -and ([math]::Abs($offset) -gt [double]$Cfg.TimeOffsetFailSec)
            if ($clockBig) { $for.Add((& $item 'EvClockOffset' @($offsetText) ('SNTP: offset {0} sec' -f $offsetText))) }
            if ($Row._KerberosSkew) { $for.Add((& $item 'EvKerberosSkew' @() 'Kerberos refusal because of the clock')) }
            if ($clockBig -and $Row._KerberosSkew) { $second = $true }
            if (($null -ne $offset) -and -not $clockBig -and $Row._KerberosSkew) {
                $against.Add((& $item 'EvClockOk' @($offsetText) ('SNTP: offset only {0} sec' -f $offsetText)))
            }
            # Whole hours (with HourOffsetToleranceSec): a wrong time zone or a local time set
            # by hand, not a drifting clock.
            if ($clockBig) {
                $hours = [math]::Round([math]::Abs($offset) / 3600)
                if (($hours -ge 1) -and ([math]::Abs([math]::Abs($offset) - $hours * 3600) -le [double]$Cfg.HourOffsetToleranceSec)) {
                    $notes.Add((& $item 'EvHourOffset' @([string]$hours) ('the offset is almost exactly {0} h: probably a wrong time zone or a local time set by hand' -f $hours)))
                }
            }
        }
        'GPO_STALE' {
            if ($Row._GpoFromRegistry) {
                # The date came from the registry: the log had no success (first method), the
                # registry is old (second method).
                $for.Add((& $item 'EvGpoNone' @() 'no successful GPO run in the log'))
            } elseif ($null -ne $gpoOldItem) {
                $for.Add($gpoOldItem)
            }
            if ($Row._GpoLogUnread) { $notes.Add((& $item 'EvGpoLogUnread' @() 'the GPO log is not read')) }
            if ($null -ne $Row._RegUtc) {
                $regLocal = ([datetime]$Row._RegUtc).ToLocalTime()
                $regText = & $timeText $regLocal
                if (($null -ne $Row._RegStatus) -and ([int64]$Row._RegStatus -ne 0)) {
                    $hex = '0x{0:x}' -f ([int64]$Row._RegStatus)
                    $for.Add((& $item 'EvRegFailed' @($hex) ('registry: the last run ended with {0}' -f $hex))); $second = $true
                } elseif ($Row._RegEmpty) {
                    $for.Add((& $item 'EvRegEmpty' @() 'registry: points to the empty run')); $second = $true
                } elseif (($Now - $regLocal).TotalHours -gt [double]$Cfg.GpoStaleHours) {
                    $for.Add((& $item 'EvRegOld' @($regText) ('registry: last run at ' + $regText))); $second = $true
                } else {
                    $against.Add((& $item 'EvRegRecent' @($regText) ('registry: a run at ' + $regText)))
                }
            }
        }
        'GPO_ERROR' {
            $for.Add((& $item 'EvGpoLastFailed' @() 'the last GPO run in the log failed'))
            if ($null -ne $Row._RegUtc) {
                $regLocal = ([datetime]$Row._RegUtc).ToLocalTime()
                $regTicks = ([datetime]$Row._RegUtc).ToUniversalTime().Ticks
                if (($null -ne $Row._RegStatus) -and ([int64]$Row._RegStatus -ne 0)) {
                    $hex = '0x{0:x}' -f ([int64]$Row._RegStatus)
                    $for.Add((& $item 'EvRegFailed' @($hex) ('registry: the last run ended with {0}' -f $hex))); $second = $true
                } elseif ($Row._RegEmpty) {
                    $for.Add((& $item 'EvRegEmpty' @() 'registry: points to the empty run')); $second = $true
                } elseif (($null -ne $Row._GpoFailTicks) -and ($regTicks - [long]$Row._GpoFailTicks -gt [long]$Cfg.GpoRegistryMatchSec * 10000000)) {
                    $regText = & $timeText $regLocal
                    $against.Add((& $item 'EvRegAfterError' @($regText) ('registry: a successful run at {0}, after the error' -f $regText)))
                }
            }
        }
        'ACCESS_ERROR' {
            if (Test-RowReasonKey -Row $Row -Key 'NoNetResult') {
                $against.Add((& $item 'EvNoNet' @() 'the network check returned no result'))
            } else {
                if ($Row._WinRmRetried) { $for.Add((& $item 'EvWinRmFailedTwice' @() 'WinRM fails on the second try too')) }
                else { $for.Add((& $item 'EvWinRmFailed' @() 'WinRM fails')) }
            }
            if ($null -ne $selfItem) { $for.Add($selfItem); $second = $true }
            # A second WinRM try is the same method again (1.3.0: mass false ACCESS_ERROR from
            # timeouts under load). Independent: RDP with its own name, or RPC/SMB that read the
            # state of the WinRM service. Closed or unread RPC/SMB is support, not a second method.
            switch ($Row._RpcKind) {
                'None' { $for.Add((& $item 'EvRpcNone' @() 'RPC/SMB do not answer either')) }
                'Unread' { $for.Add((& $item 'EvRpcUnread' @() 'RPC/SMB answer, the services are not read')) }
                'Service' {
                    $svc = [string]$Row._RpcService
                    $for.Add((& $item 'EvRpcService' @($svc) ('RPC/SMB: the WinRM service is ' + $svc))); $second = $true
                }
            }
            if ($Row._KerberosSkew) { $for.Add((& $item 'EvKerberosSkew' @() 'Kerberos refusal because of the clock')) }
            if ((Test-RowReasonKey -Row $Row -Key '0x80090322') -and -not $Row._RdpSelf) {
                $against.Add((& $item 'EvWrongPrincipal' @() 'Kerberos 0x80090322: another machine may hold the address'))
            }
            if ((Test-RowReasonKey -Row $Row -Key 'timeout') -and -not $Row._WinRmRetried) {
                $against.Add((& $item 'EvTimeout' @() 'only a timeout, without a second try'))
            }
            # A shared address speaks against the verdict only while nothing proved that the
            # machine itself answers on it (PC-008: RDP certificate with its own name).
            if (($null -eq $selfItem) -and (Test-RowReasonKey -Row $Row -Key 'SharedIpNote')) {
                $against.Add((& $item 'EvSharedIpNote' @() 'the address is in DNS for another name too'))
            }
        }
        'NO_WINRM' {
            $for.Add((& $item 'EvPortClosed' @([string]$Cfg.WinRmPort) ('ping answers, TCP {0} is closed on the second try too' -f $Cfg.WinRmPort)))
            if ($null -ne $selfItem) { $for.Add($selfItem); $second = $true }
            if ($Row._RpcKind -eq 'Service') {
                $svc = [string]$Row._RpcService
                $for.Add((& $item 'EvRpcService' @($svc) ('RPC/SMB: the WinRM service is ' + $svc))); $second = $true
            } elseif ($Row._RpcKind -eq 'None') {
                $for.Add((& $item 'EvRpcNone' @() 'RPC/SMB do not answer either'))
            } elseif ($Row._RpcKind -eq 'Unread') {
                $for.Add((& $item 'EvRpcUnread' @() 'RPC/SMB answer, the services are not read'))
            }
            if (($null -eq $selfItem) -and (Test-RowReasonKey -Row $Row -Key 'SharedIpNote')) {
                $against.Add((& $item 'EvSharedIpNote' @() 'the address is in DNS for another name too'))
            }
        }
        'OFFLINE' {
            $for.Add((& $item 'EvNoPingClosed' @([string]$Cfg.WinRmPort) ('no ping, TCP {0} is closed' -f $Cfg.WinRmPort)))
        }
        'NO_DNS' {
            $for.Add((& $item 'EvNoDns' @() 'no DNS record'))
        }
        'OK' {
            if ($null -ne $gpoRecentItem) { $for.Add($gpoRecentItem) }
            if ($null -ne $nltestOkItem) { $for.Add($nltestOkItem) }
            if (($null -ne $gpoRecentItem) -and ($null -ne $nltestOkItem)) { $second = $true }
            if ($null -ne $Row._GraceMinutes) {
                $minutes = [string][int][math]::Round([double]$Row._GraceMinutes)
                $notes.Add((& $item 'EvGrace' @($minutes) ('started or woke up {0} min ago' -f $minutes)))
            }
        }
    }

    if ($against.Count -gt 0) { $level = 'Unverified' }
    elseif ($for.Count -eq 0) { $level = 'Unverified' }
    elseif ($second) { $level = 'Confirmed' }
    else { $level = 'Likely' }
    if ($status -eq 'NO_AD_CONTACT_UNVERIFIED') { $level = 'Unverified' }

    return [pscustomobject]@{ Level = $level; For = $for.ToArray(); Against = $against.ToArray(); Notes = $notes.ToArray() }
}

function Format-EvidenceText {
    # The Evidence text: what supports the status, then ", but " and what speaks against it,
    # then the notes after "; ". Labels from the "evidence" section of actions.json; without
    # one the English text of the item. Runs for every row: loops, no pipeline.
    param([Parameter(Mandatory = $true)]$Verdict, [AllowNull()]$Texts)
    $labels = $null
    if (($null -ne $Texts) -and ($null -ne $Texts.PSObject.Properties['Evidence'])) { $labels = $Texts.Evidence }
    $parts = @(
        [System.Collections.Generic.List[string]]::new(), [System.Collections.Generic.List[string]]::new(), [System.Collections.Generic.List[string]]::new()
    )
    $groups = @($Verdict.For, $Verdict.Against, $Verdict.Notes)
    for ($g = 0; $g -lt 3; $g++) {
        foreach ($entry in @($groups[$g])) {
            if ($null -eq $entry) { continue }
            $text = [string]$entry.Text
            if (($null -ne $labels) -and $labels.ContainsKey($entry.Key)) {
                $text = [string]$labels[$entry.Key]
                $values = @($entry.Values)
                for ($i = 0; $i -lt $values.Count; $i++) { $text = $text.Replace('{' + $i + '}', [string]$values[$i]) }
            }
            $parts[$g].Add($text)
        }
    }
    $butText = ', but '
    $andText = ' and '
    if ($null -ne $labels) {
        if ($labels.ContainsKey('EvBut')) { $butText = [string]$labels['EvBut'] }
        if ($labels.ContainsKey('EvAnd')) { $andText = [string]$labels['EvAnd'] }
    }
    $text = [string]::Join(', ', $parts[0])
    if ($parts[1].Count -gt 0) {
        $againstText = [string]::Join($andText, $parts[1])
        $text = if ($text) { $text + $butText + $againstText } else { $againstText }
    }
    if ($parts[2].Count -gt 0) {
        $notesText = [string]::Join('; ', $parts[2])
        $text = if ($text) { $text + '; ' + $notesText } else { $notesText }
    }
    # 2.0.2: the machine password is explained once, at its first mention.
    if (($null -ne $Texts) -and ($null -ne $Texts.PSObject.Properties['Labels']) -and ($null -ne $Texts.Labels)) {
        $text = Remove-RepeatedNote -Text $text -Note ([string]$Texts.Labels.MachinePwdNote)
    }
    return $text
}

function Remove-RepeatedNote {
    # 2.0.2: "the machine password (Windows changes it by itself every N days)" is
    # explained at the first mention in a Reason or Evidence; later copies of the note go.
    param([AllowEmptyString()][string]$Text, [AllowEmptyString()][string]$Note)
    if ((-not $Text) -or (-not $Note)) { return $Text }
    $first = $Text.IndexOf($Note, [StringComparison]::Ordinal)
    if ($first -lt 0) { return $Text }
    $start = $first + $Note.Length
    $tail = $Text.Substring($start)
    if ($tail.IndexOf($Note, [StringComparison]::Ordinal) -lt 0) { return $Text }
    $tail = $tail.Replace(' ' + $Note, '').Replace($Note, '')
    return ($Text.Substring(0, $start) + $tail)
}

function Remove-RowRepeatedNote {
    # 2.1.1: the machine password note once per row, for Reason and Evidence
    # together. Reason keeps its first copy; then Evidence has none. Without one in Reason,
    # Evidence keeps its first copy.
    param([AllowEmptyString()][string]$Reason, [AllowEmptyString()][string]$Evidence, [AllowNull()]$Texts)
    $note = ''
    if (($null -ne $Texts) -and ($null -ne $Texts.PSObject.Properties['Labels']) -and ($null -ne $Texts.Labels)) { $note = [string]$Texts.Labels.MachinePwdNote }
    if (-not $note) { return [pscustomobject]@{ Reason = $Reason; Evidence = $Evidence } }
    $Reason = Remove-RepeatedNote -Text $Reason -Note $note
    if ($Reason -and ($Reason.IndexOf($note, [StringComparison]::Ordinal) -ge 0)) {
        if ($Evidence) { $Evidence = $Evidence.Replace(' ' + $note, '').Replace($note, '') }
    } else {
        $Evidence = Remove-RepeatedNote -Text $Evidence -Note $note
    }
    return [pscustomobject]@{ Reason = $Reason; Evidence = $Evidence }
}

function Set-Confidence {
    # Last step before the report. VerifiedBy: who confirmed the identity of the machine
    # (WinRM name or RDP certificate). NO_AD_CONTACT_ONLINE stays only with that
    # confirmation, otherwise NO_AD_CONTACT_UNVERIFIED. Then, 2.0.0: Confidence and Evidence
    # by the rules per status (Get-VerdictEvidence).
    param(
        [Parameter(Mandatory = $true)][object[]]$Rows,
        [Parameter(Mandatory = $true)][string]$NoneText,
        [AllowNull()]$Cfg,
        [AllowNull()]$Texts,
        [datetime]$Now = (Get-Date)
    )
    if ($null -eq $Cfg) { $Cfg = $script:EvidenceDefaults }
    $demoted = 0
    $counts = @{ Confirmed = 0; Likely = 0; Unverified = 0 }
    foreach ($row in $Rows) {
        if ($row._AnsweredAsSelf) {
            $row.VerifiedBy = 'WinRM'
        } elseif ($row._RdpSelf) {
            $row.VerifiedBy = 'RDP'
        } else {
            $row.VerifiedBy = $NoneText
        }
        if (($row.Status -eq 'NO_AD_CONTACT_ONLINE') -and -not ($row._AnsweredAsSelf -or $row._RdpSelf)) {
            $ip = if ($row.IP) { $row.IP } else { '?' }
            Add-ReasonDetail -Row $row -Text ('not confirmed that IP {0} is this machine' -f $ip) -Keys @('Unconfirmed') -Values @($ip)
            $row._LeadItem = 'not confirmed that IP {0} is this machine' -f $ip
            $row.Status = 'NO_AD_CONTACT_UNVERIFIED'
            $demoted++
        }
        $verdict = Get-VerdictEvidence -Row $row -Cfg $Cfg -Now $Now
        $row.Confidence = $verdict.Level
        $row._Evidence = $verdict
        $row.Evidence = Format-EvidenceText -Verdict $verdict -Texts $Texts
        $counts[$row.Confidence]++
    }
    Write-Log ('Confidence: Confirmed {0}, Likely {1}, Unverified {2}; {3} NO_AD_CONTACT_ONLINE without confirmation are NO_AD_CONTACT_UNVERIFIED.' -f
        $counts.Confirmed, $counts.Likely, $counts.Unverified, $demoted)
}

function ConvertFrom-PortsText {
    # host 0x1F 1/0 records joined by 0x1E, from $script:DcPortCheck: host (lower case) -> open.
    param([AllowEmptyString()][string]$Text)
    $ports = @{}
    foreach ($record in ($Text -split [string][char]0x1E)) {
        $fields = $record -split [string][char]0x1F
        if (($fields.Count -ne 2) -or (-not $fields[0])) { continue }
        $ports[$fields[0].ToLowerInvariant()] = ($fields[1] -eq '1')
    }
    return $ports
}

function Get-BootInfo {
    # LastBoot (dd.MM.yyyy HH:mm, by the clock of this machine) and UptimeDays from the minutes
    # the machine counted since its last boot, so a clock skew on it does not matter. $null
    # when there is no usable value.
    param([AllowNull()]$BootMinutes, [datetime]$Now)
    if (($null -eq $BootMinutes) -or ("$BootMinutes" -eq '')) { return $null }
    $minutes = 0.0
    if (-not [double]::TryParse([string]$BootMinutes, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$minutes)) { return $null }
    if ($minutes -lt 0) { return $null }
    $boot = $Now.AddMinutes(-$minutes)
    return [pscustomobject]@{
        LastBoot   = $boot.ToString('dd.MM.yyyy HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
        UptimeDays = [int][math]::Floor($minutes / 1440)
        BootTime   = $boot
    }
}

# 1.3.0: what the DC check of this run found, for the HTML table "DC check". Reset at the
# start of Invoke-HealthCheck. Dcs: the same records as for Get-DcCheckLines. Tombstone: the
# value read ($null: not set); TombstoneChecked $false: not read at all (no line in HTML).
function New-DcCheckData {
    return [pscustomobject]@{ Dcs = @(); Checked = $false; Failed = ''; TombstoneChecked = $false; Tombstone = $null; TombstoneError = '' }
}
$script:DcCheckData = New-DcCheckData

function Write-DcLine {
    param([Parameter(Mandatory = $true)]$Line)
    Write-Log $Line.Text $Line.Level
}

function Get-TombstoneLine {
    # 1.2.1: log line for tombstoneLifetime (CN=Directory Service in the configuration
    # partition). Not set means TombstoneDefaultDays (60), the legacy default; under
    # TombstoneRecommendedDays (180) is a WARN, because a DC offline longer than that must not
    # be reconnected (lingering objects).
    param([AllowNull()]$Value)
    $tail = 'DCs offline longer than that must not be reconnected.'
    if (($null -eq $Value) -or ("$Value" -eq '')) {
        return [pscustomobject]@{ Level = 'WARN'; Text = "DC check: tombstoneLifetime is not set, so $($script:TombstoneDefaultDays) days (legacy default); $tail" }
    }
    $days = 0
    if (-not [int]::TryParse([string]$Value, [ref]$days) -or ($days -le 0)) {
        return [pscustomobject]@{ Level = 'WARN'; Text = ('DC check: tombstoneLifetime is not readable: {0}.' -f (Get-SingleLine ([string]$Value) 50)) }
    }
    if ($days -lt $script:TombstoneRecommendedDays) {
        return [pscustomobject]@{ Level = 'WARN'; Text = "DC check: tombstoneLifetime is $days days (under $($script:TombstoneRecommendedDays), the default since Windows Server 2003 SP1); $tail" }
    }
    return [pscustomobject]@{ Level = 'INFO'; Text = "DC check: tombstoneLifetime is $days days." }
}

function Get-DcCheckLines {
    # Log lines for the DC check. Dcs: HostName, Here ($true, $false or $null: not checked)
    # and Remote ($null: not checked; Kind Data with Ports, or Failed or Timeout with Message).
    # A DC closed from this machine but open from another DC is a blocked path, not a dead DC.
    # 1.2.1: with UptimeWarnDays, also the last boot of each DC that answered, WARN above it.
    param(
        [AllowEmptyCollection()][object[]]$Dcs,
        [Parameter(Mandatory = $true)][int]$Port,
        [int]$UptimeWarnDays = 0,
        [datetime]$Now = (Get-Date)
    )

    $lines = New-Object System.Collections.Generic.List[object]
    $list = @($Dcs | Where-Object { $null -ne $_ })
    if ($list.Count -eq 0) {
        $lines.Add([pscustomobject]@{ Level = 'WARN'; Text = 'DC check: no domain controllers found.' })
        return $lines.ToArray()
    }
    $short = { param($n) if ([string]$n -match '^\d{1,3}(\.\d{1,3}){3}$') { [string]$n } else { ([string]$n -split '\.')[0] } }
    $lines.Add([pscustomobject]@{ Level = 'INFO'; Text = ('DC check: {0} domain controllers, TCP {1}, from this machine and from each DC.' -f $list.Count, $Port) })
    foreach ($source in $list) {
        if (($null -ne $source.Remote) -and ($source.Remote.Kind -ne 'Data')) {
            $lines.Add([pscustomobject]@{ Level = 'WARN'; Text = ('DC check: no check from {0}: {1}' -f (& $short $source.HostName), (Get-SingleLine $source.Remote.Message 200)) })
        }
    }
    foreach ($target in $list) {
        $key = ([string]$target.HostName).ToLowerInvariant()
        $hereText = if ($null -eq $target.Here) { 'not checked from this machine' } elseif ($target.Here) { 'open from this machine' } else { 'CLOSED from this machine' }
        $parts = New-Object System.Collections.Generic.List[string]
        $openFrom = New-Object System.Collections.Generic.List[string]
        $closedFrom = 0
        foreach ($source in $list) {
            if ($source.HostName -ieq $target.HostName) { continue }
            if (($null -eq $source.Remote) -or ($source.Remote.Kind -ne 'Data')) { continue }
            $name = & $short $source.HostName
            if (-not $source.Remote.Ports.ContainsKey($key)) {
                $parts.Add("$name no result")
            } elseif ($source.Remote.Ports[$key]) {
                $parts.Add("$name open")
                $openFrom.Add($name)
            } else {
                $parts.Add("$name CLOSED")
                $closedFrom++
            }
        }
        $fromText = if ($parts.Count -gt 0) { '; from ' + ($parts -join ', ') } else { '' }
        $level = if (($target.Here -eq $false) -or ($closedFrom -gt 0)) { 'WARN' } else { 'INFO' }
        $lines.Add([pscustomobject]@{ Level = $level; Text = ('DC check: {0}: {1}{2}.' -f (& $short $target.HostName), $hereText, $fromText) })
        if ($target.Here -eq $false) {
            if ($openFrom.Count -gt 0) {
                $lines.Add([pscustomobject]@{ Level = 'WARN'; Text = ('DC check: {0} is closed on port {1} from this machine but open from {2}: the path from this machine is blocked, the DC answers.' -f
                    (& $short $target.HostName), $Port, ($openFrom -join ', ')) })
            } elseif ($closedFrom -gt 0) {
                $lines.Add([pscustomobject]@{ Level = 'WARN'; Text = ('DC check: {0} is closed on port {1} from this machine and from every DC that checked it.' -f (& $short $target.HostName), $Port) })
            }
        }
    }
    if ($UptimeWarnDays -gt 0) {
        foreach ($dc in $list) {
            if (($null -eq $dc.Remote) -or ($dc.Remote.Kind -ne 'Data')) { continue }
            $name = & $short $dc.HostName
            $minutes = $null
            if ($dc.Remote.PSObject.Properties['BootMinutes']) { $minutes = $dc.Remote.BootMinutes }
            $boot = Get-BootInfo -BootMinutes $minutes -Now $Now
            if ($null -eq $boot) {
                $why = ''
                if ($dc.Remote.PSObject.Properties['BootError'] -and $dc.Remote.BootError) { $why = ': ' + (Get-SingleLine $dc.Remote.BootError 150) }
                $lines.Add([pscustomobject]@{ Level = 'WARN'; Text = ('DC check: {0}: last boot not readable{1}.' -f $name, $why) })
                continue
            }
            if ($boot.UptimeDays -gt $UptimeWarnDays) {
                $lines.Add([pscustomobject]@{ Level = 'WARN'; Text = ('DC check: {0}: last boot {1}, uptime {2} days, over UptimeWarnDays ({3}): updates are probably missing.' -f
                    $name, $boot.LastBoot, $boot.UptimeDays, $UptimeWarnDays) })
            } else {
                $lines.Add([pscustomobject]@{ Level = 'INFO'; Text = ('DC check: {0}: last boot {1}, uptime {2} days.' -f $name, $boot.LastBoot, $boot.UptimeDays) })
            }
        }
    }
    return $lines.ToArray()
}

function Invoke-DcCheck {
    # Diagnostics only: never stops the run. Lists the DCs, checks the LDAP port from this
    # machine and, with DcCheckFromDcs, from each DC to the others through Invoke-Command.
    # The second part needs remote access to the DCs, which the report account may not have:
    # then the log says so for that DC and the run goes on.
    param([Parameter(Mandatory = $true)][string]$Server, [Parameter(Mandatory = $true)]$Cfg)
    # 1.2.1: tombstoneLifetime, read only, in its own try so a failure here costs nothing else.
    try {
        $configNc = [string](Get-ADRootDSE -Server $Server -ErrorAction Stop).configurationNamingContext
        if (-not $configNc) { throw 'no configurationNamingContext in RootDSE' }
        $directoryService = Get-ADObject -Identity ('CN=Directory Service,CN=Windows NT,CN=Services,' + $configNc) `
            -Properties 'tombstoneLifetime' -Server $Server -ErrorAction Stop
        $script:DcCheckData.TombstoneChecked = $true
        $script:DcCheckData.Tombstone = $directoryService.tombstoneLifetime
        Write-DcLine (Get-TombstoneLine -Value $directoryService.tombstoneLifetime)
    } catch {
        $script:DcCheckData.TombstoneChecked = $true
        $script:DcCheckData.TombstoneError = Get-SingleLine $_.Exception.Message 200
        Write-DcLine ([pscustomobject]@{ Level = 'WARN'; Text = "DC check: tombstoneLifetime not read: $(Get-SingleLine $_.Exception.Message 200)." })
    }
    try {
        $names = New-Object System.Collections.Generic.List[string]
        foreach ($dc in @(Get-ADDomainController -Filter * -Server $Server -ErrorAction Stop)) {
            $name = [string]$dc.HostName
            if (($name -match '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$') -and (-not $names.Contains($name))) { $names.Add($name) }
        }
        $names.Sort([StringComparer]::OrdinalIgnoreCase)
        $targets = $names.ToArray()

        $here = @{}
        if ($targets.Count -gt 0) {
            $local = & $script:DcPortCheck $targets ([int]$Cfg.LdapPort) ([int]$Cfg.PortTimeoutMs)
            $here = ConvertFrom-PortsText -Text ([string]$local.PortsText)
        }

        $remote = @{}
        if ($Cfg.DcCheckFromDcs -and ($targets.Count -gt 0)) {
            $option = New-PSSessionOption -OpenTimeout ($Cfg.RemoteOpenTimeoutSec * 1000) -OperationTimeout ($Cfg.RemoteOperationTimeoutSec * 1000)
            $script:DcJob = Invoke-Command -ComputerName $targets -Port $Cfg.WinRmPort -ScriptBlock $script:DcPortCheck `
                -ArgumentList @($targets, [int]$Cfg.LdapPort, [int]$Cfg.PortTimeoutMs) -ThrottleLimit $targets.Count -SessionOption $option -AsJob
            $children = @($script:DcJob.ChildJobs)
            $deadline = (Get-Date).AddSeconds($Cfg.DcCheckTimeoutSec)
            $finalStates = @('Completed', 'Failed', 'Stopped')
            while ((Get-Date) -lt $deadline) {
                if (@($children | Where-Object { $finalStates -notcontains [string]$_.JobStateInfo.State }).Count -eq 0) { break }
                Start-Sleep -Milliseconds 500
            }
            foreach ($child in $children) {
                $outcome = Get-RemoteOutcome -Child $child
                $entry = switch ($outcome.Kind) {
                    'Data' {
                        [pscustomobject]@{
                            Kind = 'Data'; Message = ''; Ports = (ConvertFrom-PortsText -Text ([string]$outcome.Data.PortsText))
                            BootMinutes = $outcome.Data.BootMinutes; BootError = [string]$outcome.Data.BootError
                        }
                    }
                    'Timeout' { [pscustomobject]@{ Kind = 'Timeout'; Message = ('did not finish within {0} sec' -f $Cfg.DcCheckTimeoutSec); Ports = @{} } }
                    default { [pscustomobject]@{ Kind = 'Failed'; Message = $outcome.Message; Ports = @{} } }
                }
                $remote[([string]$child.Location).ToLowerInvariant()] = $entry
            }
        }

        $dcs = foreach ($name in $targets) {
            $key = $name.ToLowerInvariant()
            $hereValue = $null
            if ($here.ContainsKey($key)) { $hereValue = $here[$key] }
            $remoteValue = $null
            if ($Cfg.DcCheckFromDcs) {
                $remoteValue = if ($remote.ContainsKey($key)) { $remote[$key] } else { [pscustomobject]@{ Kind = 'Failed'; Message = 'no remote result for this name'; Ports = @{} } }
            }
            [pscustomobject]@{ HostName = $name; Here = $hereValue; Remote = $remoteValue }
        }
        $script:DcCheckData.Dcs = @($dcs | Where-Object { $null -ne $_ })
        $script:DcCheckData.Checked = $true
        foreach ($line in (Get-DcCheckLines -Dcs @($dcs) -Port $Cfg.LdapPort -UptimeWarnDays $Cfg.UptimeWarnDays -Now (Get-Date))) { Write-DcLine $line }
    } catch {
        $script:DcCheckData.Checked = $true
        $script:DcCheckData.Failed = Get-SingleLine $_.Exception.Message 200
        Write-DcLine ([pscustomobject]@{ Level = 'WARN'; Text = "DC check failed: $(Get-SingleLine $_.Exception.Message 200). The run goes on." })
    } finally {
        Stop-DcJob
    }
}

function Stop-DcJob {
    # Remove-Job only when every child finished; a child still running is asked to stop
    # (async), because Stop-Job can hang on a dead session (bug 7).
    if ($null -eq $script:DcJob) { return }
    try {
        $running = @($script:DcJob.ChildJobs | Where-Object { @('Completed', 'Failed', 'Stopped') -notcontains [string]$_.JobStateInfo.State })
        if ($running.Count -eq 0) {
            Remove-Job -Job $script:DcJob -Force -ErrorAction SilentlyContinue
        } else {
            foreach ($child in $running) { if ($child -is [System.Management.Automation.Job2]) { [void]$child.StopJobAsync() } }
        }
    } catch {
        Write-Log 'DC check job cleanup did not finish.' 'WARN'
    }
    $script:DcJob = $null
}

function Get-RemoteErrorText {
    # Full diagnostic text of a failed child job: exception type, transport error code,
    # message, inner message and the error ID. For the log only, never for the report.
    param([Parameter(Mandatory = $true)]$Child)

    $record = $null
    if (@($Child.Error).Count -gt 0) { $record = @($Child.Error)[0] }
    $exception = $Child.JobStateInfo.Reason
    if (($null -eq $exception) -and ($null -ne $record)) { $exception = $record.Exception }

    $parts = New-Object System.Collections.Generic.List[string]
    if ($null -ne $exception) {
        $parts.Add($exception.GetType().FullName)
        if ($exception.PSObject.Properties['ErrorCode'] -and $exception.ErrorCode) {
            $parts.Add('ErrorCode ' + $exception.ErrorCode)
        }
        $parts.Add([string]$exception.Message)
        if (($null -ne $exception.InnerException) -and ($exception.InnerException.Message -ne $exception.Message)) {
            $parts.Add('Inner: ' + $exception.InnerException.Message)
        }
    }
    if (($null -ne $record) -and $record.FullyQualifiedErrorId) {
        $parts.Add('ErrorId ' + $record.FullyQualifiedErrorId)
    }
    if ($parts.Count -eq 0) { $parts.Add('no data returned, no error recorded') }
    return (Get-SingleLine ($parts -join ' | '))
}

function Get-RemoteOutcome {
    # Reads one child job of the Invoke-Command job.
    param([Parameter(Mandatory = $true)]$Child)

    $state = [string]$Child.JobStateInfo.State
    $data = @($Child.Output | Where-Object { ($null -ne $_) -and ($_.PSObject.Properties['Hostname']) })
    $endTime = $null
    if ($Child.PSObject.Properties['PSEndTime']) { $endTime = $Child.PSEndTime }

    if ($data.Count -gt 0) {
        return [pscustomobject]@{ Kind = 'Data'; Data = $data[0]; Message = ''; ErrorCode = ''; Diagnostic = ''; EndTime = $endTime; TimeoutKind = '' }
    }
    # Still running when the pass ends: cut by the stage limit (1.3.1: TimeoutKind Stage).
    if (@('Completed', 'Failed', 'Stopped') -notcontains $state) {
        return [pscustomobject]@{ Kind = 'Timeout'; Data = $null; Message = ''; ErrorCode = ''; Diagnostic = ''; EndTime = $null; TimeoutKind = 'Stage' }
    }

    $message = ''
    $exception = $null
    if ($null -ne $Child.JobStateInfo.Reason) {
        $exception = $Child.JobStateInfo.Reason
    } elseif (@($Child.Error).Count -gt 0) {
        $exception = @($Child.Error)[0].Exception
    }
    if ($null -ne $exception) { $message = $exception.Message }
    if (-not $message) { $message = 'no data returned' }
    # Transport error code (PSRemotingTransportException.ErrorCode), for the Reason label.
    $code = ''
    if (($null -ne $exception) -and $exception.PSObject.Properties['ErrorCode'] -and $exception.ErrorCode) {
        $code = [string]$exception.ErrorCode
    }
    return [pscustomobject]@{
        Kind = 'Failed'; Data = $null; Message = $message; ErrorCode = $code
        Diagnostic = ('State {0} | {1}' -f $state, (Get-RemoteErrorText -Child $Child)); EndTime = $endTime; TimeoutKind = ''
    }
}

function Get-RemoteErrorKey {
    # Removes the machine name and addresses, so one error on many machines is one group.
    param([AllowEmptyString()][string]$Text, [AllowEmptyString()][string]$Target)
    $key = [string]$Text
    if ($Target) {
        $short = ($Target -split '\.')[0]
        foreach ($name in @($Target, $short) | Sort-Object -Property Length -Descending) {
            if ($name) {
                $pattern = '(?<![A-Za-z0-9-])' + [regex]::Escape($name) + '(?![A-Za-z0-9-])'
                $key = [regex]::Replace($key, $pattern, '<target>', 'IgnoreCase')
            }
        }
    }
    return [regex]::Replace($key, '\b\d{1,3}(\.\d{1,3}){3}\b', '<ip>')
}

function Get-RemoteErrorSummary {
    # Log lines: the first distinct errors by time, each with its full text and count.
    # Failures: objects with Target, Text, Seconds (since stage start, may be $null) and Index.
    param(
        [AllowEmptyCollection()][object[]]$Failures,
        [Parameter(Mandatory = $true)][int]$Samples,
        [Parameter(Mandatory = $true)][int]$MaxChars,
        [string]$Prefix = 'Remote'
    )

    $list = @($Failures | Where-Object { $null -ne $_ })
    if ($list.Count -eq 0) { return @(('{0} errors: none.' -f $Prefix)) }

    $sorted = @($list | Sort-Object -Property @{ Expression = { if ($null -ne $_.Seconds) { [double]$_.Seconds } else { [double]::MaxValue } } }, Index)
    $groups = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $order = New-Object System.Collections.Generic.List[string]
    foreach ($failure in $sorted) {
        $key = Get-RemoteErrorKey -Text ([string]$failure.Text) -Target ([string]$failure.Target)
        if (-not $groups.ContainsKey($key)) {
            $groups[$key] = [pscustomobject]@{ Count = 0; First = $failure.Seconds; Last = $failure.Seconds; Example = [string]$failure.Target }
            $order.Add($key)
        }
        $group = $groups[$key]
        $group.Count++
        if ($null -ne $failure.Seconds) { $group.Last = $failure.Seconds }
    }

    $shown = [math]::Min($Samples, $order.Count)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(('{3} errors: {0} failed machines, {1} distinct errors. First {2} by time:' -f $list.Count, $order.Count, $shown, $Prefix))
    for ($i = 0; $i -lt $shown; $i++) {
        $group = $groups[$order[$i]]
        $when = if ($null -ne $group.First) { 'at {0:0}-{1:0} sec' -f $group.First, $group.Last } else { 'time unknown' }
        $lines.Add(('{5} error {0}: {1} machines, {2}, first {3}: {4}' -f ($i + 1), $group.Count, $when,
            (Get-SingleLine $group.Example 63), (Get-SingleLine $order[$i] $MaxChars), $Prefix))
    }
    return $lines.ToArray()
}

function Set-RemoteOutcome {
    # Applies one remote outcome, real or mock. No outcome at all counts as a failure.
    param(
        [Parameter(Mandatory = $true)]$Row,
        [AllowNull()]$Outcome,
        [Parameter(Mandatory = $true)]$Cfg,
        [datetime]$Now
    )
    if ($null -eq $Outcome) {
        Set-RemoteFailure -Row $Row -Message 'no data returned'
        return
    }
    switch ($Outcome.Kind) {
        'Data' { Set-RemoteResult -Row $Row -Data $Outcome.Data -Cfg $Cfg -Now $Now }
        'Timeout' { Set-RemoteFailure -Row $Row -Message '' -Timeout }
        default {
            Set-RemoteFailure -Row $Row -Message $Outcome.Message -ErrorCode ([string]$Outcome.ErrorCode)
            # 2.2.1: no second try for 0x80090322, and Reason says so. The RPC/SMB check still runs,
            # as it does after a failed second try.
            if ((-not $Row._KerberosSkew) -and (Test-KerberosPrincipal -Outcome $Outcome)) {
                $Row._RpcCheck = $true
                Add-ReasonDetail -Row $Row -Text 'WinRM not tried again (Kerberos 0x80090322 is not temporary)' -Keys @('WinRmNoRetry')
            }
        }
    }
}

function Invoke-ParallelWork {
    # Runs Work once per item in a runspace pool. Returns a hashtable of results by Key.
    # An item that produced no result is simply absent; the caller must handle that.
    param(
        [Parameter(Mandatory = $true)][object[]]$Items,
        [Parameter(Mandatory = $true)][scriptblock]$Work,
        [Parameter(Mandatory = $true)][hashtable]$Options,
        [Parameter(Mandatory = $true)][int]$Threads,
        [Parameter(Mandatory = $true)][int]$TimeoutSec,
        [Parameter(Mandatory = $true)][string]$Activity
    )

    $results = @{}
    $workText = $Work.ToString()     # Text, so the worker is not bound to this runspace
    $state = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    $pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $Threads, $state, $Host)
    $pool.Open()

    $tasks = New-Object System.Collections.Generic.List[object]
    $abandoned = $false
    try {
        foreach ($item in $Items) {
            $shell = [powershell]::Create()
            $shell.RunspacePool = $pool
            [void]$shell.AddScript($workText).AddArgument($item).AddArgument($Options)
            $tasks.Add([pscustomobject]@{ Shell = $shell; Handle = $shell.BeginInvoke(); Open = $true })
        }

        $total = $tasks.Count
        $finished = 0
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while (($finished -lt $total) -and ((Get-Date) -lt $deadline)) {
            foreach ($task in $tasks) {
                if ($task.Open -and $task.Handle.IsCompleted) {
                    try {
                        foreach ($value in $task.Shell.EndInvoke($task.Handle)) {
                            if ($null -ne $value) { $results[[string]$value.Key] = $value }
                        }
                    } catch {
                        Write-Log "$Activity worker failed: $(Get-SingleLine $_.Exception.Message 200)" 'WARN'
                    }
                    $task.Shell.Dispose()
                    $task.Open = $false
                    $finished++
                }
            }
            Write-Progress -Activity $Activity -Status "$finished of $total" -PercentComplete ([int](100 * $finished / $total))
            if ($finished -lt $total) { Start-Sleep -Milliseconds 250 }
        }

        foreach ($task in $tasks) {
            if ($task.Open) {
                $abandoned = $true
                [void]$task.Shell.BeginStop($null, $null)
            }
        }
        if ($abandoned) {
            Write-Log "$Activity reached the $TimeoutSec sec limit with $($total - $finished) machines unfinished." 'WARN'
        }
    } finally {
        Write-Progress -Activity $Activity -Completed
        # Closing a pool with stuck workers would block, so it is left to process exit.
        if (-not $abandoned) { $pool.Dispose() }
    }

    return $results
}

function Invoke-RemotePass {
    # One Invoke-Command over Targets. Returns a hashtable target -> outcome (Data, Failed or
    # Timeout; a Timeout has TimeoutKind Machine or Stage). Every target gets an outcome.
    # 1.3.1: the first pass and the second try both run here; Label goes in front of the log lines.
    param(
        [Parameter(Mandatory = $true)][string[]]$Targets,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)][object[]]$Arguments,
        [Parameter(Mandatory = $true)][int]$ThrottleLimit,
        [Parameter(Mandatory = $true)][int]$OpenTimeoutSec,
        [Parameter(Mandatory = $true)][int]$MachineTimeoutSec,
        [Parameter(Mandatory = $true)][string]$Label
    )

    $option = New-PSSessionOption `
        -OpenTimeout ($OpenTimeoutSec * 1000) `
        -OperationTimeout ($Cfg.RemoteOperationTimeoutSec * 1000)

    Write-Log ('{0} stage: {1} targets, ThrottleLimit {2}, OpenTimeout {3} sec, OperationTimeout {4} sec, machine limit {5} sec, stage limit {6} sec.' -f
        $Label, $Targets.Count, $ThrottleLimit, $OpenTimeoutSec, $Cfg.RemoteOperationTimeoutSec, $MachineTimeoutSec, $Cfg.RemoteBatchTimeoutSec)
    if ($OpenTimeoutSec -ge $MachineTimeoutSec) {
        Write-Log ('{0}: the machine limit ({1} sec) is not above OpenTimeout ({2} sec), a slow session may be cut while it opens.' -f
            $Label, $MachineTimeoutSec, $OpenTimeoutSec) 'WARN'
    }
    $isTarget = @{}
    foreach ($target in $Targets) { $isTarget[$target] = $true }

    $stageStart = Get-Date
    $job = Invoke-Command -ComputerName $Targets -Port $Cfg.WinRmPort `
        -ScriptBlock $script:RemoteCheck -ArgumentList $Arguments `
        -ThrottleLimit $ThrottleLimit -SessionOption $option -AsJob
    $script:RemoteJobs.Add($job)

    $children = @($job.ChildJobs)
    $total = $children.Count
    if ($total -ne $Targets.Count) {
        Write-Log "$Label job has $total child jobs for $($Targets.Count) targets." 'WARN'
    }
    $finalStates = @('Completed', 'Failed', 'Stopped')
    $deadline = $stageStart.AddSeconds($Cfg.RemoteBatchTimeoutSec)

    # Bug 7: one machine (Disconnected) held the stage for the full 1200 sec. Each
    # child job now has its own limit, MachineTimeoutSec, counted from the first poll that
    # sees it started, so the ones waiting for a throttle slot are not counted. A machine over
    # its limit is a timeout and the stage stops waiting for it. The stage limit stays as a
    # safety net. The late child is only asked to stop (async): Stop-Job can hang on a dead session.
    # 1.2.0: a machine was cut 6.5 min after the stage start, not about 2. The limit counts from
    # the start of the machine's own job, which can wait minutes for a throttle slot. The log
    # now shows, per timeout, when the job was first seen running and its own begin time
    # (PSBeginTime), and at the end how often the states were polled.
    $startedAt = @{}                                       # child index -> first seen started
    $machineTimedOut = New-Object 'System.Collections.Generic.HashSet[int]'
    $polls = 0
    $longestGap = 0.0
    $lastPoll = $null
    do {
        $finished = 0
        $pollTime = Get-Date
        $polls++
        if ($null -ne $lastPoll) { $longestGap = [math]::Max($longestGap, ($pollTime - $lastPoll).TotalSeconds) }
        $lastPoll = $pollTime
        for ($i = 0; $i -lt $total; $i++) {
            if ($machineTimedOut.Contains($i)) { $finished++; continue }
            $child = $children[$i]
            $state = [string]$child.JobStateInfo.State
            if ($finalStates -contains $state) { $finished++; continue }
            if ($state -eq 'NotStarted') { continue }
            if (-not $startedAt.ContainsKey($i)) { $startedAt[$i] = $pollTime; continue }
            if (($pollTime - $startedAt[$i]).TotalSeconds -ge $MachineTimeoutSec) {
                [void]$machineTimedOut.Add($i)
                $finished++
                $begin = 'unknown'
                if ($child.PSObject.Properties['PSBeginTime'] -and ($null -ne $child.PSBeginTime)) {
                    $begin = '+{0:0} sec' -f ([datetime]$child.PSBeginTime - $stageStart).TotalSeconds
                }
                Write-Log ('{6}: {0} did not finish within {1} sec (state {2}), marked as timeout. Since the stage start: now +{3:0} sec, first seen running at +{4:0} sec, job begin time {5}.' -f
                    (Get-SingleLine $child.Location 100), $MachineTimeoutSec, $state,
                    ($pollTime - $stageStart).TotalSeconds, ($startedAt[$i] - $stageStart).TotalSeconds, $begin, $Label) 'WARN'
                try {
                    if ($child -is [System.Management.Automation.Job2]) { [void]$child.StopJobAsync() }
                } catch {
                    Write-Log ('{0}: could not ask {1} to stop.' -f $Label, (Get-SingleLine $child.Location 100)) 'WARN'
                }
            }
        }
        Write-Progress -Activity "$Label checks" -Status "$finished of $total" -PercentComplete ([int](100 * $finished / [math]::Max(1, $total)))
        if ($finished -ge $total) { break }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $deadline)
    Write-Progress -Activity "$Label checks" -Completed
    Write-Log ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture,
        '{2} polling: {0} rounds, every 2 sec plus the round itself, longest gap {1:0.0} sec.', $polls, $longestGap, $Label))

    $states = @($children | Group-Object -Property { [string]$_.JobStateInfo.State } |
        ForEach-Object { '{0}={1}' -f $_.Name, $_.Count })
    Write-Log ('{2} job states after {0:0} sec: {1}' -f ((Get-Date) - $stageStart).TotalSeconds, ($states -join ', '), $Label)

    $kinds = @{ Data = 0; Failed = 0; Timeout = 0 }
    $failures = New-Object System.Collections.Generic.List[object]
    $outcomes = @{}
    $unmatched = New-Object System.Collections.Generic.List[string]
    $index = 0
    foreach ($child in $children) {
        $index++
        $location = [string]$child.Location
        if (-not $isTarget.ContainsKey($location)) {
            $unmatched.Add($location)
            continue
        }
        if ($outcomes.ContainsKey($location)) { continue }

        # Over its own limit: a timeout, even if it finished after the limit.
        if ($machineTimedOut.Contains($index - 1)) {
            $outcome = [pscustomobject]@{ Kind = 'Timeout'; Data = $null; Message = ''; ErrorCode = ''; Diagnostic = ''; EndTime = $null; TimeoutKind = 'Machine' }
        } else {
            $outcome = Get-RemoteOutcome -Child $child
        }
        $kinds[$outcome.Kind]++
        if ($outcome.Kind -eq 'Failed') {
            $seconds = $null
            if ($null -ne $outcome.EndTime) { $seconds = ([datetime]$outcome.EndTime - $stageStart).TotalSeconds }
            $failures.Add([pscustomobject]@{ Target = $location; Text = $outcome.Diagnostic; Seconds = $seconds; Index = $index })
        }
        $outcomes[$location] = $outcome
    }

    # A target without a matching child job must not turn into a silent "timeout".
    if ($unmatched.Count -gt 0) {
        Write-Log ("{0} child jobs have a Location that matches no target, e.g. [{1}]" -f
            $unmatched.Count, (Get-SingleLine $unmatched[0] 100)) 'WARN'
    }
    foreach ($target in $Targets) {
        if ($outcomes.ContainsKey($target)) { continue }
        $kinds.Failed++
        $index++
        $failures.Add([pscustomobject]@{ Target = $target; Text = 'no child job matched this target'; Seconds = $null; Index = $index })
        $outcomes[$target] = [pscustomobject]@{
            Kind = 'Failed'; Data = $null; Message = 'no remote result for this name'; ErrorCode = ''
            Diagnostic = 'no child job matched this target'; EndTime = $null; TimeoutKind = ''
        }
    }

    Write-Log ('{3} results: data {0}, failed {1}, timeout {2}.' -f $kinds.Data, $kinds.Failed, $kinds.Timeout, $Label)
    if ($machineTimedOut.Count -gt 0) {
        Write-Log ('{2}: {0} machines over the {1} sec machine limit.' -f $machineTimedOut.Count, $MachineTimeoutSec, $Label) 'WARN'
    }
    $stageTimedOut = $kinds.Timeout - $machineTimedOut.Count
    if ($stageTimedOut -gt 0) {
        Write-Log "$Label stage limit reached: $stageTimedOut machines marked as timeout." 'WARN'
    }
    Write-RemoteErrorSummary -Failures $failures.ToArray() -Cfg $Cfg -Prefix $Label
    return $outcomes
}

function Invoke-RemoteStage {
    # 1.3.1: the first pass over all targets, then a second try for every target that failed in
    # it (Test-RemoteRetry), with RetryThrottleLimit and RetryOpenTimeoutSec, after the first
    # pass is over. Accuracy over speed.
    param(
        [Parameter(Mandatory = $true)][object[]]$Rows,
        [Parameter(Mandatory = $true)]$Cfg,
        [AllowEmptyString()][string]$ClockReference,
        [datetime]$Now,
        # 2.2.0: the software options (New-SoftwareRun) or $null. With SoftwareOnly the answers give
        # only the software and no status.
        [AllowNull()]$Software = $null
    )

    # Several AD objects may share one DNS name. They share the result too, and the
    # hostname check then tells them apart. Before, the last one overwrote the others.
    $byTarget = @{}
    foreach ($row in $Rows) {
        if (-not $byTarget.ContainsKey($row._DnsName)) {
            $byTarget[$row._DnsName] = New-Object System.Collections.Generic.List[object]
        }
        $byTarget[$row._DnsName].Add($row)
    }
    $targets = [string[]]@($byTarget.Keys)
    $shared = @($targets | Where-Object { $byTarget[$_].Count -gt 1 })
    if ($shared.Count -gt 0) {
        Write-Log ("{0} DNS names belong to more than one computer object, e.g. {1}" -f $shared.Count, (Get-SingleLine $shared[0] 100)) 'WARN'
    }

    $arguments = @(
        $Cfg.GpoLogName, @($Cfg.GpoSuccessEventIds), @($Cfg.GpoErrorLevels), @($Cfg.GpoWarningLevels),
        $Cfg.GpoErrorHours, $Cfg.GpoScanMaxEvents,
        $ClockReference, $Cfg.NtpPort, $Cfg.NtpTimeoutMs, $Cfg.DomainFqdn,
        $Cfg.GpoLogReadEvents, @(@($Cfg.GpoEmptyCycleEventIds) + @($Cfg.GpoEmptyCycleCodeEventIds)), $Cfg.GpoCycleWindowSec
    )
    # 2.2.0: the software is read in the same session (no new connection): four more arguments.
    $softwareOnly = $false
    if ($null -ne $Software) {
        $softwareOnly = [bool]$Software.SoftwareOnly
        $arguments = @($arguments) + @([int]$Software.Mode, [string[]]@($Software.Like), $softwareOnly, [int]$Software.Max)
    }

    $first = Invoke-RemotePass -Targets $targets -Cfg $Cfg -Arguments $arguments -ThrottleLimit $Cfg.ThrottleLimit `
        -OpenTimeoutSec $Cfg.RemoteOpenTimeoutSec -MachineTimeoutSec $Cfg.MachineTimeoutSec -Label 'Remote'
    $retryTargets = [string[]]@($targets | Where-Object { Test-RemoteRetry -Outcome $first[$_] })
    $second = @{}
    $principalCount = @($targets | Where-Object { Test-KerberosPrincipal -Outcome $first[$_] }).Count
    if ($principalCount -gt 0) { Write-Log ('Remote retry: {0} targets with Kerberos {1} get no second try (the error is not temporary).' -f $principalCount, $script:KerberosPrincipalCode) }
    if ($retryTargets.Count -gt 0) {
        Write-Log ('Remote retry: {0} of {1} targets failed in the first pass (any error except the Kerberos clock refusal and 0x80090322) and get a second try now.' -f
            $retryTargets.Count, $targets.Count)
        $second = Invoke-RemotePass -Targets $retryTargets -Cfg $Cfg -Arguments $arguments -ThrottleLimit $Cfg.RetryThrottleLimit `
            -OpenTimeoutSec $Cfg.RetryOpenTimeoutSec -MachineTimeoutSec $Cfg.RetryMachineTimeoutSec -Label 'Remote retry'
    }

    foreach ($target in $targets) {
        $retry = Test-RemoteRetry -Outcome $first[$target]
        $effective = if ($retry) { $second[$target] } else { $first[$target] }
        foreach ($row in $byTarget[$target]) {
            if ($softwareOnly) {
                $row._WinRmRetried = $retry
                $row._WinRmRescued = $retry -and ($null -ne $effective) -and ($effective.Kind -eq 'Data')
            } elseif ($retry) {
                Set-RetryOutcome -Row $row -Outcome $effective -Cfg $Cfg -Now $Now
            } else {
                Set-RemoteOutcome -Row $row -Outcome $effective -Cfg $Cfg -Now $Now
            }
            if ($null -ne $Software) { Set-SoftwareOutcome -Row $row -Outcome $effective }
        }
    }
    Write-RetryLog -Rows $Rows -Cfg $Cfg
}

function Write-RemoteErrorSummary {
    param([AllowEmptyCollection()][object[]]$Failures, [Parameter(Mandatory = $true)]$Cfg, [string]$Prefix = 'Remote')
    $level = if (@($Failures).Count -gt 0) { 'WARN' } else { 'INFO' }
    foreach ($line in (Get-RemoteErrorSummary -Failures $Failures -Samples $Cfg.RemoteErrorSamples -MaxChars $Cfg.RemoteErrorMaxChars -Prefix $Prefix)) {
        Write-Log $line $level
    }
}

function Get-UptimeTopLines {
    # 1.2.1: log lines, the servers (OS with "Server") with the longest uptime, most first.
    # WARN above WarnDays. Workstations are left out: Fast Startup keeps their boot time.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory = $true)][int]$Max,
        [Parameter(Mandatory = $true)][int]$WarnDays
    )
    $servers = @($Rows | Where-Object { ($null -ne $_.UptimeDays) -and ([string]$_.OS -match 'Server') })
    if ($servers.Count -eq 0) { return @([pscustomobject]@{ Level = 'INFO'; Text = 'Uptime: no server with a boot time.' }) }
    $over = @($servers | Where-Object { $_.UptimeDays -gt $WarnDays }).Count
    $top = @($servers | Sort-Object -Property @{ Expression = { [int]$_.UptimeDays }; Descending = $true }, @{ Expression = { $_.Name } } | Select-Object -First $Max)
    $lines = New-Object System.Collections.Generic.List[object]
    $lines.Add([pscustomobject]@{ Level = 'INFO'; Text = ('Uptime: {0} servers with a boot time, {1} over UptimeWarnDays ({2}). Top {3}:' -f $servers.Count, $over, $WarnDays, $top.Count) })
    $position = 0
    foreach ($row in $top) {
        $position++
        $level = if ($row.UptimeDays -gt $WarnDays) { 'WARN' } else { 'INFO' }
        $lines.Add([pscustomobject]@{ Level = $level; Text = ('Uptime {0}: {1}, {2} days, last boot {3}' -f $position, (Get-SingleLine $row.Name 63), $row.UptimeDays, $row.LastBoot) })
    }
    return $lines.ToArray()
}

function Get-NoRestartRows {
    # 1.2.2: servers (OS with "Server") with UptimeDays strictly over UptimeWarnDays, most days
    # first, then by name. Workstations are left out, as for the NoRestart note (Fast Startup).
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ReportRows,
        [Parameter(Mandatory = $true)]$Cfg
    )
    $warnDays = [int]$Cfg.UptimeWarnDays
    $servers = @($ReportRows | Where-Object { ($null -ne $_.UptimeDays) -and ([string]$_.OS -match 'Server') -and ([int]$_.UptimeDays -gt $warnDays) })
    $sorted = @($servers | Sort-Object -Property @{ Expression = { [int]$_.UptimeDays }; Descending = $true }, @{ Expression = { $_.Name } })
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $sorted) {
        $result.Add([pscustomobject]@{
            Name       = $row.Name
            OS         = $row.OS
            OU         = $row.OU
            IP         = $row.IP
            Status     = $row.Status
            LastBoot   = [string]$row.LastBoot
            UptimeDays = $row.UptimeDays
        })
    }
    return , $result.ToArray()
}

function Get-SecureChannelDcSummary {
    # Log line: machines per secure channel DC, most first, among those with remote data.
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows)
    $byDc = @{}
    $read = 0
    $unknown = 0
    foreach ($row in $Rows) {
        if (-not $row.SecureChannel) { continue }
        $read++
        if (-not $row.SecureChannelDC) { $unknown++; continue }
        $key = ([string]$row.SecureChannelDC).ToUpperInvariant()
        if ($byDc.ContainsKey($key)) { $byDc[$key]++ } else { $byDc[$key] = 1 }
    }
    if ($read -eq 0) { return 'Secure channel DC: no machine with remote data.' }
    $parts = @($byDc.GetEnumerator() |
        Sort-Object -Property @{ Expression = { $_.Value }; Descending = $true }, @{ Expression = { $_.Key } } |
        ForEach-Object { '{0} {1}' -f $_.Key, $_.Value })
    $listText = if ($parts.Count -gt 0) { $parts -join ', ' } else { 'none' }
    return ('Secure channel DC: {0}; DC not known {1} (of {2} machines with remote data).' -f $listText, $unknown, $read)
}

function Complete-MissingRows {
    # Safety net: no computer may disappear from the report.
    param([Parameter(Mandatory = $true)][object[]]$Rows)
    foreach ($row in $Rows) {
        if (-not $row.Status) {
            Add-ReasonDetail -Row $row -Text 'timeout' -Keys @('timeout')
            Complete-Row -Row $row -Status 'ACCESS_ERROR' -Alive $true
        }
    }
}

function Get-CsvSafeText {
    # Remote text must not run as a formula when the CSV is opened in Excel.
    param([AllowNull()][string]$Text)
    if ($Text -and ($Text -match '^[=+\-@]')) { return "'" + $Text }
    return $Text
}

function Get-ReportRows {
    param([Parameter(Mandatory = $true)][object[]]$Rows, [Parameter(Mandatory = $true)]$Cfg, [string]$ScopeKey = '')

    $rank = @{}
    $position = 0
    foreach ($status in @($Cfg.StatusOrder)) { $rank[$status] = $position++ }

    foreach ($row in $Rows) {
        $row.Details = Get-SingleLine (@($row._Details) -join '; ') $Cfg.DetailsMaxChars
    }
    # ScriptVersion and Scope go to the CSV only; the HTML shows both once in its header.
    # Scope (1.2.1): the New column compares only reports with the same scope.
    $version = $script:VersionText
    # 2.1.1: the IP column shows every A record of the machine, in DNS order, joined
    # by ", " (the checks keep the address they used in the internal IP).
    $ipColumn = @{ Name = 'IP'; Expression = { if (@($_._Ips).Count -gt 0) { @($_._Ips | Where-Object { $_ }) -join ', ' } else { [string]$_.IP } } }
    $columns = @(foreach ($name in $script:ReportColumns) { if ($name -eq 'IP') { $ipColumn } else { $name } }) +
        @(@{ Name = 'ScriptVersion'; Expression = { $version } }, @{ Name = 'Scope'; Expression = { $ScopeKey } })
    return @($Rows |
        Sort-Object -Property @{ Expression = { $rank[$_.Status] } }, Name |
        Select-Object -Property $columns)
}

function Expand-ConfigPlaceholders {
    # {Key} takes the value of that config key, so thresholds follow the config. Only
    # numbers and plain text; an unknown key is a typo and stops the run.
    # 2.0.2: -Runtime names stay as they are (a value of the run, filled when the report is written).
    param([AllowEmptyString()][string]$Text, [Parameter(Mandatory = $true)]$Cfg, [string]$Where, [string[]]$Runtime = @())
    foreach ($match in [regex]::Matches($Text, '\{([A-Za-z]+)\}')) {
        $key = $match.Groups[1].Value
        if ($Runtime -ccontains $key) { continue }
        if ((-not $Cfg.ContainsKey($key)) -or (($Cfg[$key] -isnot [int]) -and ($Cfg[$key] -isnot [string]))) {
            throw "actions.json: unknown placeholder {$key} in $Where"
        }
        $Text = $Text.Replace($match.Value, [string]$Cfg[$key])
    }
    return $Text
}

function Get-ActionTextsMessage {
    # 2.1.0: the only text for a person in the code. A missing or broken actions.json
    # stops the run with one message in Bulgarian and English and the full path; missing keys
    # are listed. This file is ASCII, so the Bulgarian words are \u escapes.
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Missing', 'Broken', 'Keys')][string]$Kind,
        [Parameter(Mandatory = $true)][string]$Path,
        [AllowEmptyString()][string]$Detail = ''
    )
    $text = switch ($Kind) {
        'Missing' {
            # "The file with the texts of the reports is missing"
            [regex]::Unescape('\u0424\u0430\u0439\u043b\u044a\u0442 \u0441 \u0442\u0435\u043a\u0441\u0442\u043e\u0432\u0435\u0442\u0435 \u043d\u0430 \u043e\u0442\u0447\u0435\u0442\u0438\u0442\u0435 \u043b\u0438\u043f\u0441\u0432\u0430') +
                ' / The file with the texts of the reports is missing'
        }
        'Broken' {
            # "The file with the texts of the reports is broken"
            [regex]::Unescape('\u0424\u0430\u0439\u043b\u044a\u0442 \u0441 \u0442\u0435\u043a\u0441\u0442\u043e\u0432\u0435\u0442\u0435 \u043d\u0430 \u043e\u0442\u0447\u0435\u0442\u0438\u0442\u0435 \u0435 \u043f\u043e\u0432\u0440\u0435\u0434\u0435\u043d') +
                ' / The file with the texts of the reports is broken'
        }
        'Keys' {
            # "Keys are missing in the file with the texts of the reports"
            [regex]::Unescape('\u0412\u044a\u0432 \u0444\u0430\u0439\u043b\u0430 \u0441 \u0442\u0435\u043a\u0441\u0442\u043e\u0432\u0435\u0442\u0435 \u043d\u0430 \u043e\u0442\u0447\u0435\u0442\u0438\u0442\u0435 \u043b\u0438\u043f\u0441\u0432\u0430\u0442 \u043a\u043b\u044e\u0447\u043e\u0432\u0435') +
                ' / Keys are missing in the file with the texts of the reports'
        }
    }
    $text = $text + ': ' + $Path
    if ($Detail) { $text = $text + ' | ' + $Detail }
    return $text
}

function Select-ReportLanguage {
    # 2.1.0: the language of the reports. Language 'auto': the language that the "auto" map of
    # actions.json gives for the Windows display language (bg-BG -> bg), otherwise autoDefault.
    # A code must be one of the languages of actions.json.
    param(
        [Parameter(Mandatory = $true)][string]$Setting,
        [Parameter(Mandatory = $true)][string[]]$Languages,
        [Parameter(Mandatory = $true)][hashtable]$AutoMap,
        [Parameter(Mandatory = $true)][string]$AutoDefault,
        [AllowEmptyString()][string]$Culture = ''
    )
    if ($Setting -ceq 'auto') {
        foreach ($name in $AutoMap.Keys) {
            if ([string]::Equals($name, $Culture, [StringComparison]::OrdinalIgnoreCase)) { return [string]$AutoMap[$name] }
        }
        return $AutoDefault
    }
    if ($Languages -cnotcontains $Setting) {
        throw ("Language '{0}' is not one of the languages of actions.json ({1})." -f $Setting, ($Languages -join ', '))
    }
    return $Setting
}

function Import-ActionTexts {
    # Reads actions.json: every text of the reports for a person, one per language (2.1.0).
    # Each text is { "bg": "...", "en": "..." } with the languages of the "languages" section;
    # a third language needs only a new code there and in every text, not a change in the code.
    # The file is required: missing, broken or with a missing key it stops the run before any
    # AD or network work (Get-ActionTextsMessage). An unknown key, status or placeholder is a
    # typo, not data. All languages are checked, not only the one of the report, and every
    # text has the same {placeholders} in every language.
    # Culture: the Windows display language for Language 'auto' (a parameter for the tests).
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Cfg,
        [AllowEmptyString()][string]$Culture = [System.Globalization.CultureInfo]::CurrentUICulture.Name
    )
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { throw (Get-ActionTextsMessage -Kind Missing -Path $fullPath) }
    try {
        return (Read-ActionTextsFile -Path $fullPath -Cfg $Cfg -Culture $Culture)
    } catch {
        $exception = $_.Exception
        if ($exception.Data.Contains('MissingKeys')) { throw (Get-ActionTextsMessage -Kind Keys -Path $fullPath -Detail ([string]$exception.Data['MissingKeys'])) }
        if ($exception.Data.Contains('Language')) { throw }
        throw (Get-ActionTextsMessage -Kind Broken -Path $fullPath -Detail $exception.Message)
    }
}

function Read-ActionTextsFile {
    # The checks of Import-ActionTexts. Throws an English message; Import-ActionTexts adds the
    # header in both languages and the path.
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)]$Cfg, [AllowEmptyString()][string]$Culture = '')

    if ((Get-Item -LiteralPath $Path).Length -gt 524288) { throw 'actions.json is larger than 512 KB.' }
    # UTF8 reads the BOM and the Cyrillic text correctly.
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    try {
        $json = $raw | ConvertFrom-Json
    } catch {
        throw 'actions.json is not valid JSON.'
    }
    if (($null -eq $json) -or ($json -isnot [System.Management.Automation.PSCustomObject])) { throw 'actions.json must be a JSON object.' }

    # --- languages -------------------------------------------------------------------------
    $section = $json.PSObject.Properties['languages']
    if (($null -eq $section) -or ($section.Value -isnot [System.Management.Automation.PSCustomObject])) {
        throw 'actions.json must have a "languages" section: { "list": ["bg", "en"], "auto": { "bg-BG": "bg" }, "autoDefault": "en" }.'
    }
    $languagesSection = $section.Value
    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($code in @($languagesSection.list)) {
        if (($code -isnot [string]) -or ($code -cnotmatch '^[a-z]{2,3}$') -or $list.Contains($code)) {
            throw 'actions.json: languages.list must hold different language codes of 2 or 3 small letters.'
        }
        $list.Add($code)
    }
    if (($list.Count -eq 0) -or ($list.Count -gt 20)) { throw 'actions.json: languages.list must hold 1 to 20 languages.' }
    $languages = $list.ToArray()
    $autoDefault = $languagesSection.autoDefault
    if (($autoDefault -isnot [string]) -or ($languages -cnotcontains $autoDefault)) { throw 'actions.json: languages.autoDefault must be one of languages.list.' }
    $autoMap = @{}
    if ($null -ne $languagesSection.PSObject.Properties['auto']) {
        if ($languagesSection.auto -isnot [System.Management.Automation.PSCustomObject]) { throw 'actions.json: languages.auto must map Windows languages (such as "bg-BG") to codes of languages.list.' }
        foreach ($property in $languagesSection.auto.PSObject.Properties) {
            if (($property.Name -notmatch '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$') -or ($property.Value -isnot [string]) -or ($languages -cnotcontains $property.Value)) {
                throw "actions.json: languages.auto $($property.Name) must be a Windows language name with a code of languages.list."
            }
            $autoMap[$property.Name] = $property.Value
        }
    }
    try {
        $language = Select-ReportLanguage -Setting ([string]$Cfg.Language) -Languages $languages -AutoMap $autoMap -AutoDefault $autoDefault -Culture $Culture
    } catch {
        # A config value that does not fit the file: said as it is, not as a broken file.
        $exception = [System.InvalidOperationException]::new($_.Exception.Message)
        $exception.Data['Language'] = $true
        throw $exception
    }

    $result = [pscustomobject]@{
        Actions = @{}; Labels = @{}; Reasons = @{}; Statuses = @{}; Evidence = @{}; Verify = @{}; KeepWords = @()
        Loaded = $true; Language = $language; Languages = $languages
    }
    # "labels.ColName (en)": a key that one language or more does not have.
    $missing = [System.Collections.Generic.List[string]]::new()

    # One text: an object with a non-empty string per language, the same {placeholders} in
    # each, every {Key} of config known. Returns the text of the report language, expanded.
    $readText = {
        param($Value, [string]$Name, [string]$Where, [int]$Max, [string[]]$Runtime)
        if ($Value -isnot [System.Management.Automation.PSCustomObject]) {
            throw "actions.json: $Where must be an object with one text per language ($($languages -join ', '))."
        }
        foreach ($property in $Value.PSObject.Properties) {
            if ($languages -cnotcontains $property.Name) { throw "actions.json: unknown language $($property.Name) in $Where" }
        }
        $absent = [System.Collections.Generic.List[string]]::new()
        $first = $null
        $chosen = ''
        foreach ($code in $languages) {
            if ($null -eq $Value.PSObject.Properties[$code]) { $absent.Add($code); continue }
            $text = $Value.$code
            if (($text -isnot [string]) -or (-not $text) -or ($text.Length -gt $Max)) {
                throw "actions.json: $Where ($code) must be a non-empty string of at most $Max characters."
            }
            $names = (@([regex]::Matches($text, '\{[^{}]*\}') | ForEach-Object { $_.Value } | Sort-Object) -join ' ')
            if ($null -eq $first) { $first = [pscustomobject]@{ Code = $code; Names = $names } }
            elseif (-not [string]::Equals($names, $first.Names, [StringComparison]::Ordinal)) {
                throw "actions.json: $Where has other placeholders in $code ($names) than in $($first.Code) ($($first.Names))."
            }
            $expanded = Expand-ConfigPlaceholders -Text $text -Cfg $Cfg -Where "$Where ($code)" -Runtime $Runtime
            if ($code -ceq $language) { $chosen = $expanded }
        }
        if ($absent.Count -gt 0) { $missing.Add(('{0} ({1})' -f $Name, ($absent -join ', '))) }
        return $chosen
    }

    # One section: Required keys must be there; Allowed says which other keys may be.
    $readSection = {
        param([string]$SectionName, [string[]]$Required, [scriptblock]$Allowed, [string]$What, [int]$Max, [hashtable]$Target, [hashtable]$MaxByKey = @{}, [hashtable]$RuntimeByKey = @{})
        $property = $json.PSObject.Properties[$SectionName]
        if ($null -eq $property) {
            if ($Required.Count -gt 0) { $missing.Add(('{0} (the whole section)' -f $SectionName)) }
            return
        }
        if ($property.Value -isnot [System.Management.Automation.PSCustomObject]) { throw "actions.json: $SectionName must be an object." }
        foreach ($entry in $property.Value.PSObject.Properties) {
            $key = $entry.Name
            if (($Required -cnotcontains $key) -and (-not (& $Allowed $key))) { throw "actions.json: unknown $What $key in $SectionName" }
            $limit = $Max
            if ($MaxByKey.ContainsKey($key)) { $limit = [int]$MaxByKey[$key] }
            $runtime = @()
            if ($RuntimeByKey.ContainsKey($key)) { $runtime = @($RuntimeByKey[$key]) }
            $Target[$key] = & $readText $entry.Value ($SectionName + '.' + $key) "$What $key" $limit $runtime
        }
        foreach ($key in $Required) {
            if ($null -eq $property.Value.PSObject.Properties[$key]) { $missing.Add(('{0}.{1} ({2})' -f $SectionName, $key, ($languages -join ', '))) }
        }
    }

    $none = { param($key) $false }
    # A recommended action for every status of ActionStatuses; other statuses may have one.
    & $readSection 'actions' @($Cfg.ActionStatuses) { param($key) $script:RequiredStatuses -ccontains $key } 'status' 2000 $result.Actions
    # Every label of the code ($script:ActionLabelKeys). {Key} of config in labels too; the
    # values of the run ($script:LabelRuntimePlaceholders) stay for the report.
    & $readSection 'labels' $script:ActionLabelKeys $none 'label' 200 $result.Labels $script:LabelMaxChars $script:LabelRuntimePlaceholders
    # Short texts for Reason: every fixed name; also error codes ("0x80090322", "-2144108250",
    # "5"). {0} and {1} take the values of the machine.
    & $readSection 'reasons' $script:ReasonNames { param($key) $key -cmatch '^(0x[0-9a-f]{8}|-?[0-9]{1,10})$' } 'reason' 200 $result.Reasons
    # A short meaning per status for the HTML summary.
    & $readSection 'statuses' $script:RequiredStatuses $none 'status' 300 $result.Statuses
    # How to read the result of the Verify command, per status.
    & $readSection 'verify' @($script:VerifyKinds.Keys) $none 'verify status' 400 $result.Verify
    # The Evidence column ({0}, {1} take the values of the machine).
    & $readSection 'evidence' $script:EvidenceNames $none 'evidence' 200 $result.Evidence

    # Optional: keep words for Cleanup in the language of the descriptions in AD (data to
    # match, not a text of the report, so one list for all languages), with the ASCII ones of
    # CleanupKeepWords in config. A word in a description keeps the object out.
    if ($null -ne $json.PSObject.Properties['cleanupKeepWords']) {
        $words = [System.Collections.Generic.List[string]]::new()
        foreach ($word in @($json.cleanupKeepWords)) {
            if (($word -isnot [string]) -or (-not $word.Trim()) -or ($word.Length -gt 50) -or ($word -match '[\x00-\x1F]')) { throw 'actions.json: cleanupKeepWords must be non-empty strings of at most 50 characters.' }
            $words.Add($word.Trim())
        }
        $result.KeepWords = $words.ToArray()
    }

    if ($missing.Count -gt 0) {
        $exception = [System.InvalidOperationException]::new('missing keys')
        $exception.Data['MissingKeys'] = ($missing.ToArray() -join '; ')
        throw $exception
    }
    return $result
}

function Get-PreviousActionNames {
    # The names that were in an action status in the last earlier real report with the same
    # scope. Mock reports (_MOCK_ in the name) and reports with a later stamp are skipped.
    # 1.2.1: a run with -ComputerName for 2 machines made all 40 of the next domain run "new".
    # Only a report whose Scope column equals ScopeKey counts; reports from before 1.2.1 have
    # no Scope column and are skipped. Returns $null when there is no such report; throws
    # when the chosen report cannot be read.
    param(
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)][string]$Stamp,
        [Parameter(Mandatory = $true)][string]$ScopeKey
    )
    $pattern = '^' + [regex]::Escape([string]$Cfg.ReportFilePrefix) + '_(\d{8}_\d{6})\.csv$'
    $earlier = New-Object System.Collections.Generic.List[object]
    foreach ($file in @(Get-ChildItem -LiteralPath $Directory -Filter '*.csv' -File -ErrorAction SilentlyContinue)) {
        $match = [regex]::Match($file.Name, $pattern)
        if (-not $match.Success) { continue }
        $fileStamp = $match.Groups[1].Value
        if ([string]::CompareOrdinal($fileStamp, $Stamp) -lt 0) {
            $earlier.Add([pscustomobject]@{ File = $file; Stamp = $fileStamp })
        }
    }
    # Newest first. Only the header and the first row are read to find the scope.
    $latest = $null
    foreach ($entry in @($earlier | Sort-Object -Property Stamp -Descending)) {
        $head = @(Get-Content -LiteralPath $entry.File.FullName -TotalCount 2 -Encoding UTF8 -ErrorAction SilentlyContinue)
        if ($head.Count -lt 2) { continue }
        $first = @($head | ConvertFrom-Csv -Delimiter ([char]$Cfg.CsvDelimiter))
        if (($first.Count -eq 0) -or ($null -eq $first[0].PSObject.Properties['Scope'])) { continue }
        if ([string]::Equals([string]$first[0].Scope, $ScopeKey, [StringComparison]::OrdinalIgnoreCase)) {
            $latest = $entry.File
            break
        }
    }
    if ($null -eq $latest) { return $null }

    $previous = @(Import-Csv -LiteralPath $latest.FullName -Delimiter ([char]$Cfg.CsvDelimiter))
    if (($previous.Count -gt 0) -and (($null -eq $previous[0].PSObject.Properties['Name']) -or ($null -eq $previous[0].PSObject.Properties['Status']))) {
        throw "$($latest.Name) has no Name and Status columns"
    }
    $actionStatuses = @($Cfg.ActionStatuses)
    $names = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($row in $previous) {
        if ($actionStatuses -contains [string]$row.Status) { [void]$names.Add([string]$row.Name) }
    }
    return [pscustomobject]@{ File = $latest.Name; Names = $names }
}

function Get-ScopeKey {
    # The full scope of a run, for the Scope column and the New comparison. Unlike the scope
    # line in the log, the computer list is never cut and is sorted, so the same list in
    # another order is the same scope.
    param(
        [AllowNull()][string[]]$Names,
        [AllowEmptyString()][string]$Base,
        [AllowEmptyString()][string]$MockFile,
        [Parameter(Mandatory = $true)]$Cfg
    )
    if ($MockFile) { return 'MOCK DATA: ' + (Split-Path -Leaf $MockFile) }
    if ($Names) {
        $list = @($Names | Where-Object { $_ } | ForEach-Object { $_.Trim().ToUpperInvariant() } | Sort-Object -Unique)
        return 'Computers: ' + ($list -join ', ')
    }
    if ($Base) { return 'OU: ' + $Base.Trim() }
    return 'Domain: ' + $Cfg.DomainFqdn
}

function Get-ScopeText {
    # 2.1.0: the scope in the header of the HTML reports and in the mail, in the language of the
    # report (labels Scope*). The log keeps its English line and the Scope column of the CSV the
    # full key (Get-ScopeKey), which the New column compares.
    param(
        [AllowNull()][string[]]$Names,
        [AllowEmptyString()][string]$Base,
        [AllowEmptyString()][string]$MockFile,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Labels
    )
    if ($MockFile) { return (Format-LabelText -Text ([string]$Labels.ScopeMock) -Values @((Split-Path -Leaf $MockFile))) }
    if ($Names) {
        $list = Get-NameListText -Names $Names -Max $Cfg.ScopeMaxNames -MoreFormat ([string]$Labels.ScopeMore)
        return (Format-LabelText -Text ([string]$Labels.ScopeComputers) -Values @($list))
    }
    if ($Base) { return (Format-LabelText -Text ([string]$Labels.ScopeOu) -Values @($Base.Trim())) }
    return (Format-LabelText -Text ([string]$Labels.ScopeDomain) -Values @([string]$Cfg.DomainFqdn))
}

function New-ReasonMinutes {
    # A duration value for a Reason label; it is written out when Reason is built.
    param([Parameter(Mandatory = $true)][double]$Minutes)
    return [pscustomobject]@{ ReasonMinutes = $Minutes }
}

function Format-ReasonDuration {
    # Under 60 min: "N min"; under 48 h: "N h M min"; otherwise "N days". The words come
    # from actions.json (DurationMinutes, DurationHours, DurationDays).
    param([Parameter(Mandatory = $true)][double]$Minutes, [Parameter(Mandatory = $true)]$Texts)
    $total = [int][math]::Round([math]::Max($Minutes, 0))
    if ($total -lt 60) {
        return (Format-ReasonLabel -Texts $Texts -Keys @('DurationMinutes') -Values @([string]$total) -Fallback ('{0} min' -f $total))
    }
    if ($total -lt 2880) {
        $hours = [string][math]::Floor($total / 60)
        $rest = [string]($total % 60)
        return (Format-ReasonLabel -Texts $Texts -Keys @('DurationHours') -Values @($hours, $rest) -Fallback ('{0} h {1} min' -f $hours, $rest))
    }
    $days = [string][math]::Floor($total / 1440)
    return (Format-ReasonLabel -Texts $Texts -Keys @('DurationDays') -Values @($days) -Fallback ('{0} days' -f $days))
}

function Format-ReasonLabel {
    # The first of Keys with a label in actions.json, with {0}, {1}... filled in; otherwise
    # Fallback. Dates are written dd.MM.yyyy HH:mm, durations as in Format-ReasonDuration.
    param(
        [Parameter(Mandatory = $true)]$Texts,
        [Parameter(Mandatory = $true)][string[]]$Keys,
        [AllowEmptyCollection()][object[]]$Values = @(),
        [AllowEmptyString()][string]$Fallback
    )
    foreach ($key in $Keys) {
        if (-not $Texts.Reasons.ContainsKey($key)) { continue }
        $text = [string]$Texts.Reasons[$key]
        for ($i = 0; $i -lt $Values.Count; $i++) {
            $value = $Values[$i]
            if ($value -is [datetime]) {
                $value = $value.ToString('dd.MM.yyyy HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
            } elseif (($null -ne $value) -and ($null -ne $value.PSObject.Properties['ReasonMinutes'])) {
                $value = Format-ReasonDuration -Minutes $value.ReasonMinutes -Texts $Texts
            }
            $text = $text.Replace('{' + $i + '}', [string]$value)
        }
        return $text
    }
    return $Fallback
}

function Get-ReasonPart {
    # One detail as Reason says it: its label from actions.json, or the English text.
    param([Parameter(Mandatory = $true)]$Row, [Parameter(Mandatory = $true)][string]$Item, [Parameter(Mandatory = $true)]$Texts)
    $sub = $null
    if (-not $Row._ReasonSubs.TryGetValue($Item, [ref]$sub)) { return $Item }
    $text = Format-ReasonLabel -Texts $Texts -Keys @($sub.Keys) -Values @($sub.Values) -Fallback $Item
    # 2.0.0: an error code without its own label: a short label with the code (hex), never the
    # English or local-language text of the exception; the text stays in Details.
    if (($text -ceq $Item) -and $Texts.Reasons.ContainsKey('ErrorCode')) {
        foreach ($key in @($sub.Keys)) {
            $code = ''
            if ([string]$key -match '^0x[0-9A-Fa-f]+$') { $code = [string]$key }
            elseif ([string]$key -match '^-?\d+$') { $number = [int64]$key; if ($number -lt 0) { $number = $number + 4294967296 }; $code = '0x{0:X}' -f $number }
            if ($code) { return ([string]$Texts.Reasons['ErrorCode']).Replace('{0}', $code) }
        }
    }
    return $text
}

function Get-ReasonText {
    # Reason for the action report, from the details of one machine:
    # - DNS_MISMATCH: only the proof (the address answers as another machine, the host
    #   answers with another name, or the PTR record points elsewhere), not the WinRM error.
    # - otherwise every detail except the "Secure channel DC" note (information, not a
    #   reason), each as its short label where actions.json has one. GPO_ERROR starts with
    #   the errors, GPO_STALE with the last success.
    # - a shared address without proof adds "IP x is also in DNS for Y".
    param([Parameter(Mandatory = $true)]$Row, [Parameter(Mandatory = $true)]$Texts, [Parameter(Mandatory = $true)]$Cfg)

    $parts = New-Object System.Collections.Generic.List[string]
    # 1.2.0: NO_AD_CONTACT_OFFLINE from proof (RDP certificate, stale DNS) also says only the proof.
    if ((@('DNS_MISMATCH', 'NO_AD_CONTACT_OFFLINE') -contains $Row.Status) -and $Row._ProofItem) {
        $parts.Add((Get-ReasonPart -Row $Row -Item $Row._ProofItem -Texts $Texts))
    } else {
        # NO_AD_CONTACT_UNVERIFIED starts with what is not confirmed.
        if ($Row._LeadItem) { $parts.Add((Get-ReasonPart -Row $Row -Item $Row._LeadItem -Texts $Texts)) }
        if (($Row.Status -eq 'GPO_ERROR') -and $Row.GpoErrors) {
            # 2.0.0: the words 'empty run' of the GpoErrors column in the language of actions.json.
            $gpoText = [string]$Row.GpoErrors
            if ($Texts.Reasons.ContainsKey('GpoEmptyRun')) { $gpoText = $gpoText.Replace(' empty run [', ' ' + [string]$Texts.Reasons['GpoEmptyRun'] + ' [') }
            $parts.Add((Format-ReasonLabel -Texts $Texts -Keys @('GpoErrors') -Values @($gpoText) -Fallback ('GPO errors: ' + $Row.GpoErrors)))
        }
        # Without a success Details already says "No successful computer GPO event".
        if (($Row.Status -eq 'GPO_STALE') -and $Row.LastGpoSuccess) {
            $when = if ($null -ne $Row._LastGpoTime) { $Row._LastGpoTime } else { $Row.LastGpoSuccess }
            $parts.Add((Format-ReasonLabel -Texts $Texts -Keys @('LastGpoSuccess') -Values @($when) -Fallback ('Last GPO success: ' + $Row.LastGpoSuccess)))
        }
        $noted = $false
        foreach ($item in $Row._Details) {
            if ($item.StartsWith('Secure channel DC: ')) { continue }
            if ($Row._NoReason.Contains($item) -or ($item -ceq $Row._LeadItem)) { continue }
            if ($item -match '^IP \S+ is also in DNS for ') { $noted = $true }
            # 1.3.2: on GPO_ERROR the empty last run is already first in GpoErrors.
            if (($Row.Status -eq 'GPO_ERROR') -and $item.StartsWith('The last computer GPO run (')) { continue }
            $parts.Add((Get-ReasonPart -Row $Row -Item $item -Texts $Texts))
        }
        if ($Row._SharedIp -and (-not $noted) -and (-not $Row._ProofItem)) {
            $parts.Add((Format-ReasonLabel -Texts $Texts -Keys @('SharedIpNote') -Values @($Row._SharedIp, $Row._SharedNames) `
                -Fallback ('IP {0} is also in DNS for {1}' -f $Row._SharedIp, $Row._SharedNames)))
        }
    }
    # 2.0.2: the machine password note once (Remove-RepeatedNote).
    $joined = $parts -join '; '
    if (($null -ne $Texts.PSObject.Properties['Labels']) -and ($null -ne $Texts.Labels)) { $joined = Remove-RepeatedNote -Text $joined -Note ([string]$Texts.Labels.MachinePwdNote) }
    return (Get-SingleLine $joined $Cfg.DetailsMaxChars)
}

function Get-ActionRows {
    # Report rows in an action status, in report order, with the reason, the recommended
    # action and the New mark. $Previous $null: New stays empty (nothing to compare with).
    # RowsByName: the full rows by name, for the details behind Reason.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ReportRows,
        [Parameter(Mandatory = $true)][hashtable]$RowsByName,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Texts,
        [AllowNull()]$Previous
    )
    # 1.2.0: two sections, in report order each: "For action" (Confirmed) first, then "To check"
    # (Likely and Unverified). Phase 2 may act only on the first.
    $actionStatuses = @($Cfg.ActionStatuses)
    $result = [System.Collections.Generic.List[object]]::new()
    $ordered = @($ReportRows | Where-Object { $_.Confidence -eq 'Confirmed' }) + @($ReportRows | Where-Object { $_.Confidence -ne 'Confirmed' })
    foreach ($row in $ordered) {
        if ($actionStatuses -notcontains $row.Status) { continue }
        $isNew = ($null -ne $Previous) -and (-not $Previous.Names.Contains([string]$row.Name))
        $reason = [string]$row.Details
        if ($RowsByName.ContainsKey([string]$row.Name)) {
            $reason = Get-ReasonText -Row $RowsByName[[string]$row.Name] -Texts $Texts -Cfg $Cfg
        }
        # 2.1.1: the machine password note once for Reason and Evidence together.
        $shownTexts = Remove-RowRepeatedNote -Reason $reason -Evidence ([string]$row.Evidence) -Texts $Texts
        $result.Add([pscustomobject]@{
            Status = $row.Status
            Name   = $row.Name
            IP     = $row.IP
            OU     = $row.OU
            Confidence = [string]$row.Confidence
            Evidence   = $shownTexts.Evidence
            LastBoot   = [string]$row.LastBoot
            UptimeDays = $row.UptimeDays
            Reason = $shownTexts.Reason
            Action = [string]$Texts.Actions[$row.Status]
            New    = $(if ($isNew) { $Texts.Labels.NewValue } else { '' })
            Verify = [string]$row.Verify
            VerifyHint = [string]$row.VerifyHint
        })
    }
    return , $result.ToArray()
}

function Get-StatusMachineRows {
    # 1.3.0: every report row with Reason and Action, for the expandable status rows of the
    # HTML summary. Same Reason as the action report; Action for every status from actions.json.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ReportRows,
        [Parameter(Mandatory = $true)][hashtable]$RowsByName,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Texts
    )
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $ReportRows) {
        $reason = [string]$row.Details
        if ($RowsByName.ContainsKey([string]$row.Name)) {
            $reason = Get-ReasonText -Row $RowsByName[[string]$row.Name] -Texts $Texts -Cfg $Cfg
        }
        # 2.1.1: the machine password note once for Reason and Evidence together.
        $shownTexts = Remove-RowRepeatedNote -Reason $reason -Evidence ([string]$row.Evidence) -Texts $Texts
        $result.Add([pscustomobject]@{
            Status     = $row.Status
            Name       = $row.Name
            IP         = $row.IP
            OU         = $row.OU
            Confidence = [string]$row.Confidence
            Reason     = $shownTexts.Reason
            Evidence   = $shownTexts.Evidence
            Action     = [string]$Texts.Actions[$row.Status]
            LastBoot   = [string]$row.LastBoot
            UptimeDays = $row.UptimeDays
            OS         = [string]$row.OS
            LastGpoSuccess = [string]$row.LastGpoSuccess
        })
    }
    return , $result.ToArray()
}

# --- 2.0.0: Verify (read-only commands to check a verdict by hand) -------------------------
# Every statement of a template is one line, so the per-row Verify column can join them with
# "; ". Placeholders: {NAMES} (quoted list), {DOMAIN}, {LOG}, {IDS}, {MAX}, {WINRM}, {RPC},
# {SMB}, {RDP}, {TIMEOUT}. Nothing here changes a machine or AD: no Set-, Remove-, Repair,
# /sc_verify, /sc_reset, gpupdate (Test-Offline checks every template and the Verify script).
$script:VerifyNamePattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$'
$script:VerifyKinds = @{
    SECURE_CHANNEL_BROKEN = 'SecureChannel'; NO_AD_CONTACT_ONLINE = 'NoAdContact'; NO_AD_CONTACT_UNVERIFIED = 'NoAdContact'
    NO_AD_CONTACT_OFFLINE = 'NoAdContact'; GPO_STALE = 'GpoStale'; GPO_ERROR = 'GpoError'; TIME_SKEW = 'TimeSkew'
    DNS_MISMATCH = 'DnsMismatch'; ACCESS_ERROR = 'Access'; NO_WINRM = 'Access'; OFFLINE = 'Reach'; DEAD = 'Reach'; NO_DNS = 'Reach'
}
$script:VerifyAdFilter = "('(|' + ((`$names | ForEach-Object { '(name=' + `$_ + ')' }) -join '') + ')')"
$script:VerifyTemplates = @{
    SecureChannel = @(
        "Invoke-Command -ComputerName `$names -ScriptBlock { [pscustomobject]@{ Result = ((nltest /sc_query:{DOMAIN} 2>&1) -match '0x[0-9a-fA-F]+' -join ' | ') } } | Select-Object PSComputerName, Result | Format-Table -AutoSize -Wrap"
        "Get-ADComputer -LDAPFilter $($script:VerifyAdFilter) -Server {DOMAIN} -Properties PasswordLastSet | Select-Object Name, PasswordLastSet | Format-Table -AutoSize"
    )
    NoAdContact = @(
        "foreach (`$dc in (Get-ADDomainController -Filter * -Server {DOMAIN}).HostName) { Get-ADComputer -LDAPFilter $($script:VerifyAdFilter) -Server `$dc -Properties PasswordLastSet, LastLogonTimestamp | Select-Object @{ n = 'DC'; e = { `$dc } }, Name, PasswordLastSet, @{ n = 'LastLogonTimestamp'; e = { [datetime]::FromFileTime([int64]`$_.LastLogonTimestamp) } } | Format-Table -AutoSize }"
    )
    GpoStale = @(
        "Invoke-Command -ComputerName `$names -ScriptBlock { `$e = Get-WinEvent -LogName '{LOG}' -MaxEvents {MAX} -ErrorAction SilentlyContinue | Where-Object { @({IDS}) -contains `$_.Id } | Select-Object -First 1; [pscustomobject]@{ Result = `$(if (`$e) { '{0} {1:dd.MM.yyyy HH:mm}' -f `$e.Id, `$e.TimeCreated } else { 'none' }) } } | Select-Object PSComputerName, Result | Format-Table -AutoSize"
    )
    GpoError = @(
        "Invoke-Command -ComputerName `$names -ScriptBlock { Get-WinEvent -LogName '{LOG}' -MaxEvents {MAX} -ErrorAction SilentlyContinue | Where-Object { `$_.Id -ge 7000 -and `$_.Id -le 8999 } | Select-Object -First 10 | ForEach-Object { `$c = @(([xml]`$_.ToXml()).Event.EventData.Data | Where-Object { `$_.Name -eq 'ErrorCode' })[0]; `$code = if (`$c -and `$c.'#text') { '0x{0:X}' -f [int64]`$c.'#text' } else { '' }; [pscustomobject]@{ Result = ('{0:dd.MM HH:mm} {1} {2}' -f `$_.TimeCreated, `$_.Id, `$code) } } } | Select-Object PSComputerName, Result | Format-Table -AutoSize"
    )
    TimeSkew = @(
        "Invoke-Command -ComputerName `$names -ScriptBlock { [pscustomobject]@{ Result = ((w32tm /stripchart /computer:{DOMAIN} /samples:3 /dataonly 2>&1) -join ' | ') + ' | tz: ' + (tzutil /g) } } | Select-Object PSComputerName, Result | Format-Table -AutoSize -Wrap"
    )
    DnsMismatch = @(
        "function Get-RdpName([string]`$Ip) { `$c = [System.Net.Sockets.TcpClient]::new(); try { if (-not `$c.ConnectAsync(`$Ip, {RDP}).Wait({TIMEOUT})) { return 'no answer' }; `$s = `$c.GetStream(); `$s.ReadTimeout = {TIMEOUT}; [byte[]]`$q = 3, 0, 0, 19, 14, 224, 0, 0, 0, 0, 0, 1, 0, 8, 0, 3, 0, 0, 0; `$s.Write(`$q, 0, `$q.Length); [void]`$s.Read([byte[]]::new(64), 0, 64); `$ssl = [System.Net.Security.SslStream]::new(`$s, `$false, { `$true }); `$ssl.AuthenticateAsClient(`$Ip); ([regex]::Match(`$ssl.RemoteCertificate.Subject, 'CN=([^,]+)')).Groups[1].Value } catch { 'error: ' + `$_.Exception.Message } finally { `$c.Dispose() } }"
        "`$(foreach (`$n in `$names) { foreach (`$ip in @(Resolve-DnsName -Name (`$n + '.{DOMAIN}') -Type A -DnsOnly -ErrorAction SilentlyContinue | Where-Object { `$_.IPAddress } | ForEach-Object { `$_.IPAddress })) { [pscustomobject]@{ Name = `$n; IP = `$ip; PTR = (@(Resolve-DnsName -Name `$ip -Type PTR -DnsOnly -ErrorAction SilentlyContinue)[0].NameHost); RdpCN = (Get-RdpName `$ip) } } }) | Format-Table -AutoSize"
    )
    Access = @(
        "Add-Type -AssemblyName System.ServiceProcess"
        "`$(foreach (`$n in `$names) { `$svc = try { `$x = [System.ServiceProcess.ServiceController]::new('WinRM', `$n); '{0}, {1}' -f `$x.Status, `$x.StartType } catch { 'not read' }; [pscustomobject]@{ Name = `$n; WinRM{WINRM} = (Test-NetConnection -ComputerName `$n -Port {WINRM} -InformationLevel Quiet -WarningAction SilentlyContinue); RPC{RPC} = (Test-NetConnection -ComputerName `$n -Port {RPC} -InformationLevel Quiet -WarningAction SilentlyContinue); SMB{SMB} = (Test-NetConnection -ComputerName `$n -Port {SMB} -InformationLevel Quiet -WarningAction SilentlyContinue); Service = `$svc } }) | Format-Table -AutoSize"
    )
    Reach = @(
        "`$(foreach (`$n in `$names) { [pscustomobject]@{ Name = `$n; DNS = (@(Resolve-DnsName -Name (`$n + '.{DOMAIN}') -Type A -DnsOnly -ErrorAction SilentlyContinue | Where-Object { `$_.IPAddress } | ForEach-Object { `$_.IPAddress }) -join ' '); Ping = (Test-Connection -ComputerName `$n -Count 1 -Quiet); RDP{RDP} = (Test-NetConnection -ComputerName `$n -Port {RDP} -InformationLevel Quiet -WarningAction SilentlyContinue); SMB{SMB} = (Test-NetConnection -ComputerName `$n -Port {SMB} -InformationLevel Quiet -WarningAction SilentlyContinue) } }) | Format-Table -AutoSize"
    )
}

function Get-VerifyNames {
    # Only names that are safe inside a single-quoted PowerShell string and an LDAP filter.
    # Anything else is left out (fail closed); the caller says how many.
    param([AllowEmptyCollection()][string[]]$Names)
    $safe = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($Names)) {
        if (([string]$name -match $script:VerifyNamePattern) -and -not $safe.Contains([string]$name)) { $safe.Add([string]$name) }
    }
    return , $safe.ToArray()
}

function Get-VerifyCommand {
    # The read-only check of a status for these machines, one statement per line. Empty when
    # the status has no check (OK) or no name is safe to put in a command.
    param(
        [Parameter(Mandatory = $true)][string]$Status,
        [AllowEmptyCollection()][string[]]$Names,
        [Parameter(Mandatory = $true)]$Cfg
    )
    if (-not $script:VerifyKinds.ContainsKey($Status)) { return '' }
    $safe = Get-VerifyNames -Names $Names
    if ($safe.Count -eq 0) { return '' }
    $quoted = (@($safe | ForEach-Object { "'" + $_ + "'" }) -join ',')
    $lines = @('$names = ' + $quoted) + @($script:VerifyTemplates[$script:VerifyKinds[$Status]])
    $text = $lines -join "`n"
    $text = $text.Replace('{DOMAIN}', [string]$Cfg.DomainFqdn).Replace('{LOG}', [string]$Cfg.GpoLogName).Replace('{MAX}', [string]$Cfg.GpoLogReadEvents)
    $text = $text.Replace('{IDS}', (@($Cfg.GpoSuccessEventIds) -join ', ')).Replace('{WINRM}', [string]$Cfg.WinRmPort).Replace('{RPC}', [string]$Cfg.RpcPort)
    $text = $text.Replace('{SMB}', [string]$Cfg.SmbPort).Replace('{RDP}', [string]$Cfg.RdpPort).Replace('{TIMEOUT}', [string]$Cfg.RdpTimeoutMs)
    return $text
}

function Set-VerifyColumns {
    # Verify (one line, for the CSV) and VerifyHint (how to read the result, from the "verify"
    # section of actions.json) for every row with a check. In HTML the command is per group.
    param([Parameter(Mandatory = $true)][object[]]$Rows, [Parameter(Mandatory = $true)]$Cfg, [AllowNull()]$Texts)
    $hints = @{}
    if (($null -ne $Texts) -and ($null -ne $Texts.PSObject.Properties['Verify'])) { $hints = $Texts.Verify }
    foreach ($row in $Rows) {
        $status = [string]$row.Status
        if (-not $script:VerifyKinds.ContainsKey($status)) { $row.Verify = ''; $row.VerifyHint = ''; continue }
        $row.Verify = (Get-VerifyCommand -Status $status -Names @([string]$row.Name) -Cfg $Cfg).Replace("`n", '; ')
        $row.VerifyHint = if ($hints.ContainsKey($status)) { [string]$hints[$status] } else { '' }
    }
}

function ConvertTo-PsLiteral {
    # A single-quoted PowerShell string literal.
    param([AllowEmptyString()][string]$Text)
    return "'" + $Text.Replace("'", "''") + "'"
}

# The body of Verify_<stamp>.ps1. Runs on the admin machine, Windows PowerShell 5.1 or 7, with
# the ActiveDirectory module. Read only, like the report: event log, nltest /sc_query, w32tm
# /stripchart, DNS, TCP ports, the RDP certificate name, the state of the WinRM service and
# AD attributes (one LDAP query per DC for NO_AD_CONTACT, as many names as fit in one filter).
$script:VerifyScriptBody = @'
$ErrorActionPreference = 'Continue'
$results = [System.Collections.Generic.List[object]]::new()
function Add-VerifyResult([string]$Name, [string]$Status, [string]$Verdict, [string]$Details) {
    $results.Add([pscustomobject]@{ Name = $Name; Status = $Status; VerifyResult = $Verdict; Details = $Details })
}
function Test-VerifyPort([string]$HostName, [int]$Port) {
    $client = [System.Net.Sockets.TcpClient]::new()
    try { return [bool]$client.ConnectAsync($HostName, $Port).Wait($PortTimeoutMs) -and $client.Connected } catch { return $false } finally { $client.Dispose() }
}
function Get-VerifyRdpName([string]$Ip) {
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        if (-not $client.ConnectAsync($Ip, $RdpPort).Wait($PortTimeoutMs)) { return '' }
        $stream = $client.GetStream(); $stream.ReadTimeout = $PortTimeoutMs
        [byte[]]$request = 3, 0, 0, 19, 14, 224, 0, 0, 0, 0, 0, 1, 0, 8, 0, 3, 0, 0, 0
        $stream.Write($request, 0, $request.Length)
        [void]$stream.Read([byte[]]::new(64), 0, 64)
        $ssl = [System.Net.Security.SslStream]::new($stream, $false, { $true })
        $ssl.AuthenticateAsClient($Ip)
        return ([regex]::Match($ssl.RemoteCertificate.Subject, 'CN=([^,.]+)')).Groups[1].Value
    } catch { return '' } finally { $client.Dispose() }
}
function Get-VerifyServiceState([string]$HostName) {
    try { $service = [System.ServiceProcess.ServiceController]::new('WinRM', $HostName); return ('{0}, {1}' -f $service.Status, $service.StartType) } catch { return 'not read' }
}
function Get-VerifyLdapFilter([string[]]$Names) { '(|' + (($Names | ForEach-Object { '(name=' + $_ + ')' }) -join '') + ')' }
function Invoke-VerifyRemote([string[]]$Names, [scriptblock]$Block) {
    # One Invoke-Command for the group, ThrottleLimit like the second try of the report.
    $answers = @{}
    $failures = @{}
    $remoteErrors = $null
    $output = @(Invoke-Command -ComputerName $Names -ScriptBlock $Block -ArgumentList $Domain, $GpoLog, $SuccessIds, $LogReadEvents, $UserIds, $UserPattern -ThrottleLimit $Throttle -ErrorAction SilentlyContinue -ErrorVariable remoteErrors)
    foreach ($item in $output) { $answers[[string]$item.PSComputerName] = $item }
    foreach ($record in @($remoteErrors)) {
        $target = [string]$record.TargetObject
        if (-not $target) { $target = ([regex]::Match([string]$record.Exception.Message, '^\[([^\]]+)\]')).Groups[1].Value }
        if ($target) { $failures[$target] = ([string]$record.Exception.Message -split "`n")[0] }
    }
    return [pscustomobject]@{ Answers = $answers; Failures = $failures }
}
function Get-VerifyAnswer($Remote, [string]$Name) {
    foreach ($key in $Remote.Answers.Keys) { if ($key -ieq $Name -or $key -like ($Name + '.*')) { return $Remote.Answers[$key] } }
    return $null
}
function Get-VerifyFailure($Remote, [string]$Name) {
    foreach ($key in $Remote.Failures.Keys) { if ($key -ieq $Name -or $key -like ($Name + '.*')) { return $Remote.Failures[$key] } }
    return 'no answer'
}

Add-Type -AssemblyName System.ServiceProcess
$started = Get-Date
foreach ($group in $Groups) {
    $status = [string]$group.Status
    $names = @($group.Names)
    if ($names.Count -eq 0) { continue }
    Write-Host ('{0}: {1} machines' -f $status, $names.Count)
    switch ([string]$group.Kind) {
        'SecureChannel' {
            $remote = Invoke-VerifyRemote $names { param($Domain) [pscustomobject]@{ Codes = ((@(nltest "/sc_query:$Domain" 2>&1) -join ' ') | Select-String '0x[0-9a-fA-F]+' -AllMatches).Matches.Value -join ' ' } }
            foreach ($name in $names) {
                $answer = Get-VerifyAnswer $remote $name
                if ($null -eq $answer) { Add-VerifyResult $name $status $NoAnswer (Get-VerifyFailure $remote $name); continue }
                $codes = @(([string]$answer.Codes) -split ' ' | Where-Object { $_ })
                $broken = @($codes | Where-Object { $BrokenCodes -contains [Convert]::ToInt64($_.Substring(2), 16) })
                if ($broken.Count -gt 0) { Add-VerifyResult $name $status $Confirms ('nltest ' + ($codes -join ' ')) }
                elseif (($codes.Count -gt 0) -and (@($codes | Where-Object { $_ -ne '0x0' }).Count -eq 0)) { Add-VerifyResult $name $status $Refutes 'nltest 0x0' }
                else { Add-VerifyResult $name $status $NoAnswer ('nltest ' + ($codes -join ' ')) }
            }
        }
        'NoAdContact' {
            # Password changes disabled ($PwdOff): the newest logon against PwdDays + LogonSyncDays.
            $newest = @{}
            $newestLogon = @{}
            $seen = @{}
            foreach ($dc in @((Get-ADDomainController -Filter * -Server $Domain).HostName)) {
                for ($i = 0; $i -lt $names.Count; $i += 100) {
                    $chunk = @($names[$i..([math]::Min($i + 99, $names.Count - 1))])
                    foreach ($computer in @(Get-ADComputer -LDAPFilter (Get-VerifyLdapFilter $chunk) -Server $dc -Properties PasswordLastSet, LastLogonTimestamp -ErrorAction SilentlyContinue)) {
                        $key = [string]$computer.Name
                        $seen[$key] = [string]$seen[$key] + ('{0}: {1:dd.MM.yyyy}; ' -f $dc.Split('.')[0], $computer.PasswordLastSet)
                        if (($null -ne $computer.PasswordLastSet) -and (($null -eq $newest[$key]) -or ($computer.PasswordLastSet -gt $newest[$key]))) { $newest[$key] = $computer.PasswordLastSet }
                        if ([int64]$computer.LastLogonTimestamp -gt 0) {
                            $logon = [datetime]::FromFileTime([int64]$computer.LastLogonTimestamp)
                            if (($null -eq $newestLogon[$key]) -or ($logon -gt $newestLogon[$key])) { $newestLogon[$key] = $logon }
                        }
                    }
                }
            }
            foreach ($name in $names) {
                if (-not $seen.ContainsKey($name)) { Add-VerifyResult $name $status $NoAnswer 'not found in AD'; continue }
                if ($PwdOff) {
                    $logonAge = if ($null -ne $newestLogon[$name]) { [int](($started - $newestLogon[$name]).TotalDays) } else { 99999 }
                    $verdict = if ($logonAge -gt ($PwdDays + $LogonSyncDays)) { $Confirms } else { $Refutes }
                    Add-VerifyResult $name $status $verdict ('machine password changes disabled; newest logon {0} days; {1}' -f $logonAge, $seen[$name].TrimEnd(' ', ';'))
                    continue
                }
                $age = if ($null -ne $newest[$name]) { [int](($started - $newest[$name]).TotalDays) } else { 99999 }
                $verdict = if ($age -gt $PwdDays) { $Confirms } else { $Refutes }
                Add-VerifyResult $name $status $verdict ('newest machine password {0} days; {1}' -f $age, $seen[$name].TrimEnd(' ', ';'))
            }
        }
        { $_ -in 'GpoStale', 'GpoError' } {
            $remote = Invoke-VerifyRemote $names {
                param($Domain, $GpoLog, $SuccessIds, $LogReadEvents, $UserIds, $UserPattern)
                # 2.0.1: errors of the user policy processing are not the computer.
                $events = @(Get-WinEvent -LogName $GpoLog -MaxEvents $LogReadEvents -ErrorAction SilentlyContinue | Where-Object { ($SuccessIds -contains $_.Id) -or (($_.Id -ge 7000) -and ($_.Id -le 8999) -and (@(1, 2) -contains $_.Level) -and -not (($UserIds -contains $_.Id) -or ($UserPattern -and ([string]$_.Message -match $UserPattern)))) } | Select-Object -First 10)
                [pscustomobject]@{ Items = @($events | ForEach-Object { '{0}|{1}|{2}' -f $_.TimeCreated.ToUniversalTime().Ticks, $_.Id, [int]($SuccessIds -contains $_.Id) }) -join ';' }
            }
            foreach ($name in $names) {
                $answer = Get-VerifyAnswer $remote $name
                if ($null -eq $answer) { Add-VerifyResult $name $status $NoAnswer (Get-VerifyFailure $remote $name); continue }
                $items = @(([string]$answer.Items) -split ';' | Where-Object { $_ } | ForEach-Object { $f = $_ -split '\|'; [pscustomobject]@{ Utc = [datetime]::new([int64]$f[0], 'Utc'); Id = $f[1]; Success = ($f[2] -eq '1') } })
                $lastSuccess = @($items | Where-Object { $_.Success })[0]
                $text = (@($items | Select-Object -First 5 | ForEach-Object { '{0:dd.MM HH:mm} {1}' -f $_.Utc.ToLocalTime(), $_.Id }) -join ', ')
                if ([string]$group.Kind -eq 'GpoStale') {
                    $verdict = if (($null -eq $lastSuccess) -or (($started.ToUniversalTime() - $lastSuccess.Utc).TotalHours -gt $StaleHours)) { $Confirms } else { $Refutes }
                } else {
                    $verdict = if ($items.Count -eq 0) { $NoAnswer } elseif ($items[0].Success) { $Refutes } else { $Confirms }
                }
                Add-VerifyResult $name $status $verdict $text
            }
        }
        'TimeSkew' {
            $remote = Invoke-VerifyRemote $names { param($Domain) [pscustomobject]@{ Chart = (@(w32tm /stripchart "/computer:$Domain" /samples:3 /dataonly 2>&1) -join ' | '); Zone = [string](tzutil /g) } }
            foreach ($name in $names) {
                $answer = Get-VerifyAnswer $remote $name
                if ($null -eq $answer) { Add-VerifyResult $name $status $NoAnswer (Get-VerifyFailure $remote $name); continue }
                $offsets = @([regex]::Matches([string]$answer.Chart, '([+-]\d+(?:[.,]\d+)?)s\b') | ForEach-Object { [double]($_.Groups[1].Value.Replace(',', '.')) })
                if ($offsets.Count -eq 0) { Add-VerifyResult $name $status $NoAnswer ('w32tm: ' + [string]$answer.Chart); continue }
                $largest = ($offsets | ForEach-Object { [math]::Abs($_) } | Measure-Object -Maximum).Maximum
                $verdict = if ($largest -gt $SkewSec) { $Confirms } else { $Refutes }
                Add-VerifyResult $name $status $verdict ('offset {0} s, time zone {1}' -f [math]::Round($largest, 1), $answer.Zone)
            }
        }
        'DnsMismatch' {
            foreach ($name in $names) {
                $ips = @(Resolve-DnsName -Name ($name + '.' + $Domain) -Type A -DnsOnly -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress } | ForEach-Object { $_.IPAddress })
                if ($ips.Count -eq 0) { Add-VerifyResult $name $status $NoAnswer 'no A record'; continue }
                $found = @($ips | ForEach-Object { [pscustomobject]@{ Ip = $_; Cn = (Get-VerifyRdpName $_) } })
                $named = @($found | Where-Object { $_.Cn })
                $text = (@($found | ForEach-Object { '{0} = {1}' -f $_.Ip, $(if ($_.Cn) { $_.Cn } else { '?' }) }) -join ', ')
                if ($named.Count -eq 0) { Add-VerifyResult $name $status $NoAnswer ('RDP: ' + $text) }
                elseif (@($named | Where-Object { $_.Cn -ieq $name }).Count -gt 0) { Add-VerifyResult $name $status $Refutes ('RDP: ' + $text) }
                else { Add-VerifyResult $name $status $Confirms ('RDP: ' + $text) }
            }
        }
        'Access' {
            $remote = $null
            if ($status -eq 'ACCESS_ERROR') { $remote = Invoke-VerifyRemote $names { [pscustomobject]@{ Host = $env:COMPUTERNAME } } }
            foreach ($name in $names) {
                $ports = 'WinRM {0}, RPC {1}, SMB {2}, service {3}' -f (Test-VerifyPort $name $WinRmPort), (Test-VerifyPort $name $RpcPort), (Test-VerifyPort $name $SmbPort), (Get-VerifyServiceState $name)
                if ($status -eq 'ACCESS_ERROR') {
                    $answer = Get-VerifyAnswer $remote $name
                    if ($null -eq $answer) { Add-VerifyResult $name $status $Confirms ((Get-VerifyFailure $remote $name) + '; ' + $ports) }
                    elseif ([string]$answer.Host -ieq $name) { Add-VerifyResult $name $status $Refutes ('WinRM answers; ' + $ports) }
                    else { Add-VerifyResult $name $status $Confirms ('WinRM answers as ' + [string]$answer.Host + '; ' + $ports) }
                } else {
                    $open = Test-VerifyPort $name $WinRmPort
                    $verdict = if ($open) { $Refutes } else { $Confirms }
                    Add-VerifyResult $name $status $verdict $ports
                }
            }
        }
        'Cleanup' {
            # Cleanup candidates: AD dates from EVERY DC (one query per DC for up to 100 names),
            # then DNS, ping and ports RDP and SMB of every address, in parallel batches.
            # Confirms only if nothing answers AND no DC has a logon newer than CleanupLogonDays
            # AND no DC has a password newer than FreshPwdDays (machine password age + 5).
            $newestLogon = @{}
            $newestPwd = @{}
            $perDc = @{}
            $dcs = @((Get-ADDomainController -Filter * -Server $Domain).HostName)
            foreach ($dc in $dcs) {
                for ($i = 0; $i -lt $names.Count; $i += 100) {
                    $chunk = @($names[$i..([math]::Min($i + 99, $names.Count - 1))])
                    foreach ($computer in @(Get-ADComputer -LDAPFilter (Get-VerifyLdapFilter $chunk) -Server $dc -Properties PasswordLastSet, LastLogonTimestamp -ErrorAction SilentlyContinue)) {
                        $key = [string]$computer.Name
                        $logon = $null
                        if ([int64]$computer.LastLogonTimestamp -gt 0) { $logon = [datetime]::FromFileTime([int64]$computer.LastLogonTimestamp) }
                        $perDc[$key] = [string]$perDc[$key] + ('{0}: logon {1}, pwd {2}; ' -f $dc.Split('.')[0], $(if ($logon) { $logon.ToString('dd.MM.yyyy') } else { '-' }), $(if ($computer.PasswordLastSet) { $computer.PasswordLastSet.ToString('dd.MM.yyyy') } else { '-' }))
                        if (($null -ne $logon) -and (($null -eq $newestLogon[$key]) -or ($logon -gt $newestLogon[$key]))) { $newestLogon[$key] = $logon }
                        if (($null -ne $computer.PasswordLastSet) -and (($null -eq $newestPwd[$key]) -or ($computer.PasswordLastSet -gt $newestPwd[$key]))) { $newestPwd[$key] = $computer.PasswordLastSet }
                    }
                }
            }
            $reach = @{}
            for ($i = 0; $i -lt $names.Count; $i += 50) {
                $chunk = @($names[$i..([math]::Min($i + 49, $names.Count - 1))])
                $probes = [System.Collections.Generic.List[object]]::new()
                foreach ($name in $chunk) {
                    $ips = @(Resolve-DnsName -Name ($name + '.' + $Domain) -Type A -DnsOnly -QuickTimeout -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress } | ForEach-Object { $_.IPAddress })
                    $reach[$name] = [pscustomobject]@{ Ips = $ips; Answers = [System.Collections.Generic.List[string]]::new() }
                    foreach ($ip in $ips) {
                        $ping = [System.Net.NetworkInformation.Ping]::new()
                        $probes.Add([pscustomobject]@{ Name = $name; What = "$ip ping"; Task = $ping.SendPingAsync($ip, $PortTimeoutMs); Client = $ping; Kind = 'Ping' })
                        foreach ($port in @($RdpPort, $SmbPort)) {
                            $client = [System.Net.Sockets.TcpClient]::new()
                            $probes.Add([pscustomobject]@{ Name = $name; What = "$ip $port"; Task = $client.ConnectAsync($ip, $port); Client = $client; Kind = 'Tcp' })
                        }
                    }
                }
                if ($probes.Count -gt 0) {
                    try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($probes | ForEach-Object { $_.Task }), ($PortTimeoutMs + 1000)) } catch { }
                    foreach ($probe in $probes) {
                        $answered = $false
                        if ($probe.Task.Status -eq 'RanToCompletion') {
                            if ($probe.Kind -eq 'Ping') { $answered = ($probe.Task.Result.Status -eq 'Success') } else { $answered = [bool]$probe.Client.Connected }
                        }
                        if ($answered) { $reach[$probe.Name].Answers.Add($probe.What) }
                        $probe.Client.Dispose()
                    }
                }
            }
            foreach ($name in $names) {
                if (-not $perDc.ContainsKey($name)) { Add-VerifyResult $name $status $NoAnswer 'not found in AD on any DC'; continue }
                $logonDays = if ($null -ne $newestLogon[$name]) { [int](($started - $newestLogon[$name]).TotalDays) } else { 99999 }
                $pwdAge = if ($null -ne $newestPwd[$name]) { [int](($started - $newestPwd[$name]).TotalDays) } else { 99999 }
                $net = $reach[$name]
                $netText = if ($net.Ips.Count -eq 0) { 'no DNS record' } elseif ($net.Answers.Count -eq 0) { 'no answer on ' + ($net.Ips -join ' ') } else { 'answers: ' + ($net.Answers -join ', ') }
                $dates = $perDc[$name].TrimEnd(' ', ';')
                $why = [System.Collections.Generic.List[string]]::new()
                if ($net.Answers.Count -gt 0) { $why.Add($netText) }
                if ($logonDays -lt $CleanupLogonDays) { $why.Add(('logon {0} days ago' -f $logonDays)) }
                if ((-not $PwdOff) -and ($pwdAge -le $FreshPwdDays)) { $why.Add(('password changed {0} days ago' -f $pwdAge)) }
                if ($why.Count -gt 0) { Add-VerifyResult $name $status $Refutes (($why -join '; ') + ' | ' + $dates) }
                else { Add-VerifyResult $name $status $Confirms ($netText + '; newest logon ' + $(if ($logonDays -eq 99999) { 'never' } else { "$logonDays days" }) + ' | ' + $dates) }
            }
        }
    }
}
# UTF-8 with BOM on 5.1 and 7 (Export-Csv -Encoding UTF8 has no BOM on 7).
$csvLines = @($results | ConvertTo-Csv -NoTypeInformation)
[System.IO.File]::WriteAllText($CsvPath, (($csvLines -join "`r`n") + "`r`n"), [System.Text.UTF8Encoding]::new($true))
Write-Host ('Done in {0:0} sec: {1} machines. Result: {2}' -f ((Get-Date) - $started).TotalSeconds, $results.Count, $CsvPath)
$results | Group-Object VerifyResult | ForEach-Object { Write-Host ('  {0}: {1}' -f $_.Name, $_.Count) }
'@

function Get-VerifyScript {
    # Verify_<stamp>.ps1: checks every Likely and Unverified machine of the action report, one
    # group per status, and writes Verify_<stamp>.csv (Name, Status, VerifyResult, Details)
    # next to itself. Returns the text and how many names were left out as unsafe.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ActionRows,
        [AllowEmptyCollection()][object[]]$CleanupRows = @(),
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Labels,
        [Parameter(Mandatory = $true)][string]$CsvName
    )
    $byStatus = [ordered]@{}
    $skipped = 0
    foreach ($status in @($Cfg.StatusOrder)) {
        # OFFLINE, DEAD and NO_DNS (Reach) are not action statuses: only the HTML command.
        if ((-not $script:VerifyKinds.ContainsKey([string]$status)) -or ($script:VerifyKinds[[string]$status] -eq 'Reach')) { continue }
        $names = @($ActionRows | Where-Object { ($_.Status -eq $status) -and ($_.Confidence -ne 'Confirmed') } | ForEach-Object { [string]$_.Name })
        if ($names.Count -eq 0) { continue }
        $safe = Get-VerifyNames -Names $names
        $skipped += $names.Count - $safe.Count
        if ($safe.Count -gt 0) { $byStatus[[string]$status] = $safe }
    }
    # 2.0.0 stage 3: every Cleanup candidate (automatic and manual only), Status CLEANUP.
    $cleanupNames = @($CleanupRows | ForEach-Object { [string]$_.Name })
    $cleanupSafe = Get-VerifyNames -Names $cleanupNames
    $skipped += $cleanupNames.Count - $cleanupSafe.Count
    $kinds = @{}
    foreach ($key in $byStatus.Keys) { $kinds[$key] = $script:VerifyKinds[$key] }
    if ($cleanupSafe.Count -gt 0) { $byStatus['CLEANUP'] = $cleanupSafe; $kinds['CLEANUP'] = 'Cleanup' }
    $text = [System.Text.StringBuilder]::new()
    [void]$text.AppendLine(('# ADComputerHealth {0}: Verify script for the run {1}.' -f $script:VersionText, $CsvName.Replace('Verify_', '').Replace('.csv', '')))
    [void]$text.AppendLine('# READ ONLY. It reads the GroupPolicy log, nltest /sc_query, w32tm /stripchart, DNS, TCP ports,')
    [void]$text.AppendLine('# the RDP certificate name, the state of the WinRM service and AD attributes. It changes nothing')
    [void]$text.AppendLine('# on the machines or in AD. Windows PowerShell 5.1 or 7, ActiveDirectory module, same account as the report.')
    [void]$text.AppendLine(('# Checks the Likely and Unverified machines of the action report and every Cleanup candidate (Status CLEANUP), and writes {0} next to this file.' -f $CsvName))
    [void]$text.AppendLine(('$Domain = {0}' -f (ConvertTo-PsLiteral ([string]$Cfg.DomainFqdn))))
    [void]$text.AppendLine(('$GpoLog = {0}' -f (ConvertTo-PsLiteral ([string]$Cfg.GpoLogName))))
    [void]$text.AppendLine(('$SuccessIds = @({0})' -f (@($Cfg.GpoSuccessEventIds) -join ', ')))
    [void]$text.AppendLine(('$UserIds = @({0}); $UserPattern = {1}' -f (@($Cfg.GpoUserEventIds) -join ', '), (ConvertTo-PsLiteral ([string]$Cfg.GpoUserMessagePattern))))
    [void]$text.AppendLine(('$BrokenCodes = @({0})' -f (@($Cfg.SecureChannelBrokenCodes) -join ', ')))
    [void]$text.AppendLine(('$LogReadEvents = {0}; $StaleHours = {1}; $PwdDays = {2}; $SkewSec = {3}; $CleanupLogonDays = {4}; $FreshPwdDays = {5}; $PwdOff = ${6}; $LogonSyncDays = {7}' -f [int]$Cfg.GpoLogReadEvents, [int]$Cfg.GpoStaleHours, [int]$Cfg.PwdDays, [int]$Cfg.TimeOffsetFailSec, [int]$Cfg.CleanupRecentLogonDays, ((Get-MachinePasswordAgeDays -Cfg $Cfg) + 5), $(if (Test-PasswordAgeOff -Cfg $Cfg) { 'true' } else { 'false' }), [int]$Cfg.LogonSyncDays))
    [void]$text.AppendLine(('$WinRmPort = {0}; $RpcPort = {1}; $SmbPort = {2}; $RdpPort = {3}; $PortTimeoutMs = {4}; $Throttle = {5}' -f [int]$Cfg.WinRmPort, [int]$Cfg.RpcPort, [int]$Cfg.SmbPort, [int]$Cfg.RdpPort, [int]$Cfg.PortRetryTimeoutMs, [int]$Cfg.RetryThrottleLimit))
    [void]$text.AppendLine(('$Confirms = {0}; $Refutes = {1}; $NoAnswer = {2}' -f (ConvertTo-PsLiteral ([string]$Labels.VerifyConfirms)), (ConvertTo-PsLiteral ([string]$Labels.VerifyRefutes)), (ConvertTo-PsLiteral ([string]$Labels.VerifyNoAnswer))))
    [void]$text.AppendLine(('$CsvPath = Join-Path $PSScriptRoot {0}' -f (ConvertTo-PsLiteral $CsvName)))
    [void]$text.AppendLine('$Groups = @(')
    foreach ($status in $byStatus.Keys) {
        $quoted = (@($byStatus[$status] | ForEach-Object { "'" + $_ + "'" }) -join ', ')
        [void]$text.AppendLine(('    @{{ Status = ''{0}''; Kind = ''{1}''; Names = @({2}) }}' -f $status, $kinds[$status], $quoted))
    }
    [void]$text.AppendLine(')')
    [void]$text.Append($script:VerifyScriptBody.Replace("`r`n", "`n"))
    return [pscustomobject]@{ Text = $text.ToString().Replace("`r`n", "`n"); Groups = $byStatus.Count; Names = @($byStatus.Values | ForEach-Object { $_ }).Count; Skipped = $skipped }
}

function Test-CleanupKeepWord {
    # 2.0.0: a keep word in the description keeps the object out of Cleanup. Whole words only,
    # case ignored ("keep" matches "Keep!" but not "housekeeping"). Returns the word or ''.
    param([AllowEmptyString()][string]$Description, [AllowEmptyCollection()][string[]]$Words)
    if (-not $Description) { return '' }
    foreach ($word in @($Words)) {
        if (-not $word) { continue }
        $pattern = '(?<![\p{L}\p{N}])' + [regex]::Escape([string]$word).Replace('\ ', '\s+') + '(?![\p{L}\p{N}])'
        if ([regex]::IsMatch($Description, $pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { return [string]$word }
    }
    return ''
}

function Get-CleanupManualKeys {
    # 2.0.0: why an object is for manual cleanup only: a server OS, a cluster object (words in
    # the description or a cluster SPN class) or a name like a DC. Returns the reason keys.
    param(
        [AllowEmptyString()][string]$Name,
        [AllowEmptyString()][string]$OS,
        [AllowEmptyString()][string]$Description,
        [AllowEmptyCollection()][string[]]$Spns,
        [int]$Uac = 0,
        [int]$PrimaryGroupId = 0,
        [Parameter(Mandatory = $true)]$Cfg
    )
    $keys = [System.Collections.Generic.List[string]]::new()
    if ($OS -match 'Server') { $keys.Add('Server') }
    $cluster = $false
    foreach ($word in @($Cfg.CleanupClusterWords)) {
        if ($word -and $Description -and ($Description.IndexOf([string]$word, [StringComparison]::OrdinalIgnoreCase) -ge 0)) { $cluster = $true }
    }
    foreach ($spn in @($Spns)) {
        foreach ($class in @($Cfg.CleanupClusterSpnClasses)) {
            if (([string]$spn).StartsWith([string]$class + '/', [StringComparison]::OrdinalIgnoreCase)) { $cluster = $true }
        }
    }
    if ($cluster) { $keys.Add('Cluster') }
    # 2.0.0: a DC object by its flags and group, and by the name
    # pattern for old DC objects without the flag. Each rule that matched is named.
    if (($Uac -band 0x2000) -ne 0) { $keys.Add('DcFlag') }
    if (($Uac -band 0x4000000) -ne 0) { $keys.Add('RodcFlag') }
    if (@(516, 521) -contains $PrimaryGroupId) { $keys.Add('DcGroup') }
    foreach ($pattern in @($Cfg.CleanupManualNamePatterns)) {
        if ($Name -like [string]$pattern) { $keys.Add('DcName'); break }
    }
    return , $keys.ToArray()
}

function Test-LogonAfterOverdue {
    # 2.0.0: the machine logged on to the domain when its password was
    # already overdue: logon + LogonSyncDays < password age - PwdDays. 2.0.1: only a
    # recent logon counts, under CleanupRecentLogonDays + LogonSyncDays; a DEAD machine with a
    # logon hundreds of days ago stays DEAD and stays in Cleanup. Off when password changes are
    # disabled (the password age is no evidence then).
    param([AllowNull()]$LogonDays, [AllowNull()]$PwdDays, [Parameter(Mandatory = $true)]$Cfg)
    if (($null -eq $LogonDays) -or ("$LogonDays" -eq '') -or ($null -eq $PwdDays) -or ("$PwdDays" -eq '')) { return $false }
    if (Test-PasswordAgeOff -Cfg $Cfg) { return $false }
    $logon = [int]$LogonDays
    $sync = [int]$Cfg.LogonSyncDays
    if ($logon -ge ([int]$Cfg.CleanupRecentLogonDays + $sync)) { return $false }
    return (($logon + $sync) -lt ([int]$PwdDays - [int]$Cfg.PwdDays))
}

function Get-CleanupRows {
    # DEAD and NO_AD_CONTACT_OFFLINE with a machine password older than CleanupDays.
    # 1.2.0: only machines where nothing answers on the address (no ping, no WinRM port, or no
    # DNS record). Responds holds the names that answered or whose check gave no result.
    # 2.0.0, never in Cleanup:
    #  - a logon under CleanupRecentLogonDays (InUse): the machine is used, its password is old;
    #  - a logon after the password was overdue (Overdue): logon + LogonSyncDays < pwd - PwdDays,
    #    and (2.0.1) the logon is under CleanupRecentLogonDays + LogonSyncDays (Test-LogonAfterOverdue);
    #  - a keep word in the description (KeepWord), from config and from actions.json.
    # Kept (optional list) gets one item per object left out: Name, Why, Word.
    # Servers, cluster objects and DC-like names stay, but in the "manual only" section.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ReportRows,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)][hashtable]$Descriptions,
        [hashtable]$Responds = @{},
        [hashtable]$RowsByName = @{},
        [AllowNull()]$Texts = $null,
        [AllowNull()][System.Collections.Generic.List[object]]$Kept = $null
    )
    $labels = @{}
    $keepWords = [System.Collections.Generic.List[string]]::new()
    foreach ($word in @($Cfg.CleanupKeepWords)) { if ($word) { $keepWords.Add([string]$word) } }
    if ($null -ne $Texts) {
        $labels = $Texts.Labels
        if ($null -ne $Texts.PSObject.Properties['KeepWords']) { foreach ($word in @($Texts.KeepWords)) { if ($word) { $keepWords.Add([string]$word) } } }
    }
    $recentDays = [int]$Cfg.CleanupRecentLogonDays
    $syncDays = [int]$Cfg.LogonSyncDays
    $pwdOff = Test-PasswordAgeOff -Cfg $Cfg
    $manualText = @{ Server = [string]$labels.CleanupManualServer; Cluster = [string]$labels.CleanupManualCluster; DcName = [string]$labels.CleanupManualDcName
        DcFlag = [string]$labels.CleanupManualDcFlag; RodcFlag = [string]$labels.CleanupManualRodcFlag; DcGroup = [string]$labels.CleanupManualDcGroup }
    $auto = [System.Collections.Generic.List[object]]::new()
    $manual = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $ReportRows) {
        if ($script:CleanupStatuses -notcontains $row.Status) { continue }
        if ($pwdOff) {
            # 2.0.0: password changes disabled: the logon age instead of the password age.
            if (($null -eq $row.DaysSinceLogon) -or ($row.DaysSinceLogon -le ([int]$Cfg.CleanupDays + $syncDays))) { continue }
        } elseif (($null -eq $row.DaysSincePwdSet) -or ($row.DaysSincePwdSet -le $Cfg.CleanupDays)) { continue }
        $name = [string]$row.Name
        $description = [string]$Descriptions[$name]
        $why = ''
        $word = ''
        # Used first, so a used machine reaches the action report also when it answers.
        if (($null -ne $row.DaysSinceLogon) -and ($row.DaysSinceLogon -lt $recentDays)) { $why = 'InUse' }
        elseif (Test-LogonAfterOverdue -LogonDays $row.DaysSinceLogon -PwdDays $row.DaysSincePwdSet -Cfg $Cfg) { $why = 'Overdue' }
        elseif ($Responds.ContainsKey($name)) { $why = 'Responds' }
        else {
            $word = Test-CleanupKeepWord -Description $description -Words $keepWords.ToArray()
            if ($word) { $why = 'KeepWord' }
        }
        if ($why) {
            if ($null -ne $Kept) { $Kept.Add([pscustomobject]@{ Name = $name; Why = $why; Word = $word }) }
            continue
        }
        $full = $null
        if ($RowsByName.ContainsKey($name)) { $full = $RowsByName[$name] }
        $spns = @()
        $uac = 0
        $group = 0
        $enabled = ''
        $logonDate = ''
        $pwdDate = ''
        if ($null -ne $full) {
            if ($null -ne $full.PSObject.Properties['_Spns']) { $spns = @($full._Spns) }
            if ($null -ne $full.PSObject.Properties['_Uac']) { $uac = [int]$full._Uac }
            if ($null -ne $full.PSObject.Properties['_PrimaryGroupId']) { $group = [int]$full._PrimaryGroupId }
            if ($null -ne $full.PSObject.Properties['_Enabled']) { $enabled = [string]$full._Enabled }
            if (($null -ne $full.PSObject.Properties['_LastLogonDate']) -and ($null -ne $full._LastLogonDate)) { $logonDate = ([datetime]$full._LastLogonDate).ToString('dd.MM.yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
            if (($null -ne $full.PSObject.Properties['_PwdLastSet']) -and ($null -ne $full._PwdLastSet)) { $pwdDate = ([datetime]$full._PwdLastSet).ToString('dd.MM.yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
        }
        $manualKeys = Get-CleanupManualKeys -Name $name -OS ([string]$row.OS) -Description $description -Spns $spns -Uac $uac -PrimaryGroupId $group -Cfg $Cfg
        $isManual = $manualKeys.Count -gt 0
        $item = [pscustomobject]@{
            Name            = $name
            Status          = $row.Status
            Section         = $(if ($isManual) { [string]$labels.CleanupManual } else { [string]$labels.CleanupAuto })
            ManualReason    = (@($manualKeys | ForEach-Object { $manualText[$_].Replace('{0}', $(if ($_ -eq 'DcGroup') { [string]$group } else { (@($Cfg.CleanupManualNamePatterns) -join ' ') })) }) -join ', ')
            OS              = $row.OS
            OU              = $row.OU
            Enabled         = $enabled
            LastLogonDate   = $logonDate
            PwdLastSetDate  = $pwdDate
            DaysSinceLogon  = $row.DaysSinceLogon
            DaysSincePwdSet = $row.DaysSincePwdSet
            IP              = [string]$row.IP
            Description     = $description
            Action          = $(if ($isManual) { [string]$labels.CleanupActionManual } else { ([string]$labels.CleanupActionAuto).Replace('{0}', [string]$Cfg.CleanupWaitDays) })
        }
        if ($isManual) { $manual.Add($item) } else { $auto.Add($item) }
    }
    # Automatic first, then the manual-only section.
    $auto.AddRange($manual)
    return , $auto.ToArray()
}

function Get-CleanupKeptActionRows {
    # 2.0.0: objects kept out of Cleanup because they are used (InUse) or log on after the
    # password was overdue (Overdue) go to the action report, always "to check" (Unverified):
    # an offline or dead verdict and a recent logon contradict each other.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Kept,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ReportRows,
        [Parameter(Mandatory = $true)][hashtable]$RowsByName,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Texts,
        [AllowNull()]$Previous
    )
    $byName = @{}
    foreach ($row in $ReportRows) { $byName[[string]$row.Name] = $row }
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Kept) {
        if (@('InUse', 'Overdue') -notcontains $item.Why) { continue }
        if (-not $byName.ContainsKey([string]$item.Name)) { continue }
        $row = $byName[[string]$item.Name]
        $label = if ($item.Why -eq 'InUse') { [string]$Texts.Labels.CleanupKeptInUse } else { [string]$Texts.Labels.CleanupKeptOverdue }
        $reason = [string]$row.Details
        if ($RowsByName.ContainsKey([string]$row.Name)) { $reason = Get-ReasonText -Row $RowsByName[[string]$row.Name] -Texts $Texts -Cfg $Cfg }
        $isNew = ($null -ne $Previous) -and (-not $Previous.Names.Contains([string]$row.Name))
        $evidence = [string]$row.Evidence
        # 2.1.1: Evidence no longer repeats the label of Reason. When nothing in it
        # speaks against the status, the recent logon (why the row is kept) is added as that.
        $internal = if ($RowsByName.ContainsKey([string]$row.Name)) { $RowsByName[[string]$row.Name] } else { $null }
        $hasAgainst = ($null -ne $internal) -and ($null -ne $internal._Evidence) -and ($null -ne $internal._Evidence.PSObject.Properties['Against']) -and
            (@($internal._Evidence.Against).Count -gt 0)
        if ((-not $hasAgainst) -and ($null -ne $row.DaysSinceLogon) -and ("$($row.DaysSinceLogon)" -ne '') -and $Texts.Evidence.ContainsKey('EvLogonRecentShort')) {
            $logonText = ([string]$Texts.Evidence['EvLogonRecentShort']).Replace('{0}', [string]$row.DaysSinceLogon)
            $evidence = if ($evidence) { $evidence + [string]$Texts.Evidence['EvBut'] + $logonText } else { $logonText }
        }
        $reasonText = if ($reason) { $label + '; ' + $reason } else { $label }
        $shownTexts = Remove-RowRepeatedNote -Reason $reasonText -Evidence $evidence -Texts $Texts
        $result.Add([pscustomobject]@{
            Status     = $row.Status
            Name       = $row.Name
            IP         = $row.IP
            OU         = $row.OU
            Confidence = 'Unverified'
            Evidence   = $shownTexts.Evidence
            LastBoot   = [string]$row.LastBoot
            UptimeDays = $row.UptimeDays
            Reason     = $shownTexts.Reason
            Action     = ([string]$Texts.Labels.CleanupKeptAction).Replace('{0}', [string]$Cfg.CleanupRecentLogonDays)
            New        = $(if ($isNew) { $Texts.Labels.NewValue } else { '' })
            Verify     = [string]$row.Verify
            VerifyHint = [string]$row.VerifyHint
        })
    }
    return , $result.ToArray()
}

function Export-ReportCsv {
    # UTF-8 with BOM and the delimiter from config. Text columns are protected against
    # formulas. An empty list still gets the header line, so the file shows its columns.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory = $true)][string[]]$Columns,
        [Parameter(Mandatory = $true)][string[]]$TextColumns,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Cfg
    )
    $delimiter = [char]$Cfg.CsvDelimiter
    if ($Rows.Count -eq 0) {
        $header = (@($Columns | ForEach-Object { '"' + $_ + '"' }) -join $delimiter) + "`r`n"
        [System.IO.File]::WriteAllText($Path, $header, (New-Object System.Text.UTF8Encoding($true)))
        return
    }
    $csvRows = foreach ($row in $Rows) {
        $copy = $row.PSObject.Copy()
        foreach ($column in $TextColumns) { $copy.$column = Get-CsvSafeText $copy.$column }
        $copy
    }
    # The UTF8 encoding in 5.1 writes a BOM: Excel needs it for Cyrillic text and Import-Csv
    # reads it without parameters. The rows are built with exactly $Columns, in that order.
    # 2.0.0: ConvertTo-Csv and an explicit UTF-8 with BOM: Export-Csv -Encoding UTF8 writes a BOM
    # on 5.1 but not on PowerShell 7.
    $lines = @($csvRows | ConvertTo-Csv -NoTypeInformation -Delimiter $delimiter)
    [System.IO.File]::WriteAllText($Path, (($lines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($true)))
}

function Write-ActionConsole {
    # The action list at the end of the console, grouped by status in report order.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ActionRows,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Labels
    )
    # Two sections: For action (Confirmed), then To check (Likely and Unverified).
    $sections = @(
        [pscustomobject]@{ Title = $Labels.ActionTitle; Rows = @($ActionRows | Where-Object { $_.Confidence -eq 'Confirmed' }) }
        [pscustomobject]@{ Title = $Labels.CheckTitle; Rows = @($ActionRows | Where-Object { $_.Confidence -ne 'Confirmed' }) }
    )
    foreach ($section in $sections) {
        Write-ActionConsoleSection -Title $section.Title -ActionRows $section.Rows -Cfg $Cfg -Labels $Labels
    }
    Write-Host ''
}

function Write-ActionConsoleSection {
    param(
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ActionRows,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Labels
    )
    $newCount = @($ActionRows | Where-Object { $_.New }).Count
    Write-Host ''
    Write-Host ('=== {0}: {1} ({2} {3}) ===' -f $Title, $ActionRows.Count, $newCount, $Labels.NewMarker) -ForegroundColor Cyan
    foreach ($status in @($Cfg.StatusOrder)) {
        $group = @($ActionRows | Where-Object { $_.Status -eq $status })
        if ($group.Count -eq 0) { continue }
        Write-Host ''
        Write-Host ('{0} ({1})' -f $status, $group.Count) -ForegroundColor Yellow
        $shown = [math]::Min($group.Count, $Cfg.ConsoleMaxPerStatus)
        for ($i = 0; $i -lt $shown; $i++) {
            $item = $group[$i]
            $mark = if ($item.New) { $Labels.NewMarker } else { '' }
            $line = '  {0,-5} {1,-16} {2,-15} {3}' -f $mark, $item.Name, $item.IP, (Get-SingleLine $item.Reason $Cfg.ConsoleReasonMaxChars)
            if ($item.New) { Write-Host $line -ForegroundColor Green } else { Write-Host $line }
        }
        if ($group.Count -gt $shown) {
            Write-Host ('  ' + $Labels.MoreRows.Replace('{0}', [string]($group.Count - $shown)))
        }
    }
    Write-Host ''
}

function Get-StatusCounts {
    param([Parameter(Mandatory = $true)][object[]]$ReportRows, [Parameter(Mandatory = $true)]$Cfg)
    $counts = @{}
    foreach ($row in $ReportRows) { $counts[$row.Status] = 1 + [int]$counts[$row.Status] }
    $ordered = foreach ($status in @($Cfg.StatusOrder)) {
        if ($counts.ContainsKey($status)) {
            [pscustomobject]@{ Status = $status; Count = $counts[$status] }
        }
    }
    return @($ordered)
}

$script:HtmlStyle = @'
body { font-family: Segoe UI, Arial, sans-serif; font-size: 13px; color: #222; margin: 12px 16px; max-width: 1330px; }
h1 { font-size: 20px; margin: 0 0 4px 0; }
h2 { font-size: 16px; margin: 16px 0 6px 0; }
p.meta { color: #555; margin: 0 0 8px 0; }
p.legend { color: #555; margin: 0 0 10px 0; font-size: 12px; }
table { border-collapse: collapse; width: 100%; }
table.summary, table.dc { width: auto; }
th, td { border: 1px solid #bbb; padding: 3px 6px; text-align: left; vertical-align: top; overflow-wrap: break-word; }
th { background-color: #444; color: #fff; font-weight: 600; }
td.nw, th.nw { white-space: nowrap; overflow-wrap: normal; }
td.num { text-align: right; white-space: nowrap; }
td.bar { border-left: 7px solid #bbb; white-space: nowrap; overflow-wrap: normal; }
table.summary { margin-bottom: 16px; }
div.groups { max-width: 1100px; margin-bottom: 8px; }
div.row, details.status > summary { display: grid; grid-template-columns: 18px 270px 70px 1fr; gap: 0 8px; padding: 4px 8px; border: 1px solid #bbb; border-top: 0; }
div.row.head { background-color: #444; color: #fff; font-weight: bold; border-top: 1px solid #bbb; }
div.row.total { font-weight: bold; }
details.status > summary, details.block > summary { cursor: pointer; list-style: none; }
details.status > summary::-webkit-details-marker, details.block > summary::-webkit-details-marker { display: none; }
details.status > summary::before, details.block > summary::before { content: '+'; font-weight: bold; }
details.status[open] > summary::before, details.block[open] > summary::before { content: '-'; }
details.status > summary .num, div.row .num { text-align: right; }
details.block { margin: 10px 0; }
details.block > summary { font-size: 16px; font-weight: bold; padding: 4px 0; }
details.block > summary::before { display: inline-block; width: 18px; }
div.inner { padding: 6px 0 10px 18px; }
tr.warn { background-color: #fff3b0; }
p.tomb { margin: 0 0 8px 0; padding: 4px 8px; border: 1px solid #bbb; max-width: 1100px; }
p.tomb.warn { background-color: #fff3b0; }
span.note { color: #555; }
details.vgroup { margin: 0 0 12px 0; border: 1px solid #bbb; }
details.vgroup > summary { cursor: pointer; padding: 6px 10px; border-left: 8px solid #bbb; background-color: #f4f4f4; font-size: 15px; }
div.vbody { padding: 4px 12px 10px 18px; }
div.vbody h3 { font-size: 14px; margin: 10px 0 4px 0; }
div.vbody h4.level { font-size: 13px; margin: 10px 0 4px 0; }
p.lwarn { margin: 0 0 4px 0; padding: 3px 8px; background-color: #fff3b0; border: 1px solid #e0c040; display: inline-block; }
div.cmd { position: relative; }
div.cmd pre { margin: 0; padding: 8px; background-color: #f7f7f7; border: 1px solid #ccc; white-space: pre-wrap; word-break: break-all; font-size: 12px; }
button.copy { float: right; margin: 0 0 4px 8px; cursor: pointer; }
div.mlist details.m > summary { cursor: pointer; display: grid; grid-template-columns: minmax(120px, max-content) minmax(160px, 1fr) 90px; gap: 0 12px; padding: 2px 4px; border-bottom: 1px solid #e4e4e4; }
div.mlist details.m > summary span.n { white-space: nowrap; font-weight: bold; }
div.mlist details.m > summary span.inline { grid-column: 1 / -1; color: #333; padding-left: 12px; }
div.mlist details.m > summary span.new { color: #0a7a0a; font-weight: bold; }
div.md { padding: 4px 8px 6px 24px; background-color: #fafafa; }
div.md p { margin: 2px 0; }
p.notice { margin: 6px 0 10px; padding: 6px 10px; border-left: 4px solid #b26a00; background: #fff4e0; font-weight: bold; }
div.subnet { margin: 8px 0 14px 0; padding: 6px 12px 8px 12px; border: 1px solid #d9a441; border-left: 6px solid #d9a441; background-color: #fff8e8; }
div.subnet h2 { margin: 2px 0 6px 0; }
p.sa { margin: 4px 0 8px 0; }
section.sec { margin: 18px 0 8px 0; }
section.sec > h2 { margin: 0 0 6px 0; padding-bottom: 2px; border-bottom: 2px solid #444; }
p.none { margin: 4px 0 8px 0; color: #2e6b30; }
p.policy { margin: 0 0 8px 0; color: #333; }
p.sw { margin: 4px 0 10px 0; padding: 6px 10px; border: 1px solid #bbb; border-left: 4px solid #1d4f91; max-width: 1100px; overflow-wrap: anywhere; }
p.swnote { margin: 6px 0 8px 0; color: #8a4b00; }
table.sw { width: auto; max-width: 1330px; margin-bottom: 6px; }
td.swnone { color: #2e6b30; }
div.advice { max-width: 1100px; margin: 8px 0 14px 0; padding: 8px 14px; border: 2px solid #c0392b; border-left-width: 8px; background-color: #fdecea; }
div.advice p { margin: 4px 0; font-size: 14px; }
div.advice a { font-weight: bold; color: #8e1c10; }
div.ctl { margin: 0 0 6px 0; }
div.ctl input, div.ctl select { font: inherit; padding: 2px 4px; }
div.promo { display: flex; flex-wrap: wrap; align-items: center; gap: 12px 20px; max-width: 820px; margin: 28px 0 8px 0; padding: 16px 20px; border: 1px solid #cdd9ea; border-radius: 12px; background: linear-gradient(135deg, #f3f7fd 0%, #f1f8f3 100%); }
div.promo p { flex: 1 1 320px; margin: 0; font-size: 14px; color: #263445; }
a.promo-btn { display: inline-block; padding: 8px 18px; border-radius: 8px; background-color: #1d4f91; color: #fff; font-weight: 600; text-decoration: none; white-space: nowrap; }
a.promo-btn:hover { background-color: #163d70; }
@media print {
  body { margin: 0; max-width: none; font-size: 10.5px; }
  th { background-color: #fff; color: #000; border-bottom: 2px solid #444; }
  div.row.head { background-color: #fff; color: #000; border-bottom: 2px solid #444; }
  div.ctl, button.copy { display: none; }
  tr, details.m, p.sa, div.promo { break-inside: avoid; }
  thead { display: table-header-group; }
  details.vgroup > summary, details.status > summary { background-color: #fff; }
  div.promo { background: #fff; }
  div.advice { background-color: #fff; break-inside: avoid; }
  a.promo-btn { background-color: #fff; color: #1d4f91; border: 2px solid #1d4f91; }
}
'@

function Get-HtmlHead {
    # Document start, title and the meta line with the version. All values are encoded.
    param(
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)][string]$Scope,
        [Parameter(Mandatory = $true)][datetime]$Started,
        [Parameter(Mandatory = $true)][int]$Count,
        [AllowNull()]$Cfg = $null,
        [AllowNull()]$Labels = $null,
        [string]$Lang = 'en'
    )
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    # 2.1.0: lang follows the language of the report (a code of actions.json, checked there).
    if ($Lang -cnotmatch '^[a-z]{2,3}$') { $Lang = 'en' }
    $html = New-Object System.Text.StringBuilder
    [void]$html.Append('<!DOCTYPE html><html lang="').Append($Lang).Append('"><head><meta charset="utf-8">')
    [void]$html.Append('<title>').Append((& $encode $Title)).Append('</title><style>').Append($script:HtmlStyle).Append('</style></head><body>')
    [void]$html.Append('<h1>').Append((& $encode $Title)).Append('</h1>')
    # 2.1.0: the meta line (date, scope, count, version) from the label MetaLine.
    $metaFormat = '{0} | {1} | {2} | {3}'
    if (($null -ne $Labels) -and [string]$Labels.MetaLine) { $metaFormat = [string]$Labels.MetaLine }
    $meta = Format-LabelText -Text $metaFormat -Values @($Started.ToString('yyyy-MM-dd HH:mm'), $Scope, [string]$Count, $script:VersionText)
    [void]$html.Append('<p class="meta">').Append((& $encode $meta)).Append('</p>')
    # 2.0.0: a line at the top when machine password changes are disabled.
    if (($null -ne $Cfg) -and ($null -ne $Labels) -and (Test-PasswordAgeOff -Cfg $Cfg)) {
        [void]$html.Append('<p class="notice">').Append((& $encode $Labels.PwdChangeDisabledNotice)).Append('</p>')
    }
    # 2.0.2: the password policies, so that the machine password is not taken for the
    # password of a user.
    if (($null -ne $Cfg) -and ($null -ne $Labels)) { [void]$html.Append((Get-HtmlPwdPolicyLine -Cfg $Cfg -Labels $Labels)) }
    return $html.ToString()
}

function Get-HtmlPwdPolicyLine {
    # 2.0.2: "Password policies: machine passwords N days (automatic, from Netlogon) | user
    # passwords M days (for information)". The user part only when maxPwdAge of the domain was
    # read (Resolve-UserMaxPwdAge: UserMaxPwdAgeDays, -1 = no expiry). With machine password
    # changes disabled the line says so.
    param([Parameter(Mandatory = $true)]$Cfg, [Parameter(Mandatory = $true)]$Labels)
    if (-not [string]$Labels.PwdPolicyTitle) { return '' }
    $parts = [System.Collections.Generic.List[string]]::new()
    if (Test-PasswordAgeOff -Cfg $Cfg) { $parts.Add([string]$Labels.PwdPolicyMachineOff) } else { $parts.Add([string]$Labels.PwdPolicyMachine) }
    $user = $Cfg.UserMaxPwdAgeDays
    if (($null -ne $user) -and ("$user" -match '^-?\d+$')) {
        if ([int]$user -lt 0) { $parts.Add([string]$Labels.PwdPolicyUserNever) }
        else { $parts.Add(([string]$Labels.PwdPolicyUser).Replace('{UserMaxPwdAgeDays}', [string][int]$user)) }
    }
    return ('<p class="policy"><b>{0}:</b> {1}</p>' -f [System.Net.WebUtility]::HtmlEncode([string]$Labels.PwdPolicyTitle),
        [System.Net.WebUtility]::HtmlEncode(($parts.ToArray() -join ' | ')))
}

function Get-HtmlSummary {
    # Plain counts table for the mail body: mail clients do not open <details>.
    # 2.1.0: the column titles from the labels (ColStatus, ColCount).
    param([Parameter(Mandatory = $true)][object[]]$Counts, [Parameter(Mandatory = $true)]$Cfg, [Parameter(Mandatory = $true)]$Labels)
    $html = New-Object System.Text.StringBuilder
    [void]$html.Append('<table class="summary"><tr><th>').Append([System.Net.WebUtility]::HtmlEncode([string]$Labels.ColStatus))
    [void]$html.Append('</th><th>').Append([System.Net.WebUtility]::HtmlEncode([string]$Labels.ColCount)).Append('</th></tr>')
    foreach ($entry in $Counts) {
        [void]$html.AppendFormat('<tr style="background-color:{0}"><td>{1}</td><td class="num">{2}</td></tr>',
            $Cfg.StatusColors[$entry.Status],
            [System.Net.WebUtility]::HtmlEncode($entry.Status),
            $entry.Count)
    }
    [void]$html.Append('</table>')
    return $html.ToString()
}

function Get-HtmlCellText {
    # 1.3.0: the encoded text of one cell. 2.0.0 (stage 5): UptimeDays of a workstation gets a *
    # (the Fast Startup legend is said once, Get-HtmlLegend): with Fast Startup a shutdown does
    # not reset LastBootUpTime on Windows 10 and 11. OU is the short office.
    param(
        [Parameter(Mandatory = $true)]$Row,
        [Parameter(Mandatory = $true)][string]$Column,
        [Parameter(Mandatory = $true)]$Labels,
        [hashtable]$OsByName = @{}
    )
    if ($Column -eq 'OU') { return [System.Net.WebUtility]::HtmlEncode((Get-ShortOu -Ou ([string]$Row.OU))) }
    $text = [System.Net.WebUtility]::HtmlEncode([string]$Row.$Column)
    if (($Column -eq 'UptimeDays') -and ($null -ne $Row.UptimeDays) -and ("$($Row.UptimeDays)" -ne '')) {
        $os = ''
        if ($Row.PSObject.Properties['OS']) { $os = [string]$Row.OS }
        elseif ($OsByName.ContainsKey([string]$Row.Name)) { $os = [string]$OsByName[[string]$Row.Name] }
        if ($os -notmatch 'Server') { $text += '*' }
    }
    return $text
}

function Get-HtmlMachineTable {
    # A table of machines. Colored is $true: a bar in the color of the status on the left of
    # each row (2.0.0, stage 5; the row itself stays white and readable when printed).
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory = $true)][string[]]$Columns,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Labels,
        [hashtable]$OsByName = @{},
        [bool]$Colored = $true
    )
    $html = New-Object System.Text.StringBuilder
    [void]$html.Append('<table><thead><tr>')
    foreach ($column in $Columns) {
        [void]$html.Append('<th>').Append([System.Net.WebUtility]::HtmlEncode((Get-HtmlColumnTitle -Column $column -Labels $Labels))).Append('</th>')
    }
    [void]$html.Append('</tr></thead><tbody>')
    # Hot loop (thousands of rows): no function call per cell (only the cached short office), the
    # same output as Get-HtmlCellText (checked in Test-Offline).
    $uptimeAt = [array]::IndexOf([string[]]$Columns, 'UptimeDays')
    $ouAt = [array]::IndexOf([string[]]$Columns, 'OU')
    # 2.0.0: Confidence in the words of actions.json (Confirmed, Likely, Unverified stay in the CSV).
    $confidenceAt = [array]::IndexOf([string[]]$Columns, 'Confidence')
    $confidenceWords = @{ Confirmed = [string]$Labels.ConfConfirmed; Likely = [string]$Labels.ConfLikely; Unverified = [string]$Labels.ConfUnverified }
    $noWrap = @{ Name = $true; IP = $true; LastBoot = $true; Status = $true; Confidence = $true; New = $true }
    $cellOpen = [string[]]::new($Columns.Count)
    for ($i = 0; $i -lt $Columns.Count; $i++) {
        $cellOpen[$i] = if ($Columns[$i] -eq 'UptimeDays') { '<td class="num">' } elseif ($noWrap.ContainsKey($Columns[$i])) { '<td class="nw">' } else { '<td>' }
    }
    $ouCache = @{}
    foreach ($row in $Rows) {
        [void]$html.Append('<tr>')
        $isServer = $false
        if ($uptimeAt -ge 0) {
            $osProperty = $row.PSObject.Properties['OS']
            $os = if ($null -ne $osProperty) { [string]$osProperty.Value } else { [string]$OsByName[[string]$row.Name] }
            $isServer = $os -match 'Server'
        }
        for ($i = 0; $i -lt $Columns.Count; $i++) {
            $value = $row.($Columns[$i])
            if (($i -eq $confidenceAt) -and $confidenceWords.ContainsKey([string]$value)) { $value = $confidenceWords[[string]$value] }
            if ($i -eq $ouAt) {
                $short = $ouCache[[string]$value]
                if ($null -eq $short) { $short = Get-ShortOu -Ou ([string]$value); $ouCache[[string]$value] = $short }
                [void]$html.Append('<td title="').Append([System.Net.WebUtility]::HtmlEncode([string]$value)).Append('">').Append([System.Net.WebUtility]::HtmlEncode($short)).Append('</td>')
                continue
            }
            if (($i -eq 0) -and $Colored) {
                [void]$html.Append('<td class="bar ').Append($(if ($noWrap.ContainsKey($Columns[0])) { 'nw' } else { '' })).Append('" style="border-left-color:').Append($Cfg.StatusColors[[string]$row.Status]).Append('">')
            } else {
                [void]$html.Append($cellOpen[$i])
            }
            [void]$html.Append([System.Net.WebUtility]::HtmlEncode([string]$value))
            if (($i -eq $uptimeAt) -and ($null -ne $value) -and ("$value" -ne '') -and (-not $isServer)) { [void]$html.Append('*') }
            [void]$html.Append('</td>')
        }
        [void]$html.Append('</tr>')
    }
    [void]$html.Append('</tbody></table>')
    return $html.ToString()
}

function Get-HtmlStatusGroups {
    # 1.3.0: one expandable row per status, in StatusOrder: status, count and meaning in the
    # status color; opened, the machines of that status. Only statuses with machines.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory = $true)][string[]]$Columns,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Labels,
        [hashtable]$StatusTexts = @{},
        [hashtable]$OsByName = @{},
        [AllowEmptyString()][string]$IdPrefix = '',
        [hashtable]$GroupNotes = @{}
    )
    # 2.0.2: with -IdPrefix each status row gets the id "<prefix>-st-<status>" (the DNS_MISMATCH
    # advice links to it); the prefix keeps the ids unique when the groups are in several blocks.
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    $byStatus = @{}
    foreach ($row in $Rows) {
        $key = [string]$row.Status
        if (-not $byStatus.ContainsKey($key)) { $byStatus[$key] = [System.Collections.Generic.List[object]]::new() }
        $byStatus[$key].Add($row)
    }
    $html = New-Object System.Text.StringBuilder
    [void]$html.Append('<div class="groups">')
    [void]$html.AppendFormat('<div class="row head"><span></span><span>{0}</span><span class="num">{1}</span><span>{2}</span></div>',
        (& $encode $Labels.ColStatus), (& $encode $Labels.ColCount), (& $encode $Labels.ColMeaning))
    foreach ($status in @($Cfg.StatusOrder)) {
        if (-not $byStatus.ContainsKey([string]$status)) { continue }
        $group = $byStatus[[string]$status].ToArray()
        $idAttr = if ($IdPrefix) { ' id="' + (& $encode (Get-HtmlGroupId -Prefix $IdPrefix -Status ([string]$status))) + '"' } else { '' }
        [void]$html.AppendFormat('<details class="status"' + $idAttr + '><summary style="background-color:{0}"><span>{1}</span><span class="num">{2}</span><span>{3}</span></summary>',
            $Cfg.StatusColors[[string]$status], (& $encode $status), $group.Count, (& $encode $StatusTexts[[string]$status]))
        [void]$html.Append('<div class="inner">')
        # 2.1.1: a note for the whole group (the GPO_STALE pattern), above its machines.
        if ($GroupNotes.ContainsKey([string]$status)) { [void]$html.Append([string]$GroupNotes[[string]$status]) }
        [void]$html.Append((Get-HtmlMachineTable -Rows $group -Columns $Columns -Cfg $Cfg -Labels $Labels -OsByName $OsByName))
        [void]$html.Append('</div></details>')
    }
    [void]$html.AppendFormat('<div class="row total"><span></span><span>{0}</span><span class="num">{1}</span><span></span></div>',
        (& $encode $Labels.TotalLabel), $Rows.Count)
    [void]$html.Append('</div>')
    return $html.ToString()
}

function Get-HtmlBlock {
    # 1.3.0: an expandable block with a title and an optional count, closed by default.
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][string]$Title,
        [AllowEmptyString()][string]$CountText = '',
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Inner,
        [switch]$Open
    )
    $count = if ($CountText) { ' (' + [System.Net.WebUtility]::HtmlEncode($CountText) + ')' } else { '' }
    # 2.0.0 (stage 5): -Open for "For action", open by default.
    return ('<details class="block" id="{0}"{4}><summary>{1}{2}</summary><div class="inner">{3}</div></details>' -f
        $Id, [System.Net.WebUtility]::HtmlEncode($Title), $count, $Inner, $(if ($Open) { ' open' } else { '' }))
}

function Get-HtmlActionBlocks {
    # For action (Confirmed) and To check (Likely and Unverified), each as a block with the
    # status groups inside. Phase 2 may act only on the first.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ActionRows,
        [Parameter(Mandatory = $true)]$Labels,
        [Parameter(Mandatory = $true)]$Cfg,
        [hashtable]$StatusTexts = @{},
        [hashtable]$OsByName = @{},
        [AllowEmptyString()][string]$IdPrefix = ''
    )
    # 2.0.2: -IdPrefix (srv, ws): the blocks are "<prefix>-action" and "<prefix>-check", once for
    # the servers and once for the workstations.
    $columns = @($script:HtmlMachineColumns) + @('New')
    $confirmed = @($ActionRows | Where-Object { $_.Confidence -eq 'Confirmed' })
    $toCheck = @($ActionRows | Where-Object { $_.Confidence -ne 'Confirmed' })
    $actionId = if ($IdPrefix) { $IdPrefix + '-action' } else { 'action' }
    $checkId = if ($IdPrefix) { $IdPrefix + '-check' } else { 'check' }
    $html = New-Object System.Text.StringBuilder
    [void]$html.Append((Get-HtmlBlock -Id $actionId -Title ([string]$Labels.ActionTitle) -CountText ([string]$confirmed.Count) -Open `
        -Inner (Get-HtmlStatusGroups -Rows $confirmed -Columns $columns -Cfg $Cfg -Labels $Labels -StatusTexts $StatusTexts -OsByName $OsByName -IdPrefix $actionId)))
    [void]$html.Append((Get-HtmlBlock -Id $checkId -Title ([string]$Labels.CheckTitle) -CountText ([string]$toCheck.Count) `
        -Inner (Get-HtmlStatusGroups -Rows $toCheck -Columns $columns -Cfg $Cfg -Labels $Labels -StatusTexts $StatusTexts -OsByName $OsByName -IdPrefix $checkId)))
    return $html.ToString()
}

function Get-HtmlNoRestartSection {
    # 1.2.2: servers over UptimeWarnDays, most days first (Get-NoRestartRows). 1.3.0: as an
    # expandable block. Rows are plain <tr>: the list is about the restart, not the status.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ReportRows,
        [Parameter(Mandatory = $true)]$Labels,
        [Parameter(Mandatory = $true)]$Cfg
    )
    $rows = Get-NoRestartRows -ReportRows $ReportRows -Cfg $Cfg
    # 2.0.2: inside the "Servers" section; nothing when no server is over the threshold.
    if ($rows.Count -eq 0) { return '' }
    $over = Format-LabelText -Text ([string]$Labels.NoRestartOver) -Values @([string][int]$Cfg.UptimeWarnDays)
    $inner = ('<p class="meta">' + [System.Net.WebUtility]::HtmlEncode($over) + '</p>') +
        (Get-HtmlMachineTable -Rows $rows -Columns $script:NoRestartColumns -Cfg $Cfg -Labels $Labels -Colored $false)
    return (Get-HtmlBlock -Id 'norestart' -Title ([string]$Labels.NoRestartTitle) -CountText ([string]$rows.Count) -Inner $inner)
}

function Get-DcTableRows {
    # 1.3.0: one row per DC for the HTML table, from the same records as Get-DcCheckLines:
    # reachable from here, from the other DCs, last restart and a note. Warn marks the rows
    # the log writes as WARN. All texts come from the labels (Bulgarian in actions.json).
    param(
        [AllowEmptyCollection()][object[]]$Dcs = @(),
        [Parameter(Mandatory = $true)]$Labels,
        [int]$UptimeWarnDays = 0,
        [datetime]$Now = (Get-Date)
    )
    $short = { param($n) if ([string]$n -match '^\d{1,3}(\.\d{1,3}){3}$') { [string]$n } else { ([string]$n -split '\.')[0] } }
    $list = @($Dcs | Where-Object { $null -ne $_ })
    $result = [System.Collections.Generic.List[object]]::new()
    foreach ($target in $list) {
        $key = ([string]$target.HostName).ToLowerInvariant()
        $here = if ($null -eq $target.Here) { $Labels.DcNotChecked } elseif ($target.Here) { $Labels.DcYes } else { $Labels.DcNo }
        $parts = New-Object System.Collections.Generic.List[string]
        $openFrom = 0
        $closedFrom = 0
        $closedNames = New-Object System.Collections.Generic.List[string]
        foreach ($source in $list) {
            if ($source.HostName -ieq $target.HostName) { continue }
            if (($null -eq $source.Remote) -or ($source.Remote.Kind -ne 'Data')) { continue }
            $name = & $short $source.HostName
            if (-not $source.Remote.Ports.ContainsKey($key)) {
                $parts.Add("$name $($Labels.DcNoResult)")
            } elseif ($source.Remote.Ports[$key]) {
                $parts.Add("$name $($Labels.DcYes)")
                $openFrom++
            } else {
                $parts.Add("$name $($Labels.DcNo)")
                $closedFrom++
                $closedNames.Add($name)
            }
        }
        $others = if ($parts.Count -gt 0) { $parts -join ', ' } else { [string]$Labels.DcNotChecked }

        $notes = New-Object System.Collections.Generic.List[string]
        $warn = ($target.Here -eq $false) -or ($closedFrom -gt 0)
        if (($null -ne $target.Remote) -and ($target.Remote.Kind -ne 'Data')) {
            $notes.Add([string]$Labels.DcNoRemote)
            $warn = $true
        }
        if ($target.Here -eq $false) {
            if ($openFrom -gt 0) { $notes.Add([string]$Labels.DcBlocked) }
            elseif ($closedFrom -gt 0) { $notes.Add([string]$Labels.DcClosedAll) }
        } elseif ($closedFrom -gt 0) {
            $notes.Add(([string]$Labels.DcClosedFrom).Replace('{0}', ($closedNames -join ', ')))
        }
        $lastBoot = ''
        $uptime = $null
        if (($null -ne $target.Remote) -and ($target.Remote.Kind -eq 'Data')) {
            $minutes = $null
            if ($target.Remote.PSObject.Properties['BootMinutes']) { $minutes = $target.Remote.BootMinutes }
            $boot = Get-BootInfo -BootMinutes $minutes -Now $Now
            if ($null -eq $boot) {
                $notes.Add([string]$Labels.DcBootUnknown)
                $warn = $true
            } else {
                $lastBoot = $boot.LastBoot
                $uptime = $boot.UptimeDays
                if (($UptimeWarnDays -gt 0) -and ($boot.UptimeDays -gt $UptimeWarnDays)) {
                    $notes.Add(([string]$Labels.DcUptimeOver).Replace('{0}', [string]$UptimeWarnDays))
                    $warn = $true
                }
            }
        }
        $result.Add([pscustomobject]@{
            DC         = & $short $target.HostName
            Here       = [string]$here
            Others     = $others
            LastBoot   = $lastBoot
            UptimeDays = $uptime
            Note       = ($notes -join '; ')
            Warn       = [bool]$warn
        })
    }
    return , $result.ToArray()
}

function Get-TombstoneHtmlLine {
    # 1.3.0: the tombstoneLifetime line above the DC table, in the same cases as
    # Get-TombstoneLine. $null when it was not read in this run.
    param([AllowNull()]$Data, [Parameter(Mandatory = $true)]$Labels)
    if (($null -eq $Data) -or (-not $Data.TombstoneChecked)) { return $null }
    if ($Data.TombstoneError) {
        return [pscustomobject]@{ Warn = $true; Text = ([string]$Labels.TombstoneUnknown).Replace('{0}', [string]$Data.TombstoneError) }
    }
    $value = $Data.Tombstone
    if (($null -eq $value) -or ("$value" -eq '')) { return [pscustomobject]@{ Warn = $true; Text = ([string]$Labels.TombstoneNotSet).Replace('{0}', [string]$script:TombstoneDefaultDays) } }
    $days = 0
    if (-not [int]::TryParse([string]$value, [ref]$days) -or ($days -le 0)) {
        return [pscustomobject]@{ Warn = $true; Text = ([string]$Labels.TombstoneUnknown).Replace('{0}', (Get-SingleLine ([string]$value) 50)) }
    }
    if ($days -lt $script:TombstoneRecommendedDays) { return [pscustomobject]@{ Warn = $true; Text = ([string]$Labels.TombstoneLow).Replace('{0}', [string]$days).Replace('{1}', [string]$script:TombstoneRecommendedDays) } }
    return [pscustomobject]@{ Warn = $false; Text = ([string]$Labels.TombstoneOk).Replace('{0}', [string]$days) }
}

function Get-HtmlDcSection {
    # 1.3.0: the DC check as a table (DC, reachable from here, from the other DCs, last restart,
    # days without restart, note), WARN rows highlighted, the tombstoneLifetime line above it.
    param(
        [AllowNull()]$Data,
        [Parameter(Mandatory = $true)]$Labels,
        [Parameter(Mandatory = $true)]$Cfg,
        [datetime]$Now = (Get-Date)
    )
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    $inner = New-Object System.Text.StringBuilder
    $tomb = Get-TombstoneHtmlLine -Data $Data -Labels $Labels
    if ($null -ne $tomb) {
        $class = if ($tomb.Warn) { 'tomb warn' } else { 'tomb' }
        [void]$inner.AppendFormat('<p class="{0}">{1}</p>', $class, (& $encode $tomb.Text))
    }
    $rows = @()
    if (($null -ne $Data) -and $Data.Checked) {
        $rows = Get-DcTableRows -Dcs @($Data.Dcs) -Labels $Labels -UptimeWarnDays ([int]$Cfg.UptimeWarnDays) -Now $Now
    }
    if (($null -ne $Data) -and $Data.Failed) {
        [void]$inner.AppendFormat('<p class="tomb warn">{0}</p>', (& $encode (([string]$Labels.DcFailed).Replace('{0}', [string]$Data.Failed))))
    }
    if ($rows.Count -eq 0) {
        if (($null -eq $Data) -or (-not $Data.Failed)) {
            [void]$inner.Append('<p class="meta">').Append((& $encode $Labels.DcNoData)).Append('</p>')
        }
    } else {
        $headers = @($Labels.DcColName, ([string]$Labels.DcColHere).Replace('{0}', [string]$Cfg.LdapPort), $Labels.DcColOthers,
            $Labels.DcColLastBoot, $Labels.DcColUptime, $Labels.DcColNote)
        [void]$inner.Append('<table class="dc"><tr>')
        foreach ($header in $headers) { [void]$inner.Append('<th>').Append((& $encode $header)).Append('</th>') }
        [void]$inner.Append('</tr>')
        foreach ($row in $rows) {
            [void]$inner.Append($(if ($row.Warn) { '<tr class="warn">' } else { '<tr>' }))
            foreach ($value in @($row.DC, $row.Here, $row.Others, $row.LastBoot, $row.UptimeDays, $row.Note)) {
                [void]$inner.Append('<td>').Append((& $encode $value)).Append('</td>')
            }
            [void]$inner.Append('</tr>')
        }
        [void]$inner.Append('</table>')
    }
    $countText = if ($rows.Count -gt 0) { [string]$rows.Count } else { '' }
    # 2.0.2: an open section, the first after the summary (no DC data keeps its own line).
    return (Get-HtmlSection -Id 'dccheck' -Title ([string]$Labels.DcCheckTitle) -CountText $countText -Inner $inner.ToString())
}

function Get-ShortOu {
    # 2.0.0 (stage 5): the office in short: the last two OU levels (nearest the domain), from the
    # top down, joined with " / ". "OU=Branch2,OU=Region1" gives "Region1 / Branch2". Escaped
    # characters (\, in a name) stay as they are without the backslash.
    param([AllowEmptyString()][string]$Ou)
    if (-not $Ou) { return '' }
    $parts = [System.Collections.Generic.List[string]]::new()
    foreach ($match in [regex]::Matches($Ou, '(?:\\.|[^,])+')) {
        $value = $match.Value -replace '^\s*(?:OU|CN)=', ''
        $parts.Add(($value -replace '\\(.)', '$1').Trim())
    }
    if ($parts.Count -eq 0) { return '' }
    if ($parts.Count -eq 1) { return $parts[0] }
    return ($parts[$parts.Count - 1] + ' / ' + $parts[$parts.Count - 2])
}

function Test-DcLinkProblem {
    # 2.0.0 (stage 5): the machine has a problem with the connection to the DC: GPO error code
    # 0x54B (no DC found) or 0x51F (no logon servers), nltest failed, or SNTP to the DC failed.
    # 2.1.1: also 0x3A (ERROR_BAD_NET_RESP, a network error). Whole codes only, so
    # 0x3A does not match 0x3A5.
    param([Parameter(Mandatory = $true)]$Row)
    if ([string]$Row.GpoErrors -match '(?i)\b0x(54B|51F|3A)\b') { return $true }
    if ([string]$Row.SecureChannel -ieq 'False') { return $true }
    foreach ($key in 'ClockNoAnswer', 'ClockClosed', 'ClockNoDc', 'ClockCheck') {
        if (Test-RowReasonKey -Row $Row -Key $key) { return $true }
    }
    return $false
}

function Test-RemoteUnreachable {
    # 2.1.1: WinRM timed out or gave no answer in time (also on the second try) and RPC/SMB
    # do not answer either (TCP 135 and 445 closed).
    param([Parameter(Mandatory = $true)]$Row)
    if ([string]$Row._RpcKind -ne 'None') { return $false }
    return ((Test-RowReasonKey -Row $Row -Key 'timeout') -or (Test-RowReasonKey -Row $Row -Key 'WinRmNoAnswer'))
}

function Get-GpoBootPattern {
    # 2.1.1: GPO_STALE machines whose last successful GPO run is at most
    # GpoBootPatternHours before their last restart (so none after it). At least
    # GpoBootPatternMinCount such machines point to one cause (an update, a policy), not to
    # single machines. A note only, the statuses stay. Returns $null under the threshold.
    # Both times are local times of this machine: the GPO time from the UTC of the event, the
    # boot time from the minutes since the start (GPO_STALE excludes a skewed clock).
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows, [Parameter(Mandatory = $true)]$Cfg)
    $window = [double]$Cfg.GpoBootPatternHours
    $total = 0
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($row in $Rows) {
        if ([string]$row.Status -ne 'GPO_STALE') { continue }
        $total++
        if (-not ($row._LastGpoTime -is [datetime]) -or -not ($row._BootTime -is [datetime])) { continue }
        $gap = ([datetime]$row._BootTime - [datetime]$row._LastGpoTime).TotalHours
        if (($gap -ge 0) -and ($gap -le $window)) { $names.Add([string]$row.Name) }
    }
    if ($names.Count -lt [int]$Cfg.GpoBootPatternMinCount) { return $null }
    return [pscustomobject]@{ Count = $names.Count; Total = $total; Names = @($names.ToArray() | Sort-Object) }
}

function Get-HtmlGpoBootNote {
    # 2.1.1: the GPO_STALE pattern as a note at the top of the GPO_STALE group.
    param([AllowNull()]$Pattern, [Parameter(Mandatory = $true)]$Labels)
    if ($null -eq $Pattern) { return '' }
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    $text = ([string]$Labels.GpoBootPattern).Replace('{0}', [string]$Pattern.Count).Replace('{1}', [string]$Pattern.Total)
    $machines = ([string]$Labels.SubnetMachines).Replace('{0}', (@($Pattern.Names) -join ', '))
    return ('<div class="subnet"><p class="sa">' + (& $encode $text) + '<br><span class="note">' + (& $encode $machines) + '</span></p></div>')
}

function Get-SubnetAlerts {
    # 2.0.0: a /24 where at least SubnetAlertMinCount machines and at least
    # SubnetAlertMinPercent of the machines checked remotely there have a problem with the
    # connection to the DC: probably the network of that office. A note only, statuses stay.
    # SECURE_CHANNEL_BROKEN rows in such a /24 get _SubnetAlert (a contradiction in Evidence).
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows, [Parameter(Mandatory = $true)]$Cfg)
    $total = @{}
    $bad = @{}
    $names = @{}
    foreach ($row in $Rows) {
        if (-not $row._HasRemoteData) { continue }
        $match = [regex]::Match([string]$row.IP, '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}$')
        if (-not $match.Success) { continue }
        $net = $match.Groups[1].Value + '.0/24'
        $total[$net] = 1 + [int]$total[$net]
        if (Test-DcLinkProblem -Row $row) {
            $bad[$net] = 1 + [int]$bad[$net]
            if (-not $names.ContainsKey($net)) { $names[$net] = [System.Collections.Generic.List[string]]::new() }
            $names[$net].Add([string]$row.Name)
        }
    }
    $alerts = [System.Collections.Generic.List[object]]::new()
    foreach ($net in $bad.Keys) {
        $count = [int]$bad[$net]
        $all = [int]$total[$net]
        if (($count -ge [int]$Cfg.SubnetAlertMinCount) -and (($count * 100) -ge ([int]$Cfg.SubnetAlertMinPercent * $all))) {
            $sorted = @($names[$net].ToArray() | Sort-Object)
            $alerts.Add([pscustomobject]@{ Kind = 'DcLink'; Net = $net; Count = $count; Total = $all; Names = $sorted })
        }
    }
    # 2.1.1: at least SubnetAlertMinCount machines of one /24 where WinRM timed out
    # (or gave no answer in time) and RPC/SMB do not answer either: probably the network or the
    # firewall of that office. These machines have no remote data, so only the count applies.
    $unreachable = @{}
    foreach ($row in $Rows) {
        if (-not (Test-RemoteUnreachable -Row $row)) { continue }
        $match = [regex]::Match([string]$row.IP, '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}$')
        if (-not $match.Success) { continue }
        $net = $match.Groups[1].Value + '.0/24'
        if (-not $unreachable.ContainsKey($net)) { $unreachable[$net] = [System.Collections.Generic.List[string]]::new() }
        $unreachable[$net].Add([string]$row.Name)
    }
    foreach ($net in $unreachable.Keys) {
        $count = $unreachable[$net].Count
        if ($count -ge [int]$Cfg.SubnetAlertMinCount) {
            $sorted = @($unreachable[$net].ToArray() | Sort-Object)
            $alerts.Add([pscustomobject]@{ Kind = 'Unreachable'; Net = $net; Count = $count; Total = $count; Names = $sorted })
        }
    }
    $result = @($alerts.ToArray() | Sort-Object -Property @{ Expression = { $_.Kind -ne 'DcLink' } }, @{ Expression = { $_.Count }; Descending = $true }, @{ Expression = { $_.Net }; Descending = $false })
    $byNet = @{}
    foreach ($alert in $result) { if ($alert.Kind -eq 'DcLink') { $byNet[$alert.Net] = $alert } }
    foreach ($row in $Rows) {
        if ([string]$row.Status -ne 'SECURE_CHANNEL_BROKEN') { continue }
        $match = [regex]::Match([string]$row.IP, '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}$')
        if (-not $match.Success) { continue }
        $net = $match.Groups[1].Value + '.0/24'
        if ($byNet.ContainsKey($net)) { $row._SubnetAlert = $byNet[$net] }
    }
    return , $result
}

function Get-HtmlColumnTitle {
    # 2.0.0 (stage 5): the title of an HTML column in the language of the report (labels Col*);
    # the CSV keeps the English names (Import-Csv, the New column and Verify read them).
    param([Parameter(Mandatory = $true)][string]$Column, [Parameter(Mandatory = $true)]$Labels)
    $key = $script:HtmlColumnLabels[$Column]
    if ($key -and $Labels.PSObject.Properties[$key] -and [string]$Labels.$key) { return [string]$Labels.$key }
    if ($key -and ($Labels -is [hashtable]) -and $Labels.ContainsKey($key)) { return [string]$Labels[$key] }
    return $Column
}

function Get-HtmlLegend {
    # 2.0.0 (stage 5): the Fast Startup note once, for the * after the uptime of a workstation.
    param([Parameter(Mandatory = $true)]$Labels)
    return '<p class="legend">' + [System.Net.WebUtility]::HtmlEncode([string]$Labels.FastStartupLegend) + '</p>'
}

function Get-HtmlSubnetBlock {
    # 2.0.0 (stage 5): "Problems by office or network" at the top of the action report. Nothing
    # when no /24 is over the thresholds.
    # 2.0.2: a section in both reports, after the servers; "No problems" when no /24 is over
    # the thresholds.
    param([AllowEmptyCollection()][object[]]$Alerts = @(), [Parameter(Mandatory = $true)]$Labels)
    $list = @($Alerts | Where-Object { $null -ne $_ })
    if ($list.Count -eq 0) {
        return (Get-HtmlSection -Id 'subnet' -Title ([string]$Labels.SubnetTitle) -Inner (Get-HtmlNoProblems -Labels $Labels))
    }
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    $html = [System.Text.StringBuilder]::new()
    [void]$html.Append('<div class="subnet">')
    foreach ($alert in $list) {
        # 2.1.1: the second kind, WinRM and RPC/SMB do not answer ({0} machines, {1} the network).
        $text = if ([string]$alert.Kind -eq 'Unreachable') {
            ([string]$Labels.SubnetUnreachable).Replace('{0}', [string]$alert.Count).Replace('{1}', [string]$alert.Net)
        } else {
            ([string]$Labels.SubnetAlert).Replace('{0}', [string]$alert.Count).Replace('{1}', [string]$alert.Total).Replace('{2}', [string]$alert.Net)
        }
        $machines = ([string]$Labels.SubnetMachines).Replace('{0}', (@($alert.Names) -join ', '))
        [void]$html.Append('<p class="sa">').Append((& $encode $text)).Append('<br><span class="note">').Append((& $encode $machines)).Append('</span></p>')
    }
    [void]$html.Append('</div>')
    return (Get-HtmlSection -Id 'subnet' -Title ([string]$Labels.SubnetTitle) -CountText ([string]$list.Count) -Inner $html.ToString())
}

function Get-HtmlAllTable {
    # 2.0.0 (stage 5): "All machines": eight columns in Bulgarian, a search field and a status
    # filter (Get-HtmlFilterScript, static, offline). The CSV keeps every column.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Labels
    )
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    $columns = @('Status', 'Name', 'OU', 'IP', 'Confidence', 'LastGpoSuccess', 'UptimeDays', 'Note')
    $present = @{}
    foreach ($row in $Rows) { $present[[string]$row.Status] = $true }
    $html = [System.Text.StringBuilder]::new()
    [void]$html.Append('<div class="ctl"><label>').Append((& $encode $Labels.SearchLabel)).Append(' <input type="search" id="all-q" size="32"></label> ')
    [void]$html.Append('<select id="all-s"><option value="">').Append((& $encode $Labels.FilterAll)).Append('</option>')
    foreach ($status in @($Cfg.StatusOrder)) {
        if ($present.ContainsKey([string]$status)) { [void]$html.Append('<option>').Append((& $encode $status)).Append('</option>') }
    }
    [void]$html.Append('</select> <span id="all-n" data-f="').Append((& $encode $Labels.SearchShown)).Append('"></span></div>')
    [void]$html.Append('<table class="all" id="all-t"><thead><tr>')
    foreach ($column in $columns) { [void]$html.Append('<th class="nw">').Append((& $encode (Get-HtmlColumnTitle -Column $column -Labels $Labels))).Append('</th>') }
    [void]$html.Append('</tr></thead><tbody>')
    # Hot loop (thousands of rows): no function call per row except the cached short office.
    $confidenceWords = @{ Confirmed = [string]$Labels.ConfConfirmed; Likely = [string]$Labels.ConfLikely; Unverified = [string]$Labels.ConfUnverified }
    $ouCache = @{}
    foreach ($row in $Rows) {
        $status = [string]$row.Status
        $ou = [string]$row.OU
        $short = $ouCache[$ou]
        if ($null -eq $short) { $short = Get-ShortOu -Ou $ou; $ouCache[$ou] = $short }
        $level = [string]$row.Confidence
        if ($confidenceWords.ContainsKey($level)) { $level = $confidenceWords[$level] }
        $uptime = [System.Net.WebUtility]::HtmlEncode([string]$row.UptimeDays)
        if ($uptime -and ([string]$row.OS -notmatch 'Server')) { $uptime += '*' }
        [void]$html.Append('<tr data-s="').Append([System.Net.WebUtility]::HtmlEncode($status)).Append('"><td class="bar" style="border-left-color:').Append($Cfg.StatusColors[$status]).Append('">')
        [void]$html.Append([System.Net.WebUtility]::HtmlEncode($status)).Append('</td><td class="nw">').Append([System.Net.WebUtility]::HtmlEncode([string]$row.Name))
        [void]$html.Append('</td><td title="').Append([System.Net.WebUtility]::HtmlEncode($ou)).Append('">').Append([System.Net.WebUtility]::HtmlEncode($short))
        [void]$html.Append('</td><td class="nw">').Append([System.Net.WebUtility]::HtmlEncode([string]$row.IP)).Append('</td><td class="nw">').Append([System.Net.WebUtility]::HtmlEncode($level))
        [void]$html.Append('</td><td class="nw">').Append([System.Net.WebUtility]::HtmlEncode([string]$row.LastGpoSuccess)).Append('</td><td class="num">').Append($uptime)
        [void]$html.Append('</td><td>').Append([System.Net.WebUtility]::HtmlEncode([string]$row.Reason)).Append('</td></tr>')
    }
    [void]$html.Append('</tbody></table>')
    return $html.ToString()
}

function Get-HtmlPromo {
    # 2.0.0: the VINDEXultra card at the very end of the HTML reports, after
    # all sections. Inline HTML and CSS only: no picture, font or script from outside (the reports
    # open offline and hold sensitive data). ShowPromo $false: nothing at all. Never in the CSV,
    # the mail body or the log.
    param([Parameter(Mandatory = $true)]$Cfg, [Parameter(Mandatory = $true)]$Labels)
    if (-not [bool]$Cfg.ShowPromo) { return '' }
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    return ('<div class="promo"><p>{0}</p><a class="promo-btn" href="{1}" target="_blank" rel="noopener noreferrer">{2}</a></div>' -f
        (& $encode $Labels.PromoText), (& $encode $Cfg.PromoUrl), (& $encode $Labels.PromoButtonText))
}

# 2.0.0 (stage 5): search and status filter of "All machines". Static: no data from machines
# inside; it only shows or hides the rows of #all-t.
$script:HtmlFilterScript = "(function(){var q=document.getElementById('all-q'),s=document.getElementById('all-s'),c=document.getElementById('all-n'),t=document.getElementById('all-t');" +
    "if(!q||!s||!t){return;}var rows=t.tBodies[0].rows;" +
    "var f=function(){var w=q.value.toLowerCase(),v=s.value,n=0;for(var i=0;i<rows.length;i++){var r=rows[i];" +
    "var ok=(!v||r.getAttribute('data-s')===v)&&(!w||r.textContent.toLowerCase().indexOf(w)>=0);r.style.display=ok?'':'none';if(ok){n++;}}" +
    "if(c){c.textContent=c.getAttribute('data-f').replace('{0}',n).replace('{1}',rows.length);}};" +
    "q.addEventListener('input',f);s.addEventListener('change',f);f();})();"

function Get-OsByName {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ReportRows)
    $map = @{}
    foreach ($row in $ReportRows) { $map[[string]$row.Name] = [string]$row.OS }
    return $map
}

# 2.0.0: the copy button of the Verify blocks. Static: it only copies the text of the <pre>
# named in data-target; no data from machines is inside the script.
$script:HtmlCopyScript = "document.addEventListener('click',function(e){var b=e.target;if(!b||!b.classList||!b.classList.contains('copy')){return;}" +
    "var p=document.getElementById(b.getAttribute('data-target'));if(!p){return;}var t=p.textContent;" +
    "var done=function(){b.textContent=b.getAttribute('data-done');};" +
    "var old=function(){var a=document.createElement('textarea');a.value=t;document.body.appendChild(a);a.select();try{document.execCommand('copy');done();}catch(x){}document.body.removeChild(a);};" +
    "if(navigator.clipboard&&window.isSecureContext){navigator.clipboard.writeText(t).then(done,old);}else{old();}});"

# 2.0.2: the link of the DNS_MISMATCH advice opens the collapsed blocks around its target, then
# the browser scrolls to it. Static: no data from machines inside.
$script:HtmlJumpScript = "document.addEventListener('click',function(e){var a=e.target;while(a&&a.tagName!=='A'){a=a.parentElement;}" +
    "if(!a||!a.classList||!a.classList.contains('jump')){return;}var t=document.getElementById((a.getAttribute('href')||'').slice(1));" +
    "for(var d=t;d;d=d.parentElement){if(d.tagName==='DETAILS'){d.open=true;}}});"

function Get-HtmlGroupId {
    # 2.0.2: the id of a status group, "<prefix>-st-<status>". The prefixes come from the code
    # and the statuses are the fixed names of RequiredStatuses.
    param([Parameter(Mandatory = $true)][string]$Prefix, [Parameter(Mandatory = $true)][string]$Status)
    return ($Prefix + '-st-' + $Status)
}

function Get-HtmlSection {
    # 2.0.2: one of the main sections of both reports (DC check, servers, offices, workstations):
    # always open, a title with an optional count, never hidden.
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][string]$Title,
        [AllowEmptyString()][string]$CountText = '',
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Inner
    )
    $count = if ($CountText) { ' (' + [System.Net.WebUtility]::HtmlEncode($CountText) + ')' } else { '' }
    return ('<section class="sec" id="{0}"><h2>{1}{2}</h2>{3}</section>' -f $Id, [System.Net.WebUtility]::HtmlEncode($Title), $count, $Inner)
}

function Get-HtmlNoProblems {
    # 2.0.2: the one line of an empty section.
    param([Parameter(Mandatory = $true)]$Labels)
    return '<p class="none">' + [System.Net.WebUtility]::HtmlEncode([string]$Labels.NoProblems) + '</p>'
}

function Split-ActionRowsByOs {
    # 2.0.2: the action rows of servers (OS with "Server", as for the restart list) and of
    # workstations (every other OS, also an empty one), each in the order of the rows.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ActionRows,
        [hashtable]$OsByName = @{}
    )
    $servers = [System.Collections.Generic.List[object]]::new()
    $workstations = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $ActionRows) {
        if ([string]$OsByName[[string]$row.Name] -match 'Server') { $servers.Add($row) } else { $workstations.Add($row) }
    }
    return [pscustomobject]@{ Servers = $servers.ToArray(); Workstations = $workstations.ToArray() }
}

function Get-HtmlDnsAdvice {
    # 2.0.2: stale DNS records make the tool check the wrong machine and cause many of
    # the other errors, so with at least one DNS_MISMATCH the reports start with this advice
    # (label DnsAdvice, {Count} = the DNS_MISMATCH machines) and a link to the group. Nothing
    # without DNS_MISMATCH.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ActionRows,
        [Parameter(Mandatory = $true)]$Labels,
        [Parameter(Mandatory = $true)][string]$TargetId
    )
    $count = @($ActionRows | Where-Object { $_.Status -eq 'DNS_MISMATCH' }).Count
    if ($count -eq 0) { return '' }
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    $text = ([string]$Labels.DnsAdvice).Replace('{Count}', [string]$count)
    return ('<div class="advice" id="dns-advice"><p>{0}</p><p><a class="jump" href="#{1}">{2}</a></p></div>' -f
        (& $encode $text), (& $encode $TargetId), (& $encode $Labels.DnsAdviceLink))
}

function Get-HtmlVerifyGroups {
    # 2.0.0: one block per status, in StatusOrder. Title with count and
    # meaning; "What to do" once; "How to check": ONE read-only command for all machines of
    # the group, how to read it and a copy button; then the machines by level (Confirmed,
    # Likely, Unverified with a warning), a compact line each that opens to the details.
    # DNS_MISMATCH shows its machine data (the proof) on the line itself.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ActionRows,
        [Parameter(Mandatory = $true)]$Labels,
        [Parameter(Mandatory = $true)]$Cfg,
        [hashtable]$StatusTexts = @{},
        [hashtable]$ActionTexts = @{},
        [hashtable]$VerifyHints = @{},
        [hashtable]$OsByName = @{},
        [AllowEmptyString()][string]$IdPrefix = '',
        [hashtable]$GroupNotes = @{}
    )
    # 2.0.2: -IdPrefix (srv, ws): each group gets the id "<prefix>-st-<status>" and the command
    # "verify-<prefix>-<n>", unique when the groups are written for servers and workstations.
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    $levelWords = @{ Confirmed = [string]$Labels.ConfConfirmed; Likely = [string]$Labels.ConfLikely; Unverified = [string]$Labels.ConfUnverified }
    $html = [System.Text.StringBuilder]::new()
    $index = 0
    foreach ($status in @($Cfg.StatusOrder)) {
        $group = @($ActionRows | Where-Object { $_.Status -eq $status })
        if ($group.Count -eq 0) { continue }
        $index++
        $idAttr = if ($IdPrefix) { ' id="' + (& $encode (Get-HtmlGroupId -Prefix $IdPrefix -Status ([string]$status))) + '"' } else { '' }
        [void]$html.AppendFormat('<details class="vgroup"' + $idAttr + ' open><summary style="border-left-color:{0}"><b>{1}</b> ({2}): {3}</summary><div class="vbody">',
            $Cfg.StatusColors[[string]$status], (& $encode $status), $group.Count, (& $encode $StatusTexts[[string]$status]))
        # 2.1.1: a note for the whole group (the GPO_STALE pattern), first in the group.
        if ($GroupNotes.ContainsKey([string]$status)) { [void]$html.Append([string]$GroupNotes[[string]$status]) }
        # The status text from actions.json; without one (rows kept out of Cleanup), the action
        # of the rows when they all share it.
        $what = ''
        if ($ActionTexts.ContainsKey([string]$status)) { $what = [string]$ActionTexts[[string]$status] }
        if (-not $what) {
            $own = @($group | ForEach-Object { [string]$_.Action } | Sort-Object -Unique)
            if ($own.Count -eq 1) { $what = $own[0] }
        }
        if ($what) {
            [void]$html.Append('<h3>').Append((& $encode $Labels.VerifyWhatToDo)).Append('</h3><p>').Append((& $encode $what)).Append('</p>')
        }
        [void]$html.Append('<h3>').Append((& $encode $Labels.VerifyHowToCheck)).Append('</h3>')
        $command = Get-VerifyCommand -Status ([string]$status) -Names @($group | ForEach-Object { [string]$_.Name }) -Cfg $Cfg
        if ($command) {
            if ($VerifyHints.ContainsKey([string]$status)) { [void]$html.Append('<p>').Append((& $encode $VerifyHints[[string]$status])).Append('</p>') }
            $id = if ($IdPrefix) { 'verify-' + $IdPrefix + '-' + $index } else { 'verify-' + $index }
            [void]$html.AppendFormat('<div class="cmd"><button type="button" class="copy" data-target="{0}" data-done="{1}">{2}</button><pre id="{0}">{3}</pre></div>',
                $id, (& $encode $Labels.VerifyCopied), (& $encode $Labels.VerifyCopy), (& $encode $command))
        } else {
            [void]$html.Append('<p>').Append((& $encode $Labels.VerifyNoCommand)).Append('</p>')
        }
        foreach ($level in $script:ConfidenceLevels) {
            $rows = @($group | Where-Object { $_.Confidence -eq $level })
            if ($rows.Count -eq 0) { continue }
            [void]$html.AppendFormat('<h4 class="level {0}">{1} ({2})</h4>', $level.ToLowerInvariant(), (& $encode $levelWords[$level]), $rows.Count)
            if ($level -eq 'Unverified') { [void]$html.Append('<p class="lwarn">').Append((& $encode $Labels.VerifyWarnUnverified)).Append('</p>') }
            [void]$html.Append('<div class="mlist">')
            foreach ($row in $rows) {
                $new = if ($row.New) { ' <span class="new">' + (& $encode $Labels.NewMarker) + '</span>' } else { '' }
                $inline = if ($status -eq 'DNS_MISMATCH') { '<span class="inline">' + (& $encode $row.Reason) + '</span>' } else { '' }
                # 2.0.0 (stage 5): the office in short on the line, the full OU in the details.
                [void]$html.AppendFormat('<details class="m"><summary><span class="n">{0}{1}</span><span class="o" title="{5}">{2}</span><span class="l">{3}</span>{4}</summary><div class="md">',
                    (& $encode $row.Name), $new, (& $encode (Get-ShortOu -Ou ([string]$row.OU))), (& $encode $levelWords[[string]$row.Confidence]), $inline, (& $encode $row.OU))
                $uptime = (& $encode $row.UptimeDays)
                if ($uptime -and ([string]$OsByName[[string]$row.Name] -notmatch 'Server')) { $uptime += '*' }
                [void]$html.AppendFormat('<p><b>{0}:</b> {1}</p><p><b>{2}:</b> {3}</p><p><b>{4}:</b> {5} &nbsp; <b>{6}:</b> {7} &nbsp; <b>{8}:</b> {9} &nbsp; <b>{10}:</b> {11}</p>',
                    (& $encode $Labels.ColReason), (& $encode $row.Reason), (& $encode $Labels.ColEvidence), (& $encode $row.Evidence),
                    (& $encode $Labels.ColIp), (& $encode $row.IP), (& $encode $Labels.ColLastBoot), (& $encode $row.LastBoot),
                    (& $encode $Labels.ColUptime), $uptime, (& $encode $Labels.ColOu), (& $encode $row.OU))
                [void]$html.Append('</div></details>')
            }
            [void]$html.Append('</div>')
        }
        [void]$html.Append('</div></details>')
    }
    return $html.ToString()
}

function Get-HtmlActionReport {
    # 2.0.0: one block per status with the action once, one read-only check for the group and
    # the machines by level (Get-HtmlVerifyGroups). The only script is the copy button.
    # 2.0.0 (stage 5): on top "Problems by office or network" (Get-SubnetAlerts), then "For
    # action" open, then the servers without restart, the DC check and the promo card.
    # 2.0.2: the DNS_MISMATCH advice on top (only with DNS_MISMATCH), then the
    # sections in this order: DC check; servers (their status groups and the servers without
    # restart); problems by office or network; workstations. A server is never in the
    # workstation groups. An empty section says "No problems". The promo card stays last.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ActionRows,
        [AllowEmptyCollection()][object[]]$ReportRows = @(),
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Labels,
        [hashtable]$StatusTexts = @{},
        [hashtable]$ActionTexts = @{},
        [hashtable]$VerifyHints = @{},
        [AllowEmptyString()][string]$VerifyFile = '',
        [AllowEmptyString()][string]$VerifyCsvName = '',
        [AllowEmptyCollection()][object[]]$SubnetAlerts = @(),
        [AllowNull()]$GpoBootPattern = $null,
        [AllowNull()]$DcData = $null,
        [datetime]$Now = (Get-Date),
        [Parameter(Mandatory = $true)][string]$Scope,
        [Parameter(Mandatory = $true)][datetime]$Started,
        [string]$Lang = 'en'
    )
    $html = New-Object System.Text.StringBuilder
    $title = [string]$Labels.ReportTitle + ': ' + [string]$Labels.ActionTitle
    [void]$html.Append((Get-HtmlHead -Title $title -Scope $Scope -Started $Started -Count $ActionRows.Count -Cfg $Cfg -Labels $Labels -Lang $Lang))
    $osByName = Get-OsByName -ReportRows $ReportRows
    $split = Split-ActionRowsByOs -ActionRows $ActionRows -OsByName $osByName
    # The advice links to the first DNS_MISMATCH group in the page: the servers come first.
    $target = if (@($split.Servers | Where-Object { $_.Status -eq 'DNS_MISMATCH' }).Count -gt 0) { 'srv' } else { 'ws' }
    [void]$html.Append((Get-HtmlDnsAdvice -ActionRows $ActionRows -Labels $Labels -TargetId (Get-HtmlGroupId -Prefix $target -Status 'DNS_MISMATCH')))
    if ($VerifyFile) {
        $line = ([string]$Labels.VerifyScriptLine).Replace('{0}', $VerifyFile).Replace('{1}', $VerifyCsvName)
        [void]$html.Append('<p class="meta">').Append([System.Net.WebUtility]::HtmlEncode($line)).Append('</p>')
    }
    [void]$html.Append((Get-HtmlLegend -Labels $Labels))
    [void]$html.Append((Get-HtmlDcSection -Data $DcData -Labels $Labels -Cfg $Cfg -Now $Now))

    # 2.1.1: the GPO_STALE pattern once, in the first GPO_STALE group of the page.
    $srvNotes = @{}
    $wsNotes = @{}
    if ($null -ne $GpoBootPattern) {
        $note = Get-HtmlGpoBootNote -Pattern $GpoBootPattern -Labels $Labels
        if (@($split.Servers | Where-Object { $_.Status -eq 'GPO_STALE' }).Count -gt 0) { $srvNotes['GPO_STALE'] = $note } else { $wsNotes['GPO_STALE'] = $note }
    }
    $serverInner = ''
    if ($split.Servers.Count -gt 0) {
        $serverInner = Get-HtmlVerifyGroups -ActionRows $split.Servers -Labels $Labels -Cfg $Cfg -StatusTexts $StatusTexts -ActionTexts $ActionTexts -VerifyHints $VerifyHints -OsByName $osByName -IdPrefix 'srv' -GroupNotes $srvNotes
    }
    $serverInner += Get-HtmlNoRestartSection -ReportRows $ReportRows -Labels $Labels -Cfg $Cfg
    if (-not $serverInner) { $serverInner = Get-HtmlNoProblems -Labels $Labels }
    [void]$html.Append((Get-HtmlSection -Id 'servers' -Title ([string]$Labels.ServersTitle) -CountText ([string]$split.Servers.Count) -Inner $serverInner))

    [void]$html.Append((Get-HtmlSubnetBlock -Alerts $SubnetAlerts -Labels $Labels))

    $wsInner = if ($split.Workstations.Count -gt 0) {
        Get-HtmlVerifyGroups -ActionRows $split.Workstations -Labels $Labels -Cfg $Cfg -StatusTexts $StatusTexts -ActionTexts $ActionTexts -VerifyHints $VerifyHints -OsByName $osByName -IdPrefix 'ws' -GroupNotes $wsNotes
    } else { Get-HtmlNoProblems -Labels $Labels }
    [void]$html.Append((Get-HtmlSection -Id 'workstations' -Title ([string]$Labels.WorkstationsTitle) -CountText ([string]$split.Workstations.Count) -Inner $wsInner))

    [void]$html.Append((Get-HtmlPromo -Cfg $Cfg -Labels $Labels))
    [void]$html.Append('<script>').Append($script:HtmlCopyScript).Append($script:HtmlJumpScript).Append('</script></body></html>')
    return $html.ToString()
}

function Get-HtmlRetryLine {
    # 1.3.1: one line under the summary: second tries and what they saved, the RPC/SMB check.
    param([AllowNull()]$Stats, [Parameter(Mandatory = $true)]$Labels)
    if ($null -eq $Stats) { return '' }
    $values = @($Stats.WinRmRetried, $Stats.WinRmRescued, $Stats.PortRetried, $Stats.PortRescued,
        $Stats.RpcChecked, $Stats.RpcAnswered, $Stats.RpcServiceRead)
    $text = [string]$Labels.RetrySummary
    for ($i = 0; $i -lt $values.Count; $i++) { $text = $text.Replace('{' + $i + '}', [string][int]$values[$i]) }
    return '<p class="retry">' + [System.Net.WebUtility]::HtmlEncode($text) + '</p>'
}

function Get-HtmlReport {
    # All values are encoded: names, OS strings and event text come from the machines.
    # 1.3.0: the status summary first, each status expandable to its machines; then the
    # blocks for action, to check, servers without restart, DC check and all computers.
    # 2.0.0 (stage 5): "For action" open; "All machines" with eight columns, a search field and
    # a status filter (static script); the promo card last.
    # 2.0.2: the DNS_MISMATCH advice on top; after the summary the sections DC check,
    # servers ("For action" and "To check" with the server rows, then the servers without
    # restart), problems by office or network, workstations (the same two blocks); then "All
    # machines". An empty section says "No problems".
    param(
        [Parameter(Mandatory = $true)][object[]]$ReportRows,
        [AllowEmptyCollection()][object[]]$StatusRows = @(),
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ActionRows,
        [Parameter(Mandatory = $true)]$Labels,
        [hashtable]$StatusTexts = @{},
        [AllowEmptyCollection()][object[]]$SubnetAlerts = @(),
        [AllowNull()]$GpoBootPattern = $null,
        [AllowNull()]$DcData = $null,
        [AllowNull()]$RetryStats = $null,
        [datetime]$Now = (Get-Date),
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)][string]$Scope,
        [Parameter(Mandatory = $true)][datetime]$Started,
        [string]$Lang = 'en',
        # 2.2.0: the software sections, after the workstations and before "All machines".
        [AllowEmptyString()][string]$SoftwareHtml = ''
    )
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    $osByName = Get-OsByName -ReportRows $ReportRows
    $html = New-Object System.Text.StringBuilder
    [void]$html.Append((Get-HtmlHead -Title ([string]$Labels.ReportTitle) -Scope $Scope -Started $Started -Count $ReportRows.Count -Cfg $Cfg -Labels $Labels -Lang $Lang))
    $split = Split-ActionRowsByOs -ActionRows $ActionRows -OsByName $osByName
    # The advice links to the first DNS_MISMATCH group in the page, in the order of the blocks.
    $target = 'ws-check'
    foreach ($candidate in @(
            @{ Id = 'srv-action'; Rows = $split.Servers; Confirmed = $true }, @{ Id = 'srv-check'; Rows = $split.Servers; Confirmed = $false },
            @{ Id = 'ws-action'; Rows = $split.Workstations; Confirmed = $true }, @{ Id = 'ws-check'; Rows = $split.Workstations; Confirmed = $false })) {
        $hit = @($candidate.Rows | Where-Object { ($_.Status -eq 'DNS_MISMATCH') -and (($_.Confidence -eq 'Confirmed') -eq $candidate.Confirmed) })
        if ($hit.Count -gt 0) { $target = $candidate.Id; break }
    }
    [void]$html.Append((Get-HtmlDnsAdvice -ActionRows $ActionRows -Labels $Labels -TargetId (Get-HtmlGroupId -Prefix $target -Status 'DNS_MISMATCH')))
    [void]$html.Append((Get-HtmlLegend -Labels $Labels))
    [void]$html.Append('<h2 id="summary">').Append((& $encode $Labels.SummaryTitle)).Append('</h2>')
    # 2.1.1: the GPO_STALE pattern once, in the GPO_STALE group of the summary (all its machines).
    $notes = @{}
    if ($null -ne $GpoBootPattern) { $notes['GPO_STALE'] = Get-HtmlGpoBootNote -Pattern $GpoBootPattern -Labels $Labels }
    [void]$html.Append((Get-HtmlStatusGroups -Rows $StatusRows -Columns $script:HtmlMachineColumns -Cfg $Cfg -Labels $Labels -StatusTexts $StatusTexts -OsByName $osByName -GroupNotes $notes))
    [void]$html.Append((Get-HtmlRetryLine -Stats $RetryStats -Labels $Labels))
    [void]$html.Append((Get-HtmlDcSection -Data $DcData -Labels $Labels -Cfg $Cfg -Now $Now))

    $serverInner = ''
    if ($split.Servers.Count -gt 0) {
        $serverInner = Get-HtmlActionBlocks -ActionRows $split.Servers -Labels $Labels -Cfg $Cfg -StatusTexts $StatusTexts -OsByName $osByName -IdPrefix 'srv'
    }
    $serverInner += Get-HtmlNoRestartSection -ReportRows $ReportRows -Labels $Labels -Cfg $Cfg
    if (-not $serverInner) { $serverInner = Get-HtmlNoProblems -Labels $Labels }
    [void]$html.Append((Get-HtmlSection -Id 'servers' -Title ([string]$Labels.ServersTitle) -CountText ([string]$split.Servers.Count) -Inner $serverInner))

    [void]$html.Append((Get-HtmlSubnetBlock -Alerts $SubnetAlerts -Labels $Labels))

    $wsInner = if ($split.Workstations.Count -gt 0) {
        Get-HtmlActionBlocks -ActionRows $split.Workstations -Labels $Labels -Cfg $Cfg -StatusTexts $StatusTexts -OsByName $osByName -IdPrefix 'ws'
    } else { Get-HtmlNoProblems -Labels $Labels }
    [void]$html.Append((Get-HtmlSection -Id 'workstations' -Title ([string]$Labels.WorkstationsTitle) -CountText ([string]$split.Workstations.Count) -Inner $wsInner))
    [void]$html.Append($SoftwareHtml)
    # Without StatusRows (tests), the report rows with their Details as the note.
    $allRows = $StatusRows
    if (@($allRows).Count -eq 0) {
        $allRows = @($ReportRows | ForEach-Object { [pscustomobject]@{ Status = $_.Status; Name = $_.Name; OU = $_.OU; IP = $_.IP; Confidence = $_.Confidence; LastGpoSuccess = $_.LastGpoSuccess; UptimeDays = $_.UptimeDays; OS = $_.OS; Reason = $_.Details } })
    }
    [void]$html.Append((Get-HtmlBlock -Id 'all' -Title ([string]$Labels.AllTitle) -CountText ([string]$ReportRows.Count) `
        -Inner (Get-HtmlAllTable -Rows @($allRows) -Cfg $Cfg -Labels $Labels)))
    [void]$html.Append((Get-HtmlPromo -Cfg $Cfg -Labels $Labels))
    [void]$html.Append('<script>').Append($script:HtmlFilterScript).Append($script:HtmlJumpScript).Append('</script></body></html>')
    return $html.ToString()
}

function Write-Reports {
    param(
        [Parameter(Mandatory = $true)][object[]]$ReportRows,
        [Parameter(Mandatory = $true)][object[]]$Counts,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$ActionRows,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$CleanupRows,
        [Parameter(Mandatory = $true)]$Labels,
        [hashtable]$ActionTexts = @{},
        [hashtable]$VerifyHints = @{},
        [Parameter(Mandatory = $true)]$Cfg,
        [AllowEmptyCollection()][object[]]$StatusRows = @(),
        [AllowEmptyCollection()][object[]]$SubnetAlerts = @(),
        [AllowNull()]$GpoBootPattern = $null,
        [hashtable]$StatusTexts = @{},
        [AllowNull()]$DcData = $null,
        [AllowNull()]$RetryStats = $null,
        [datetime]$Now = (Get-Date),
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Stamp,
        [Parameter(Mandatory = $true)][string]$Scope,
        [Parameter(Mandatory = $true)][datetime]$Started,
        [switch]$Mock,
        [string]$Lang = 'en',
        # 2.2.0: the software sections of the HTML report (Get-HtmlSoftwareSections), or empty.
        [AllowEmptyString()][string]$SoftwareHtml = ''
    )

    # Same stamp for all files of a run; mock files carry _MOCK_ so they are never mixed
    # up with real ones (and never used for the New column).
    $tag = if ($Mock) { '_MOCK' } else { '' }
    $base = Join-Path $Directory ('{0}{1}_{2}' -f $Cfg.ReportFilePrefix, $tag, $Stamp)
    $actionBase = Join-Path $Directory ('Action{0}_{1}' -f $tag, $Stamp)
    $files = [pscustomobject]@{
        Csv        = $base + '.csv'
        Html       = $base + '.html'
        ActionCsv  = $actionBase + '.csv'
        ActionHtml = $actionBase + '.html'
        CleanupCsv = Join-Path $Directory ('Cleanup{0}_{1}.csv' -f $tag, $Stamp)
        VerifyPs1  = Join-Path $Directory ('Verify{0}_{1}.ps1' -f $tag, $Stamp)
        VerifyCsvName = ('Verify{0}_{1}.csv' -f $tag, $Stamp)
        VerifyGroups = 0
        VerifyNames = 0
        VerifySkipped = 0
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    Export-ReportCsv -Rows $ReportRows -Columns (@($script:ReportColumns) + @('ScriptVersion', 'Scope')) `
        -TextColumns @('Name', 'OS', 'OU', 'VerifiedBy', 'Evidence', 'GpoDC', 'GpoErrors', 'SecureChannel', 'SecureChannelDC', 'Details', 'Verify', 'VerifyHint', 'Scope') -Path $files.Csv -Cfg $Cfg
    $html = Get-HtmlReport -ReportRows $ReportRows -StatusRows $StatusRows -ActionRows $ActionRows -Labels $Labels `
        -StatusTexts $StatusTexts -SubnetAlerts $SubnetAlerts -GpoBootPattern $GpoBootPattern -DcData $DcData -RetryStats $RetryStats -Now $Now -Cfg $Cfg -Scope $Scope -Started $Started -Lang $Lang `
        -SoftwareHtml $SoftwareHtml
    [System.IO.File]::WriteAllText($files.Html, $html, $utf8NoBom)

    Export-ReportCsv -Rows $ActionRows -Columns $script:ActionColumns `
        -TextColumns @('Name', 'OU', 'Evidence', 'Reason', 'Action', 'New', 'Verify', 'VerifyHint') -Path $files.ActionCsv -Cfg $Cfg
    $html = Get-HtmlActionReport -ActionRows $ActionRows -ReportRows $ReportRows -Cfg $Cfg -Labels $Labels -StatusTexts $StatusTexts -Scope $Scope -Started $Started `
        -ActionTexts $ActionTexts -VerifyHints $VerifyHints -VerifyFile (Split-Path -Leaf $files.VerifyPs1) -VerifyCsvName $files.VerifyCsvName `
        -SubnetAlerts $SubnetAlerts -GpoBootPattern $GpoBootPattern -DcData $DcData -Now $Now -Lang $Lang
    [System.IO.File]::WriteAllText($files.ActionHtml, $html, $utf8NoBom)

    # 2.0.0: Verify_<stamp>.ps1, UTF-8 with BOM (Windows PowerShell 5.1 reads the labels right).
    $verify = Get-VerifyScript -ActionRows $ActionRows -CleanupRows $CleanupRows -Cfg $Cfg -Labels $Labels -CsvName $files.VerifyCsvName
    [System.IO.File]::WriteAllText($files.VerifyPs1, $verify.Text, (New-Object System.Text.UTF8Encoding($true)))
    $files.VerifyGroups = $verify.Groups; $files.VerifyNames = $verify.Names; $files.VerifySkipped = $verify.Skipped

    Export-ReportCsv -Rows $CleanupRows -Columns $script:CleanupColumns `
        -TextColumns @('Name', 'Section', 'ManualReason', 'OS', 'OU', 'Description', 'Action') -Path $files.CleanupCsv -Cfg $Cfg

    return $files
}

function Send-HealthMail {
    param(
        [Parameter(Mandatory = $true)][object[]]$ReportRows,
        [Parameter(Mandatory = $true)][object[]]$Counts,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Files,
        [Parameter(Mandatory = $true)][string]$Scope,
        [Parameter(Mandatory = $true)]$Labels
    )

    if (-not $Cfg.SmtpServer) {
        Write-Log 'SmtpServer is empty, no mail sent.'
        return
    }

    $problems = @($ReportRows | Where-Object { $_.Status -ne 'OK' }).Count
    $mail = @{
        SmtpServer  = $Cfg.SmtpServer
        Port        = $Cfg.SmtpPort
        From        = $Cfg.MailFrom
        To          = @($Cfg.MailTo)
        Subject     = Format-LabelText -Text ([string]$Labels.MailSubject) -Values @([string]$Cfg.MailSubjectPrefix, [string]$ReportRows.Count, [string]$problems)
        Body        = '<p>{0}</p>{1}' -f [System.Net.WebUtility]::HtmlEncode($Scope), (Get-HtmlSummary -Counts $Counts -Cfg $Cfg -Labels $Labels)
        BodyAsHtml  = $true
        Encoding    = [System.Text.Encoding]::UTF8
        # The Action files go with the full report; the Cleanup list stays on disk.
        Attachments = @($Files.Csv, $Files.Html, $Files.ActionCsv, $Files.ActionHtml)
        UseSsl      = [bool]$Cfg.SmtpUseSsl
    }

    for ($attempt = 1; $attempt -le $Cfg.MailRetries; $attempt++) {
        try {
            Send-MailMessage @mail
            Write-Log "Mail sent to $(@($Cfg.MailTo).Count) recipients."
            return
        } catch {
            Write-Log "Mail attempt $attempt failed: $(Get-SingleLine $_.Exception.Message 200)" 'WARN'
            if ($attempt -lt $Cfg.MailRetries) { Start-Sleep -Seconds (5 * $attempt) }
        }
    }
    Write-Log 'Mail was not sent. The reports are still on disk.' 'ERROR'
}

function Test-PasswordAgeOff {
    # 2.0.0: machine password changes are disabled (Netlogon
    # DisablePasswordChange on the computer that runs the script, or a GPO in SYSVOL). Then the
    # age of the password proves nothing and only lastLogonTimestamp counts.
    param([Parameter(Mandatory = $true)]$Cfg)
    return ([bool]$Cfg.PasswordChangeDisabled)
}

function Test-NoAdContactAge {
    # The age rule for NO_AD_CONTACT: the password older than PwdDays, or, with password changes
    # disabled, no logon for more than PwdDays + LogonSyncDays (lastLogonTimestamp lags).
    # Adds the reason to the row and returns $true when the rule holds.
    param([Parameter(Mandatory = $true)]$Row, [Parameter(Mandatory = $true)]$Cfg)
    if (Test-PasswordAgeOff -Cfg $Cfg) {
        if (($null -ne $Row.DaysSinceLogon) -and ($Row.DaysSinceLogon -gt ([int]$Cfg.PwdDays + [int]$Cfg.LogonSyncDays))) {
            Add-ReasonDetail -Row $Row -Text ('No logon to the domain for {0} days (machine password changes are disabled)' -f $Row.DaysSinceLogon) -Keys @('LogonAge') -Values @([string]$Row.DaysSinceLogon)
            return $true
        }
        return $false
    }
    if (($null -ne $Row.DaysSincePwdSet) -and ($Row.DaysSincePwdSet -gt $Cfg.PwdDays)) {
        Add-ReasonDetail -Row $Row -Text ("Machine password is {0} days old" -f $Row.DaysSincePwdSet) -Keys @('PwdAge') -Values @([string]$Row.DaysSincePwdSet)
        return $true
    }
    return $false
}

function Get-MachinePasswordAgeDays {
    # The machine password age in days: the value resolved for this run (or set in config), or
    # the Windows default 30 when it is 0 (not resolved yet, for example in the tests).
    param([Parameter(Mandatory = $true)]$Cfg)
    $value = 0
    if ($null -ne $Cfg.MachinePasswordAgeDays) { $value = [int]$Cfg.MachinePasswordAgeDays }
    if ($value -gt 0) { return $value }
    return 30
}

function Resolve-HealthDomain {
    # 2.0.0: DomainFqdn empty in config = the domain of the computer that runs the script
    # (System.DirectoryServices, no module). Mock mode without a domain: mock.invalid. When the
    # domain cannot be read the run stops: guessing would query the wrong domain.
    param([Parameter(Mandatory = $true)]$Cfg, [switch]$Mock, [scriptblock]$Reader = $null)
    if ([string]$Cfg.DomainFqdn) {
        Write-Log ('Domain: {0} (from config).' -f $Cfg.DomainFqdn)
        return
    }
    if ($Mock) {
        $Cfg.DomainFqdn = 'mock.invalid'
        Write-Log 'Domain: mock.invalid (mock mode, DomainFqdn is empty).'
        return
    }
    $name = ''
    $why = ''
    try {
        if ($null -ne $Reader) { $name = [string](& $Reader) }
        else { $name = [string][System.DirectoryServices.ActiveDirectory.Domain]::GetComputerDomain().Name }
    } catch {
        $why = Get-SingleLine $_.Exception.Message 200
    }
    if ($name -notmatch '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$') {
        throw ('DomainFqdn is empty in config and the domain of this computer could not be read ({0}). Set DomainFqdn in config.psd1.' -f $(if ($why) { $why } else { 'not a domain member' }))
    }
    $Cfg.DomainFqdn = $name.ToLowerInvariant()
    Write-Log ('Domain: {0} (the domain of this computer; DomainFqdn is empty in config).' -f $Cfg.DomainFqdn)
}

function Get-GptMachinePasswordAge {
    # 2.0.0: the GPOs of the domain that set "Domain member: Maximum machine account password
    # age" or "Disable machine account password changes", from GptTmpl.inf in SYSVOL. Read only,
    # files only. Returns items Gpo (folder name), Age (days or $null), Disabled (bool or $null).
    # Root: only for the tests (a folder instead of \\domain\SYSVOL\domain\Policies).
    param([Parameter(Mandatory = $true)][string]$Domain, [int]$MaxGpos = 2000, [string]$Root = '')
    $root = if ($Root) { $Root } else { '\\{0}\SYSVOL\{0}\Policies' -f $Domain }
    $items = [System.Collections.Generic.List[object]]::new()
    $count = 0
    foreach ($folder in [System.IO.Directory]::EnumerateDirectories($root)) {
        $count++
        if ($count -gt $MaxGpos) { break }
        $file = [System.IO.Path]::Combine($folder, 'MACHINE\Microsoft\Windows NT\SecEdit\GptTmpl.inf')
        if (-not [System.IO.File]::Exists($file)) { continue }
        $text = [System.IO.File]::ReadAllText($file)
        $age = $null
        $disabled = $null
        $match = [regex]::Match($text, '(?im)^\s*MACHINE\\System\\CurrentControlSet\\Services\\Netlogon\\Parameters\\MaximumPasswordAge\s*=\s*4\s*,\s*(\d+)')
        if ($match.Success) { $age = [int]$match.Groups[1].Value }
        $match = [regex]::Match($text, '(?im)^\s*MACHINE\\System\\CurrentControlSet\\Services\\Netlogon\\Parameters\\DisablePasswordChange\s*=\s*4\s*,\s*(\d+)')
        if ($match.Success) { $disabled = ($match.Groups[1].Value -ne '0') }
        if (($null -ne $age) -or ($null -ne $disabled)) {
            $items.Add([pscustomobject]@{ Gpo = [System.IO.Path]::GetFileName($folder); Age = $age; Disabled = $disabled })
        }
    }
    return , $items.ToArray()
}

function Resolve-MachinePasswordAge {
    # 2.0.0: how often a domain member changes its machine password. This is NOT maxPwdAge of
    # the domain (that is the password policy of the users, often 90-180 days), but the Netlogon
    # setting "Domain member: Maximum machine account password age" (default 30 days), which a
    # GPO writes to HKLM\SYSTEM\CurrentControlSet\Services\Netlogon\Parameters\MaximumPasswordAge.
    # MachinePasswordAgeDays 0 in config: read it from the registry of this computer (a domain
    # member with the same policies); without a value: 30. A positive value is used as it is.
    # The GPOs in SYSVOL that set it are listed in the log (WARN when they disagree).
    # 2.0.0: DisablePasswordChange on this computer or in any GPO sets
    # PasswordChangeDisabled: no check by password age, only lastLogonTimestamp. It is read also
    # when the age comes from config. PwdDays 0 in config = machine password age + 5.
    # Mock mode: the optional "MachinePassword" object of the mock file (MaximumPasswordAge,
    # DisablePasswordChange, Gpos) stands for the registry and SYSVOL.
    param(
        [Parameter(Mandatory = $true)]$Cfg,
        [switch]$Mock,
        [AllowEmptyString()][string]$MockFile = '',
        [scriptblock]$RegistryReader = $null,
        [scriptblock]$GpoReader = $null
    )
    if ($Mock -and ($null -eq $RegistryReader)) {
        $mockPolicy = $null
        if ($MockFile -and (Test-Path -LiteralPath $MockFile -PathType Leaf)) {
            $parsed = Get-Content -LiteralPath $MockFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $parsed.PSObject.Properties['MachinePassword']) { $mockPolicy = $parsed.MachinePassword }
        }
        $RegistryReader = { [pscustomobject]@{} }.GetNewClosure()
        $GpoReader = { @() }.GetNewClosure()
        if ($null -ne $mockPolicy) {
            $values = [pscustomobject]@{}
            foreach ($name in 'MaximumPasswordAge', 'DisablePasswordChange') {
                if ($null -ne $mockPolicy.PSObject.Properties[$name]) { $values | Add-Member -NotePropertyName $name -NotePropertyValue $mockPolicy.$name }
            }
            $gpos = @()
            if ($null -ne $mockPolicy.PSObject.Properties['Gpos']) {
                $gpos = @($mockPolicy.Gpos | ForEach-Object { [pscustomobject]@{ Gpo = [string]$_.Gpo; Age = $(if ($null -ne $_.PSObject.Properties['Age']) { $_.Age } else { $null }); Disabled = $(if ($null -ne $_.PSObject.Properties['Disabled']) { [bool]$_.Disabled } else { $null }) } })
            }
            $RegistryReader = { $values }.GetNewClosure()
            $GpoReader = { $gpos }.GetNewClosure()
        }
        Write-Log ('Machine password policy: mock mode, {0}.' -f $(if ($null -ne $mockPolicy) { 'from MachinePassword in the mock file' } else { 'Windows defaults' }))
    }

    $age = $null
    $disabledHere = $false
    try {
        $values = if ($null -ne $RegistryReader) { & $RegistryReader } else {
            Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon\Parameters' -ErrorAction Stop
        }
        if (($null -ne $values) -and ($null -ne $values.PSObject.Properties['MaximumPasswordAge']) -and ([string]$values.MaximumPasswordAge -match '^\d+$')) {
            $age = [int]$values.MaximumPasswordAge
        }
        if (($null -ne $values) -and ($null -ne $values.PSObject.Properties['DisablePasswordChange'])) { $disabledHere = ([string]$values.DisablePasswordChange -ne '0') }
    } catch {
        Write-Log "Machine password age: the Netlogon registry of this computer could not be read ($(Get-SingleLine $_.Exception.Message 200))." 'WARN'
    }

    $configured = [int]$Cfg.MachinePasswordAgeDays
    if ($configured -gt 0) {
        Write-Log ('Machine password age: {0} days (from config MachinePasswordAgeDays).' -f $configured)
    } elseif (($null -ne $age) -and ($age -ge 1) -and ($age -le 999)) {
        $Cfg.MachinePasswordAgeDays = $age
        Write-Log ('Machine password age: {0} days (Netlogon MaximumPasswordAge on this computer, set by policy).' -f $age)
    } else {
        $Cfg.MachinePasswordAgeDays = 30
        $note = if ($null -ne $age) { "MaximumPasswordAge $age on this computer is outside 1-999" } else { 'no MaximumPasswordAge on this computer' }
        Write-Log ('Machine password age: 30 days (Windows default; {0}).' -f $note)
    }

    $disabledGpos = @()
    try {
        $gpos = if ($null -ne $GpoReader) { @(& $GpoReader) } else { Get-GptMachinePasswordAge -Domain ([string]$Cfg.DomainFqdn) }
        if (@($gpos).Count -eq 0) {
            Write-Log 'Machine password age: no GPO in SYSVOL sets it.'
        } else {
            $list = (@($gpos | ForEach-Object { '{0} age {1}{2}' -f $_.Gpo, $(if ($null -ne $_.Age) { $_.Age } else { '-' }), $(if ($_.Disabled) { ', changes disabled' } else { '' }) }) -join '; ')
            Write-Log ('Machine password age: GPOs in SYSVOL that set it: {0}.' -f (Get-SingleLine $list 1000))
            $disabledGpos = @($gpos | Where-Object { $_.Disabled })
            $other = @($gpos | Where-Object { ($null -ne $_.Age) -and ($_.Age -ne [int]$Cfg.MachinePasswordAgeDays) })
            if ($other.Count -gt 0) {
                Write-Log ('Machine password age: {0} GPO(s) set another age; machines under them may be judged wrongly. Check the GPO links, or set MachinePasswordAgeDays in config.' -f $other.Count) 'WARN'
            }
        }
    } catch {
        Write-Log "Machine password age: SYSVOL could not be read ($(Get-SingleLine $_.Exception.Message 200)); only this computer's value is used." 'WARN'
    }

    $Cfg.PasswordChangeDisabled = ($disabledHere -or ($disabledGpos.Count -gt 0))
    if ($Cfg.PasswordChangeDisabled) {
        $where = @()
        if ($disabledHere) { $where += 'DisablePasswordChange on this computer' }
        if ($disabledGpos.Count -gt 0) { $where += ('GPO ' + (@($disabledGpos | ForEach-Object { $_.Gpo }) -join ', ')) }
        Write-Log ('Machine password changes are disabled ({0}): checks by password age are off; NO_AD_CONTACT and Cleanup use only lastLogonTimestamp (with LogonSyncDays {1}).' -f (Get-SingleLine ($where -join '; ') 500), $Cfg.LogonSyncDays) 'WARN'
    }

    if ([int]$Cfg.PwdDays -eq 0) {
        $Cfg.PwdDays = [int]$Cfg.MachinePasswordAgeDays + 5
        Write-Log ('PwdDays: {0} (automatic: machine password age {1} + 5).' -f $Cfg.PwdDays, $Cfg.MachinePasswordAgeDays)
    } else {
        Write-Log ('PwdDays: {0} (from config).' -f $Cfg.PwdDays)
        if ([int]$Cfg.PwdDays -le [int]$Cfg.MachinePasswordAgeDays) {
            Write-Log ('PwdDays ({0}) is not above the machine password age ({1}): healthy machines will look like NO_AD_CONTACT. Set PwdDays to at least {2}, or to 0 (automatic).' -f $Cfg.PwdDays, $Cfg.MachinePasswordAgeDays, ([int]$Cfg.MachinePasswordAgeDays + 5)) 'WARN'
        }
    }
}

function ConvertFrom-MaxPwdAge {
    # 2.0.2: maxPwdAge of the domain (a negative interval in 100 ns) in days. 0 or the smallest
    # Int64 is "never expires": -1. Anything else that is not a whole day count from 1 to 36500
    # is $null (not read; fail closed, the line then leaves the users out).
    param([AllowNull()]$Value)
    if ($null -eq $Value) { return $null }
    $ticks = [int64]0
    if (-not [int64]::TryParse([string]$Value, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$ticks)) { return $null }
    if (($ticks -eq 0) -or ($ticks -eq [int64]::MinValue)) { return -1 }
    if ($ticks -gt 0) { return $null }
    $days = [math]::Floor((-1.0 * $ticks) / 864000000000.0)
    if (($days -lt 1) -or ($days -gt 36500)) { return $null }
    return [int]$days
}

function Resolve-UserMaxPwdAge {
    # 2.0.2: maxPwdAge from the root of the domain, ONE read-only LDAP query for the
    # whole run (base scope, one attribute), only for the "Password policies" line of the HTML
    # reports: the tool does not check user passwords. Sets $Cfg.UserMaxPwdAgeDays (days, -1 =
    # no expiry, $null = not read). A failure is a WARN and the run goes on.
    # Mock mode: the optional "UserMaxPwdAgeDays" of the mock file, no LDAP.
    param(
        [Parameter(Mandatory = $true)]$Cfg,
        [AllowEmptyString()][string]$Server = '',
        [switch]$Mock,
        [AllowEmptyString()][string]$MockFile = '',
        [scriptblock]$Reader = $null
    )
    $Cfg.UserMaxPwdAgeDays = $null
    if ($Mock) {
        $value = $null
        if ($MockFile -and (Test-Path -LiteralPath $MockFile -PathType Leaf)) {
            $parsed = Get-Content -LiteralPath $MockFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $parsed.PSObject.Properties['UserMaxPwdAgeDays']) { $value = $parsed.UserMaxPwdAgeDays }
        }
        if (($null -ne $value) -and ("$value" -match '^-?\d{1,5}$') -and (([int]$value -eq -1) -or (([int]$value -ge 1) -and ([int]$value -le 36500)))) {
            $Cfg.UserMaxPwdAgeDays = [int]$value
            Write-Log ('User password policy: maxPwdAge {0} (mock file), for information only.' -f $(if ([int]$value -lt 0) { 'never expires' } else { "$value days" }))
        } else {
            Write-Log 'User password policy: not in the mock file, the HTML line leaves it out.'
        }
        return
    }
    try {
        $raw = $null
        if ($null -ne $Reader) {
            $raw = & $Reader
        } else {
            if ($Server -notmatch '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$') { throw 'the domain controller name is not a valid DNS name' }
            $domainDn = Get-DomainDn -Fqdn $Cfg.DomainFqdn
            $entry = $null
            $searcher = $null
            try {
                $entry = New-AdDirectoryEntry -Path ('LDAP://' + $Server + '/' + $domainDn.Replace('/', '\/'))
                $searcher = [System.DirectoryServices.DirectorySearcher]::new($entry)
                $searcher.Filter = '(objectClass=domainDNS)'
                $searcher.SearchScope = [System.DirectoryServices.SearchScope]::Base
                $searcher.CacheResults = $false
                [void]$searcher.PropertiesToLoad.Add('maxPwdAge')
                $result = $searcher.FindOne()
                if (($null -ne $result) -and ($result.Properties['maxpwdage'].Count -gt 0)) { $raw = $result.Properties['maxpwdage'][0] }
            } finally {
                if ($null -ne $searcher) { $searcher.Dispose() }
                if ($null -ne $entry) { $entry.PSBase.Dispose() }
            }
        }
        $days = ConvertFrom-MaxPwdAge -Value $raw
        if ($null -eq $days) {
            Write-Log 'User password policy: maxPwdAge of the domain not readable, the HTML line leaves it out.' 'WARN'
            return
        }
        $Cfg.UserMaxPwdAgeDays = $days
        Write-Log ('User password policy: maxPwdAge {0} (domain root, 1 LDAP query), for information only.' -f $(if ($days -lt 0) { 'never expires' } else { "$days days" }))
    } catch {
        Write-Log "User password policy: maxPwdAge of the domain not read ($(Get-SingleLine $_.Exception.Message 200)); the HTML line leaves it out." 'WARN'
    }
}

# --- 2.2.0: installed software (-Inventory, -FindSoftware, -SoftwareOnly, Software-Denylist.txt) ---
# The software is read in the remote session of the check (the remote block, SoftwareMode), from
# the Uninstall keys of the registry only. The name of the denylist is fixed (next to the script,
# edited by the client); the limits below protect the run from a huge input. They are not in
# config.psd1, so a work copy keeps its config without new keys.
$script:SoftwareDenylistFile = 'Software-Denylist.txt'
$script:SoftwareMaxPerMachine = 5000
$script:SoftwareMaxSearches = 50
$script:SoftwareMaxDenyEntries = 500
# CSV columns are technical and English in every language.
$script:SoftwareColumns = @('Computer', 'Program', 'Version', 'Publisher', 'InstallDate', 'Scope', 'InstallLocation')
# 2.2.1: two more columns follow in the FindSoftware CSV, the result and the reason; their names
# and values are in the language of the report (ColSwResult, ColReason).
$script:FindSoftwareColumns = @('Search', 'Computer', 'Program', 'Version', 'Scope')
# Why a machine was not checked; each key has the label SwSkip<Key> in actions.json.
# 2.2.1: Partial is a machine read only in part: what was found there counts, but a program that
# was not found is "not checked", never "missing".
$script:SoftwareSkipKeys = @('Dead', 'NoDns', 'Offline', 'NoWinRm', 'Failed', 'OtherHost', 'ReadError', 'Partial', 'Kerberos')
# 2.2.1: a longer list of missing machines is closed in the HTML and opens with a click.
$script:SoftwareMissingOpenMax = 50

function Get-SoftwareMessage {
    # 2.2.0: a stop for a person about the software parameters, in Bulgarian and English (this file
    # is ASCII, so the Bulgarian words are \u escapes), like Get-ActionTextsMessage.
    param(
        [Parameter(Mandatory = $true)][ValidateSet('OnlyAlone', 'Search', 'Denylist')][string]$Kind,
        [AllowEmptyString()][string]$Detail = ''
    )
    $text = switch ($Kind) {
        'OnlyAlone' {
            # "-SoftwareOnly works only together with -Inventory or -FindSoftware"
            [regex]::Unescape('-SoftwareOnly \u0440\u0430\u0431\u043e\u0442\u0438 \u0441\u0430\u043c\u043e \u0437\u0430\u0435\u0434\u043d\u043e \u0441 -Inventory \u0438\u043b\u0438 -FindSoftware') +
                ' / -SoftwareOnly works only together with -Inventory or -FindSoftware'
        }
        'Search' {
            # "Invalid software search name"
            [regex]::Unescape('\u041d\u0435\u0432\u0430\u043b\u0438\u0434\u043d\u043e \u0438\u043c\u0435 \u0437\u0430 \u0442\u044a\u0440\u0441\u0435\u043d\u0435 \u043d\u0430 \u0441\u043e\u0444\u0442\u0443\u0435\u0440') +
                ' / Invalid software search name'
        }
        'Denylist' {
            # "The list of software that is not allowed is broken"
            [regex]::Unescape('\u0421\u043f\u0438\u0441\u044a\u043a\u044a\u0442 \u0441 \u043d\u0435\u0440\u0430\u0437\u0440\u0435\u0448\u0435\u043d \u0441\u043e\u0444\u0442\u0443\u0435\u0440 \u0435 \u043f\u043e\u0432\u0440\u0435\u0434\u0435\u043d') +
                ' / The list of software that is not allowed is broken'
        }
    }
    if ($Detail) { $text = $text + ': ' + $Detail }
    return $text
}

function Test-SoftwareParameters {
    # 2.2.0: -SoftwareOnly alone has nothing to read. Checked first, before the config and the log.
    param([switch]$Inventory, [AllowNull()][string[]]$FindSoftware, [switch]$SoftwareOnly)
    $finds = @($FindSoftware | Where-Object { $null -ne $_ })
    if ($SoftwareOnly -and (-not $Inventory) -and ($finds.Count -eq 0)) {
        throw (Get-SoftwareMessage -Kind OnlyAlone)
    }
}

function ConvertTo-SoftwareSearch {
    # 2.2.0: one search text (a value of -FindSoftware or a line of the denylist). * is the only
    # wildcard; without * the program name only has to contain the text; case does not matter.
    # Like: the -like pattern for the filter on the machine ([, ] and ? are literal there).
    # Pattern: the same pattern here, where every match is checked again (the source of truth).
    param([AllowNull()][string]$Text, [Parameter(Mandatory = $true)][string]$Where)
    $value = if ($null -eq $Text) { '' } else { $Text.Trim() }
    if (($value.Length -lt 2) -or ($value.Length -gt 100)) { throw ('{0} must have 2 to 100 characters: [{1}]' -f $Where, (Get-SingleLine $value 100)) }
    if ($value -match '[\x00-\x1F\x7F`]') { throw ('{0} must not hold control characters or a backtick: [{1}]' -f $Where, (Get-SingleLine $value 100)) }
    if ($value -match '^[''"]|[''"]$') {
        throw ('{0} must not start or end with a quote (through Start-ADComputerHealth.cmd give one name without quotes): [{1}]' -f $Where, $value)
    }
    if (($value -replace '\*', '').Length -lt 2) { throw ('{0} must have at least 2 characters besides *: [{1}]' -f $Where, $value) }
    $escaped = $value.Replace('[', '`[').Replace(']', '`]').Replace('?', '`?')
    $like = if ($value.Contains('*')) { $escaped } else { '*' + $escaped + '*' }
    return [pscustomobject]@{
        Text    = $value
        Like    = $like
        Pattern = [System.Management.Automation.WildcardPattern]::new($like, [System.Management.Automation.WildcardOptions]::IgnoreCase)
    }
}

function Get-SoftwareSearches {
    # 2.2.0: the values of -FindSoftware, checked, without repeats (case does not matter).
    param([AllowNull()][string[]]$Texts)
    $list = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($text in @($Texts)) {
        if ($null -eq $text) { continue }
        try {
            $search = ConvertTo-SoftwareSearch -Text $text -Where '-FindSoftware'
        } catch {
            throw (Get-SoftwareMessage -Kind Search -Detail $_.Exception.Message)
        }
        if ($seen.Add($search.Text)) { $list.Add($search) }
    }
    if ($list.Count -gt $script:SoftwareMaxSearches) {
        throw (Get-SoftwareMessage -Kind Search -Detail ('at most {0} names in -FindSoftware' -f $script:SoftwareMaxSearches))
    }
    return , $list.ToArray()
}

function Import-SoftwareDenylist {
    # 2.2.0: Software-Denylist.txt next to the script, edited by the client: one entry per line
    # (a part of the program name, * as a wildcard), # starts a note. No file: $null. A broken file
    # stops the run (fail closed): larger than 64 KB, not UTF-8, a bad line, too many entries.
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $entries = [System.Collections.Generic.List[object]]::new()
    try {
        if ((Get-Item -LiteralPath $Path).Length -gt 65536) { throw 'the file is larger than 64 KB.' }
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $offset = 0
        if (($bytes.Length -ge 3) -and ($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) { $offset = 3 }
        try {
            $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes, $offset, $bytes.Length - $offset)
        } catch {
            throw 'the file is not UTF-8 (save it as UTF-8 in Notepad).'
        }
        $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        $lineNumber = 0
        foreach ($line in ($text -split "`r?`n")) {
            $lineNumber++
            $value = $line
            $note = $value.IndexOf('#')
            if ($note -ge 0) { $value = $value.Substring(0, $note) }
            $value = $value.Trim()
            if (-not $value) { continue }
            $entry = ConvertTo-SoftwareSearch -Text $value -Where ('line {0}' -f $lineNumber)
            if ($seen.Add($entry.Text)) { $entries.Add($entry) }
        }
        if ($entries.Count -gt $script:SoftwareMaxDenyEntries) { throw ('more than {0} entries.' -f $script:SoftwareMaxDenyEntries) }
    } catch {
        throw (Get-SoftwareMessage -Kind Denylist -Detail ('{0} | {1}' -f $Path, $_.Exception.Message))
    }
    return [pscustomobject]@{ Path = $Path; Entries = $entries.ToArray() }
}

function New-SoftwareRun {
    # 2.2.0: what this run reads and reports about the software; $null when nothing is asked.
    # Mode 1 (-Inventory): every program comes back. Mode 2 (only -FindSoftware): the machine sends
    # back only the names that match a search or a denylist entry (Like), so a search over the
    # whole domain does not carry every program; the matches are checked again here.
    param(
        [switch]$Inventory,
        [AllowNull()][string[]]$FindSoftware,
        [switch]$SoftwareOnly,
        [Parameter(Mandatory = $true)][string]$Root
    )
    Test-SoftwareParameters -Inventory:$Inventory -FindSoftware $FindSoftware -SoftwareOnly:$SoftwareOnly
    $searches = Get-SoftwareSearches -Texts $FindSoftware
    if ((-not $Inventory) -and ($searches.Count -eq 0)) { return $null }
    $deny = Import-SoftwareDenylist -Path (Join-Path $Root $script:SoftwareDenylistFile)
    $like = [System.Collections.Generic.List[string]]::new()
    if (-not $Inventory) {
        $items = @($searches)
        if ($null -ne $deny) { $items += @($deny.Entries) }
        foreach ($item in $items) { if (-not $like.Contains($item.Like)) { $like.Add($item.Like) } }
    }
    return [pscustomobject]@{
        Inventory    = [bool]$Inventory
        Searches     = $searches
        Deny         = $deny
        SoftwareOnly = [bool]$SoftwareOnly
        Mode         = $(if ($Inventory) { 1 } else { 2 })
        Like         = [string[]]$like.ToArray()
        Max          = $script:SoftwareMaxPerMachine
    }
}

function ConvertFrom-SoftwareText {
    # 2.2.0: the flat text of the remote block -> records. It is data from the machine: every
    # field is checked again here (control characters, length); a record of another shape is
    # skipped and counted in Bad. InstallDate yyyyMMdd becomes yyyy-MM-dd, other forms stay.
    # Scope: Machine, or User (<account>). Called once per machine, no function call per record.
    param([AllowNull()][string]$Text)
    $records = [System.Collections.Generic.List[object]]::new()
    $bad = 0
    if ($Text) {
        $control = [regex]'[\x00-\x1F\x7F]+'
        $limits = @(1, 256, 256, 64, 256, 32, 260)
        foreach ($line in $Text.Split([char]0x1E)) {
            $fields = $line.Split([char]0x1F)
            if (($fields.Length -ne 7) -or (($fields[0] -cne 'M') -and ($fields[0] -cne 'U'))) { $bad++; continue }
            for ($i = 1; $i -lt 7; $i++) {
                $value = $control.Replace($fields[$i], ' ').Trim()
                if ($value.Length -gt $limits[$i]) { $value = $value.Substring(0, $limits[$i]) }
                $fields[$i] = $value
            }
            if (-not $fields[2]) { $bad++; continue }
            $date = $fields[5]
            $parsed = [datetime]::MinValue
            if (($date -match '^\d{8}$') -and [datetime]::TryParseExact($date, 'yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
                $date = $parsed.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
            }
            $scope = 'Machine'
            if ($fields[0] -ceq 'U') { $scope = if ($fields[1]) { 'User (' + $fields[1] + ')' } else { 'User' } }
            $records.Add([pscustomobject]@{
                Program = $fields[2]; Version = $fields[3]; Publisher = $fields[4]; InstallDate = $date; Scope = $scope; InstallLocation = $fields[6]
            })
        }
    }
    return [pscustomobject]@{ Records = $records.ToArray(); Bad = $bad }
}

function Set-SoftwareOutcome {
    # 2.2.0: the software part of one remote outcome (the first pass, or the second try when there
    # was one). Only an answer from the machine itself counts: WinRM with another name is another
    # machine, whose programs must not be listed under this name (fail closed).
    param([Parameter(Mandatory = $true)]$Row, [AllowNull()]$Outcome)
    if (($null -eq $Outcome) -or ($Outcome.Kind -ne 'Data') -or ($null -eq $Outcome.Data)) {
        # 2.2.1: 0x80090322 on the first pass had no second try; the reason says so.
        $Row._SwState = if ((-not $Row._WinRmRetried) -and (Test-KerberosPrincipal -Outcome $Outcome)) { 'Kerberos' } else { 'Failed' }
        return
    }
    $data = $Outcome.Data
    if (-not (Test-SameHost -Row $Row -HostName ([string]$data.Hostname))) {
        $Row._SwState = 'OtherHost'
        return
    }
    if ($null -ne $data.PSObject.Properties['SoftwareMs']) { $Row._SwMs = [long]$data.SoftwareMs }
    if ($null -eq $data.PSObject.Properties['SoftwareRead']) {
        $Row._SwState = 'ReadError'
        $Row._SwError = 'no software in the answer of the machine'
        return
    }
    if ([string]$data.SoftwareError -or (-not [bool]$data.SoftwareRead)) {
        $Row._SwState = 'ReadError'
        $Row._SwError = Get-SingleLine $(if ([string]$data.SoftwareError) { $data.SoftwareError } else { 'not read' }) 300
        return
    }
    $Row._SwState = 'Read'
    $Row._SwText = [string]$data.SoftwareText
    $Row._SwTotal = [int]$data.SoftwareTotal
    $Row._SwNotes = Get-SingleLine $data.SoftwareNotes 300
    $Row._SwTruncated = [bool]$data.SoftwareTruncated
}

function Set-SoftwareSkipped {
    # 2.2.0: the machines that never reached the remote stage get the reason why their software
    # was not read, from the facts of the earlier stages. "Not checked" is never "not installed".
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows)
    foreach ($row in $Rows) {
        if ($row._SwState) { continue }
        $net = $row._Net
        $row._SwState = if ($row._Dead) { 'Dead' }
            elseif ($row._Proofs.Contains('ScriptHost')) { 'OtherHost' }
            elseif ($null -eq $net) { 'Failed' }
            elseif (-not $net.Resolved) { 'NoDns' }
            elseif ($net.Port) { 'Failed' }
            elseif ($net.Ping) { 'NoWinRm' }
            else { 'Offline' }
    }
}

function Add-MockSoftware {
    # 2.2.0, mock mode: the software of a Data outcome comes from the same filter as on a real
    # machine: the remote block runs here with the entries of the mock file instead of the
    # registry (SoftwareOnly, so it reads nothing else). Returns a copy; the mock stays as it is.
    param([AllowNull()]$Outcome, [Parameter(Mandatory = $true)]$Software)
    if (($null -eq $Outcome) -or ($Outcome.Kind -ne 'Data') -or ($null -eq $Outcome.Data)) { return $Outcome }
    $data = $Outcome.Data.PSObject.Copy()
    $entries = @()
    if ($null -ne $data.PSObject.Properties['MockSoftware']) { $entries = @($data.MockSoftware) }
    $read = & $script:RemoteCheck '' @() @() @() 0 0 '' 0 0 '' 0 @() 0 ([int]$Software.Mode) ([string[]]@($Software.Like)) $true ([int]$Software.Max) $entries
    foreach ($name in 'SoftwareRead', 'SoftwareText', 'SoftwareError', 'SoftwareNotes', 'SoftwareCount', 'SoftwareTotal', 'SoftwareTruncated', 'SoftwareMs') {
        $data | Add-Member -NotePropertyName $name -NotePropertyValue $read.$name -Force
    }
    if (($null -ne $data.PSObject.Properties['MockSoftwareError']) -and [string]$data.MockSoftwareError) {
        $data.SoftwareRead = $false
        $data.SoftwareText = ''
        $data.SoftwareError = [string]$data.MockSoftwareError
    }
    if (($null -ne $data.PSObject.Properties['MockSoftwareNotes']) -and [string]$data.MockSoftwareNotes) { $data.SoftwareNotes = [string]$data.MockSoftwareNotes }
    $copy = $Outcome.PSObject.Copy()
    $copy.Data = $data
    return $copy
}

function Get-SoftwarePartialText {
    # 2.2.1: why the software of a machine that answered was not read in full, or empty when it
    # was: a registry key could not be read, the list was cut at the limit, or records came back
    # in a wrong form. On such a machine a program that was not found may still be there.
    param([Parameter(Mandatory = $true)]$Row, [int]$Bad, [int]$Max)
    $parts = [System.Collections.Generic.List[string]]::new()
    if ($Row._SwNotes) { $parts.Add([string]$Row._SwNotes) }
    if ($Row._SwTruncated) { $parts.Add(('more than {0} programs, the list is cut' -f $Max)) }
    if ($Bad -gt 0) { $parts.Add(('{0} records in a wrong form' -f $Bad)) }
    return ($parts.ToArray() -join '; ')
}

function Get-SoftwareSummary {
    # 2.2.0: one pass over the machines, by name. Writes the inventory CSV as a stream (it may have
    # a million rows), matches the searches and the denylist, counts. UTF-8 with BOM, the delimiter
    # of the config, every field quoted, text that starts with = + - @ gets an apostrophe (formula).
    # 2.2.1: for every search each machine is in exactly one group: Machines (found), Missing (read
    # in full and the program is not there) or NotChecked (not read, or read only in part and not
    # found in what was read).
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory = $true)]$Software,
        [AllowEmptyString()][string]$InventoryPath = '',
        [Parameter(Mandatory = $true)]$Cfg
    )
    $result = [pscustomobject]@{
        Checked = 0; Programs = 0; Seen = 0; Bad = 0; Ms = [long]0; MaxMs = [long]0; MaxName = ''
        NotChecked = [System.Collections.Generic.List[object]]::new()
        Partial = [System.Collections.Generic.List[object]]::new()
        Truncated = [System.Collections.Generic.List[string]]::new()
        Notes = [System.Collections.Generic.List[object]]::new()
        Find = [System.Collections.Generic.List[object]]::new()
        Deny = [System.Collections.Generic.List[object]]::new()
        InventoryPath = $InventoryPath
    }
    foreach ($search in @($Software.Searches)) {
        $result.Find.Add([pscustomobject]@{ Search = $search; Machines = [System.Collections.Generic.List[string]]::new(); Missing = [System.Collections.Generic.List[string]]::new(); NotChecked = [System.Collections.Generic.List[object]]::new(); Seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase); Hits = [System.Collections.Generic.List[object]]::new() })
    }
    if ($null -ne $Software.Deny) {
        foreach ($entry in @($Software.Deny.Entries)) {
            $result.Deny.Add([pscustomobject]@{
                Entry = $entry; Machines = [System.Collections.Generic.List[string]]::new()
                Seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                Programs = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            })
        }
    }
    $delimiter = [string][char]$Cfg.CsvDelimiter
    $writer = $null
    try {
        if ($InventoryPath) {
            $writer = [System.IO.StreamWriter]::new($InventoryPath, $false, [System.Text.UTF8Encoding]::new($true))
            $writer.Write((@($script:SoftwareColumns | ForEach-Object { '"' + $_ + '"' }) -join $delimiter) + "`r`n")
        }
        $line = [System.Text.StringBuilder]::new()
        foreach ($row in @($Rows | Sort-Object -Property Name)) {
            if ($row._SwState -ne 'Read') {
                # A state without a label would leave the reason empty (it does not happen).
                $key = if ($script:SoftwareSkipKeys -contains [string]$row._SwState) { [string]$row._SwState } else { 'Failed' }
                $item = [pscustomobject]@{ Name = [string]$row.Name; Key = $key; Error = [string]$row._SwError }
                $result.NotChecked.Add($item)
                foreach ($find in $result.Find) { $find.NotChecked.Add($item) }
                continue
            }
            $result.Checked++
            $result.Ms += [long]$row._SwMs
            if ([long]$row._SwMs -gt $result.MaxMs) { $result.MaxMs = [long]$row._SwMs; $result.MaxName = [string]$row.Name }
            $result.Seen += [int]$row._SwTotal
            if ($row._SwTruncated) { $result.Truncated.Add([string]$row.Name) }
            if ($row._SwNotes) { $result.Notes.Add([pscustomobject]@{ Name = [string]$row.Name; Text = [string]$row._SwNotes }) }
            $parsed = ConvertFrom-SoftwareText -Text $row._SwText
            $result.Bad += $parsed.Bad
            $name = [string]$row.Name
            foreach ($record in $parsed.Records) {
                $result.Programs++
                if ($null -ne $writer) {
                    [void]$line.Clear()
                    $first = $true
                    foreach ($value in @($name, $record.Program, $record.Version, $record.Publisher, $record.InstallDate, $record.Scope, $record.InstallLocation)) {
                        if (-not $first) { [void]$line.Append($delimiter) }
                        $first = $false
                        $text = [string]$value
                        if ($text -match '^[=+\-@]') { $text = "'" + $text }
                        [void]$line.Append('"').Append($text.Replace('"', '""')).Append('"')
                    }
                    [void]$line.Append("`r`n")
                    $writer.Write($line.ToString())
                }
                foreach ($find in $result.Find) {
                    if (-not $find.Search.Pattern.IsMatch($record.Program)) { continue }
                    $find.Hits.Add([pscustomobject]@{ Search = $find.Search.Text; Computer = $name; Program = $record.Program; Version = $record.Version; Scope = $record.Scope })
                    if ($find.Seen.Add($name)) { $find.Machines.Add($name) }
                }
                foreach ($deny in $result.Deny) {
                    if (-not $deny.Entry.Pattern.IsMatch($record.Program)) { continue }
                    [void]$deny.Programs.Add($record.Program)
                    if ($deny.Seen.Add($name)) { $deny.Machines.Add($name) }
                }
            }
            # 2.2.1: a program that was not found is missing only when everything was read.
            $partialText = Get-SoftwarePartialText -Row $row -Bad $parsed.Bad -Max ([int]$Software.Max)
            $item = $null
            if ($partialText) {
                $item = [pscustomobject]@{ Name = $name; Key = 'Partial'; Error = $partialText }
                $result.Partial.Add($item)
            }
            foreach ($find in $result.Find) {
                if ($find.Seen.Contains($name)) { continue }
                if ($null -ne $item) { $find.NotChecked.Add($item) } else { $find.Missing.Add($name) }
            }
        }
    } finally {
        if ($null -ne $writer) { $writer.Dispose() }
    }
    return $result
}

function Get-SoftwareFindRows {
    # 2.2.1: the rows of the FindSoftware CSV. For every search, in the order of the searches: a row
    # per found program, then a row per machine where it is missing, then a row per machine that was
    # not checked, with the reason (and the error text from the machine when there is one).
    param([Parameter(Mandatory = $true)]$Summary, [Parameter(Mandatory = $true)]$Labels)
    $resultColumn = [string]$Labels.ColSwResult
    $reasonColumn = [string]$Labels.ColReason
    $rows = [System.Collections.Generic.List[object]]::new()
    $add = {
        param($Search, $Computer, $Program, $Version, $Scope, $Result, $Reason)
        $rows.Add([pscustomobject][ordered]@{ Search = $Search; Computer = $Computer; Program = $Program; Version = $Version; Scope = $Scope; $resultColumn = $Result; $reasonColumn = $Reason })
    }
    foreach ($find in $Summary.Find) {
        $search = [string]$find.Search.Text
        foreach ($hit in $find.Hits) { & $add $search $hit.Computer $hit.Program $hit.Version $hit.Scope ([string]$Labels.SwResultFound) '' }
        foreach ($name in $find.Missing) { & $add $search $name '' '' '' ([string]$Labels.SwResultMissing) '' }
        foreach ($item in $find.NotChecked) {
            $reason = [string]$Labels[('SwSkip' + $item.Key)]
            if ($item.Error) { $reason = $reason + ': ' + $item.Error }
            & $add $search $item.Name '' '' '' ([string]$Labels.SwResultNotChecked) $reason
        }
    }
    return , $rows.ToArray()
}

function Write-SoftwareFiles {
    # 2.2.0: Software_<stamp>.csv (-Inventory) and FindSoftware_<stamp>.csv (-FindSoftware), with
    # _MOCK in mock mode like the other reports. Returns the summary of Get-SoftwareSummary.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory = $true)]$Software,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Stamp,
        [Parameter(Mandatory = $true)]$Labels,
        [switch]$Mock
    )
    $tag = if ($Mock) { '_MOCK' } else { '' }
    $inventoryPath = ''
    if ($Software.Inventory) { $inventoryPath = Join-Path $Directory ('Software{0}_{1}.csv' -f $tag, $Stamp) }
    $summary = Get-SoftwareSummary -Rows $Rows -Software $Software -InventoryPath $inventoryPath -Cfg $Cfg
    $summary | Add-Member -NotePropertyName FindPath -NotePropertyValue ''
    if (@($Software.Searches).Count -gt 0) {
        $summary.FindPath = Join-Path $Directory ('FindSoftware{0}_{1}.csv' -f $tag, $Stamp)
        $columns = @($script:FindSoftwareColumns) + @([string]$Labels.ColSwResult, [string]$Labels.ColReason)
        Export-ReportCsv -Rows (Get-SoftwareFindRows -Summary $summary -Labels $Labels) -Columns $columns -TextColumns $columns -Path $summary.FindPath -Cfg $Cfg
    }
    return $summary
}

function Write-SoftwareLog {
    # 2.2.0: the software part of the log, in English like the rest of it: what was asked, how many
    # machines were read and not checked (by reason), the programs, the found machines, and how
    # long the reading took on the machines in total (point 7 of the task).
    param([Parameter(Mandatory = $true)]$Summary, [Parameter(Mandatory = $true)]$Software, [Parameter(Mandatory = $true)]$Cfg)
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $byKey = @{}
    foreach ($item in $Summary.NotChecked) { $byKey[$item.Key] = 1 + [int]$byKey[$item.Key] }
    $keysText = @($script:SoftwareSkipKeys | Where-Object { $byKey.ContainsKey($_) } | ForEach-Object { '{0} {1}' -f $_, $byKey[$_] }) -join ', '
    if (-not $keysText) { $keysText = 'none' }
    $partText = if ($Summary.Partial.Count -gt 0) { ' ({0} of them only in part)' -f $Summary.Partial.Count } else { '' }
    Write-Log ('Software: read on {0} machines{1}; not checked {2} ({3}).' -f $Summary.Checked, $partText, $Summary.NotChecked.Count, $keysText)
    if ($Summary.Checked -gt 0) {
        Write-Log ([string]::Format($invariant, 'Software: the reading took {0:0.0} sec in total on the machines (in the same remote session), average {1:0.00} sec, longest {2:0.0} sec on {3}.',
            ($Summary.Ms / 1000.0), ($Summary.Ms / 1000.0 / $Summary.Checked), ($Summary.MaxMs / 1000.0), $Summary.MaxName))
    } else {
        Write-Log 'Software: the reading took 0.0 sec in total on the machines (in the same remote session): no machine was read.'
    }
    if ($Software.Inventory) {
        Write-Log ('Software: {0} programs written to {1}.' -f $Summary.Programs, $Summary.InventoryPath)
    } else {
        Write-Log ('Software: {0} programs on the machines, {1} of them match a search or the denylist.' -f $Summary.Seen, $Summary.Programs)
    }
    foreach ($find in $Summary.Find) {
        # 2.2.1: checked for this search = found + missing.
        $text = "FindSoftware '{0}': found on {1} of {2} machines read, missing on {3}, not checked {4}." -f $find.Search.Text, $find.Machines.Count,
            ($find.Machines.Count + $find.Missing.Count), $find.Missing.Count, $find.NotChecked.Count
        if ($find.Machines.Count -gt 0) { $text += ' Found on: ' + (Get-SingleLine (Get-NameListText -Names $find.Machines.ToArray() -Max $Cfg.ScopeMaxNames) 1000) }
        Write-Log $text
    }
    if (@($Software.Searches).Count -gt 0) { Write-Log ('Report: {0}' -f $Summary.FindPath) }
    if ($null -ne $Software.Deny) {
        $found = @($Summary.Deny | Where-Object { $_.Machines.Count -gt 0 })
        $level = if ($found.Count -gt 0) { 'WARN' } else { 'INFO' }
        Write-Log ('Software denylist {0}: {1} entries, {2} found on the machines checked.' -f $Software.Deny.Path, @($Software.Deny.Entries).Count, $found.Count) $level
        foreach ($deny in $found) {
            Write-Log ("Software denylist '{0}': {1} machines: {2}" -f $deny.Entry.Text, $deny.Machines.Count,
                (Get-SingleLine (Get-NameListText -Names $deny.Machines.ToArray() -Max $Cfg.ScopeMaxNames) 1000)) 'WARN'
        }
    }
    foreach ($item in @($Summary.NotChecked | Where-Object { $_.Key -eq 'ReadError' } | Select-Object -First 10)) {
        Write-Log ('Software: not read on {0}: {1}' -f $item.Name, $item.Error) 'WARN'
    }
    if ($Summary.Truncated.Count -gt 0) {
        Write-Log ('Software: more than {0} programs, the list is cut, on: {1}' -f $Software.Max, (Get-SingleLine ($Summary.Truncated.ToArray() -join ', ') 1000)) 'WARN'
    }
    foreach ($note in @($Summary.Notes | Select-Object -First 10)) { Write-Log ('Software: part not read on {0}: {1}' -f $note.Name, $note.Text) 'WARN' }
    if ($Summary.Bad -gt 0) { Write-Log ('Software: {0} records in a wrong form were skipped.' -f $Summary.Bad) 'WARN' }
}

function Get-HtmlSoftwareSections {
    # 2.2.0: the software in the HTML report. The full list never goes in (it may be a million
    # rows): with -Inventory one line, how many programs from how many machines and the path of the
    # CSV. "Found software" per search: on how many and on which machines, or clearly that it was
    # found nowhere; 2.2.1: also on how many and which machines it is missing, and how many were not
    # checked for it. "Software that is not allowed" with Software-Denylist.txt. The machines that
    # were not checked, separately: for them it is not known whether a program is there.
    param([Parameter(Mandatory = $true)]$Summary, [Parameter(Mandatory = $true)]$Software, [Parameter(Mandatory = $true)]$Labels)
    $encode = { param($v) [System.Net.WebUtility]::HtmlEncode([string]$v) }
    $html = [System.Text.StringBuilder]::new()
    $checked = [string]$Summary.Checked
    if ($Software.Inventory) {
        $line = Format-LabelText -Text ([string]$Labels.SoftwareInventoryLine) -Values @([string]$Summary.Programs, $checked, [string]$Summary.NotChecked.Count, [string]$Summary.InventoryPath)
        [void]$html.Append('<p class="sw">').Append((& $encode $line)).Append('</p>')
    }
    $notCheckedNote = ''
    if ($Summary.NotChecked.Count -gt 0) {
        $notCheckedNote = '<p class="swnote">' + (& $encode (Format-LabelText -Text ([string]$Labels.SoftwareNotCheckedNote) -Values @([string]$Summary.NotChecked.Count))) + '</p>'
    }
    if ($Summary.Partial.Count -gt 0) {
        $notCheckedNote += '<p class="swnote">' + (& $encode (Format-LabelText -Text ([string]$Labels.SoftwarePartialNote) -Values @([string]$Summary.Partial.Count))) + '</p>'
    }
    if ($Summary.Find.Count -gt 0) {
        $inner = [System.Text.StringBuilder]::new()
        [void]$inner.Append('<table class="sw"><thead><tr><th class="nw">').Append((& $encode $Labels.ColSearched)).Append('</th><th class="nw">')
        [void]$inner.Append((& $encode $Labels.ColSwResult)).Append('</th><th>').Append((& $encode $Labels.ColFoundOn)).Append('</th><th>').Append((& $encode $Labels.ColMissingOn)).Append('</th></tr></thead><tbody>')
        foreach ($find in $Summary.Find) {
            [void]$inner.Append('<tr><td class="nw">').Append((& $encode $find.Search.Text)).Append('</td>')
            $checkedHere = [string]($find.Machines.Count + $find.Missing.Count)
            $count = Format-LabelText -Text ([string]$Labels.SoftwareFindCount) -Values @([string]$find.Machines.Count, $checkedHere)
            $missing = Format-LabelText -Text ([string]$Labels.SoftwareMissingCount) -Values @([string]$find.Missing.Count)
            $unchecked = Format-LabelText -Text ([string]$Labels.SoftwareUncheckedCount) -Values @([string]$find.NotChecked.Count)
            [void]$inner.Append('<td class="nw">').Append((& $encode $count)).Append('<br>').Append((& $encode $missing)).Append('<br>').Append((& $encode $unchecked)).Append('</td>')
            if ($find.Machines.Count -gt 0) {
                [void]$inner.Append('<td>').Append((& $encode ($find.Machines.ToArray() -join ', '))).Append('</td>')
            } else {
                $none = Format-LabelText -Text ([string]$Labels.SoftwareFindNone) -Values @($checkedHere)
                [void]$inner.Append('<td class="swnone">').Append((& $encode $none)).Append('</td>')
            }
            $names = & $encode ($find.Missing.ToArray() -join ', ')
            if ($find.Missing.Count -gt $script:SoftwareMissingOpenMax) { $names = '<details><summary>' + (& $encode $missing) + '</summary>' + $names + '</details>' }
            [void]$inner.Append('<td>').Append($names).Append('</td></tr>')
        }
        # A program of a user who is not logged on is out of sight: said next to "missing".
        [void]$inner.Append('</tbody></table>').Append($notCheckedNote).Append('<p class="meta">').Append((& $encode $Labels.SoftwareProfilesNote)).Append('</p>')
        [void]$html.Append((Get-HtmlSection -Id 'software-find' -Title ([string]$Labels.SoftwareFindTitle) -Inner $inner.ToString()))
    }
    if ($null -ne $Software.Deny) {
        $found = @($Summary.Deny | Where-Object { $_.Machines.Count -gt 0 } | Sort-Object -Property @{ Expression = { $_.Machines.Count }; Descending = $true }, @{ Expression = { $_.Entry.Text } })
        $inner = [System.Text.StringBuilder]::new()
        $fileLine = Format-LabelText -Text ([string]$Labels.SoftwareDenyFile) -Values @((Split-Path -Leaf $Software.Deny.Path), [string]@($Software.Deny.Entries).Count)
        [void]$inner.Append('<p class="meta">').Append((& $encode $fileLine)).Append('</p>')
        if ($found.Count -gt 0) {
            [void]$inner.Append('<table class="sw"><thead><tr><th class="nw">').Append((& $encode $Labels.ColDenyEntry)).Append('</th><th>').Append((& $encode $Labels.ColFoundPrograms))
            [void]$inner.Append('</th><th class="nw">').Append((& $encode $Labels.ColMachineCount)).Append('</th><th>').Append((& $encode $Labels.ColMachines)).Append('</th></tr></thead><tbody>')
            foreach ($deny in $found) {
                [void]$inner.Append('<tr><td class="nw">').Append((& $encode $deny.Entry.Text)).Append('</td><td>').Append((& $encode (@($deny.Programs) -join '; ')))
                [void]$inner.Append('</td><td class="num">').Append([string]$deny.Machines.Count).Append('</td><td>').Append((& $encode ($deny.Machines.ToArray() -join ', '))).Append('</td></tr>')
            }
            [void]$inner.Append('</tbody></table>')
        } else {
            [void]$inner.Append('<p class="none">').Append((& $encode (Format-LabelText -Text ([string]$Labels.SoftwareDenyNone) -Values @([string]($Summary.Checked - $Summary.Partial.Count))))).Append('</p>')
        }
        [void]$inner.Append($notCheckedNote)
        [void]$html.Append((Get-HtmlSection -Id 'software-deny' -Title ([string]$Labels.SoftwareDenyTitle) -CountText ([string]$found.Count) -Inner $inner.ToString()))
    }
    # 2.2.1: the machines read only in part are in the same list, with their own reason.
    $skipped = @(@($Summary.NotChecked) + @($Summary.Partial) | Sort-Object -Property Name)
    if ($skipped.Count -gt 0) {
        $inner = [System.Text.StringBuilder]::new()
        [void]$inner.Append('<table class="sw"><thead><tr><th class="nw">').Append((& $encode $Labels.ColName)).Append('</th><th>').Append((& $encode $Labels.ColReason)).Append('</th></tr></thead><tbody>')
        foreach ($item in $skipped) {
            $reason = [string]$Labels[('SwSkip' + $item.Key)]
            [void]$inner.Append('<tr><td class="nw">').Append((& $encode $item.Name)).Append('</td><td>').Append((& $encode $reason)).Append('</td></tr>')
        }
        [void]$inner.Append('</tbody></table>')
        [void]$html.Append((Get-HtmlBlock -Id 'software-skipped' -Title ([string]$Labels.SoftwareNotCheckedTitle) -CountText ([string]$skipped.Count) -Inner $inner.ToString()))
    }
    return $html.ToString()
}

function Get-HtmlSoftwareOnlyReport {
    # 2.2.0 (-SoftwareOnly): only AD, ping and WinRM ran and the software was read. The report says
    # so first, right under the title; it has no statuses, since the other checks were skipped.
    param(
        [Parameter(Mandatory = $true)]$Summary,
        [Parameter(Mandatory = $true)]$Software,
        [Parameter(Mandatory = $true)]$Labels,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)][string]$Scope,
        [Parameter(Mandatory = $true)][datetime]$Started,
        [Parameter(Mandatory = $true)][int]$Count,
        [string]$Lang = 'en'
    )
    $html = [System.Text.StringBuilder]::new()
    [void]$html.Append((Get-HtmlHead -Title ([string]$Labels.SoftwareOnlyTitle) -Scope $Scope -Started $Started -Count $Count -Labels $Labels -Lang $Lang))
    [void]$html.Append('<p class="notice">').Append([System.Net.WebUtility]::HtmlEncode([string]$Labels.SoftwareOnlyNotice)).Append('</p>')
    [void]$html.Append((Get-HtmlSoftwareSections -Summary $Summary -Software $Software -Labels $Labels))
    [void]$html.Append((Get-HtmlPromo -Cfg $Cfg -Labels $Labels))
    [void]$html.Append('</body></html>')
    return $html.ToString()
}

function Complete-SoftwareOnlyRun {
    # 2.2.0 (-SoftwareOnly): the end of the run after the remote stage. Only the software files and
    # the HTML report; no status CSV, Action, Cleanup or Verify file and no mail, because no
    # health check ran. Returns the exit code.
    param(
        [Parameter(Mandatory = $true)][object[]]$Rows,
        [Parameter(Mandatory = $true)]$Software,
        [Parameter(Mandatory = $true)]$Cfg,
        [Parameter(Mandatory = $true)]$Texts,
        [Parameter(Mandatory = $true)][string]$Directory,
        [Parameter(Mandatory = $true)][string]$Stamp,
        [Parameter(Mandatory = $true)][string]$Scope,
        [Parameter(Mandatory = $true)][datetime]$Started,
        [switch]$Mock
    )
    $summary = Write-SoftwareFiles -Rows $Rows -Software $Software -Cfg $Cfg -Directory $Directory -Stamp $Stamp -Labels $Texts.Labels -Mock:$Mock
    $tag = if ($Mock) { '_MOCK' } else { '' }
    $htmlPath = Join-Path $Directory ('{0}{1}_{2}.html' -f $Cfg.ReportFilePrefix, $tag, $Stamp)
    $html = Get-HtmlSoftwareOnlyReport -Summary $summary -Software $Software -Labels $Texts.Labels -Cfg $Cfg -Scope $Scope -Started $Started -Count $Rows.Count -Lang $Texts.Language
    [System.IO.File]::WriteAllText($htmlPath, $html, (New-Object System.Text.UTF8Encoding($false)))
    Write-SoftwareLog -Summary $summary -Software $Software -Cfg $Cfg
    Write-Log "Report: $htmlPath"
    Write-Log 'Software only: no status report, no Action, Cleanup or Verify file and no mail.'
    $elapsed = (Get-Date) - $Started
    Write-Log ('Finished in {0:hh\:mm\:ss}, {1} computers (software only).' -f $elapsed, $Rows.Count)
    return 0
}

function Invoke-HealthCheck {
    param(
        [AllowNull()][string[]]$Names,
        [AllowEmptyString()][string]$Base,
        [AllowEmptyString()][string]$MockFile,
        [Parameter(Mandatory = $true)][string]$ConfigFile,
        # 2.2.0: installed software (see New-SoftwareRun).
        [switch]$Inventory,
        [AllowNull()][string[]]$FindSoftware,
        [switch]$SoftwareOnly
    )

    # 2.2.0: -SoftwareOnly without -Inventory or -FindSoftware stops here, before anything else.
    Test-SoftwareParameters -Inventory:$Inventory -FindSoftware $FindSoftware -SoftwareOnly:$SoftwareOnly

    $started = Get-Date
    $stamp = $started.ToString('yyyyMMdd_HHmmss')
    $script:DcCheckData = New-DcCheckData
    $script:RetryStats = New-RetryStats
    $cfg = Import-HealthConfig -Path $ConfigFile

    $root = $script:ScriptRoot
    $reportDir = Get-SafeSubPath -Root $root -Relative $cfg.ReportDir -Setting 'ReportDir'
    $logDir = Get-SafeSubPath -Root $root -Relative $cfg.LogDir -Setting 'LogDir'
    [void](New-Item -ItemType Directory -Force -Path $reportDir)
    [void](New-Item -ItemType Directory -Force -Path $logDir)
    $script:LogFile = Join-Path $logDir ('{0}_{1}.log' -f $cfg.ReportFilePrefix, $stamp)

    Write-Log "ADComputerHealth $($script:VersionText) started (read-only)."
    # Only for a run started as a script (not dot-sourced by the tests). The main block
    # restores the mode in its finally, also after an error or Ctrl+C.
    if ($script:IsScriptRun -and $cfg.DisableQuickEdit) {
        $script:SavedConsoleMode = Disable-ConsoleQuickEdit
        if ($null -ne $script:SavedConsoleMode) {
            Write-Log 'Console QuickEdit is off for this run and is restored at the end.'
        }
    }

    # 2.0.0: the domain and the machine password age, before the texts ({DomainFqdn}) and the rules.
    Resolve-HealthDomain -Cfg $cfg -Mock:([bool]$MockFile)
    Resolve-MachinePasswordAge -Cfg $cfg -Mock:([bool]$MockFile) -MockFile $MockFile

    # Read before any AD or network work: a broken actions.json stops the run early.
    $texts = Import-ActionTexts -Path (Join-Path $root $cfg.ActionsFile) -Cfg $cfg
    Write-Log ("Report language: {0} (Language = '{1}', Windows display language: {2})." -f $texts.Language, $cfg.Language, [System.Globalization.CultureInfo]::CurrentUICulture.Name)

    # 2.2.0: the software options (the search names and Software-Denylist.txt are checked here,
    # before any AD or network work).
    $software = New-SoftwareRun -Inventory:$Inventory -FindSoftware $FindSoftware -SoftwareOnly:$SoftwareOnly -Root $root
    $softwareOnlyRun = ($null -ne $software) -and $software.SoftwareOnly
    if ($null -ne $software) {
        $what = @()
        if ($software.Inventory) { $what += 'Inventory (every program)' }
        if (@($software.Searches).Count -gt 0) { $what += ('FindSoftware: ' + ((@($software.Searches) | ForEach-Object { "'" + $_.Text + "'" }) -join ', ')) }
        $denyText = if ($null -ne $software.Deny) { '{0} with {1} entries' -f $software.Deny.Path, @($software.Deny.Entries).Count } else { 'no ' + $script:SoftwareDenylistFile + ' next to the script' }
        Write-Log ('Software: {0}; denylist: {1}. Read from the Uninstall keys of the registry in the remote session, read only.' -f ($what -join '; '), $denyText)
        if ($softwareOnlyRun) {
            Write-Log 'Software only (-SoftwareOnly): AD, ping and WinRM, then only the software is read. The DC check and the GPO, DNS, clock, secure channel and password checks are skipped; the report has no statuses.' 'WARN'
        }
    }

    $mock = $null
    if ($MockFile) {
        Write-Log "MOCK MODE: no AD, DNS, network or remote calls. Data: $MockFile" 'WARN'
        $mock = Import-MockData -Path $MockFile -Now $started -Cfg $cfg
        $script:ScriptHostName = [string]$mock.ScriptHost.Name
        $script:ScriptHostIps = @($mock.ScriptHost.Ips)
        Write-ScriptHostLog
        $scope = 'MOCK DATA: ' + (Split-Path -Leaf $MockFile)
        $server = ''
        Resolve-UserMaxPwdAge -Cfg $cfg -Mock -MockFile $MockFile
        $computers = Select-InScopeComputers -Found $mock.Found -Cfg $cfg -ReportSkipped
        $allFound = @($mock.Found)
        if ($softwareOnlyRun) {
            # No DC check with -SoftwareOnly.
        } elseif (@($mock.Dcs).Count -gt 0) {
            $script:DcCheckData.Dcs = @($mock.Dcs)
            $script:DcCheckData.Checked = $true
            foreach ($line in (Get-DcCheckLines -Dcs @($mock.Dcs) -Port $cfg.LdapPort -UptimeWarnDays $cfg.UptimeWarnDays -Now $started)) { Write-DcLine $line }
        }
        if ($mock.HasTombstone -and (-not $softwareOnlyRun)) {
            $script:DcCheckData.TombstoneChecked = $true
            $script:DcCheckData.Tombstone = $mock.Tombstone
            Write-DcLine (Get-TombstoneLine -Value $mock.Tombstone)
        }
    } else {
        Import-Module ActiveDirectory -ErrorAction Stop -Verbose:$false
        $script:ScriptHostName = [string]$env:COMPUTERNAME
        try {
            $script:ScriptHostIps = Get-LocalIPv4
        } catch {
            $script:ScriptHostIps = @()
            Write-Log "Script machine: the local addresses could not be read ($(Get-SingleLine $_.Exception.Message 200))." 'WARN'
        }
        Write-ScriptHostLog

        if (-not $Base) { $Base = [string]$cfg.SearchBase }
        $scope = if ($Names) { 'Computers: ' + (Get-NameListText -Names $Names -Max $cfg.ScopeMaxNames) }
            elseif ($Base) { 'OU: ' + $Base }
            else { 'Domain: ' + $cfg.DomainFqdn }

        $server = [string]$cfg.DomainController
        if (-not $server) {
            $found = Get-ADDomainController -Discover -DomainName $cfg.DomainFqdn -ErrorAction Stop
            $server = [string]@($found.HostName)[0]
        }
        Write-Log "Scope: $scope. Domain controller: $server."
        if (-not $softwareOnlyRun) {
            Invoke-DcCheck -Server $server -Cfg $cfg
            Resolve-UserMaxPwdAge -Cfg $cfg -Server $server
        }

        $target = Get-TargetComputers -Names $Names -Base $Base -Server $server -Cfg $cfg
        $computers = $target.InScope
        $allFound = @($target.Found)
    }
    # Full scope for the Scope column; New compares only with a report of the same scope.
    $scopeKey = Get-ScopeKey -Names $Names -Base $Base -MockFile $MockFile -Cfg $cfg
    # 2.1.0: the same scope for the reports and the mail, in the language of the report.
    $scopeText = Get-ScopeText -Names $Names -Base $Base -MockFile $MockFile -Cfg $cfg -Labels $texts.Labels
    if ($computers.Count -eq 0) {
        Write-Log 'No computers in scope, nothing to report.' 'WARN'
        return 0
    }

    # Stage 1: AD
    $now = Get-Date
    $rows = @(foreach ($computer in $computers) { New-HealthRow -Computer $computer -Cfg $cfg -Now $now })
    $byName = @{}
    foreach ($row in $rows) { $byName[$row.Name] = $row }
    Add-DuplicateSpnDetails -Rows $rows -Computers $allFound -Cfg $cfg

    # Stages 2 and 3: DNS and network. DEAD goes too (1.2.0), only to see whether it answers.
    $pending = @($rows | Where-Object { (-not $_._Done) -or $_._Dead })
    $deadRows = @($rows | Where-Object { $_._Dead })
    Write-Log "AD stage done: $($rows.Count - $pending.Count) finished, $($pending.Count) go to the network stage ($($deadRows.Count) of them DEAD, network and RDP only)."
    if ($pending.Count -gt 0) {
        if ($mock) {
            $network = $mock.Network
        } else {
            $items = @($pending | ForEach-Object { [pscustomobject]@{ Key = $_.Name; DnsName = $_._DnsName } })
            $options = @{
                DnsTimeoutMs  = $cfg.DnsTimeoutMs
                PingTimeoutMs = $cfg.PingTimeoutMs
                PortTimeoutMs = $cfg.PortTimeoutMs
                PortRetryTimeoutMs = $cfg.PortRetryTimeoutMs
                WinRmPort     = $cfg.WinRmPort
            }
            $network = Invoke-ParallelWork -Items $items -Work $script:NetworkWork -Options $options `
                -Threads $cfg.NetworkThreads -TimeoutSec $cfg.NetworkStageTimeoutSec -Activity 'DNS and network checks'
        }
        foreach ($row in $pending) {
            if ($row._Dead) {
                Set-DeadNetworkResult -Row $row -Net $network[$row.Name]
            } else {
                Set-NetworkResult -Row $row -Net $network[$row.Name]
            }
        }
        $retried = 0
        $rescued = 0
        foreach ($row in $pending) {
            $net = $network[$row.Name]
            if ($null -eq $net) { continue }
            if ($net.PortRetried) { $retried++ }
            if ($net.PortRescued) { $rescued++ }
        }
        Write-Log ('Network: {0} machines answered ping but not TCP {1} within {2} ms; second try with {3} ms: {4} answered and go to the remote stage.' -f
            $retried, $cfg.WinRmPort, $cfg.PortTimeoutMs, $cfg.PortRetryTimeoutMs, $rescued)
        $script:RetryStats.PortRetried = $retried
        $script:RetryStats.PortRescued = $rescued
        if ($deadRows.Count -gt 0) {
            $deadAnswer = @($deadRows | Where-Object { $_._Responds }).Count
            Write-Log "Network: $deadAnswer of $($deadRows.Count) DEAD answer on the network (or gave no result) and are not cleanup candidates."
        }
    }

    # 1.2.1: objects whose DNS address is this machine: a stale record, no remote or RDP check.
    $hostMarked = Set-ScriptHostIpResults -Rows $rows -HostName $script:ScriptHostName -HostIps $script:ScriptHostIps
    if ($hostMarked -gt 0) {
        Write-Log "Script machine: $hostMarked objects have only addresses of this machine in DNS: stale DNS records, no remote or RDP check." 'WARN'
    }

    # Stage 4: remote
    $pending = @($rows | Where-Object { -not $_._Done })
    Write-Log "Network stage done: $($pending.Count) machines go to the remote stage."
    if ($pending.Count -gt 0) {
        if ($mock) {
            $failures = New-Object System.Collections.Generic.List[object]
            $index = 0
            foreach ($row in $pending) {
                $outcome = $mock.Remote[$row.Name]
                $index++
                if (($null -ne $outcome) -and ($outcome.Kind -eq 'Failed')) {
                    $failures.Add([pscustomobject]@{ Target = $row._DnsName; Text = $outcome.Message; Seconds = $null; Index = $index })
                }
                $retry = Test-RemoteRetry -Outcome $outcome
                # 1.3.1: the second try; without "Retry" in the mock it fails the same way.
                $effective = $outcome
                if ($retry) { $effective = if ($mock.Retry.ContainsKey($row.Name)) { $mock.Retry[$row.Name] } else { $outcome } }
                # 2.2.0: the software of the answer, through the filter of the remote block.
                if ($null -ne $software) { $effective = Add-MockSoftware -Outcome $effective -Software $software }
                if ($softwareOnlyRun) {
                    $row._WinRmRetried = $retry
                    $row._WinRmRescued = $retry -and ($null -ne $effective) -and ($effective.Kind -eq 'Data')
                } elseif ($retry) {
                    Set-RetryOutcome -Row $row -Outcome $effective -Cfg $cfg -Now (Get-Date)
                } else {
                    Set-RemoteOutcome -Row $row -Outcome $effective -Cfg $cfg -Now (Get-Date)
                }
                if ($null -ne $software) { Set-SoftwareOutcome -Row $row -Outcome $effective }
            }
            Write-RemoteErrorSummary -Failures $failures.ToArray() -Cfg $cfg
            Write-RetryLog -Rows $pending -Cfg $cfg
        } else {
            Invoke-RemoteStage -Rows $pending -Cfg $cfg -ClockReference $server -Now (Get-Date) -Software $software
        }
    }

    # 2.2.0: the software of the machines that did not reach the remote stage: why it was not read.
    if ($null -ne $software) {
        Set-SoftwareSkipped -Rows $rows
        if ($softwareOnlyRun) {
            return (Complete-SoftwareOnlyRun -Rows $rows -Software $software -Cfg $cfg -Texts $texts -Directory $reportDir -Stamp $stamp `
                -Scope $scopeText -Started $started -Mock:([bool]$mock))
        }
    }

    Write-Log (Get-SecureChannelDcSummary -Rows $rows)
    foreach ($line in (Get-UptimeTopLines -Rows $rows -Max 10 -WarnDays $cfg.UptimeWarnDays)) { Write-Log $line.Text $line.Level }

    # Shared IP addresses in DNS, then reverse DNS for the connection failures still unexplained
    Set-SharedIpResults -Rows $rows
    # Identity by RDP certificate for what WinRM could not confirm. Before PTR: a certificate
    # is stronger proof, and a confirmed or proven machine needs no PTR check.
    Invoke-RdpStage -Rows $rows -Cfg $cfg -Mock $mock
    $pending = @($rows | Where-Object { $_._NeedsPtr -and (@($_._Ips).Count -gt 0) })
    if ($pending.Count -gt 0) {
        Write-Log "Reverse DNS check for $($pending.Count) machines with a connection failure."
        if ($mock) {
            $ptr = $mock.Ptr
        } else {
            $items = @($pending | ForEach-Object { [pscustomobject]@{ Key = $_.Name; Ips = @($_._Ips) } })
            $ptr = Invoke-ParallelWork -Items $items -Work $script:PtrWork -Options @{ DnsTimeoutMs = $cfg.DnsTimeoutMs } `
                -Threads $cfg.NetworkThreads -TimeoutSec $cfg.NetworkStageTimeoutSec -Activity 'Reverse DNS checks'
        }
        foreach ($row in $pending) {
            $names = $null
            if ($ptr.ContainsKey($row.Name)) { $names = @($ptr[$row.Name].Names) }
            Set-PtrResult -Row $row -Names $names
        }
    }

    # 1.3.1: second failure on WinRM or NO_WINRM: the independent check by RPC/SMB. Last, so the
    # machines proven by RDP or PTR to be another machine on the address are left out.
    Invoke-RpcStage -Rows $rows -Cfg $cfg -Mock $mock

    Complete-MissingRows -Rows $rows
    # 2.0.0 (stage 5): offices or networks where many machines cannot reach the DC (a note).
    $subnetAlerts = Get-SubnetAlerts -Rows $rows -Cfg $cfg
    foreach ($alert in $subnetAlerts) {
        $first = Get-SingleLine ((@($alert.Names) | Select-Object -First 10) -join ', ') 300
        if ([string]$alert.Kind -eq 'Unreachable') {
            Write-Log ('Network: {0} machines in {1} answer neither on WinRM (timeout) nor on RPC/SMB: probably the network or the firewall of this office. First: {2}' -f $alert.Count, $alert.Net, $first) 'WARN'
        } else {
            Write-Log ('Network: {0} of {1} machines checked in {2} have a problem with the connection to the DC (0x54B, 0x51F, 0x3A, nltest, SNTP): probably the network of this office. First: {3}' -f $alert.Count, $alert.Total, $alert.Net, $first) 'WARN'
        }
    }
    # 2.1.1: GPO_STALE machines that stopped applying policies right after a restart.
    $gpoBootPattern = Get-GpoBootPattern -Rows $rows -Cfg $cfg
    if ($null -ne $gpoBootPattern) {
        Write-Log ('GPO_STALE: on {0} of {1} machines the last successful GPO run is at most {2} h before the last restart, none after it: probably one cause (an update, a policy). First: {3}' -f
            $gpoBootPattern.Count, $gpoBootPattern.Total, $cfg.GpoBootPatternHours, (Get-SingleLine ((@($gpoBootPattern.Names) | Select-Object -First 10) -join ', ') 300)) 'WARN'
    }
    Set-Confidence -Rows $rows -NoneText ([string]$texts.Labels.VerifiedNone) -Cfg $cfg -Texts $texts -Now $now
    Set-VerifyColumns -Rows $rows -Cfg $cfg -Texts $texts

    # Reports are written before the job cleanup, which can hang on dead sessions.
    $report = @(Get-ReportRows -Rows $rows -Cfg $cfg -ScopeKey $scopeKey)
    $counts = @(Get-StatusCounts -ReportRows $report -Cfg $cfg)

    # New: against the last earlier real report. Not in mock mode, and never fatal.
    $previous = $null
    if ($mock) {
        Write-Log 'Mock mode: the New column is empty.'
    } else {
        try {
            $previous = Get-PreviousActionNames -Directory $reportDir -Cfg $cfg -Stamp $stamp -ScopeKey $scopeKey
            if ($null -eq $previous) { Write-Log "New: no earlier report with the same scope ($(Get-SingleLine $scopeKey 200)), the New column is empty." }
        } catch {
            Write-Log "New: the earlier report could not be read ($(Get-SingleLine $_.Exception.Message 200)), the New column is empty." 'WARN'
        }
    }
    $actionRows = Get-ActionRows -ReportRows $report -RowsByName $byName -Cfg $cfg -Texts $texts -Previous $previous
    $descriptions = @{}
    $responds = @{}
    foreach ($row in $rows) {
        $descriptions[$row.Name] = $row._Description
        if ($row._Responds) { $responds[$row.Name] = $true }
    }
    $kept = [System.Collections.Generic.List[object]]::new()
    $cleanupRows = Get-CleanupRows -ReportRows $report -Cfg $cfg -Descriptions $descriptions -Responds $responds -RowsByName $byName -Texts $texts -Kept $kept
    # 2.0.0: used machines kept out of Cleanup go to the action report, as Unverified.
    $keptAction = Get-CleanupKeptActionRows -Kept $kept.ToArray() -ReportRows $report -RowsByName $byName -Cfg $cfg -Texts $texts -Previous $previous
    if ($keptAction.Count -gt 0) { $actionRows = @($actionRows) + @($keptAction) }
    $keptBy = @{ Responds = 0; InUse = 0; Overdue = 0; KeepWord = 0 }
    foreach ($item in $kept) { $keptBy[$item.Why]++ }
    $manualCount = @($cleanupRows | Where-Object { $_.ManualReason }).Count

    $statusRows = Get-StatusMachineRows -ReportRows $report -RowsByName $byName -Cfg $cfg -Texts $texts
    # 2.2.0: the software files first; the HTML report gets only its sections (never the full list).
    $softwareHtml = ''
    if ($null -ne $software) {
        $softwareSummary = Write-SoftwareFiles -Rows $rows -Software $software -Cfg $cfg -Directory $reportDir -Stamp $stamp -Labels $texts.Labels -Mock:([bool]$mock)
        Write-SoftwareLog -Summary $softwareSummary -Software $software -Cfg $cfg
        $softwareHtml = Get-HtmlSoftwareSections -Summary $softwareSummary -Software $software -Labels $texts.Labels
    }
    $files = Write-Reports -ReportRows $report -Counts $counts -ActionRows $actionRows -CleanupRows $cleanupRows `
        -StatusRows $statusRows -SubnetAlerts $subnetAlerts -GpoBootPattern $gpoBootPattern -StatusTexts $texts.Statuses -DcData $script:DcCheckData -RetryStats $script:RetryStats -Now $started `
        -Labels $texts.Labels -ActionTexts $texts.Actions -VerifyHints $texts.Verify -Cfg $cfg -Directory $reportDir -Stamp $stamp -Scope $scopeText -Started $started -Mock:([bool]$mock) -Lang $texts.Language `
        -SoftwareHtml $softwareHtml

    Write-Log "Report: $($files.Csv)"
    Write-Log "Report: $($files.Html)"
    Write-Log "Report: $($files.ActionCsv)"
    Write-Log "Report: $($files.ActionHtml)"
    Write-Log "Report: $($files.CleanupCsv)"
    Write-Log ('Verify script (read-only): {0}; {1} groups, {2} machines (Likely or Unverified, and Cleanup candidates); {3} names left out (not safe in a command).' -f $files.VerifyPs1, $files.VerifyGroups, $files.VerifyNames, $files.VerifySkipped)
    foreach ($entry in $counts) { Write-Log ('{0,-22} {1,6}' -f $entry.Status, $entry.Count) }
    $newCount = @($actionRows | Where-Object { $_.New }).Count
    if ($null -ne $previous) {
        Write-Log "For action: $($actionRows.Count) machines, $newCount new against $($previous.File) (same scope)."
    } else {
        Write-Log "For action: $($actionRows.Count) machines."
    }
    $cleanupBy = if (Test-PasswordAgeOff -Cfg $cfg) { 'no logon for more than {0} days, password changes disabled' -f ([int]$cfg.CleanupDays + [int]$cfg.LogonSyncDays) } else { 'password older than {0} days' -f $cfg.CleanupDays }
    Write-Log "Cleanup candidates: $($cleanupRows.Count) (DEAD or NO_AD_CONTACT_OFFLINE, $cleanupBy)."
    Write-Log "Cleanup: $($keptBy.Responds) more left out because something answers on their address."
    Write-Log ("Cleanup: left out as used: {0} with a logon under {1} days, {2} logging on after the password was overdue (both in the action report, to check); {3} with a keep word in the description." -f $keptBy.InUse, $cfg.CleanupRecentLogonDays, $keptBy.Overdue, $keptBy.KeepWord)
    Write-Log ("Cleanup: {0} automatic, {1} manual only (server, cluster object or name like a DC)." -f ($cleanupRows.Count - $manualCount), $manualCount)
    $confirmedCount = @($actionRows | Where-Object { $_.Confidence -eq 'Confirmed' }).Count
    Write-Log "Action sections: for action (Confirmed) $confirmedCount, to check (Likely or Unverified) $($actionRows.Count - $confirmedCount)."
    if ($report.Count -le 20) {
        $report | Select-Object Status, Name, IP, Confidence, VerifiedBy, LastGpoSuccess, GpoDC, SecureChannel, SecureChannelDC, TimeOffsetSec, LastBoot, UptimeDays, Details |
            Format-List | Out-Host
    }

    if ($mock) {
        Write-Log 'Mock mode: no mail sent.'
    } else {
        Send-HealthMail -ReportRows $report -Counts $counts -Cfg $cfg -Files $files -Scope $scopeText -Labels $texts.Labels
    }

    $elapsed = (Get-Date) - $started
    Write-Log ('Finished in {0:hh\:mm\:ss}, {1} computers.' -f $elapsed, $report.Count)
    # Console only, last thing on screen; the same list is in the Action report.
    Write-ActionConsole -ActionRows $actionRows -Cfg $cfg -Labels $texts.Labels
    return 0
}

function Get-ConsoleInputHandle {
    # Returns the console input handle, or $null when there is no real console: ISE, VS Code,
    # redirected input, or the scheduled task. Loads the kernel32 calls once per session.
    if ($Host.Name -ne 'ConsoleHost' -or [Console]::IsInputRedirected) { return $null }
    if (-not ('AdHealth.ConsoleMode' -as [type])) {
        Add-Type -Namespace AdHealth -Name ConsoleMode -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr GetStdHandle(int nStdHandle);
[DllImport("kernel32.dll", SetLastError = true)] public static extern bool GetConsoleMode(IntPtr hConsoleHandle, out uint lpMode);
[DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetConsoleMode(IntPtr hConsoleHandle, uint dwMode);
'@
    }
    $handle = [AdHealth.ConsoleMode]::GetStdHandle(-10)   # STD_INPUT_HANDLE
    if ($handle -eq [IntPtr]::Zero -or $handle -eq [IntPtr]::new(-1)) { return $null }
    return $handle
}

function Disable-ConsoleQuickEdit {
    # A click in a console window with QuickEdit starts a selection and blocks the next
    # write to the console, so the whole script waits.
    # Clears ENABLE_QUICK_EDIT_MODE (0x40) for this console only; ENABLE_EXTENDED_FLAGS
    # (0x80) is needed for the change. Returns the old mode, or $null if nothing changed.
    try {
        $handle = Get-ConsoleInputHandle
        if ($null -eq $handle) { return $null }
        $mode = [uint32]0
        if (-not [AdHealth.ConsoleMode]::GetConsoleMode($handle, [ref]$mode)) { return $null }
        if (($mode -band 0x40) -eq 0) { return $null }
        $newMode = [uint32](([long]$mode - 0x40) -bor 0x80)
        if (-not [AdHealth.ConsoleMode]::SetConsoleMode($handle, $newMode)) { return $null }
        return $mode
    } catch {
        # Add-Type can be blocked (for example Constrained Language Mode): run as before.
        return $null
    }
}

function Restore-ConsoleMode {
    param([AllowNull()]$Mode)
    if ($null -eq $Mode) { return }
    try {
        $handle = Get-ConsoleInputHandle
        if ($null -ne $handle) {
            [void][AdHealth.ConsoleMode]::SetConsoleMode($handle, [uint32]([long]$Mode -bor 0x80))
        }
    } catch {
        Write-Warning 'Could not restore the console QuickEdit mode. Closing the window resets it.'
    }
}

function Stop-RemoteJob {
    foreach ($job in $script:RemoteJobs.ToArray()) {
        try {
            Stop-Job -Job $job -ErrorAction SilentlyContinue
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        } catch {
            Write-Log 'Remote job cleanup did not finish.' 'WARN'
        }
    }
    $script:RemoteJobs.Clear()
}

# Set in both cases: StrictMode refuses a variable that was never assigned.
$script:IsScriptRun = $false
$script:SavedConsoleMode = $null

# Dot-sourcing loads the functions without running anything.
if ($MyInvocation.InvocationName -ne '.') {
    $exitCode = 1
    $script:IsScriptRun = $true
    try {
        $exitCode = Invoke-HealthCheck -Names $ComputerName -Base $SearchBase -MockFile $MockData -ConfigFile $ConfigPath `
            -Inventory:$Inventory -FindSoftware $FindSoftware -SoftwareOnly:$SoftwareOnly
    } catch {
        Write-Log ('Stopped: {0} (line {1})' -f (Get-SingleLine $_.Exception.Message 2000), $_.InvocationInfo.ScriptLineNumber) 'ERROR'
    } finally {
        Stop-RemoteJob
        Stop-DcJob
        Restore-ConsoleMode -Mode $script:SavedConsoleMode
    }
    exit $exitCode
}
