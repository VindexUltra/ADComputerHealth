# Offline test for what -MockData cannot reach: the sockets, the remote block and the job
# reading. Runs on PS 5.1 with mocked AD and WinRM and touches no domain.
# Sandbox: an empty folder holding copies of ADComputerHealth.ps1 and config.psd1.
param([Parameter(Mandatory = $true)][string]$Sandbox)

$ErrorActionPreference = 'Stop'
# 2.0.0: the project config has DomainFqdn empty (the domain of the running computer). This
# workgroup machine has none, so the sandbox copy gets a made-up domain for every test.
$sandboxConfig = Join-Path $Sandbox 'config.psd1'
$sandboxText = [System.IO.File]::ReadAllText($sandboxConfig)
# MachinePasswordAgeDays 0 would read this computer's Netlogon registry and SYSVOL of the made-up
# domain; the end-to-end runs use a fixed value (Resolve-MachinePasswordAge has its own tests).
if ($sandboxText.Contains("DomainFqdn         = ''")) { $sandboxText = $sandboxText.Replace("DomainFqdn         = ''", "DomainFqdn         = 'corp.example.local'") }
if ($sandboxText.Contains('PwdDays            = 0')) { $sandboxText = $sandboxText.Replace('PwdDays            = 0', 'PwdDays            = 35') }
if ($sandboxText.Contains('MachinePasswordAgeDays = 0')) { $sandboxText = $sandboxText.Replace('MachinePasswordAgeDays = 0', 'MachinePasswordAgeDays = 30') }
# 2.1.0: Language 'auto' would follow the display language of this machine; the tests read bg.
if ($sandboxText.Contains("Language           = 'auto'")) { $sandboxText = $sandboxText.Replace("Language           = 'auto'", "Language           = 'bg'") }
[System.IO.File]::WriteAllText($sandboxConfig, $sandboxText, (New-Object System.Text.UTF8Encoding($false)))
$script:Fail = 0
$script:Pass = 0
function Check([string]$Label, $Actual, $Expected) {
    if ("$Actual" -ceq "$Expected") { $script:Pass++ }
    else { $script:Fail++; Write-Host "FAIL $Label : got [$Actual] expected [$Expected]" -ForegroundColor Red }
}

function Remove-CheckedItem {
    # Safety rule: Remove-Item on a path from a variable only after
    # this check. The path must be absolute, strictly under one of AllowedRoots and never a
    # drive root; an allowed root that is itself a drive root does not count. Otherwise it
    # stops with an error (fail closed). Only single items: never -Recurse.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$AllowedRoots,
        [switch]$Force
    )
    if ([string]::IsNullOrWhiteSpace($Path) -or (-not [System.IO.Path]::IsPathRooted($Path)) -or ($Path -match '[*?]')) {
        throw "Remove-CheckedItem: refused, not an absolute literal path: [$Path]"
    }
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $driveRoot = [System.IO.Path]::GetPathRoot($full).TrimEnd('\')
    if (($full -eq $driveRoot) -or ($full -match '^[A-Za-z]:$')) {
        throw "Remove-CheckedItem: refused, $full is a drive root."
    }
    $allowed = $false
    foreach ($root in $AllowedRoots) {
        if ([string]::IsNullOrWhiteSpace($root) -or (-not [System.IO.Path]::IsPathRooted($root))) { continue }
        $rootFull = [System.IO.Path]::GetFullPath($root).TrimEnd('\')
        if ($rootFull -eq [System.IO.Path]::GetPathRoot($rootFull).TrimEnd('\')) { continue }
        if ($full.StartsWith($rootFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) { $allowed = $true }
    }
    if (-not $allowed) { throw "Remove-CheckedItem: refused, $full is not under an allowed folder." }
    if ($Force) { Remove-Item -LiteralPath $full -Force } else { Remove-Item -LiteralPath $full }
}

# Safety rule for Remove-Item: the guard itself, before anything else runs.
$guardRoot = Join-Path $Sandbox 'guard-test'
[void](New-Item -ItemType Directory -Force -Path $guardRoot)
$guardFile = Join-Path $guardRoot 'x.tmp'
function GuardRefuses([string]$P, [string[]]$Roots) {
    try { Remove-CheckedItem -Path $P -AllowedRoots $Roots; return 'removed' } catch { return 'refused' }
}
Set-Content -LiteralPath $guardFile -Value 'x' -Encoding ASCII
Check 'guard: drive root' (GuardRefuses 'D:\' @('D:\')) 'refused'
Check 'guard: drive without slash' (GuardRefuses 'D:' @($guardRoot)) 'refused'
Check 'guard: empty path' (GuardRefuses '' @($guardRoot)) 'refused'
Check 'guard: relative path' (GuardRefuses 'x.tmp' @($guardRoot)) 'refused'
Check 'guard: wildcard' (GuardRefuses (Join-Path $guardRoot '*') @($guardRoot)) 'refused'
Check 'guard: the allowed root itself' (GuardRefuses $guardRoot @($guardRoot)) 'refused'
Check 'guard: outside the allowed root' (GuardRefuses $guardFile @((Join-Path $Sandbox 'other'))) 'refused'
Check 'guard: same prefix is not under' (GuardRefuses ($guardRoot + 'X\x.tmp') @($guardRoot)) 'refused'
Check 'guard: dot-dot out of the root' (GuardRefuses (Join-Path $guardRoot '..\x.tmp') @($guardRoot)) 'refused'
Check 'guard: a drive root is never an allowed root' (GuardRefuses $guardFile @(([IO.Path]::GetPathRoot($guardFile)))) 'refused'
Check 'guard: file still there after refusals' (Test-Path -LiteralPath $guardFile) $true
Check 'guard: file under the root is removed' "$(GuardRefuses $guardFile @($guardRoot))|$(Test-Path -LiteralPath $guardFile)" 'removed|False'
# Deploy.ps1 is only in the project folder, not in the public copy.
$guardScripts = @(@((Join-Path $PSScriptRoot '*.ps1'), (Join-Path (Split-Path -Parent $PSScriptRoot) 'Deploy.ps1')) | Where-Object { Test-Path -Path $_ })
Check 'guard: no -Recurse in the tests and in Deploy.ps1' (@(Select-String -Path $guardScripts -Pattern ('Remove-Item.*-' + 'Recurse')).Count) 0

. (Join-Path $Sandbox 'ADComputerHealth.ps1')
$ErrorActionPreference = 'Stop'
$cfg = Import-HealthConfig -Path (Join-Path $Sandbox 'config.psd1')
$now = Get-Date

function Pc($Name, $Pwd, $Logon, $Group = 515, $Dn = $null, $Enabled = $true, $Dns = 'x') {
    if (-not $Dn) { $Dn = "CN=$Name,OU=Office1,DC=corp,DC=example,DC=local" }
    if ($Dns -eq 'x') { $Dns = "$Name.corp.example.local" }
    [pscustomobject]@{
        Name = $Name; SamAccountName = "$Name$"; DNSHostName = $Dns; OperatingSystem = 'Windows 11'
        PasswordLastSet = $(if ($null -ne $Pwd) { $now.AddDays(-$Pwd) }); LastLogonDate = $(if ($null -ne $Logon) { $now.AddDays(-$Logon) })
        whenCreated = $now.AddDays(-10); PrimaryGroupID = $Group; Enabled = $Enabled; DistinguishedName = $Dn
    }
}

# A fake LDAP SearchResult: lower case keys, every value a collection, as DirectorySearcher
# returns them. Dates as the directory holds them: file times and UTC.
function FakeLdap($M) {
    $p = @{
        name = @($M.Name); samaccountname = @($M.SamAccountName); operatingsystem = @($M.OperatingSystem)
        distinguishedname = @($M.DistinguishedName); primarygroupid = @([int]$M.PrimaryGroupID)
        useraccountcontrol = @($(if ($M.Enabled) { 4096 } else { 4098 }))
        pwdlastset = @($(if ($M.PasswordLastSet) { $M.PasswordLastSet.ToFileTime() } else { [int64]0 }))
        whencreated = @($M.whenCreated.ToUniversalTime())
    }
    if ($M.DNSHostName) { $p.dnshostname = @($M.DNSHostName) }
    if ($M.LastLogonDate) { $p.lastlogontimestamp = @($M.LastLogonDate.ToFileTime()) }
    if ($M.PSObject.Properties['servicePrincipalName']) { $p.serviceprincipalname = @($M.servicePrincipalName) }
    if ($M.PSObject.Properties['Description'] -and $M.Description) { $p.description = @($M.Description) }
    [pscustomobject]@{ Properties = $p }
}

# --- Config validation ------------------------------------------------------
Check 'cfg order' (@($cfg.StatusOrder).IndexOf('TIME_SKEW') - @($cfg.StatusOrder).IndexOf('DNS_MISMATCH')) 1
Check 'cfg color' $cfg.StatusColors.TIME_SKEW $cfg.StatusColors.DNS_MISMATCH
$badPath = Join-Path $Sandbox 'bad.psd1'
$text = Get-Content (Join-Path $Sandbox 'config.psd1') -Raw
$cases = @(
    @{ From = "ThrottleLimit          = 30"; To = "ThrottleLimit          = 0"; Hint = 'ThrottleLimit' }
    @{ From = "'TIME_SKEW'"; To = "'OK2'"; Hint = 'TIME_SKEW' }
    @{ From = "TimeOffsetWarnSec  = 120"; To = "TimeOffsetWarnSec  = 400"; Hint = 'TimeOffsetWarnSec' }
    @{ From = "OK                    = '#c9eccb'"; To = "OK                    = 'red;}'"; Hint = 'color' }
    @{ From = "GpoSuccessEventIds = @(8000, 8004, 8006)"; To = "GpoSuccessEventIds = @()"; Hint = 'GpoSuccessEventIds' }
    @{ From = 'DisableQuickEdit   = $true'; To = "DisableQuickEdit   = 'yes'"; Hint = 'DisableQuickEdit' }
    @{ From = "0x6fb   # ERROR_NO_TRUST_SAM_ACCOUNT"; To = "'0x6fb'   # as text"; Hint = 'SecureChannelBrokenCodes' }
    @{ From = "DuplicateSpnClasses = @('HOST', 'HTTP')"; To = "DuplicateSpnClasses = @('HO ST')"; Hint = 'DuplicateSpnClasses' }
    @{ From = "DuplicateSpnClasses = @('HOST', 'HTTP')"; To = "DuplicateSpnClasses = @()"; Hint = 'DuplicateSpnClasses' }
    @{ From = "GpoSuccessEventIds = @(8000, 8004, 8006)"; To = "GpoSuccessEventIds = @(8000, 'x')"; Hint = 'GpoSuccessEventIds' }
    @{ From = "RemoteErrorSamples     = 5"; To = "RemoteErrorSamples     = 0"; Hint = 'RemoteErrorSamples' }
    @{ From = "ScopeMaxNames      = 10"; To = "ScopeMaxNames      = 0"; Hint = 'ScopeMaxNames' }
    @{ From = "MachineTimeoutSec      = 180"; To = "MachineTimeoutSec      = 2500"; Hint = 'MachineTimeoutSec' }
    @{ From = "MachineTimeoutSec      = 180"; To = "MachineTimeoutSec      = 0"; Hint = 'MachineTimeoutSec' }
    @{ From = "RetryThrottleLimit     = 10"; To = "RetryThrottleLimit     = 0"; Hint = 'RetryThrottleLimit' }
    @{ From = "RetryOpenTimeoutSec    = 120"; To = "RetryOpenTimeoutSec    = '120'"; Hint = 'RetryOpenTimeoutSec' }
    @{ From = "RetryMachineTimeoutSec = 300"; To = "RetryMachineTimeoutSec = 2500"; Hint = 'RetryMachineTimeoutSec must not be greater than RemoteBatchTimeoutSec' }
    @{ From = "PortRetryTimeoutMs = 10000"; To = "PortRetryTimeoutMs = 3000"; Hint = 'PortRetryTimeoutMs must be greater than PortTimeoutMs' }
    @{ From = "RpcPort                = 135"; To = "RpcPort                = 0"; Hint = 'RpcPort' }
    @{ From = "SmbPort                = 445"; To = ""; Hint = 'SmbPort' }
    @{ From = "RpcStageTimeoutSec     = 300"; To = "RpcStageTimeoutSec     = -1"; Hint = 'RpcStageTimeoutSec' }
    @{ From = "DomainFqdn         = 'corp.example.local'"; To = "DomainFqdn         = 'corp /sc_verify:x'"; Hint = 'DomainFqdn' }
    @{ From = "AdPageSize         = 1000"; To = "AdPageSize         = 0"; Hint = 'AdPageSize' }
    @{ From = "ActionStatuses     = @("; To = "ActionStatuses     = @('BOGUS',"; Hint = 'ActionStatuses' }
    @{ From = "ActionsFile        = 'actions.json'"; To = "ActionsFile        = '..\x.json'"; Hint = 'ActionsFile' }
    @{ From = "ActionsFile        = 'actions.json'"; To = "ActionsFile        = 'actions.psd1'"; Hint = 'ActionsFile' }
    @{ From = "CleanupDays        = 90"; To = "CleanupDays        = 0"; Hint = 'CleanupDays' }
    @{ From = "'vcsa-*'"; To = "'vcsa-*;x'"; Hint = 'ExcludedNames' }
    @{ From = "GpoGraceMinutes    = 120"; To = "GpoGraceMinutes    = 0"; Hint = 'GpoGraceMinutes' }
    @{ From = "ConsoleReasonMaxChars = 100"; To = "ConsoleReasonMaxChars = 0"; Hint = 'ConsoleReasonMaxChars' }
    @{ From = "ConsoleMaxPerStatus = 50"; To = "ConsoleMaxPerStatus = -1"; Hint = 'ConsoleMaxPerStatus' }
    @{ From = "RdpTimeoutMs       = 3000"; To = "RdpTimeoutMs       = 0"; Hint = 'RdpTimeoutMs' }
    @{ From = "RdpPort            = 3389"; To = "RdpPort            = '3389'"; Hint = 'RdpPort' }
    @{ From = "LdapPort           = 389"; To = "LdapPort           = 0"; Hint = 'LdapPort' }
    @{ From = 'DcCheckFromDcs     = $true'; To = "DcCheckFromDcs     = 'yes'"; Hint = 'DcCheckFromDcs' }
    @{ From = "DcCheckTimeoutSec  = 60"; To = "DcCheckTimeoutSec  = 0"; Hint = 'DcCheckTimeoutSec' }
    @{ From = "UptimeWarnDays     = 35"; To = "UptimeWarnDays     = 0"; Hint = 'UptimeWarnDays' }
    @{ From = 'PwdDays            = 35'; To = 'PwdDays            = -1'; Hint = 'PwdDays must be 0' }
    @{ From = 'GpoUserEventIds    = @(7001, 7005, 7007)'; To = 'GpoUserEventIds    = @(7001, 8004)'; Hint = 'GpoUserEventIds must not contain a success ID' }
    @{ From = 'GpoUserEventIds    = @(7001, 7005, 7007)'; To = 'GpoUserEventIds    = @(-1)'; Hint = 'GpoUserEventIds must contain only positive integers' }
    @{ From = 'GpoUserMessagePattern = ''User\b.*\bpolicy processing'''; To = 'GpoUserMessagePattern = ''User(['''; Hint = 'GpoUserMessagePattern is not a valid regular expression' }
    @{ From = 'ShowPromo          = $true'; To = 'ShowPromo          = 1'; Hint = 'ShowPromo must be' }
    @{ From = "Language           = 'bg'"; To = "Language           = 'BG'"; Hint = "Language must be 'auto' or a language code" }
    @{ From = "Language           = 'bg'"; To = "Language           = 'b g'"; Hint = "Language must be 'auto' or a language code" }
    @{ From = "Language           = 'bg'"; To = "Language           = 1"; Hint = "Language must be 'auto' or a language code" }
    @{ From = "Language           = 'bg'"; To = ""; Hint = 'missing: Language' }
    @{ From = 'PromoUrl           = ''https://vindexultra.pro/apps?'; To = 'PromoUrl           = ''http://vindexultra.pro/apps?'; Hint = 'PromoUrl must be an https address' }
    @{ From = 'PromoUrl           = ''https://vindexultra.pro/apps?'; To = 'PromoUrl           = ''https://vindexultra.pro/a"b?'; Hint = 'PromoUrl must be an https address' }
    @{ From = 'SubnetAlertMinPercent = 30'; To = 'SubnetAlertMinPercent = 101'; Hint = 'SubnetAlertMinPercent must be from 1 to 100' }
    @{ From = 'SubnetAlertMinCount   = 3'; To = 'SubnetAlertMinCount   = 0'; Hint = 'positive integer: SubnetAlertMinCount' }
    @{ From = "MachinePasswordAgeDays = 30"; To = "MachinePasswordAgeDays = -1"; Hint = 'MachinePasswordAgeDays must be 0' }
    @{ From = "MachinePasswordAgeDays = 30"; To = "MachinePasswordAgeDays = 1000"; Hint = 'MachinePasswordAgeDays must be 0' }
    @{ From = "HourOffsetToleranceSec = 60"; To = "HourOffsetToleranceSec = '60'"; Hint = 'positive integer: HourOffsetToleranceSec' }
    @{ From = "CleanupRecentLogonDays = 90"; To = "CleanupRecentLogonDays = 0"; Hint = 'positive integer: CleanupRecentLogonDays' }
    @{ From = "CleanupWaitDays    = 30"; To = "CleanupWaitDays    = -1"; Hint = 'positive integer: CleanupWaitDays' }
    @{ From = "CleanupKeepWords   = @('do not delete', 'dont delete', 'keep')"; To = "CleanupKeepWords   = @('ke;ep')"; Hint = 'CleanupKeepWords must contain only words' }
    @{ From = "CleanupClusterWords = @('Failover cluster')"; To = "CleanupClusterWords = @(1)"; Hint = 'CleanupClusterWords must contain only words' }
    @{ From = "CleanupManualNamePatterns = @('*DC*')"; To = "CleanupManualNamePatterns = @('a/b')"; Hint = 'CleanupManualNamePatterns must contain only name patterns' }
    @{ From = "CleanupClusterSpnClasses = @('MSClusterVirtualServer', 'MSServerClusterMgmtAPI', 'MSServerCluster')"; To = "CleanupClusterSpnClasses = @('MS/x')"; Hint = 'CleanupClusterSpnClasses must contain only service class names' }
    @{ From = "LogonSyncDays      = 14"; To = ""; Hint = 'missing: LogonSyncDays' }
    @{ From = "GpoIgnoredEventIds = @(6035, 6016)"; To = "GpoIgnoredEventIds = @(6035, 'x')"; Hint = 'GpoIgnoredEventIds must contain only positive integers' }
    @{ From = "GpoIgnoredEventIds = @(6035, 6016)"; To = "GpoIgnoredEventIds = @(0)"; Hint = 'GpoIgnoredEventIds must contain only positive integers' }
    @{ From = "GpoIgnoredEventIds = @(6035, 6016)"; To = "GpoIgnoredEventIds = @(6035, 8006)"; Hint = 'GpoIgnoredEventIds must not contain a success ID \(8006\)' }
    @{ From = "GpoIgnoredEventIds = @(6035, 6016)"; To = ""; Hint = 'GpoIgnoredEventIds' }
    @{ From = "NO_AD_CONTACT_UNVERIFIED = '#f7c9a3'"; To = ''; Hint = 'StatusColors is missing: NO_AD_CONTACT_UNVERIFIED' }
)
foreach ($case in $cases) {
    Set-Content -LiteralPath $badPath -Value ($text.Replace($case.From, $case.To)) -Encoding ASCII
    $msg = ''
    try { [void](Import-HealthConfig -Path $badPath) } catch { $msg = $_.Exception.Message }
    Check "cfg rejects $($case.Hint)" ($msg -match $case.Hint) $true
}
Remove-CheckedItem -Path $badPath -AllowedRoots @($Sandbox)
$names = @(1..12 | ForEach-Object { "PC$_" })
Check 'scope list cut' (Get-NameListText -Names $names -Max 10) 'PC1, PC2, PC3, PC4, PC5, PC6, PC7, PC8, PC9, PC10 ... and 2 more'
Check 'scope list exact max' (Get-NameListText -Names $names[0..9] -Max 10) 'PC1, PC2, PC3, PC4, PC5, PC6, PC7, PC8, PC9, PC10'
Check 'scope list one' (Get-NameListText -Names @('A') -Max 10) 'A'
Check 'scope list max from config' $cfg.ScopeMaxNames 10
$msg = ''; try { Get-SafeSubPath -Root 'C:\a' -Relative '..\b' -Setting 'X' } catch { $msg = $_.Exception.Message }
Check 'path traversal' ($msg -match 'relative') $true
$msg = ''; try { Get-SafeSubPath -Root 'C:\a' -Relative 'C:\b' -Setting 'X' } catch { $msg = $_.Exception.Message }
Check 'rooted path' ($msg -match 'relative') $true

# --- Scope ------------------------------------------------------------------
Check 'scope ok' (Test-InScope -Computer (Pc 'A' 1 1) -Cfg $cfg) ''
Check 'scope 516' (Test-InScope -Computer (Pc 'A' 1 1 516) -Cfg $cfg) 'domain controller'
Check 'scope 521' (Test-InScope -Computer (Pc 'A' 1 1 521) -Cfg $cfg) 'domain controller'
Check 'scope DC in plain OU' (Test-InScope -Computer (Pc 'A' 1 1 516 'CN=A,OU=Office1,DC=x') -Cfg $cfg) 'domain controller'
Check 'scope OU' ((Test-InScope -Computer (Pc 'A' 1 1 515 'CN=A,OU=Old,OU=Disabled Computers,DC=x') -Cfg $cfg) -match 'excluded') $true
Check 'scope disabled' (Test-InScope -Computer (Pc 'A' 1 1 515 $null $false) -Cfg $cfg) 'disabled in AD'

# --- Stage 1 ----------------------------------------------------------------
$r = New-HealthRow -Computer (Pc 'A' 200 200) -Cfg $cfg -Now $now
Check 'dead wins over pwd' $r.Status 'DEAD'; Check 'dead done' $r._Done $true
$r = New-HealthRow -Computer (Pc 'A' 40 10) -Cfg $cfg -Now $now
Check 'pwd marks only' $r._NoAdContact $true; Check 'pwd no stop' $r._Done $false
$r = New-HealthRow -Computer (Pc 'A' 35 180) -Cfg $cfg -Now $now
Check 'boundaries are strict' "$($r._NoAdContact)|$($r.Status)" 'False|'
$r = New-HealthRow -Computer (Pc 'A' $null $null) -Cfg $cfg -Now $now
Check 'null dates use whenCreated' "$($r.DaysSinceLogon)|$($r.Status)" '10|'
$r = New-HealthRow -Computer (Pc 'A' 1 1 515 'CN=Last\, First,OU=Office1,DC=corp,DC=local') -Cfg $cfg -Now $now
Check 'OU with escaped comma' $r.OU 'OU=Office1'
$r = New-HealthRow -Computer (Pc 'A' 1 1 515 $null $true '') -Cfg $cfg -Now $now
Check 'dns fallback' $r._DnsName 'A.corp.example.local'

# --- Stages 2 and 3 ---------------------------------------------------------
function Net($Resolved, $Ping, $Port) {
    [pscustomobject]@{ Key = 'A'; Resolved = $Resolved; DnsError = 'not resolved in DNS'; Ips = @('10.0.0.1'); Ip = '10.0.0.1'; Ping = $Ping; Port = $Port }
}
foreach ($case in @(
    @(40, $false, $false, $false, 'NO_AD_CONTACT_OFFLINE', $true), @(1, $false, $false, $false, 'NO_DNS', $true),
    @(40, $true, $false, $false, 'NO_AD_CONTACT_OFFLINE', $true), @(1, $true, $false, $false, 'OFFLINE', $true),
    @(40, $true, $true, $false, 'NO_AD_CONTACT_ONLINE', $true), @(1, $true, $true, $false, 'NO_WINRM', $true),
    @(1, $true, $false, $true, $null, $false), @(1, $true, $true, $true, $null, $false))) {
    $r = New-HealthRow -Computer (Pc 'A' $case[0] 1) -Cfg $cfg -Now $now
    Set-NetworkResult -Row $r -Net (Net $case[1] $case[2] $case[3])
    Check "net $($case -join ',')" "$($r.Status)|$($r._Done)" "$($case[4])|$($case[5])"
}
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net $null
Check 'net missing result stays visible' $r.Status 'ACCESS_ERROR'

# --- Stage 4 ----------------------------------------------------------------
function Data($H = 'A', $Age = 1, $Err = 0, $Off = 0.5, $Warn = 0, $Old = 0, $LogErr = '', $Sc = 'True') {
    $base = if ($null -ne $Age) { [double]$Age } else { 0 }
    $events = @()
    for ($i = 0; $i -lt $Err; $i++) { $events += [pscustomobject]@{ HoursAgo = 0.1; Level = 2; Id = 1058; Message = 'boom' } }
    for ($i = 0; $i -lt $Old; $i++) { $events += [pscustomobject]@{ HoursAgo = $base + 1; Level = 2; Id = 1030; Message = 'old' } }
    for ($i = 0; $i -lt $Warn; $i++) { $events += [pscustomobject]@{ HoursAgo = 0.1; Level = 3; Id = 1085; Message = 'warn' } }
    [pscustomobject]@{
        Hostname = $H; LastSuccessUtc = $(if ($null -ne $Age) { $now.AddHours(-$Age).ToUniversalTime() })
        EventsText = (ConvertTo-EventsText -Events $events -NowUtc $now.ToUniversalTime()); LogError = $LogErr
        NltestExit = $(if ($Sc -eq 'True') { 0 } else { 1 }); NltestError = ''
        NltestOutput = (NltestText $(if ($Sc -eq 'True') { 'Status = 0 0x0 NERR_Success' } else { 'Status = 1787 0x6fb ERROR_NO_TRUST_SAM_ACCOUNT' }))
        OffsetSec = $Off; ClockError = $(if ($null -eq $Off) { 'blocked' } else { '' })
    }
}
function NltestText($StatusLine, $Dc = '\\DC1.corp.example.local') {
    @('Flags: b0 HAS_IP  HAS_TIMESERV', "Trusted DC Name $Dc", "Trusted DC Connection Status $StatusLine", 'The command completed successfully') -join [string][char]0x1E
}
function Remote($Data, $Pwd = 1) {
    $r = New-HealthRow -Computer (Pc 'A' $Pwd 1) -Cfg $cfg -Now $now
    Set-RemoteResult -Row $r -Data $Data -Cfg $cfg -Now $now
    $r
}
Check 'OK' (Remote (Data)).Status 'OK'
Check 'case-insensitive host' (Remote (Data 'a')).Status 'OK'
Check 'mismatch' (Remote (Data 'B')).Status 'DNS_MISMATCH'
Check 'stale' (Remote (Data 'A' 25)).Status 'GPO_STALE'
Check 'no success event' (Remote (Data 'A' $null)).Status 'GPO_STALE'
Check 'gpo error' (Remote (Data 'A' 1 2)).Status 'GPO_ERROR'
Check 'warnings do not change status' (Remote (Data 'A' 1 0 0.5 4 0)).Status 'OK'
Check 'older errors do not change status' (Remote (Data 'A' 1 0 0.5 0 4)).Status 'OK'
$r = Remote (Data 'A' 1 0 0.5 4 2)
Check 'warnings in details' ((@($r._Details) -join ';') -match 'warnings.*: 4;.*Older.*: 2') $true
Check 'skew' (Remote (Data 'A' 1 0 301)).Status 'TIME_SKEW'
Check 'negative skew' (Remote (Data 'A' 1 0 -301)).Status 'TIME_SKEW'
Check 'skew boundary' (Remote (Data 'A' 1 0 300)).Status 'OK'
Check 'skew beats gpo error' (Remote (Data 'A' 30 3 400)).Status 'TIME_SKEW'
$r = Remote (Data 'A' 1 0 150)
Check 'warn offset' "$($r.Status)|$((@($r._Details) -join ';') -match 'Clock offset')" 'OK|True'
$r = Remote (Data 'A' 1 0 100)
Check 'below warn' ((@($r._Details) -join ';') -match 'Clock offset') $false
$r = Remote (Data 'A' 1 0 $null)
Check 'clock failure is not a failure' "$($r.Status)|$((@($r._Details) -join ';') -match 'blocked')" 'OK|True'
Check 'log unreadable' (Remote (Data 'A' 1 0 0.5 0 0 'denied')).Status 'ACCESS_ERROR'
Check 'pwd flag holds over GPO' (Remote (Data 'A' 1 2) 40).Status 'NO_AD_CONTACT_ONLINE'
Check 'pwd flag holds over OK' (Remote (Data) 40).Status 'NO_AD_CONTACT_ONLINE'
$r = Remote (Data 'A' 1 0 0.5 0 0 '' 'False')
Check 'secure false noted' ((@($r._Details) -join ';') -match 'Secure channel: nltest status 0x6fb, exit 1, DC DC1\.corp\.example\.local') $true
Check 'secure false is not OK' "$($r.Status)|$($r.SecureChannel)" 'SECURE_CHANNEL_BROKEN|False'
$r = Remote (Data)
Check 'secure ok shows DC' "$($r.SecureChannel)|$((@($r._Details) -join ';') -match 'Secure channel DC: DC1\.corp')" 'True|True'

# nltest reading: no text labels, so any OS language works.
function Get-TestChannel($Exit, $Output, $Err = '') { Get-SecureChannelState -ExitCode $Exit -Output $Output -RunError $Err -BrokenCodes @($cfg.SecureChannelBrokenCodes) }
$sep = [string][char]0x1E
# Bulgarian labels from char codes: this file stays ASCII. "Ime na DC" and "Sastoyanie".
$ime = -join ([char[]](0x0418, 0x043C, 0x0435))
$sast = -join ([char[]](0x0421, 0x044A, 0x0441, 0x0442, 0x043E, 0x044F, 0x043D, 0x0438, 0x0435))
$bg = @("$ime DC \\DC7.x.bg", "$sast $sast = 0 0x0 NERR_Success") -join $sep
$o = Get-TestChannel 0 $bg; Check 'nltest localized ok' "$($o.Value)|$($o.Detail)" 'True|Secure channel DC: DC7.x.bg'
$o = Get-TestChannel 1 (NltestText 'Status = 1311 0x51F ERROR_NO_LOGON_SERVERS' ''); Check 'nltest 0x51f (no DC) is not broken' "$($o.Value)|$($o.Detail)" 'Error|Secure channel check: nltest status 0x51f, exit 1'
$o = Get-TestChannel 0 (NltestText 'Status = 5 0x5 ERROR_ACCESS_DENIED'); Check 'nltest 0x5 with exit 0 is still False' $o.Value 'False'
foreach ($code in '0x6fb', '0x6fc', '0x6fd', '0x5', '0x6FC') {
    $o = Get-TestChannel 1 (NltestText "Status = 1 $code X"); Check "nltest $code is broken" $o.Value 'False'
}
$o = Get-TestChannel 1 ('Status = 0 0x0 NERR_Success' + $sep + 'Trust Verification Status = 1786 0x6fa X'); Check 'nltest other non-zero code is not broken' "$($o.Value)|$($o.Detail)" 'Error|Secure channel check: nltest status 0x6fa, exit 1'
$o = Get-TestChannel 1 ('Status = 1311 0x51f X' + $sep + 'Trust Verification Status = 1787 0x6fb X'); Check 'nltest broken code wins over others' "$($o.Value)|$($o.Detail)" 'False|Secure channel: nltest status 0x51f 0x6fb, exit 1'
$o = Get-TestChannel 0 'I_NetLogonControl failed: Status = -1073741790 0xc0000022 STATUS_ACCESS_DENIED'; Check 'nltest NTSTATUS code is not in the list' "$($o.Value)|$($o.Detail)" 'Error|Secure channel check: nltest status 0xc0000022, exit 0'
$o = Get-SecureChannelState -ExitCode 1 -Output (NltestText 'Status = 1311 0x51f X') -RunError '' -BrokenCodes @(0x51f)
Check 'nltest broken list comes from the caller' $o.Value 'False'

# SPN keys: only the configured classes, lower case, without the port.
function SpnNote($SpnA, $SpnB, $Classes = @('HOST', 'HTTP')) {
    $a = Pc 'SA' 1 1; $a | Add-Member -NotePropertyName servicePrincipalName -NotePropertyValue @($SpnA)
    $b = Pc 'SB' 1 1; $b | Add-Member -NotePropertyName servicePrincipalName -NotePropertyValue @($SpnB)
    $rowA = New-HealthRow -Computer $a -Cfg $cfg -Now $now
    $spnCfg = @{ DuplicateSpnClasses = $Classes }
    Add-DuplicateSpnDetails -Rows @($rowA) -Computers @($a, $b) -Cfg $spnCfg
    @($rowA._Details) -join ';'
}
Check 'spn key case and port' (SpnNote 'HTTP/PC1.Example.local:5985' 'http/pc1.example.local') 'SPN http/pc1.example.local is also on SB'
Check 'spn key other class' (SpnNote 'RestrictedKrbHost/pc1' 'RestrictedKrbHost/pc1') ''
Check 'spn key class is not a prefix match' (SpnNote 'HOSTX/pc1' 'HOSTX/pc1') ''
Check 'spn key broken value' (SpnNote 'HOST' 'HOST') ''
Check 'spn key empty value' (SpnNote '' '') ''
Check 'spn key service name part' (SpnNote 'HOST/pc1.x/x.bg' 'HOST/pc1.x') 'SPN host/pc1.x is also on SB'
Check 'spn class is escaped' (SpnNote 'AxB/pc1' 'AxB/pc1' @('A.B')) ''
Check 'spn same object twice is no duplicate' (SpnNote @('HOST/pc1', 'host/PC1') 'HOST/other') ''

# Bug 6: copy, filter, SPN and shared IP checks on 5000 objects stay fast (target: under 5 sec).
$big = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt 5000; $i++) {
    $n = 'PC{0:0000}' -f $i
    $big.Add([pscustomobject]@{
        Name = $n; SamAccountName = "$n$"; DNSHostName = "$n.corp.example.local"; OperatingSystem = 'Windows 11'
        PasswordLastSet = $now; LastLogonDate = $now; whenCreated = $now; PrimaryGroupID = $(if ($i % 500 -eq 0) { 516 } else { 515 }); Enabled = $true
        DistinguishedName = "CN=$n,OU=Office-07,DC=corp,DC=example,DC=local"
        Description = $(if ($i % 2) { "Room $i" } else { $null })
        servicePrincipalName = @("HOST/$n.corp.example.local", "HOST/$n", "RestrictedKrbHost/$n", "RestrictedKrbHost/$n.corp.example.local", "WSMAN/$n", "WSMAN/$n.corp.example.local")
    })
}
$big[1].servicePrincipalName = @('HOST/PC0002.corp.example.local')
$watch = [Diagnostics.Stopwatch]::StartNew()
$bigRecords = ConvertTo-ComputerRecords -Computers $big.ToArray()
$copySec = $watch.Elapsed.TotalSeconds
$bigScope = Select-InScopeComputers -Found $bigRecords -Cfg $cfg
$filterSec = $watch.Elapsed.TotalSeconds - $copySec
$bigRows = @(foreach ($c in $bigScope) { New-HealthRow -Computer $c -Cfg $cfg -Now $now })
$mark = $watch.Elapsed.TotalSeconds
Add-DuplicateSpnDetails -Rows $bigRows -Computers $bigRecords -Cfg $cfg
$spnSec = $watch.Elapsed.TotalSeconds - $mark
for ($i = 0; $i -lt $bigRows.Count; $i++) {
    $bigRows[$i]._Ips = @('10.1.{0}.{1}' -f [math]::Floor($i / 200), ($i % 200)); $bigRows[$i].IP = $bigRows[$i]._Ips[0]
}
$bigRows[11]._Ips = $bigRows[10]._Ips; $bigRows[11].IP = $bigRows[10].IP; $bigRows[11]._NeedsPtr = $true; $bigRows[10]._AnsweredAsSelf = $true
$mark = $watch.Elapsed.TotalSeconds
Set-SharedIpResults -Rows $bigRows
$ipSec = $watch.Elapsed.TotalSeconds - $mark
Write-Host ('bug 6 timing on 5000 objects: copy {0:0.00} s, filter {1:0.00} s, SPN {2:0.00} s, shared IP {3:0.00} s' -f $copySec, $filterSec, $spnSec, $ipSec)
Check 'big copy keeps all' $bigRecords.Count 5000
Check 'big scope drops DCs' $bigScope.Count (5000 - 10)
Check 'big copy SPN is a string array' ($bigRecords[0].servicePrincipalName -is [string[]]) $true
Check 'big duplicate SPN found' ((@($bigRows | Where-Object { $_.Name -eq 'PC0001' })[0]._Details -join ';') -match 'SPN host/pc0002\.corp\.example\.local is also on PC0002') $true
Check 'big shared IP found' "$($bigRows[11].Status)" 'DNS_MISMATCH'
Check 'big filter and SPN under 5 sec' (($filterSec + $spnSec) -lt 5) $true
Check 'big copy, filter, SPN and shared IP under 5 sec' (($copySec + $filterSec + $spnSec + $ipSec) -lt 5) $true

# Bug 6: the LDAP search results give the same records as ConvertTo-ComputerRecords.
$bigLdap = @(foreach ($m in $big) { FakeLdap $m })
$watch = [Diagnostics.Stopwatch]::StartNew()
$ldapRecords = ConvertFrom-AdSearchResults -Results $bigLdap
$ldapSec = $watch.Elapsed.TotalSeconds
Write-Host ('bug 6 timing on 5000 LDAP results: copy {0:0.00} s' -f $ldapSec)
Check 'ldap copy keeps all' $ldapRecords.Count 5000
Check 'ldap copy under 5 sec' ($ldapSec -lt 5) $true
$same = $true
foreach ($i in 0, 1, 500, 4999) {
    $a = $bigRecords[$i]; $b = $ldapRecords[$i]
    foreach ($f in 'Name', 'SamAccountName', 'DNSHostName', 'OperatingSystem', 'DistinguishedName', 'PrimaryGroupID', 'Enabled', 'Description') {
        if ("$($a.$f)" -cne "$($b.$f)") { $same = $false; Write-Host "ldap differs: $i $f [$($a.$f)] [$($b.$f)]" }
    }
    foreach ($f in 'PasswordLastSet', 'LastLogonDate', 'whenCreated') {
        if ($a.$f.Ticks -ne $b.$f.Ticks -or $b.$f.Kind -ne [DateTimeKind]::Local) { $same = $false; Write-Host "ldap differs: $i $f" }
    }
    if ((@($a.servicePrincipalName) -join '|') -cne (@($b.servicePrincipalName) -join '|')) { $same = $false; Write-Host "ldap differs: $i SPN" }
}
Check 'ldap copy equals ADComputer copy' $same $true
Check 'ldap SPN is a string array' ($ldapRecords[0].servicePrincipalName -is [string[]]) $true
Check 'ldap group is int' ($ldapRecords[500].PrimaryGroupID -is [int]) $true
$odd = @(
    [pscustomobject]@{ Properties = @{ name = @('NEVER'); useraccountcontrol = @(4098); pwdlastset = @([int64]::MaxValue); lastlogontimestamp = @([int64]0) } }
    [pscustomobject]@{ Properties = @{ name = @('BARE') } }
    [pscustomobject]@{ Properties = @{ name = @('UNSPEC'); whencreated = @([datetime]::new(2026, 1, 2, 3, 4, 5, [DateTimeKind]::Unspecified)) } }
    $null
)
$oddRecords = ConvertFrom-AdSearchResults -Results $odd
Check 'ldap null result skipped' $oddRecords.Count 3
Check 'ldap disabled' $oddRecords[0].Enabled $false
Check 'ldap pwd never and zero logon are no date' "$($null -eq $oddRecords[0].PasswordLastSet)|$($null -eq $oddRecords[0].LastLogonDate)" 'True|True'
Check 'ldap missing attributes' "$($oddRecords[1].DNSHostName)|$($oddRecords[1].DistinguishedName)|$($null -eq $oddRecords[1].PasswordLastSet)|$($null -eq $oddRecords[1].PrimaryGroupID)|$(@($oddRecords[1].servicePrincipalName).Count)|$($oddRecords[1].Enabled)" '||True|True|0|True'
Check 'ldap unspecified time is UTC' $oddRecords[2].whenCreated.Ticks ([datetime]::new(2026, 1, 2, 3, 4, 5, [DateTimeKind]::Utc).ToLocalTime().Ticks)
Check 'ldap empty results' (ConvertFrom-AdSearchResults -Results $null).Count 0
# Server and SearchBase go into the LDAP path: refused before any connection.
foreach ($case in @(
        @{ S = 'dc1/evil'; B = ''; Hint = 'DNS name' }
        @{ S = 'dc1.corp.example.local'; B = 'OU=X,DC=other,DC=com'; Hint = 'inside the configured domain' }
        @{ S = 'dc1.corp.example.local'; B = "OU=X`n,DC=corp,DC=example,DC=local"; Hint = 'inside the configured domain' }
        @{ S = 'dc1.corp.example.local'; B = 'OU=X,DC=xcorp,DC=example,DC=local2'; Hint = 'inside the configured domain' }
    )) {
    $msg = ''
    try { [void](Invoke-AdComputerSearch -Server $case.S -Base $case.B -Cfg $cfg) } catch { $msg = $_.Exception.Message }
    Check "ldap refuses $($case.S) $($case.B -replace '\s', ' ')" ($msg -match $case.Hint) $true
}
Check 'domain dn' (Get-DomainDn -Fqdn 'corp.example.local') 'DC=corp,DC=example,DC=local'
# Bug 9: the entry must carry no user name and no password (null, not ""), so it binds as
# the account that runs the script. PSBase: the adapter would contact the server.
$entry = New-AdDirectoryEntry -Path 'LDAP://dc1.example.invalid/DC=example,DC=invalid'
Check 'ldap entry has no user name (bug 9)' "$($null -eq $entry.PSBase.Username)|$($entry.PSBase.AuthenticationType)" 'True|Secure, Signing, Sealing, ServerBind'
$entry.PSBase.Dispose()
# The test must catch the bug: the old call gives an empty user name.
$entry = [System.DirectoryServices.DirectoryEntry]::new('LDAP://dc1.example.invalid/DC=x', $null, $null, [System.DirectoryServices.AuthenticationTypes]::Secure)
Check 'ldap $null gives an empty user name (bug 9 cause)' "$($null -eq $entry.PSBase.Username)|$($entry.PSBase.Username)" 'False|'
$entry.PSBase.Dispose()
Check 'ldap search builds its entry with the helper' ((Get-Command Invoke-AdComputerSearch).Definition -match 'New-AdDirectoryEntry -Path') $true
Check 'no DirectoryEntry with $null credentials in the script' ((Get-Content (Join-Path $Sandbox 'ADComputerHealth.ps1') -Raw) -match 'DirectoryEntry\]::new\([^)]*\$null') $false

# QuickEdit: dot-sourced, the run never touches the console; the helpers never throw.
Check 'quickedit not a script run' $script:IsScriptRun $false
$qe = Disable-ConsoleQuickEdit
Check 'quickedit returns old mode or nothing' (($null -eq $qe) -or ($qe -is [uint32])) $true
Restore-ConsoleMode -Mode $qe
Restore-ConsoleMode -Mode $null

# --- actions.json -------------------------------------------------------------
$aj = Join-Path $Sandbox 'actions-test.json'
# 2.1.0: every text is { "bg": ..., "en": ... } and every key is required. A test writes flat
# texts ("Key": "text"); Set-TestActions gives each string to every language and puts it over a
# copy of the project actions.json, so a test sets only what it checks. -NoFill: only the
# sections of the test (for missing keys). JSON that does not parse is written as it is.
$script:BaseActionsPath = Join-Path (Split-Path -Parent $PSCommandPath) '..\actions.json'
$script:BaseActions = [IO.File]::ReadAllText($script:BaseActionsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json
function Set-TestActions([string]$Json, [switch]$NoFill) {
    $utf8Bom = New-Object Text.UTF8Encoding($true)
    $flat = $null
    try { $flat = $Json | ConvertFrom-Json } catch { $flat = $null }
    if ($null -eq $flat) { [IO.File]::WriteAllText($aj, $Json, $utf8Bom); return }
    $out = [ordered]@{}
    if ($null -ne $flat.PSObject.Properties['languages']) { $out['languages'] = $flat.languages } else { $out['languages'] = $script:BaseActions.languages }
    foreach ($section in 'labels', 'reasons', 'statuses', 'actions', 'evidence', 'verify') {
        $has = $null -ne $flat.PSObject.Properties[$section]
        if ($NoFill -and (-not $has)) { continue }
        $entries = [ordered]@{}
        if (-not $NoFill) { foreach ($property in $script:BaseActions.$section.PSObject.Properties) { $entries[$property.Name] = $property.Value } }
        if ($has) {
            foreach ($property in $flat.$section.PSObject.Properties) {
                if ($property.Value -is [string]) { $entries[$property.Name] = [ordered]@{ bg = $property.Value; en = $property.Value } }
                else { $entries[$property.Name] = $property.Value }
            }
        }
        $out[$section] = $entries
    }
    if ($null -ne $flat.PSObject.Properties['cleanupKeepWords']) { $out['cleanupKeepWords'] = $flat.cleanupKeepWords }
    elseif (-not $NoFill) { $out['cleanupKeepWords'] = $script:BaseActions.cleanupKeepWords }
    [IO.File]::WriteAllText($aj, ($out | ConvertTo-Json -Depth 8), $utf8Bom)
}
$labelsJson = '"labels": { "NewValue": "y", "NewMarker": "N", "ActionTitle": "T", "MoreRows": "more {0}", "CheckTitle": "C", "VerifiedNone": "-", "NoRestartTitle": "R", "SummaryTitle": "S", "ColStatus": "cs", "ColCount": "cc", "ColMeaning": "cm", "TotalLabel": "t", "DcCheckTitle": "D", "AllTitle": "A", "FastStartupNote": "fs", "DcColName": "d1", "DcColHere": "d2 {0}", "DcColOthers": "d3", "DcColLastBoot": "d4", "DcColUptime": "d5", "DcColNote": "d6", "DcYes": "y", "DcNo": "n", "DcNotChecked": "nc", "DcNoResult": "nr", "DcNoRemote": "norem", "DcBlocked": "blk", "DcClosedAll": "ca", "DcClosedFrom": "cf {0}", "DcUptimeOver": "up {0}", "DcBootUnknown": "bu", "DcNoData": "nd", "DcFailed": "f {0}", "TombstoneNotSet": "tn", "TombstoneLow": "tl {0}", "TombstoneOk": "to {0}", "TombstoneUnknown": "tu {0}", "RetrySummary": "rs {0} {1} {2} {3} {4} {5} {6}", "ConfConfirmed": "cc1", "ConfLikely": "cl1", "ConfUnverified": "cu1", "VerifyWhatToDo": "v1", "VerifyHowToCheck": "v2", "VerifyCopy": "v3", "VerifyCopied": "v4", "VerifyNoCommand": "v5", "VerifyWarnUnverified": "v6", "VerifyConfirms": "v7", "VerifyRefutes": "v8", "VerifyNoAnswer": "v9", "VerifyScriptLine": "v10 {0} {1}", "ColReason": "c1", "ColEvidence": "c2", "ColIp": "c3", "ColLastBoot": "c4", "CleanupAuto": "k1", "CleanupManual": "k2", "CleanupManualServer": "k3", "CleanupManualCluster": "k4", "CleanupManualDcName": "k5", "CleanupManualDcFlag": "k11", "PwdChangeDisabledNotice": "k14", "SubnetTitle": "k15", "SubnetAlert": "k16 {0} {1} {2}", "SubnetMachines": "k17 {0}", "FastStartupLegend": "k18", "ColName": "k19", "ColOffice": "k20", "ColOu": "k21", "ColLevel": "k22", "ColAction": "k23", "ColUptime": "k24", "ColLastGpo": "k25", "ColNote": "k26", "ColNew": "k27", "ColOs": "k28", "SearchLabel": "k29", "FilterAll": "k30", "SearchShown": "k31 {0} {1}", "PromoText": "k32", "PromoButtonText": "k33", "CleanupManualRodcFlag": "k12", "CleanupManualDcGroup": "k13 {0}", "CleanupActionAuto": "k6 {0}", "CleanupActionManual": "k7", "CleanupKeptInUse": "k8", "CleanupKeptOverdue": "k9", "CleanupKeptAction": "k10 {0}", "ServersTitle": "m1", "WorkstationsTitle": "m2", "NoProblems": "m3", "DnsAdvice": "m4 {Count}", "DnsAdviceLink": "m5", "MachinePwdNote": "(m6 {MachinePasswordAgeDays})", "PwdPolicyTitle": "m7", "PwdPolicyMachine": "m8 {MachinePasswordAgeDays}", "PwdPolicyMachineOff": "m9", "PwdPolicyUser": "m10 {UserMaxPwdAgeDays}", "PwdPolicyUserNever": "m11" }'
$noneJson = Join-Path $Sandbox 'none.json'
$msg = ''
try { [void](Import-ActionTexts -Path $noneJson -Cfg $cfg) } catch { $msg = $_.Exception.Message }
$bgFile = [string]::new([char[]]@(0x0424, 0x0430, 0x0439, 0x043B, 0x044A, 0x0442))
Check '2.1.0 missing actions.json: Bulgarian first' ($msg.StartsWith($bgFile + ' ')) $true
Check '2.1.0 missing actions.json: English' ($msg.Contains(' / The file with the texts of the reports is missing: ')) $true
Check '2.1.0 missing actions.json: the full path' ($msg.EndsWith(': ' + [IO.Path]::GetFullPath($noneJson))) $true
$msg = ''
try { [void](Import-ActionTexts -Path 'relative-none.json' -Cfg $cfg) } catch { $msg = $_.Exception.Message }
Check '2.1.0 missing actions.json: a relative path is shown full' ($msg.EndsWith(': ' + [IO.Path]::GetFullPath('relative-none.json'))) $true
Set-TestActions ('{ ' + $labelsJson + ', "actions": { "GPO_STALE": "over {GpoStaleHours} h, {GpoStaleHours} again, on {DomainFqdn}" } }')
$t = Import-ActionTexts -Path $aj -Cfg $cfg
Check 'actions placeholders from config' $t.Actions['GPO_STALE'] 'over 24 h, 24 again, on corp.example.local'
Check 'actions labels' "$($t.Loaded)|$($t.Labels.NewValue)|$($t.Labels.MoreRows)|$($t.Actions.ContainsKey('NO_WINRM'))|$($t.Language)" 'True|y|more {0}|True|bg'
foreach ($case in @(
        @{ Json = '{ "labels": '; Hint = 'is broken: .*not valid JSON' }
        @{ Json = '{ ' + $labelsJson + ', "actions": { "BOGUS": "x" } }'; Hint = 'unknown status BOGUS' }
        @{ Json = '{ ' + $labelsJson + ', "actions": { "GPO_STALE": "x {Nope}" } }'; Hint = 'unknown placeholder \{Nope\}' }
        @{ Json = '{ ' + $labelsJson + ', "actions": { "GPO_STALE": "x {ActionStatuses}" } }'; Hint = 'unknown placeholder \{ActionStatuses\}' }
        @{ Json = '{ ' + $labelsJson + ', "actions": { "GPO_STALE": 5 } }'; Hint = 'status GPO_STALE must be an object with one text per language \(bg, en\)' }
        @{ Json = '{ "labels": { "NewValue": "", "NewMarker": "N" } }'; Hint = 'label NewValue \(bg\) must be a non-empty string' }
        @{ Json = '{ "labels": { "NewValue": "y", "Extra": "e" } }'; Hint = 'unknown label Extra' }
    )) {
    Set-TestActions $case.Json
    $msg = ''
    try { [void](Import-ActionTexts -Path $aj -Cfg $cfg) } catch { $msg = $_.Exception.Message }
    Check "actions rejects: $($case.Hint)" ($msg -match $case.Hint) $true
}
# 2.0.2: {Key} of config in labels; the values of the run only where allowed.
Set-TestActions ('{ ' + $labelsJson + ', "actions": {} }')
$t = Import-ActionTexts -Path $aj -Cfg $cfg
Check '2.0.2 label: config placeholder expanded' "$($t.Labels.MachinePwdNote)|$($t.Labels.PwdPolicyMachine)" '(m6 30)|m8 30'
Check '2.0.2 label: run values stay for the report' "$($t.Labels.DnsAdvice)|$($t.Labels.PwdPolicyUser)" 'm4 {Count}|m10 {UserMaxPwdAgeDays}'
$longAdvice = 'x' * 590 + ' {Count}'
foreach ($case in @(
        @{ From = '"NoProblems": "m3"'; To = '"NoProblems": "m3 {Nope}"'; Hint = 'unknown placeholder \{Nope\} in label NoProblems' }
        @{ From = '"NoProblems": "m3"'; To = '"NoProblems": "m3 {Count}"'; Hint = 'unknown placeholder \{Count\} in label NoProblems' }
        @{ From = '"PwdPolicyMachine": "m8 {MachinePasswordAgeDays}"'; To = '"PwdPolicyMachine": "m8 {UserMaxPwdAgeDays}"'; Hint = 'unknown placeholder \{UserMaxPwdAgeDays\} in label PwdPolicyMachine' }
        @{ From = '"DnsAdvice": "m4 {Count}"'; To = ('"DnsAdvice": "' + ('y' * 601) + '"'); Hint = 'label DnsAdvice \(bg\) must be a non-empty string of at most 600' }
        @{ From = '"NoProblems": "m3"'; To = ('"NoProblems": "' + ('y' * 201) + '"'); Hint = 'label NoProblems \(bg\) must be a non-empty string of at most 200' }
    )) {
    Set-TestActions ('{ ' + $labelsJson.Replace($case.From, $case.To) + ', "actions": {} }')
    $msg = ''
    try { [void](Import-ActionTexts -Path $aj -Cfg $cfg) } catch { $msg = $_.Exception.Message }
    Check "2.0.2 label rejects: $($case.Hint)" ($msg -match $case.Hint) $true
}
Set-TestActions ('{ ' + $labelsJson.Replace('"DnsAdvice": "m4 {Count}"', ('"DnsAdvice": "' + $longAdvice + '"')) + ', "actions": {} }')
Check '2.0.2 label: DnsAdvice up to 600 characters' (Import-ActionTexts -Path $aj -Cfg $cfg).Labels.DnsAdvice $longAdvice
$cfgEn = $cfg.Clone(); $cfgEn['Language'] = 'en'
$t = Import-ActionTexts -Path $script:BaseActionsPath -Cfg $cfgEn
Check '2.1.0 English labels get the config values' "$($t.Language)|$($t.Labels.MachinePwdNote)|$($t.Labels.DnsAdvice.StartsWith('For the most accurate results, start with DNS_MISMATCH ({Count} machines).'))" 'en|(Windows changes it automatically every 30 days)|True'
Remove-CheckedItem -Path $aj -AllowedRoots @($Sandbox)
$projectActions = Join-Path (Split-Path -Parent $PSCommandPath) '..\actions.json'
$real = Import-ActionTexts -Path $projectActions -Cfg $cfg
Check 'project actions.json loads' $real.Loaded $true
Check 'project actions.json covers ActionStatuses' (@(@($cfg.ActionStatuses) | Where-Object { -not $real.Actions[$_] }).Count) 0
Check 'project actions.json has no placeholder left' (@($real.Actions.Values | Where-Object { $_ -match '\{[A-Za-z]+\}' }).Count) 0
# 2.0.2: labels too, except the values of the run.
$leftLabels = @($real.Labels.Keys | Where-Object { ($real.Labels[$_] -replace '\{(Count|UserMaxPwdAgeDays)\}', '') -match '\{[A-Za-z]+\}' })
Check '2.0.2 project labels have no config placeholder left' ($leftLabels -join ',') ''
$rawProject = [IO.File]::ReadAllText($projectActions, [Text.Encoding]::UTF8) | ConvertFrom-Json
# 2.0.2: the tombstoneLifetime numbers come from the script, not from the texts.
foreach ($code in @($rawProject.languages.list)) {
    Check "2.0.2 tombstone labels without fixed 60 and 180 ($code)" (([string]$rawProject.labels.TombstoneNotSet.$code + [string]$rawProject.labels.TombstoneLow.$code) -match '\b(60|180)\b') $false
    Check "2.0.2 tombstone labels with {0} and {1} ($code)" "$(([string]$rawProject.labels.TombstoneNotSet.$code).Contains('{0}'))|$(([string]$rawProject.labels.TombstoneLow.$code).Contains('{1}'))" 'True|True'
}
# 2.0.2: no text says "password" for the computer without "machine". Allowed: the
# machine password (the word for "machine" before it, also with "si" between) and the user passwords
# (the word for "user" before it); the title PwdPolicyTitle is general.
$pwdWord = [regex]('(?i)\w*' + [char]0x043F + [char]0x0430 + [char]0x0440 + [char]0x043E + [char]0x043B + '\w*')
$machineBefore = [regex]('(?i)(' + [char]0x043C + [char]0x0430 + [char]0x0448 + [char]0x0438 + [char]0x043D + [char]0x043D + '\w*|' + [char]0x043F + [char]0x043E + [char]0x0442 + [char]0x0440 + [char]0x0435 + [char]0x0431 + [char]0x0438 + [char]0x0442 + [char]0x0435 + [char]0x043B + [char]0x0441 + [char]0x043A + '\w*)(\s+\w{1,3})?\s+$')
$bad = [System.Collections.Generic.List[string]]::new()
$checkedTexts = 0
foreach ($section in 'labels', 'reasons', 'verify', 'evidence', 'statuses', 'actions') {
    foreach ($property in $rawProject.$section.PSObject.Properties) {
        $pwdText = [string]$property.Value.bg
        $checkedTexts++
        foreach ($match in $pwdWord.Matches($pwdText)) {
            $before = $pwdText.Substring(0, $match.Index)
            if ($machineBefore.IsMatch($before)) { continue }
            if (($section -eq 'labels') -and ($property.Name -eq 'PwdPolicyTitle')) { continue }
            $bad.Add("$section.$($property.Name)")
        }
    }
}
Check '2.0.2 every password in actions.json is the machine (or the user) password' ($bad -join ', ') ''
Check '2.0.2 password check saw the texts' ($checkedTexts -gt 150) $true
# The check itself catches the old wording.
$oldWording = 'x ' + [char]0x043F + [char]0x0430 + [char]0x0440 + [char]0x043E + [char]0x043B + [char]0x0430 + [char]0x0442 + [char]0x0430 + ' y'
$oldHit = @($pwdWord.Matches($oldWording) | Where-Object { -not $machineBefore.IsMatch($oldWording.Substring(0, $_.Index)) }).Count
Check '2.0.2 password check catches "the password" alone' $oldHit 1
# Explanation once: in the Reason and Evidence labels the machine password carries the note.
foreach ($key in 'PwdAge') { Check "2.0.2 reason $key has the machine password note" ($real.Reasons[$key].Contains($real.Labels.MachinePwdNote)) $true }
foreach ($key in 'EvPwdOld', 'EvPwdRecent', 'EvLogonRecent') { Check "2.0.2 evidence $key has the machine password note" ($real.Evidence[$key].Contains($real.Labels.MachinePwdNote)) $true }
Check '2.0.2 MachinePwdNote with the age of the config' ($real.Labels.MachinePwdNote -match '\b30\b') $true
$note = $real.Labels.MachinePwdNote
Check '2.0.2 Remove-RepeatedNote keeps the first' (Remove-RepeatedNote -Text "a $note, b $note; c $note" -Note $note) "a $note, b; c"
Check '2.0.2 Remove-RepeatedNote one note' (Remove-RepeatedNote -Text "a $note" -Note $note) "a $note"
Check '2.0.2 Remove-RepeatedNote no note' (Remove-RepeatedNote -Text 'a b' -Note $note) 'a b'
Check '2.0.2 Remove-RepeatedNote empty' (Remove-RepeatedNote -Text '' -Note $note) ''

# --- Action and Cleanup rows ----------------------------------------------------
$t = Import-ActionTexts -Path $projectActions -Cfg $cfg
$t.Actions.Remove('NO_WINRM')
$rr = @(
    [pscustomobject]@{ Status = 'GPO_ERROR'; Name = 'A'; IP = '1'; OU = 'x'; Details = 'Secure channel DC: DC1; Clock offset 1 sec'; GpoErrors = '1058 x1: boom'; LastGpoSuccess = '' }
    [pscustomobject]@{ Status = 'NO_WINRM'; Name = 'B'; IP = '2'; OU = 'x'; Details = 'responds to ping'; GpoErrors = ''; LastGpoSuccess = '' }
    [pscustomobject]@{ Status = 'OK'; Name = 'C'; IP = '3'; OU = 'x'; Details = ''; GpoErrors = ''; LastGpoSuccess = '' }
    [pscustomobject]@{ Status = 'GPO_STALE'; Name = 'D'; IP = '4'; OU = 'x'; Details = 'Secure channel DC: DC1'; GpoErrors = ''; LastGpoSuccess = '2026-11-01 10:00' }
)
# The full rows behind them: Reason is built from their details.
$raw = @{}
foreach ($x in $rr) {
    $full = New-HealthRow -Computer (Pc $x.Name 1 1) -Cfg $cfg -Now $now
    $full.Status = $x.Status; $full.GpoErrors = $x.GpoErrors; $full.LastGpoSuccess = $x.LastGpoSuccess
    if ($x.LastGpoSuccess) { $full._LastGpoTime = [datetime]::ParseExact($x.LastGpoSuccess, 'yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) }
    foreach ($d in ($x.Details -split '; ')) { Add-Detail $full $d }
    $raw[$x.Name] = $full
}
$prev = [pscustomobject]@{ File = 'f.csv'; Names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase) }
[void]$prev.Names.Add('a')
$ar = Get-ActionRows -ReportRows $rr -RowsByName $raw -Cfg $cfg -Texts $t -Previous $prev
Check 'action rows only action statuses' (($ar | ForEach-Object { $_.Name }) -join ',') 'A,B,D'
Check 'action reason GPO_ERROR' $ar[0].Reason ($t.Reasons['GpoErrors'].Replace('{0}', '1058 x1: boom') + '; Clock offset 1 sec')
Check 'action reason GPO_STALE with dd.MM.yyyy' $ar[2].Reason $t.Reasons['LastGpoSuccess'].Replace('{0}', '01.11.2026 10:00')
Check 'action text removed from the texts is empty' $ar[1].Action ''
Check 'action new against previous' "$($ar[0].New)|$($ar[1].New -eq $t.Labels.NewValue)" '|True'
$ar = Get-ActionRows -ReportRows $rr -RowsByName $raw -Cfg $cfg -Texts $t -Previous $null
Check 'action no previous: New empty' (@($ar | Where-Object { $_.New }).Count) 0
$ar = Get-ActionRows -ReportRows $rr -RowsByName @{} -Cfg $cfg -Texts $t -Previous $null
Check 'action without a full row keeps Details' $ar[1].Reason 'responds to ping'

# --- 1.1.0: Reason labels by error code ------------------------------------------
Check 'error keys: hex code first' ((Get-ErrorReasonKeys -Message 'x errorcode 0x80090322 y 0X80090322' -ErrorCode '-2144108387') -join ',') '0x80090322'
Check 'error keys: transport code without hex' ((Get-ErrorReasonKeys -Message 'WinRM cannot complete' -ErrorCode '-2144108250') -join ',') '-2144108250'
$noKeys = Get-ErrorReasonKeys -Message 'boom' -ErrorCode ''
Check 'error keys: none' "$($noKeys -is [string[]])|$($noKeys.Count)" 'True|0'
function ReasonOf($Message, $Code, [switch]$Timeout, $Pwd = 1) {
    $r = New-HealthRow -Computer (Pc 'A' $Pwd 1) -Cfg $cfg -Now $now
    if ($Timeout) { Set-RemoteFailure -Row $r -Message '' -Timeout } else { Set-RemoteFailure -Row $r -Message $Message -ErrorCode $Code }
    $r.Status = $(if ($r._NoAdContact) { 'NO_AD_CONTACT_ONLINE' } else { 'ACCESS_ERROR' })
    Get-ReasonText -Row $r -Texts $real -Cfg $cfg
}
$kerb = $real.Reasons['0x80090322']
Check 'reason 0x80090322' (ReasonOf 'WinRM cannot process the request. The following error with errorcode 0x80090322 occurred' '-2144108387') $kerb
Check 'reason -2144108387 alone' (ReasonOf 'WinRM cannot process the request.' '-2144108387') $real.Reasons['-2144108387']
# Another inner code with no label: the generic -2144108387 label must not hide it. 2.0.0: the code
# with the ErrorCode label, never the English text (it stays in Details).
Check 'reason unlabeled inner code: the code, not the text' (ReasonOf 'The following error with errorcode 0x80090311 occurred' '-2144108387') $real.Reasons['ErrorCode'].Replace('{0}', '0x80090311')
Check 'reason -2144108269 with WinRmPort' (ReasonOf 'The WinRM client sent a request to an HTTP server' '-2144108269') ($real.Reasons['-2144108269'])
Check 'reason -2144108269 has the port' ((ReasonOf 'HTTP server' '-2144108269') -match ' 5985 ') $true
Check 'reason access denied' (ReasonOf 'Access is denied.' '5') $real.Reasons['5']
Check 'reason timeout from config' (ReasonOf -Timeout) $real.Reasons['timeout']
Check 'reason timeout has MachineTimeoutSec' ((ReasonOf -Timeout) -match " $($cfg.MachineTimeoutSec) ") $true
Check 'reason old password in Bulgarian' (ReasonOf 'Access is denied.' '5' -Pwd 40) ($real.Reasons['PwdAge'].Replace('{0}', '40') + '; ' + $real.Reasons['5'])

Check 'reason without a label or code: fixed label' (ReasonOf 'boom' '') $real.Reasons['RemoteNoCode']
Check 'reason negative ErrorCode without a label: hex' (ReasonOf 'whatever text' '-2144108526') $real.Reasons['ErrorCode'].Replace('{0}', '0x80338012')
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-RemoteFailure -Row $r -Message 'Access is denied.' -ErrorCode '5'
Set-PtrResult -Row $r -Names @('OTHER.x')
Check 'reason DNS_MISMATCH by PTR is the proof only' (Get-ReasonText -Row $r -Texts $real -Cfg $cfg) $real.Reasons['PtrPoints'].Replace('{0}', 'OTHER.x')
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-RemoteFailure -Row $r -Message '' -Timeout
$r._SharedIp = '10.20.50.10'; $r._SharedNames = 'PC-014'
Check 'reason shared IP without proof' (Get-ReasonText -Row $r -Texts $real -Cfg $cfg) ($real.Reasons['timeout'] + '; ' + $real.Reasons['SharedIpNote'].Replace('{0}', '10.20.50.10').Replace('{1}', 'PC-014'))
Check 'shared IP note stays out of a timeout Details' (@($r._Details) -join ';') 'timeout'
$noLabels = [pscustomobject]@{ Actions = @{}; Labels = @{}; Reasons = @{}; Loaded = $false }
Check 'reason without actions.json is English' (Get-ReasonText -Row $r -Texts $noLabels -Cfg $cfg) 'timeout; IP 10.20.50.10 is also in DNS for PC-014'
Set-TestActions ('{ ' + $labelsJson + ', "actions": {}, "reasons": { "timeout": "t {MachineTimeoutSec}", "0x80090322": "k", "-5": "m", "SharedIpNote": "{0}/{1}" } }')
$t2 = Import-ActionTexts -Path $aj -Cfg $cfg
Check 'reasons read with config values' "$($t2.Reasons['timeout'])|$($t2.Reasons['0x80090322'])|$($t2.Reasons['-5'])|$($t2.Reasons['SharedIpNote'])" "t $($cfg.MachineTimeoutSec)|k|m|{0}/{1}"
foreach ($case in @(
        @{ Json = '{ ' + $labelsJson + ', "actions": {}, "reasons": { "Bogus": "x" } }'; Hint = 'unknown reason Bogus' }
        @{ Json = '{ ' + $labelsJson + ', "actions": {}, "reasons": { "0x8009032": "x" } }'; Hint = 'unknown reason 0x8009032' }
        @{ Json = '{ ' + $labelsJson + ', "actions": {}, "reasons": { "timeout": "" } }'; Hint = 'reason timeout \(bg\) must be' }
        @{ Json = '{ ' + $labelsJson + ', "actions": {}, "reasons": { "timeout": "x {Nope}" } }'; Hint = 'unknown placeholder \{Nope\} in reason timeout \(bg\)' }
    )) {
    Set-TestActions $case.Json
    $msg = ''
    try { [void](Import-ActionTexts -Path $aj -Cfg $cfg) } catch { $msg = $_.Exception.Message }
    Check "reasons reject: $($case.Hint)" ($msg -match $case.Hint) $true
}
Remove-CheckedItem -Path $aj -AllowedRoots @($Sandbox)

# --- 1.2.2: ignored GPO IDs, Kerberos clock refusal, broken PowerShell, servers without restart --
Check 'cfg GpoIgnoredEventIds' (@($cfg.GpoIgnoredEventIds) -join ',') '6035,6016'
$emptyIgnored = Join-Path $Sandbox 'cfg-empty-ignored.psd1'
Set-Content -LiteralPath $emptyIgnored -Value ($text.Replace('GpoIgnoredEventIds = @(6035, 6016)', 'GpoIgnoredEventIds = @()')) -Encoding ASCII
$msg = ''; $emptyCfg = $null
try { $emptyCfg = Import-HealthConfig -Path $emptyIgnored } catch { $msg = $_.Exception.Message }
Check 'cfg accepts an empty GpoIgnoredEventIds' "$msg|$(@($emptyCfg.GpoIgnoredEventIds).Count)" '|0'
Remove-CheckedItem -Path $emptyIgnored -AllowedRoots @($Sandbox)
function IgnoredEvents([object[]]$Events) { ConvertTo-EventsText -Events $Events -NowUtc $now.ToUniversalTime() }
$ign = @(
    [pscustomobject]@{ HoursAgo = 0.1; Level = 3; Id = 6035; Message = 'deferred' }
    [pscustomobject]@{ HoursAgo = 0.1; Level = 3; Id = 6016; Message = 'completed' }
    [pscustomobject]@{ HoursAgo = 0.1; Level = 2; Id = 6016; Message = 'completed, error level' }
    [pscustomobject]@{ HoursAgo = 5; Level = 2; Id = 6035; Message = 'older, error level' }
    [pscustomobject]@{ HoursAgo = 0.1; Level = 3; Id = 1085; Message = 'warn' }
)
$g = Get-GpoClassification -LastSuccessUtc $now.AddHours(-1).ToUniversalTime() -EventsText (IgnoredEvents $ign) -Cfg $cfg
Check 'ignored IDs: not counted at any level' "$($g.Warnings)|$($g.ErrorCount)|$($g.OlderErrors)|$($g.Ignored)" '1|0|0|4'
$g = Get-GpoClassification -LastSuccessUtc $now.AddHours(-1).ToUniversalTime() -EventsText (IgnoredEvents $ign) -Cfg $emptyCfg
Check 'ignored IDs: empty list counts everything' "$($g.Warnings)|$($g.ErrorCount)|$($g.OlderErrors)|$($g.Ignored)" '3|1|1|0'
$d = (Data 'A' 1)
$d.EventsText = IgnoredEvents @($ign[0], $ign[1], $ign[2])
$r = Remote $d
Check 'ignored IDs: OK without warnings in Details' "$($r.Status)|$((@($r._Details) -join ';') -match 'warnings|6035|6016')" 'OK|False'

$skewMsg = 'WinRM cannot process the request. The following error with errorcode 0x80090324 occurred while using Kerberos authentication: There is a time and/or date difference between the client and server.'
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-RemoteFailure -Row $r -Message $skewMsg -ErrorCode '-2144108387'
Check 'skew: hex code gives TIME_SKEW' "$($r.Status)|$($r._NeedsPtr)|$([bool]$r._ProofItem)|$(Test-RdpCandidate -Row $r)" 'TIME_SKEW|False|True|False'
Check 'skew: Details keeps the code and the text' ((@($r._Details) -join ';').StartsWith('[0x80090324] WinRM cannot process the request.')) $true
Check 'skew: Reason label' (Get-ReasonText -Row $r -Texts $real -Cfg $cfg) $real.Reasons['KerberosSkew']
Set-Confidence -Rows @($r) -NoneText '-'
Check 'skew: Likely' $r.Confidence 'Likely'
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-RemoteFailure -Row $r -Message 'The time difference is too large.' -ErrorCode '1398'
Check 'skew: ErrorCode 1398 without hex' "$($r.Status)|$(@($r._Details) -join ';')|$(Get-ReasonText -Row $r -Texts $real -Cfg $cfg)" "TIME_SKEW|[1398] The time difference is too large.|$($real.Reasons['KerberosSkew'])"
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-RemoteFailure -Row $r -Message 'errorcode 0x80090322 occurred' -ErrorCode '1398'
Check 'skew: ErrorCode 1398 with another hex code' $r.Status 'TIME_SKEW'
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-RemoteFailure -Row $r -Message 'errorcode 0x80090322 occurred' -ErrorCode '-2144108387'
Check 'skew: other Kerberos code stays ACCESS_ERROR' "$($r.Status)|$($r._NeedsPtr)" 'ACCESS_ERROR|True'
$r = New-HealthRow -Computer (Pc 'A' 40 1) -Cfg $cfg -Now $now
Set-RemoteFailure -Row $r -Message $skewMsg
Set-Confidence -Rows @($r) -NoneText '-'
Check 'skew: old password is NO_AD_CONTACT_UNVERIFIED' "$($r.Status)|$($r.Confidence)" 'NO_AD_CONTACT_UNVERIFIED|Unverified'
Check 'skew: codes' ($script:KerberosSkewCodes -join ',') '0x80090324,1398'
Check 'reason -2141974624 broken PowerShell' (ReasonOf 'InitialSessionState threw an exception.' '-2141974624') $real.Reasons['-2141974624']
Check 'reason -2141974624 is 0x80540fa0' ('0x{0:x8}' -f [int]-2141974624) '0x80540fa0'

$nr = @(
    [pscustomobject]@{ Name = 'S1'; OS = 'Windows Server 2016'; OU = 'OU=S'; IP = '1.1.1.1'; Status = 'OK'; UptimeDays = 36; LastBoot = 'b1' }
    [pscustomobject]@{ Name = 'S2'; OS = 'Windows Server 2019'; OU = 'OU=S'; IP = '1.1.1.2'; Status = 'GPO_STALE'; UptimeDays = 500; LastBoot = 'b2' }
    [pscustomobject]@{ Name = 'S0'; OS = 'Windows Server 2019'; OU = 'OU=S'; IP = '1.1.1.3'; Status = 'OK'; UptimeDays = 36; LastBoot = 'b0' }
    [pscustomobject]@{ Name = 'S35'; OS = 'Windows Server 2022'; OU = 'OU=S'; IP = '1.1.1.4'; Status = 'OK'; UptimeDays = 35; LastBoot = 'b3' }
    [pscustomobject]@{ Name = 'W1'; OS = 'Windows 10 Pro'; OU = 'OU=W'; IP = '1.1.1.5'; Status = 'OK'; UptimeDays = 900; LastBoot = 'b4' }
    [pscustomobject]@{ Name = 'SN'; OS = 'Windows Server 2022'; OU = 'OU=S'; IP = '1.1.1.6'; Status = 'ACCESS_ERROR'; UptimeDays = $null; LastBoot = '' }
)
$nrRows = Get-NoRestartRows -ReportRows $nr -Cfg $cfg
Check 'no restart: servers over the limit, most days first, then name' (($nrRows | ForEach-Object { "$($_.Name)=$($_.UptimeDays)" }) -join ',') 'S2=500,S0=36,S1=36'
Check 'no restart: columns' ($nrRows[0].PSObject.Properties.Name -join ',') ($script:NoRestartColumns -join ',')
$nrEmpty = Get-NoRestartRows -ReportRows @() -Cfg $cfg
Check 'no restart: empty input' "$($nrEmpty -is [object[]])|$($nrEmpty.Count)" 'True|0'
$nrLabels = [pscustomobject]@{ NoRestartTitle = 'R<x>' }
$nrMore = $nr + @([pscustomobject]@{ Name = '<b>S9'; OS = 'Windows Server 2019'; OU = 'OU=S'; IP = ''; Status = 'OK'; UptimeDays = 99; LastBoot = 'b9' })
$nrHtml = Get-HtmlNoRestartSection -ReportRows $nrMore -Labels $nrLabels -Cfg $cfg
Check 'no restart HTML title and count' ($nrHtml.StartsWith('<details class="block" id="norestart"><summary>R&lt;x&gt; (4)</summary>')) $true
Check 'no restart HTML encodes values' (($nrHtml.Contains('<td class="nw">&lt;b&gt;S9</td>')) -and (-not $nrHtml.Contains('<b>S9'))) $true
Check 'no restart HTML rows have no status color' ([regex]::Matches($nrHtml, '<tr style=').Count) 0
Check 'action columns 2.0.0' ($script:ActionColumns -join ',') 'Status,Name,IP,OU,Confidence,Evidence,LastBoot,UptimeDays,Reason,Action,New,Verify,VerifyHint'

# --- 1.3.0: HTML with expandable status rows, meanings per status, DC table -------------
Set-TestActions ('{ ' + $labelsJson + ', "actions": { "OK": "fine" }, "statuses": { "GPO_STALE": "over {GpoStaleHours} h", "OK": "all good" } }')
$t3 = Import-ActionTexts -Path $aj -Cfg $cfg
Check 'statuses read with config values' "$($t3.Statuses['GPO_STALE'])|$($t3.Statuses['OK'])|$($t3.Statuses.Count)" "over $($cfg.GpoStaleHours) h|all good|14"
foreach ($case in @(
        @{ Json = '{ ' + $labelsJson + ', "actions": {}, "statuses": { "BOGUS": "x" } }'; Hint = 'unknown status BOGUS in statuses' }
        @{ Json = '{ ' + $labelsJson + ', "actions": {}, "statuses": { "OK": "" } }'; Hint = 'status OK \(bg\) must be' }
        @{ Json = '{ ' + $labelsJson + ', "actions": {}, "statuses": { "OK": 5 } }'; Hint = 'status OK must be an object' }
        @{ Json = '{ ' + $labelsJson + ', "actions": {}, "statuses": { "OK": "x {Nope}" } }'; Hint = 'unknown placeholder \{Nope\} in status OK' }
    )) {
    Set-TestActions $case.Json
    $msg = ''
    try { [void](Import-ActionTexts -Path $aj -Cfg $cfg) } catch { $msg = $_.Exception.Message }
    Check "statuses reject: $($case.Hint)" ($msg -match $case.Hint) $true
}
Remove-CheckedItem -Path $aj -AllowedRoots @($Sandbox)
Check 'project actions.json has a meaning for every status' (@($script:RequiredStatuses | Where-Object { -not $real.Statuses[$_] }).Count) 0

# --- 2.1.0: languages ------------------------------------------------------------------
# The project dictionary: every text in every language of the list, the same {placeholders},
# English without Cyrillic, no em or en dash, a key list like the code.
$langList = @($rawProject.languages.list)
Check '2.1.0 project languages' (($langList -join ',') + '|' + $rawProject.languages.autoDefault + '|' + $rawProject.languages.auto.'bg-BG') 'bg,en|en|bg'
$incomplete = [System.Collections.Generic.List[string]]::new()
$otherNames = [System.Collections.Generic.List[string]]::new()
$cyrillicEn = [System.Collections.Generic.List[string]]::new()
$dashes = [System.Collections.Generic.List[string]]::new()
$textCount = 0
foreach ($section in 'labels', 'reasons', 'verify', 'evidence', 'statuses', 'actions') {
    foreach ($property in $rawProject.$section.PSObject.Properties) {
        $textCount++
        $first = $null
        foreach ($code in $langList) {
            $value = $property.Value.$code
            if (($value -isnot [string]) -or (-not $value)) { $incomplete.Add("$section.$($property.Name) ($code)"); continue }
            $names = (@([regex]::Matches($value, '\{[^{}]*\}') | ForEach-Object { $_.Value } | Sort-Object) -join ' ')
            if ($null -eq $first) { $first = $names } elseif ($names -cne $first) { $otherNames.Add("$section.$($property.Name)") }
            if ($value -match '[\u2013\u2014]') { $dashes.Add("$section.$($property.Name) ($code)") }
        }
        if ([string]$property.Value.en -match '[\u0400-\u04FF]') { $cyrillicEn.Add("$section.$($property.Name)") }
        if (@($property.Value.PSObject.Properties).Count -ne $langList.Count) { $incomplete.Add("$section.$($property.Name) (other languages)") }
    }
}
Check '2.1.0 dictionary: every text in every language' ($incomplete -join ', ') ''
Check '2.1.0 dictionary: the same placeholders in every language' ($otherNames -join ', ') ''
Check '2.1.0 dictionary: English without Cyrillic' ($cyrillicEn -join ', ') ''
Check '2.1.0 dictionary: no em or en dash' ($dashes -join ', ') ''
Check '2.1.0 dictionary: all texts seen' ($textCount -gt 250) $true
Check '2.1.0 dictionary: labels = the keys of the code' ((@($rawProject.labels.PSObject.Properties.Name) -join ',') -ceq ($script:ActionLabelKeys -join ',')) $true
Check '2.1.0 dictionary: reasons, evidence, verify, statuses complete' "$(@($script:ReasonNames | Where-Object { -not $rawProject.reasons.PSObject.Properties[$_] }).Count)|$(@($script:EvidenceNames | Where-Object { -not $rawProject.evidence.PSObject.Properties[$_] }).Count)|$(@($script:VerifyKinds.Keys | Where-Object { -not $rawProject.verify.PSObject.Properties[$_] }).Count)|$(@($script:RequiredStatuses | Where-Object { -not $rawProject.statuses.PSObject.Properties[$_] }).Count)" '0|0|0|0'
# Both languages load and expand the config keys; bg is the old text.
$realEn = Import-ActionTexts -Path $projectActions -Cfg $cfgEn
Check '2.1.0 bg and en load' "$($real.Language)|$($realEn.Language)|$($real.Labels.Count -eq $realEn.Labels.Count)|$($realEn.Reasons.Count -eq $real.Reasons.Count)" 'bg|en|True|True'
Check '2.1.0 en text with a config value' ($realEn.Actions['GPO_STALE'].StartsWith("No successful GPO processing for over $($cfg.GpoStaleHours) hours.")) $true
Check '2.1.0 bg text is the Bulgarian one' ($real.Labels.ActionTitle -ceq [string]$rawProject.labels.ActionTitle.bg) $true
Check '2.1.0 en texts have no Cyrillic after expanding' (@(@($realEn.Labels.Values) + @($realEn.Reasons.Values) + @($realEn.Evidence.Values) + @($realEn.Statuses.Values) + @($realEn.Actions.Values) + @($realEn.Verify.Values) | Where-Object { $_ -match '[\u0400-\u04FF]' }).Count) 0

# Language 'auto': the Windows display language through the map of the file.
$autoMap = @{ 'bg-BG' = 'bg' }
Check '2.1.0 auto: bg-BG is bg' (Select-ReportLanguage -Setting 'auto' -Languages @('bg', 'en') -AutoMap $autoMap -AutoDefault 'en' -Culture 'bg-BG') 'bg'
Check '2.1.0 auto: case of the culture does not matter' (Select-ReportLanguage -Setting 'auto' -Languages @('bg', 'en') -AutoMap $autoMap -AutoDefault 'en' -Culture 'BG-bg') 'bg'
Check '2.1.0 auto: en-US is en' (Select-ReportLanguage -Setting 'auto' -Languages @('bg', 'en') -AutoMap $autoMap -AutoDefault 'en' -Culture 'en-US') 'en'
Check '2.1.0 auto: de-DE is en' (Select-ReportLanguage -Setting 'auto' -Languages @('bg', 'en') -AutoMap $autoMap -AutoDefault 'en' -Culture 'de-DE') 'en'
Check '2.1.0 auto: no culture is en' (Select-ReportLanguage -Setting 'auto' -Languages @('bg', 'en') -AutoMap $autoMap -AutoDefault 'en' -Culture '') 'en'
Check '2.1.0 a code is taken as it is' "$(Select-ReportLanguage -Setting 'en' -Languages @('bg', 'en') -AutoMap $autoMap -AutoDefault 'en' -Culture 'bg-BG')|$(Select-ReportLanguage -Setting 'bg' -Languages @('bg', 'en') -AutoMap $autoMap -AutoDefault 'en' -Culture 'en-US')" 'en|bg'
$cfgAuto = $cfg.Clone(); $cfgAuto['Language'] = 'auto'
Check '2.1.0 auto with Windows in Bulgarian' (Import-ActionTexts -Path $projectActions -Cfg $cfgAuto -Culture 'bg-BG').Language 'bg'
Check '2.1.0 auto with Windows in English' (Import-ActionTexts -Path $projectActions -Cfg $cfgAuto -Culture 'en-GB').Language 'en'
$cfgDe = $cfg.Clone(); $cfgDe['Language'] = 'de'
$msg = ''
try { [void](Import-ActionTexts -Path $projectActions -Cfg $cfgDe) } catch { $msg = $_.Exception.Message }
Check '2.1.0 a language that the file does not have' $msg "Language 'de' is not one of the languages of actions.json (bg, en)."

# Missing keys: the run stops and lists them (both languages in the header, the full path).
$aj = Join-Path $Sandbox 'actions-lang.json'
Set-TestActions '{ "labels": { "NewValue": { "bg": "y" }, "ActionTitle": "a" }, "actions": {}, "statuses": {}, "evidence": {}, "verify": {} }' -NoFill
$msg = ''
try { [void](Import-ActionTexts -Path $aj -Cfg $cfg) } catch { $msg = $_.Exception.Message }
$bgKeys = [string]::new([char[]]@(0x0412, 0x044A, 0x0432))
Check '2.1.0 missing keys: Bulgarian first' ($msg.StartsWith($bgKeys + ' ')) $true
Check '2.1.0 missing keys: English and the path' ($msg.Contains(' / Keys are missing in the file with the texts of the reports: ' + [IO.Path]::GetFullPath($aj) + ' | ')) $true
Check '2.1.0 missing keys: a language of one text' ($msg.Contains('labels.NewValue (en)')) $true
Check '2.1.0 missing keys: a whole key' ($msg.Contains('labels.MoreRows (bg, en)')) $true
Check '2.1.0 missing keys: a whole section' ($msg.Contains('reasons (the whole section)')) $true
Check '2.1.0 missing keys: an action of ActionStatuses' ($msg.Contains('actions.GPO_STALE (bg, en)')) $true
Check '2.1.0 missing keys: a present key is not listed' ($msg.Contains('labels.ActionTitle')) $false
# Broken: other placeholders, an unknown language, a text that is not an object.
foreach ($case in @(
        @{ Json = '{ "labels": { "MoreRows": { "bg": "x {0}", "en": "x" } } }'; Hint = 'label MoreRows has other placeholders in en \(\) than in bg \(\{0\}\)' }
        @{ Json = '{ "labels": { "MoreRows": { "bg": "x {0}", "en": "x {1}" } } }'; Hint = 'other placeholders in en' }
        @{ Json = '{ "labels": { "NewValue": { "bg": "y", "en": "y", "de": "j" } } }'; Hint = 'unknown language de in label NewValue' }
        @{ Json = '{ "labels": { "NewValue": ["y"] } }'; Hint = 'label NewValue must be an object' }
        @{ Json = '{ "languages": { "list": ["bg", "en"], "autoDefault": "de" } }'; Hint = 'autoDefault must be one of' }
        @{ Json = '{ "languages": { "list": ["bg", "BG"], "autoDefault": "bg" } }'; Hint = 'languages.list must hold' }
        @{ Json = '{ "languages": { "list": [], "autoDefault": "bg" } }'; Hint = 'languages.list must hold 1 to 20' }
        @{ Json = '{ "languages": { "list": ["bg", "en"], "autoDefault": "en", "auto": { "bg-BG": "de" } } }'; Hint = 'languages.auto bg-BG must be' }
    )) {
    Set-TestActions $case.Json
    $msg = ''
    try { [void](Import-ActionTexts -Path $aj -Cfg $cfg) } catch { $msg = $_.Exception.Message }
    Check "2.1.0 rejects: $($case.Hint)" (($msg -match $case.Hint) -and $msg.Contains(' / The file with the texts of the reports is broken: ')) $true
}
[IO.File]::WriteAllText($aj, '{ "labels": {}, "actions": {} }', (New-Object Text.UTF8Encoding($true)))
$msg = ''
try { [void](Import-ActionTexts -Path $aj -Cfg $cfg) } catch { $msg = $_.Exception.Message }
Check '2.1.0 rejects a file without languages' ($msg -match 'must have a "languages" section') $true

# A third language needs no change in the code: only the file.
$third = [IO.File]::ReadAllText($projectActions, [Text.Encoding]::UTF8) | ConvertFrom-Json
$third.languages.list = @('bg', 'en', 'de')
$third.languages.auto | Add-Member -NotePropertyName 'de-DE' -NotePropertyValue 'de'
foreach ($section in 'labels', 'reasons', 'verify', 'evidence', 'statuses', 'actions') {
    foreach ($property in $third.$section.PSObject.Properties) { $property.Value | Add-Member -NotePropertyName 'de' -NotePropertyValue ('DE ' + $property.Value.en) }
}
[IO.File]::WriteAllText($aj, ($third | ConvertTo-Json -Depth 8), (New-Object Text.UTF8Encoding($true)))
$tDe = Import-ActionTexts -Path $aj -Cfg $cfgDe
Check '2.1.0 third language by code' "$($tDe.Language)|$($tDe.Labels.ActionTitle)|$($tDe.Languages -join ',')" 'de|DE For action|bg,en,de'
$tDe = Import-ActionTexts -Path $aj -Cfg $cfgAuto -Culture 'de-DE'
Check '2.1.0 third language by auto' "$($tDe.Language)|$($tDe.Actions['GPO_STALE'].StartsWith('DE No successful GPO processing for over ' + $cfg.GpoStaleHours))" 'de|True'
$deHtml = Get-HtmlHead -Title $tDe.Labels.ReportTitle -Scope 'x' -Started (Get-Date) -Count 1 -Labels $tDe.Labels -Lang $tDe.Language
Check '2.1.0 third language in the HTML' "$($deHtml.StartsWith('<!DOCTYPE html><html lang="de">'))|$($deHtml.Contains('<h1>DE AD Computer Health</h1>'))" 'True|True'
Remove-CheckedItem -Path $aj -AllowedRoots @($Sandbox)

# The texts that were in the code: the HTML head, the scope, the mail, the threshold line.
$headBg = Get-HtmlHead -Title 'T' -Scope 'S' -Started ([datetime]'2026-11-30 10:05') -Count 7 -Labels $real.Labels -Lang 'bg'
$headEn = Get-HtmlHead -Title 'T' -Scope 'S' -Started ([datetime]'2026-11-30 10:05') -Count 7 -Labels $realEn.Labels -Lang 'en'
Check '2.1.0 head: lang bg' $headBg.StartsWith('<!DOCTYPE html><html lang="bg">') $true
Check '2.1.0 head: meta line in English' $headEn.Contains("<p class=""meta"">2026-11-30 10:05 | S | 7 computers | version $($script:VersionText)</p>") $true
Check '2.1.0 head: meta line from the bg label' $headBg.Contains('<p class="meta">' + [System.Net.WebUtility]::HtmlEncode((Format-LabelText -Text $real.Labels.MetaLine -Values @('2026-11-30 10:05', 'S', '7', $script:VersionText))) + '</p>') $true
Check '2.1.0 head: a bad lang becomes en' (Get-HtmlHead -Title 'T' -Scope 'S' -Started (Get-Date) -Count 1 -Lang '"><x').StartsWith('<!DOCTYPE html><html lang="en">') $true
Check '2.1.0 head: the scope is encoded' (Get-HtmlHead -Title 'T' -Scope '<b>' -Started (Get-Date) -Count 1 -Labels $realEn.Labels).Contains('| &lt;b&gt; |') $true
Check '2.1.0 Format-LabelText: one pass' (Format-LabelText -Text '{0} and {1}' -Values @('{1}', 'x')) '{1} and x'
Check '2.1.0 Format-LabelText: missing value stays' (Format-LabelText -Text '{0} {2}' -Values @('a')) 'a {2}'
Check '2.1.0 scope: domain' "$(Get-ScopeText -Names $null -Base '' -MockFile '' -Cfg $cfg -Labels $realEn.Labels)|$(Get-ScopeText -Names $null -Base ' OU=X ' -MockFile '' -Cfg $cfg -Labels $realEn.Labels)" 'Domain: corp.example.local|OU: OU=X'
Check '2.1.0 scope: mock' (Get-ScopeText -Names $null -Base '' -MockFile 'C:\x\m.json' -Cfg $cfg -Labels $realEn.Labels) 'MOCK DATA: m.json'
$manyNames = @(1..12 | ForEach-Object { "PC$_" })
Check '2.1.0 scope: names with more' (Get-ScopeText -Names $manyNames -Base '' -MockFile '' -Cfg $cfg -Labels $realEn.Labels) 'Computers: PC1, PC2, PC3, PC4, PC5, PC6, PC7, PC8, PC9, PC10 ... and 2 more'
Check '2.1.0 scope: the log keeps English' (Get-NameListText -Names $manyNames -Max 10) 'PC1, PC2, PC3, PC4, PC5, PC6, PC7, PC8, PC9, PC10 ... and 2 more'
Check '2.1.0 scope: bg from the labels' (Get-ScopeText -Names @('A') -Base '' -MockFile '' -Cfg $cfg -Labels $real.Labels) (Format-LabelText -Text $real.Labels.ScopeComputers -Values @('A'))
Check '2.1.0 scope: the Scope key stays English' (Get-ScopeKey -Names @('b', 'a') -Base '' -MockFile '' -Cfg $cfg) 'Computers: A, B'
$mailSummary = Get-HtmlSummary -Counts @([pscustomobject]@{ Status = 'OK'; Count = 3 }) -Cfg $cfg -Labels $realEn.Labels
Check '2.1.0 mail summary with the labels' $mailSummary.StartsWith('<table class="summary"><tr><th>Status</th><th>Count</th></tr><tr style=') $true
Check '2.1.0 mail summary in bg' (Get-HtmlSummary -Counts @([pscustomobject]@{ Status = 'OK'; Count = 1 }) -Cfg $cfg -Labels $real.Labels).StartsWith('<table class="summary"><tr><th>' + [System.Net.WebUtility]::HtmlEncode($real.Labels.ColStatus) + '</th>') $true
Check '2.1.0 mail subject label' (Format-LabelText -Text $realEn.Labels.MailSubject -Values @('[AD]', '10', '2')) '[AD] 10 computers, 2 with problems'
Check '2.1.0 one Get-HtmlSummary only' (@(Select-String -LiteralPath (Join-Path $Sandbox 'ADComputerHealth.ps1') -Pattern '^function Get-HtmlSummary ').Count) 1
$overEn = Get-HtmlNoRestartSection -ReportRows $nr -Labels $realEn.Labels -Cfg $cfg
Check '2.1.0 servers without restart: the threshold line' $overEn.Contains('<p class="meta">Over 35 days without restart</p>') $true
Check '2.1.0 no English label texts left in the code' (@(Select-String -LiteralPath (Join-Path $Sandbox 'ADComputerHealth.ps1') -Pattern "DefaultActionLabels|'AD Computer Health|computers \| version|UptimeDays &gt;|<th>Status</th>").Count) 0

$sm = Get-StatusMachineRows -ReportRows @(
    [pscustomobject]@{ Status = 'OK'; Name = 'A'; IP = '1'; OU = 'x'; Details = 'd'; Confidence = 'Confirmed'; LastBoot = 'b'; UptimeDays = 3 }
) -RowsByName @{} -Cfg $cfg -Texts $real
Check 'status machine rows' "$($sm.Count)|$($sm[0].Reason)|$($sm[0].Action -eq [string]$real.Actions['OK'])|$($sm[0].LastBoot)|$($sm[0].UptimeDays)" '1|d|True|b|3'
Check 'status machine rows columns' (($sm[0].PSObject.Properties.Name | Where-Object { $_ -ne 'Status' }) -join ',') ((@($script:HtmlMachineColumns) + @('OS', 'LastGpoSuccess')) -join ',')

$cellLabels = [pscustomobject]@{ FastStartupNote = '(fs<>)' }
Check 'cell: workstation uptime gets the note' (Get-HtmlCellText -Row ([pscustomobject]@{ Name = 'W'; OS = 'Windows 11 Pro'; UptimeDays = 9 }) -Column 'UptimeDays' -Labels $cellLabels) '9*'
Check 'cell: server uptime has no note' (Get-HtmlCellText -Row ([pscustomobject]@{ Name = 'S'; OS = 'Windows Server 2019'; UptimeDays = 9 }) -Column 'UptimeDays' -Labels $cellLabels) '9'
Check 'cell: OS from the map' (Get-HtmlCellText -Row ([pscustomobject]@{ Name = 'S'; UptimeDays = 9 }) -Column 'UptimeDays' -Labels $cellLabels -OsByName @{ S = 'Windows Server 2022' }) '9'
Check 'cell: empty uptime has no note' (Get-HtmlCellText -Row ([pscustomobject]@{ Name = 'W'; OS = 'Windows 11 Pro'; UptimeDays = $null }) -Column 'UptimeDays' -Labels $cellLabels) ''
Check 'cell: other columns are encoded' (Get-HtmlCellText -Row ([pscustomobject]@{ Name = '<b>&' }) -Column 'Name' -Labels $cellLabels) '&lt;b&gt;&amp;'
$cellRows = @(
    [pscustomobject]@{ Status = 'OK'; Name = 'W<'; UptimeDays = 9 }
    [pscustomobject]@{ Status = 'OK'; Name = 'S'; UptimeDays = 9 }
    [pscustomobject]@{ Status = 'OK'; Name = 'E'; UptimeDays = $null }
)
$cellMap = @{ 'W<' = 'Windows 11 Pro'; S = 'Windows Server 2019'; E = 'Windows 10 Pro' }
# 2.0.0 (stage 5): a color bar in the first cell instead of a colored row; * instead of the note.
$expectedTable = '<table><thead><tr><th>Name</th><th>UptimeDays</th></tr></thead><tbody>' + (($cellRows | ForEach-Object {
    $r = $_; '<tr><td class="bar nw" style="border-left-color:' + $cfg.StatusColors['OK'] + '">' + (Get-HtmlCellText -Row $r -Column 'Name' -Labels $cellLabels -OsByName $cellMap) + '</td><td class="num">' + (Get-HtmlCellText -Row $r -Column 'UptimeDays' -Labels $cellLabels -OsByName $cellMap) + '</td>' }) -join '</tr>') + '</tr></tbody></table>'
Check 'machine table equals the cell function' (Get-HtmlMachineTable -Rows $cellRows -Columns @('Name', 'UptimeDays') -Cfg $cfg -Labels $cellLabels -OsByName $cellMap) $expectedTable
Check 'machine table: note only on the workstation' ([regex]::Matches((Get-HtmlMachineTable -Rows $cellRows -Columns @('Name', 'UptimeDays') -Cfg $cfg -Labels $cellLabels -OsByName $cellMap), '\*</td>').Count) 1
Check 'machine table without UptimeDays has no note' ((Get-HtmlMachineTable -Rows $cellRows -Columns @('Name') -Cfg $cfg -Labels $cellLabels -OsByName $cellMap) -match 'note') $false

$groupRows = @(
    [pscustomobject]@{ Status = 'OK'; Name = 'O1'; IP = ''; OU = ''; Confidence = ''; Reason = ''; Action = ''; LastBoot = ''; UptimeDays = $null }
    [pscustomobject]@{ Status = 'DEAD'; Name = '<x>'; IP = ''; OU = ''; Confidence = ''; Reason = ''; Action = ''; LastBoot = ''; UptimeDays = $null }
    [pscustomobject]@{ Status = 'OK'; Name = 'O2'; IP = ''; OU = ''; Confidence = ''; Reason = ''; Action = ''; LastBoot = ''; UptimeDays = $null }
)
$groups = Get-HtmlStatusGroups -Rows $groupRows -Columns $script:HtmlMachineColumns -Cfg $cfg -Labels $real.Labels -StatusTexts @{ OK = 'fine <b>' }
Check 'groups: one per status in StatusOrder' (([regex]::Matches($groups, '<summary style="[^"]*"><span>([A-Z_]+)</span>') | ForEach-Object { $_.Groups[1].Value }) -join ',') 'DEAD,OK'
Check 'groups: count and encoded meaning' $groups.Contains('<span>OK</span><span class="num">2</span><span>fine &lt;b&gt;</span></summary>') $true
Check 'groups: missing meaning is empty' $groups.Contains('<span>DEAD</span><span class="num">1</span><span></span></summary>') $true
Check 'groups: names encoded' (($groups.Contains('">&lt;x&gt;</td>')) -and (-not $groups.Contains('<x>'))) $true
Check 'groups: total' $groups.Contains('<span>' + $real.Labels.TotalLabel + '</span><span class="num">3</span>') $true
Check 'groups: closed by default' ($groups -match '<details[^>]* open') $false
$emptyGroups = Get-HtmlStatusGroups -Rows @() -Columns $script:HtmlMachineColumns -Cfg $cfg -Labels $real.Labels
Check 'groups: empty list has only header and total' "$([regex]::Matches($emptyGroups, '<details').Count)|$($emptyGroups.Contains('<span class=""num"">0</span>'))" '0|True'
Check 'block: title encoded, id, closed' (Get-HtmlBlock -Id 'x' -Title 'a<b' -CountText '2' -Inner 'i') '<details class="block" id="x"><summary>a&lt;b (2)</summary><div class="inner">i</div></details>'
Check 'block: without count' (Get-HtmlBlock -Id 'x' -Title 'a' -Inner '') '<details class="block" id="x"><summary>a</summary><div class="inner"></div></details>'

# DC table: same records as Get-DcCheckLines.
$dl = [pscustomobject]@{ DcYes = 'y'; DcNo = 'n'; DcNotChecked = 'nc'; DcNoResult = 'nr'; DcNoRemote = 'norem'; DcBlocked = 'blk'; DcClosedAll = 'ca'
    DcClosedFrom = 'cf {0}'; DcUptimeOver = 'up {0}'; DcBootUnknown = 'bu' }
function DcT($Name, $Here, $Kind, $Ports, $Boot) {
    $remote = $null
    if ($Kind -eq 'Data') { $remote = [pscustomobject]@{ Kind = 'Data'; Message = ''; Ports = $Ports; BootMinutes = $Boot; BootError = '' } }
    elseif ($Kind) { $remote = [pscustomobject]@{ Kind = $Kind; Message = 'denied'; Ports = @{} } }
    [pscustomobject]@{ HostName = $Name; Here = $Here; Remote = $remote }
}
$fixedNow = [datetime]::new(2026, 11, 14, 12, 0, 0)
$dcRows = Get-DcTableRows -Dcs @(
    (DcT 'a.x' $true 'Data' @{ 'b.x' = $false; 'c.x' = $true } (40 * 1440))
    (DcT 'b.x' $false 'Data' @{ 'a.x' = $true } 60)
    (DcT 'c.x' $true 'Failed' @{} $null)
    (DcT 'd.x' $false 'Data' @{ 'a.x' = $true } $null)
) -Labels $dl -UptimeWarnDays 35 -Now $fixedNow
$dcShown = ($dcRows | ForEach-Object { '{0}|{1}|{2}|{3}|{4}|{5}|{6}' -f $_.DC, $_.Here, $_.Others, $_.LastBoot, $_.UptimeDays, $_.Note, $_.Warn }) -join ' / '
Check 'dc table rows' $dcShown ('a|y|b y, d y|05.10.2026 12:00|40|up 35|True / ' +
    'b|n|a n, d nr|14.11.2026 11:00|0|ca|True / ' +
    'c|y|a y, b nr, d nr|||norem|True / ' +
    'd|n|a nr, b nr|||bu|True')
$dcRows = Get-DcTableRows -Dcs @((DcT 'a.x' $true 'Data' @{ 'b.x' = $true } 1440), (DcT 'b.x' $false 'Data' @{ 'a.x' = $true } 1440)) -Labels $dl -UptimeWarnDays 35 -Now $fixedNow
Check 'dc table blocked path' (($dcRows | ForEach-Object { "$($_.DC):$($_.Note):$($_.Warn)" }) -join ',') 'a::False,b:blk:True'
$dcRows = Get-DcTableRows -Dcs @((DcT 'a.x' $true 'Data' @{ 'b.x' = $false } 1440), (DcT 'b.x' $true 'Data' @{ 'a.x' = $true } 1440)) -Labels $dl -UptimeWarnDays 35 -Now $fixedNow
Check 'dc table closed from another DC' (($dcRows | ForEach-Object { "$($_.DC):$($_.Note):$($_.Warn)" }) -join ',') 'a::False,b:cf a:True'
$dcRows = Get-DcTableRows -Dcs @((DcT 'a.x' $null $null @{} $null)) -Labels $dl -UptimeWarnDays 35 -Now $fixedNow
Check 'dc table not checked' "$($dcRows[0].Here)|$($dcRows[0].Others)|$($dcRows[0].Note)|$($dcRows[0].Warn)" 'nc|nc||False'
$dcEmpty = Get-DcTableRows -Dcs @() -Labels $dl
Check 'dc table empty' "$($dcEmpty -is [object[]])|$($dcEmpty.Count)" 'True|0'

$tl = [pscustomobject]@{ TombstoneNotSet = 'tn'; TombstoneLow = 'tl {0}'; TombstoneOk = 'to {0}'; TombstoneUnknown = 'tu {0}' }
function TombData($Checked, $Value, $Err = '') { [pscustomobject]@{ TombstoneChecked = $Checked; Tombstone = $Value; TombstoneError = $Err } }
$tombShown = @(
    (Get-TombstoneHtmlLine -Data (TombData $true $null) -Labels $tl)
    (Get-TombstoneHtmlLine -Data (TombData $true 179) -Labels $tl)
    (Get-TombstoneHtmlLine -Data (TombData $true 180) -Labels $tl)
    (Get-TombstoneHtmlLine -Data (TombData $true 'x<y') -Labels $tl)
    (Get-TombstoneHtmlLine -Data (TombData $true $null 'denied') -Labels $tl)
) | ForEach-Object { "$($_.Warn):$($_.Text)" }
Check 'tombstone html lines' ($tombShown -join ',') 'True:tn,True:tl 179,False:to 180,True:tu x<y,True:tu denied'
Check 'tombstone html not read' "$($null -eq (Get-TombstoneHtmlLine -Data (TombData $false $null) -Labels $tl))|$($null -eq (Get-TombstoneHtmlLine -Data $null -Labels $tl))" 'True|True'

$dcHtml = Get-HtmlDcSection -Data $null -Labels $real.Labels -Cfg $cfg
Check 'dc html without data' (($dcHtml.Contains([System.Net.WebUtility]::HtmlEncode($real.Labels.DcNoData))) -and ($dcHtml -notmatch '<table')) $true
$dcData = New-DcCheckData
$dcData.Checked = $true
$dcData.Failed = 'boom <x>'
$dcHtml = Get-HtmlDcSection -Data $dcData -Labels $real.Labels -Cfg $cfg
Check 'dc html failed check' $dcHtml.Contains([System.Net.WebUtility]::HtmlEncode($real.Labels.DcFailed.Replace('{0}', 'boom <x>'))) $true
$dcData = New-DcCheckData
$dcData.Checked = $true
$dcData.Dcs = @((DcT '<b>.x' $true 'Data' @{} 1440))
$dcData.TombstoneChecked = $true
$dcData.Tombstone = 180
$dcHtml = Get-HtmlDcSection -Data $dcData -Labels $real.Labels -Cfg $cfg -Now $fixedNow
Check 'dc html table' "$($dcHtml.Contains('<p class=""tomb"">'))|$($dcHtml.Contains('<td>&lt;b&gt;</td>'))|$($dcHtml.Contains('<b>'))|$([regex]::Matches($dcHtml, '<tr class=""warn"">').Count)" 'True|True|False|0'
Check 'dc html title count' $dcHtml.StartsWith('<section class="sec" id="dccheck"><h2>' + [System.Net.WebUtility]::HtmlEncode($real.Labels.DcCheckTitle) + ' (1)</h2>') $true
Check 'dc html port in header' $dcHtml.Contains('<th>' + [System.Net.WebUtility]::HtmlEncode($real.Labels.DcColHere.Replace('{0}', [string]$cfg.LdapPort)) + '</th>') $true

# --- 1.1.0: GPO grace after start or wake ---------------------------------------
function Awake($D, $Minutes, $Source = 'wake', $AwakeErr = '') {
    $D | Add-Member -NotePropertyName AwakeMinutes -NotePropertyValue $Minutes
    $D | Add-Member -NotePropertyName AwakeSource -NotePropertyValue $Source
    $D | Add-Member -NotePropertyName AwakeError -NotePropertyValue $AwakeErr
    $D
}
$r = Remote (Awake (Data 'A' 30) 40)
Check 'grace: woke 40 min ago is OK' "$($r.Status)|$((@($r._Details) -join ';') -match 'woke up 40 min ago, under GpoGraceMinutes \(120\): not GPO_STALE')" 'OK|True'
$r = Remote (Awake (Data 'A' $null) 10 'boot')
Check 'grace: started 10 min ago without any success is OK' "$($r.Status)|$((@($r._Details) -join ';') -match 'started 10 min ago')" 'OK|True'
Check 'grace: 119 min is OK' (Remote (Awake (Data 'A' 30) 119)).Status 'OK'
Check 'grace: 120 min is GPO_STALE' (Remote (Awake (Data 'A' 30) 120)).Status 'GPO_STALE'
$r = Remote (Awake (Data 'A' 30) 300)
Check 'grace: long awake keeps GPO_STALE with the time' "$($r.Status)|$((@($r._Details) -join ';') -match 'woke up 300 min ago')" 'GPO_STALE|True'
$r = Remote (Awake (Data 'A' 30) $null '' 'Access denied')
Check 'grace: unknown awake time is GPO_STALE with the reason' "$($r.Status)|$((@($r._Details) -join ';') -match 'Boot and wake time: Access denied')" 'GPO_STALE|True'
Check 'grace: no awake data at all is GPO_STALE' (Remote (Data 'A' 30)).Status 'GPO_STALE'
Check 'grace: fresh GPO errors still count' (Remote (Awake (Data 'A' 30 1) 40)).Status 'GPO_ERROR'
Check 'grace: fresh success is untouched' (Remote (Awake (Data 'A' 1) 40)).Status 'OK'
Check 'grace from config' $cfg.GpoGraceMinutes 120

# --- 1.1.1: every part of Reason from actions.json, durations and dates ----------
Check 'duration 0 min' (Format-ReasonDuration -Minutes 0 -Texts $real) $real.Reasons['DurationMinutes'].Replace('{0}', '0')
Check 'duration 59 min' (Format-ReasonDuration -Minutes 59 -Texts $real) $real.Reasons['DurationMinutes'].Replace('{0}', '59')
Check 'duration 60 min' (Format-ReasonDuration -Minutes 60 -Texts $real) $real.Reasons['DurationHours'].Replace('{0}', '1').Replace('{1}', '0')
Check 'duration 2879 min' (Format-ReasonDuration -Minutes 2879 -Texts $real) $real.Reasons['DurationHours'].Replace('{0}', '47').Replace('{1}', '59')
Check 'duration 2880 min' (Format-ReasonDuration -Minutes 2880 -Texts $real) $real.Reasons['DurationDays'].Replace('{0}', '2')
Check 'duration 10000 min' (Format-ReasonDuration -Minutes 10000 -Texts $real) $real.Reasons['DurationDays'].Replace('{0}', '6')
Check 'duration English fallback' "$(Format-ReasonDuration -Minutes 5 -Texts $noLabels)|$(Format-ReasonDuration -Minutes 125 -Texts $noLabels)|$(Format-ReasonDuration -Minutes 4000 -Texts $noLabels)" '5 min|2 h 5 min|2 days'
Check 'date in a label' (Format-ReasonLabel -Texts $real -Keys @('LastGpoSuccess') -Values @([datetime]::new(2026, 3, 4, 5, 6, 0)) -Fallback 'x') $real.Reasons['LastGpoSuccess'].Replace('{0}', '04.03.2026 05:06')
function ReasonRow([scriptblock]$Fill, $Status) {
    $r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
    & $Fill $r
    $r.Status = $Status
    Get-ReasonText -Row $r -Texts $real -Cfg $cfg
}
Check 'reason NO_WINRM' (ReasonRow { param($r) Set-NetworkResult -Row $r -Net ([pscustomobject]@{ Ip = '1.2.3.4'; Ips = @('1.2.3.4'); Resolved = $true; Port = $false; Ping = $true }) } 'NO_WINRM') $real.Reasons['NoWinRm']
Check 'reason NO_WINRM has the port' ($real.Reasons['NoWinRm'] -match ' 5985 ') $true
Check 'reason no PTR' (ReasonRow { param($r) Set-RemoteFailure -Row $r -Message 'Access is denied.' -ErrorCode '5'; Set-PtrResult -Row $r -Names @() } 'ACCESS_ERROR') ($real.Reasons['5'] + '; ' + $real.Reasons['NoPtr'])
$d = Awake (Data 'A' 30) 300
Check 'reason woke up with hours' (ReasonRow { param($r) Set-RemoteResult -Row $r -Data $d -Cfg $cfg -Now $now } 'GPO_STALE') ($real.Reasons['LastGpoSuccess'].Replace('{0}', $now.AddHours(-30).ToString('dd.MM.yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture)) + '; ' + $real.Reasons['WokeUp'].Replace('{0}', $real.Reasons['DurationHours'].Replace('{0}', '5').Replace('{1}', '0')))
$d = Awake (Data 'A' 30) 3000 'boot'
Check 'reason started with days' ((ReasonRow { param($r) Set-RemoteResult -Row $r -Data $d -Cfg $cfg -Now $now } 'GPO_STALE').EndsWith($real.Reasons['Started'].Replace('{0}', $real.Reasons['DurationDays'].Replace('{0}', '2')))) $true
$d = Awake (Data 'A' 30) $null '' 'denied'
Check 'reason awake unknown' ((ReasonRow { param($r) Set-RemoteResult -Row $r -Data $d -Cfg $cfg -Now $now } 'GPO_STALE').EndsWith($real.Reasons['AwakeUnknown'].Replace('{0}', 'denied'))) $true
$d = (Data 'A' $null)
Check 'reason no GPO success' (ReasonRow { param($r) Set-RemoteResult -Row $r -Data $d -Cfg $cfg -Now $now } 'GPO_STALE') $real.Reasons['NoGpoSuccess']
$d = (Data 'A' 1 0 0.5 0 0 'The log is locked')
Check 'reason GPO log' (ReasonRow { param($r) Set-RemoteResult -Row $r -Data $d -Cfg $cfg -Now $now } 'ACCESS_ERROR') $real.Reasons['GpoLog'].Replace('{0}', 'The log is locked')
$d = (Data 'A' 1 0 400)
Check 'reason clock offset' (ReasonRow { param($r) Set-RemoteResult -Row $r -Data $d -Cfg $cfg -Now $now } 'TIME_SKEW') $real.Reasons['ClockOffset'].Replace('{0}', '400')
$d = (Data 'A' 1 0 0.5 0 0 '' 'False')
Check 'reason secure channel broken' (ReasonRow { param($r) Set-RemoteResult -Row $r -Data $d -Cfg $cfg -Now $now } 'SECURE_CHANNEL_BROKEN') $real.Reasons['SecureChannelBroken'].Replace('{0}', '0x6fb').Replace('{1}', '1').Replace('{2}', ', DC DC1.corp.example.local')
$d = (Data 'A' 1 0 0.5 2 1)
Check 'reason GPO warnings and older errors' (ReasonRow { param($r) Set-RemoteResult -Row $r -Data $d -Cfg $cfg -Now $now } 'GPO_ERROR') ($real.Reasons['GpoWarnings'].Replace('{0}', '24').Replace('{1}', '2') + '; ' + $real.Reasons['GpoOlderErrors'].Replace('{0}', '24').Replace('{1}', '1'))
Check 'reason timeout from Complete-MissingRows' (ReasonRow { param($r) Complete-MissingRows -Rows @($r) } 'ACCESS_ERROR') $real.Reasons['timeout']
Check 'every reason label is used by the script' (@($script:ReasonNames | Where-Object { -not $real.Reasons.ContainsKey($_) }).Count) 0

# --- 1.1.0: excluded names ------------------------------------------------------
Check 'excluded name' (Test-InScope -Computer (Pc 'VCSA-02' 1 1) -Cfg $cfg) 'excluded name (vcsa-*)'
Check 'excluded name only by pattern' (Test-InScope -Computer (Pc 'XVCSA-02' 1 1) -Cfg $cfg) ''
$cr = Get-CleanupRows -ReportRows @(
    [pscustomobject]@{ Status = 'DEAD'; Name = 'E'; OS = 'w'; OU = 'x'; DaysSinceLogon = 400; DaysSincePwdSet = 91 }
    [pscustomobject]@{ Status = 'NO_AD_CONTACT_OFFLINE'; Name = 'F'; OS = 'w'; OU = 'x'; DaysSinceLogon = 100; DaysSincePwdSet = 90 }
    [pscustomobject]@{ Status = 'NO_AD_CONTACT_OFFLINE'; Name = 'G'; OS = 'w'; OU = 'x'; DaysSinceLogon = 100; DaysSincePwdSet = $null }
    [pscustomobject]@{ Status = 'OFFLINE'; Name = 'H'; OS = 'w'; OU = 'x'; DaysSinceLogon = 100; DaysSincePwdSet = 500 }
) -Cfg $cfg -Descriptions @{ E = 'old pc' }
Check 'cleanup rows' "$(($cr | ForEach-Object { $_.Name }) -join ',')|$($cr[0].Description)" 'E|old pc'
$emptyCsv = Join-Path $Sandbox 'empty-test.csv'
Export-ReportCsv -Rows @() -Columns $script:CleanupColumns -TextColumns @('Name') -Path $emptyCsv -Cfg $cfg
$emptyBytes = [IO.File]::ReadAllBytes($emptyCsv)
Check 'empty csv has BOM and header' "$($emptyBytes[0] -eq 0xEF)|$([IO.File]::ReadAllText($emptyCsv).Trim())" 'True|"Name","Status","Section","ManualReason","OS","OU","Enabled","LastLogonDate","PwdLastSetDate","DaysSinceLogon","DaysSincePwdSet","IP","Description","Action"'
Remove-CheckedItem -Path $emptyCsv -AllowedRoots @($Sandbox)
$o = Get-TestChannel 3 (NltestText 'Status = 0 0x0 NERR_Success'); Check 'nltest exit without code is Error' "$($o.Value)|$($o.Detail)" 'Error|Secure channel check: nltest exit 3 with status 0x0, DC DC1.corp.example.local'
$o = Get-TestChannel $null (NltestText 'Status = 0 0x0 NERR_Success'); Check 'nltest no exit code is Error' $o.Value 'Error'
$o = Get-TestChannel 0 'garbage'; Check 'nltest unreadable is Error' "$($o.Value)|$($o.Detail)" 'Error|Secure channel check: nltest output not readable, exit 0'
$o = Get-TestChannel 0 ''; Check 'nltest empty is Error' $o.Value 'Error'
$o = Get-TestChannel $null '' "nltest.exe not found`r`n"; Check 'nltest not run is Error' "$($o.Value)|$($o.Detail)" 'Error|Secure channel check: nltest.exe not found'
$d = (Data); $d.NltestError = 'nltest.exe not found'
$r = Remote $d; Check 'nltest error keeps OK' "$($r.Status)|$($r.SecureChannel)" 'OK|Error'
$d = (Data); $d.NltestExit = 0; $d.NltestOutput = 'garbage'
Check 'nltest unreadable keeps OK' (Remote $d).Status 'OK'

# Read-only: the remote block may only query the channel.
$blockCode = ($script:RemoteCheck.ToString() -split "`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
Check 'block uses sc_query' ($blockCode -match "'/sc_query:'") $true
Check 'block has no sc_verify, sc_reset or sc_change_pwd' ($blockCode -match 'sc_(verify|reset|change_pwd)') $false
Check 'block has no Test-ComputerSecureChannel' ($blockCode -match 'Test-ComputerSecureChannel') $false
Check 'secure false beats skew' (Remote (Data 'A' 1 0 400 0 0 '' 'False')).Status 'SECURE_CHANNEL_BROKEN'
Check 'secure false beats log error' (Remote (Data 'A' 1 0 0.5 0 0 'denied' 'False')).Status 'SECURE_CHANNEL_BROKEN'
Check 'wrong host beats secure false' (Remote (Data 'B' 1 0 0.5 0 0 '' 'False')).Status 'DNS_MISMATCH'
Check 'pwd flag holds over secure false' (Remote (Data 'A' 1 0 0.5 0 0 '' 'False') 40).Status 'NO_AD_CONTACT_ONLINE'

# --- Failures and PTR -------------------------------------------------------
function Failed($Pwd = 1) {
    $r = New-HealthRow -Computer (Pc 'A' $Pwd 1) -Cfg $cfg -Now $now
    Set-RemoteFailure -Row $r -Message "Access`r`nis denied"
    $r
}
$r = Failed; Check 'failure' "$($r.Status)|$($r._NeedsPtr)" 'ACCESS_ERROR|True'
Check 'failure single line' ((@($r._Details) -join ';') -cmatch '^Access is denied') $true
$r = Failed; Set-PtrResult -Row $r -Names @('OTHER.corp.example.local'); Check 'ptr other' $r.Status 'DNS_MISMATCH'
$r = Failed; Set-PtrResult -Row $r -Names @('a.corp.example.local', 'OTHER.x'); Check 'ptr one matches' $r.Status 'ACCESS_ERROR'
$r = Failed; Set-PtrResult -Row $r -Names @(); Check 'ptr none' "$($r.Status)|$((@($r._Details) -join ';') -match 'no PTR')" 'ACCESS_ERROR|True'
$r = Failed; Set-PtrResult -Row $r -Names $null; Check 'ptr null' $r.Status 'ACCESS_ERROR'
$r = Failed 40; Set-PtrResult -Row $r -Names @('OTHER.x'); Check 'ptr keeps pwd flag' "$($r.Status)|$((@($r._Details) -join ';') -match 'PTR points')" 'NO_AD_CONTACT_ONLINE|True'
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-RemoteFailure -Row $r -Message '' -Timeout
Check 'timeout' "$($r.Status)|$(@($r._Details) -join ';')|$($r._NeedsPtr)" 'ACCESS_ERROR|timeout|False'

# --- Real remote check block, run locally, against a fake SNTP server ---------
$ntp = [powershell]::Create().AddScript({
    param($Port, $SkewSec)
    $server = New-Object System.Net.Sockets.UdpClient $Port
    $server.Client.ReceiveTimeout = 15000
    $peer = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Any), 0
    $req = $server.Receive([ref]$peer)
    $rep = New-Object byte[] 48
    $rep[0] = 0x24; $rep[1] = 2
    [Array]::Copy($req, 40, $rep, 24, 8)
    $epoch = New-Object datetime 1900, 1, 1, 0, 0, 0, ([System.DateTimeKind]::Utc)
    $sec = [uint32][math]::Floor(([datetime]::UtcNow.AddSeconds($SkewSec) - $epoch).TotalSeconds)
    $bytes = [BitConverter]::GetBytes($sec); [Array]::Reverse($bytes)
    [Array]::Copy($bytes, 0, $rep, 32, 4); [Array]::Copy($bytes, 0, $rep, 40, 4)
    [void]$server.Send($rep, 48, $peer)
    $server.Close()
}).AddArgument(12399).AddArgument(-200)
$ntpHandle = $ntp.BeginInvoke()
Start-Sleep -Milliseconds 700
$local = & $script:RemoteCheck 'Microsoft-Windows-GroupPolicy/Operational' @($cfg.GpoSuccessEventIds) @(1, 2) @(3) 24 500 '127.0.0.1' 12399 3000 $cfg.DomainFqdn `
    $cfg.GpoLogReadEvents @(@($cfg.GpoEmptyCycleEventIds) + @($cfg.GpoEmptyCycleCodeEventIds)) $cfg.GpoCycleWindowSec
[void]$ntp.EndInvoke($ntpHandle); $ntp.Dispose()
Check 'block result is flat for remoting' ($local.EventsText -is [string]) $true
# This machine: LastBootUpTime is readable, so the awake time is known.
Check 'block awake time' "$(($null -ne $local.AwakeMinutes) -and ([double]$local.AwakeMinutes -ge 0))|$(@('boot', 'wake') -contains $local.AwakeSource)|$($local.AwakeError)" 'True|True|'
Check 'block reads the wake event read-only' ($blockCode -match "ProviderName = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1") $true
$parsedLocal = Get-GpoClassification -LastSuccessUtc $local.LastSuccessUtc -EventsText $local.EventsText -Cfg $cfg
Check 'block events can be read' ($parsedLocal.ErrorCount -ge 0) $true
Check 'block hostname' $local.Hostname $env:COMPUTERNAME
Check 'block offset is +200 (target ahead)' ([math]::Abs($local.OffsetSec - 200) -lt 2) $true
Check 'block no clock error' $local.ClockError ''
Check 'block ran nltest' "$($local.NltestError)|$($null -ne $local.NltestExit)" '|True'
Check 'block nltest output is flat' ($local.NltestOutput -is [string]) $true
$localChannel = Get-SecureChannelState -ExitCode $local.NltestExit -Output $local.NltestOutput -RunError $local.NltestError -BrokenCodes @($cfg.SecureChannelBrokenCodes)
Check 'block nltest output can be read' (@('True', 'False', 'Error') -contains $localChannel.Value) $true
Write-Host ("block on this workgroup machine: logError=[{0}] nltest exit=[{1}] channel=[{2}] detail=[{3}]" -f $local.LogError, $local.NltestExit, $localChannel.Value, $localChannel.Detail)
# 1.3.1: without a success event the block reads the registry; here it gives a time or an error.
$regState = if ($null -ne $local.LastSuccessUtc) { 'event' } elseif ($null -ne $local.GpoRegistryUtc) { 'registry' } elseif ($local.GpoRegistryError) { 'error' } else { 'none' }
Check 'block GPO registry fallback answers' (@('event', 'registry', 'error') -contains $regState) $true
Check 'block GPO registry time is UTC' ($(if ($null -ne $local.GpoRegistryUtc) { $local.GpoRegistryUtc.Kind } else { 'Utc' })) 'Utc'
Write-Host ("block GPO registry here: state=[{0}] time=[{1}] status=[{2}] error=[{3}]" -f $regState, $local.GpoRegistryUtc, $local.GpoRegistryStatus, $local.GpoRegistryError)
$local = & $script:RemoteCheck 'Microsoft-Windows-GroupPolicy/Operational' @($cfg.GpoSuccessEventIds) @(1, 2) @(3) 24 500 '127.0.0.1' 12398 300 $cfg.DomainFqdn `
    $cfg.GpoLogReadEvents @(@($cfg.GpoEmptyCycleEventIds) + @($cfg.GpoEmptyCycleCodeEventIds)) $cfg.GpoCycleWindowSec
Check 'block ntp no answer is reported' ([bool]$local.ClockError) $true
Check 'block ntp no answer no offset' ($null -eq $local.OffsetSec) $true

# --- Job reading ------------------------------------------------------------
function Child($State, $Output = @(), $Reason = $null) {
    [pscustomobject]@{ Location = 'A'; JobStateInfo = [pscustomobject]@{ State = $State; Reason = $Reason }; Output = $Output; Error = @() }
}
Check 'child data' (Get-RemoteOutcome -Child (Child 'Completed' @([pscustomobject]@{ Hostname = 'A' }))).Kind 'Data'
Check 'child running' (Get-RemoteOutcome -Child (Child 'Running')).Kind 'Timeout'
Check 'child not started' (Get-RemoteOutcome -Child (Child 'NotStarted')).Kind 'Timeout'
$o = Get-RemoteOutcome -Child (Child 'Failed' @() ([Exception]'Access is denied'))
Check 'child failed' "$($o.Kind)|$($o.Message)" 'Failed|Access is denied'
Check 'child empty' (Get-RemoteOutcome -Child (Child 'Completed')).Message 'no data returned'
Check 'child failed diagnostic' $o.Diagnostic 'State Failed | System.Exception | Access is denied'
Check 'child empty diagnostic' (Get-RemoteOutcome -Child (Child 'Completed')).Diagnostic 'State Completed | no data returned, no error recorded'

# Transport error as WinRM gives it: error code, inner exception, error ID from the record.
$inner = New-Object System.ComponentModel.Win32Exception 5
$transport = New-Object System.Management.Automation.Remoting.PSRemotingTransportException ("Connecting to remote server PC1.corp.example.local failed`r`nAccess is denied."), $inner
$transport.ErrorCode = 5
$record = New-Object System.Management.Automation.ErrorRecord $transport, 'AccessDenied,PSSessionStateBroken', ([System.Management.Automation.ErrorCategory]::OpenError), $null
$c = Child 'Failed' @() $transport
$c.Error = @($record)
$text = Get-RemoteErrorText -Child $c
Check 'error text has type' ($text -match '^System\.Management\.Automation\.Remoting\.PSRemotingTransportException \| ') $true
Check 'error text has code' ($text -match '\| ErrorCode 5 \|') $true
Check 'error text is one line' ($text -match '[\r\n]') $false
Check 'error text has inner' ($text -match '\| Inner: ') $true
Check 'error text has error ID' ($text -match '\| ErrorId AccessDenied,PSSessionStateBroken$') $true
$c = Child 'Failed'
$c.Error = @($record)
Check 'error text from record only' ((Get-RemoteErrorText -Child $c) -match '^System\.Management\.Automation\.Remoting\.PSRemotingTransportException') $true

Check 'error key FQDN and short name' (Get-RemoteErrorKey 'Server PC1.corp.x failed; pc1 said no' 'pc1.CORP.x') 'Server <target> failed; <target> said no'
Check 'error key IP' (Get-RemoteErrorKey 'at 10.1.2.3 port 5985' 'pc1') 'at <ip> port 5985'
Check 'error key regex chars in name' (Get-RemoteErrorKey 'a+b failed' 'a+b') '<target> failed'
Check 'error key keeps longer names' (Get-RemoteErrorKey 'pc10 and pc1-x' 'pc1') 'pc10 and pc1-x'

function Fail($Target, $Text, $Seconds, $Index) { [pscustomobject]@{ Target = $Target; Text = $Text; Seconds = $Seconds; Index = $Index } }
$sample = @(
    (Fail 'pc3.x' 'late error' 30 1)
    (Fail 'pc1.x' 'Server pc1.x: boom' 2 2)
    (Fail 'pc2.x' 'Server pc2.x: boom' 5 3)
    (Fail 'pc4.x' 'unknown time' $null 4)
    (Fail 'pc5.x' 'third' 10 5)
)
$lines = @(Get-RemoteErrorSummary -Failures $sample -Samples 2 -MaxChars 1000)
Check 'summary line count' $lines.Count 3
Check 'summary header' $lines[0] 'Remote errors: 5 failed machines, 4 distinct errors. First 2 by time:'
Check 'summary first by time' $lines[1] 'Remote error 1: 2 machines, at 2-5 sec, first pc1.x: Server <target>: boom'
Check 'summary second by time' $lines[2] 'Remote error 2: 1 machines, at 10-10 sec, first pc5.x: third'
$lines = @(Get-RemoteErrorSummary -Failures $sample -Samples 10 -MaxChars 1000)
Check 'summary unknown time last' $lines[4] 'Remote error 4: 1 machines, time unknown, first pc4.x: unknown time'
$lines = @(Get-RemoteErrorSummary -Failures @((Fail 'p' ('x' * 50) 1 1)) -Samples 5 -MaxChars 10)
Check 'summary text limit' $lines[1] 'Remote error 1: 1 machines, at 1-1 sec, first p: xxxxxxxxxx'
Check 'summary empty' (@(Get-RemoteErrorSummary -Failures @() -Samples 5 -MaxChars 10) -join '|') 'Remote errors: none.'

# --- CSV safety -------------------------------------------------------------
Check 'csv formula' (Get-CsvSafeText '=HYPERLINK("x")') "'=HYPERLINK(`"x`")"
Check 'csv plain' (Get-CsvSafeText 'plain') 'plain'

# --- Parallel worker with real sockets --------------------------------------
$listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 15985
$listener.Start()
$items = @(
    [pscustomobject]@{ Key = 'L'; DnsName = 'localhost' }
    [pscustomobject]@{ Key = 'N'; DnsName = 'no-such-host-zz.invalid' }
)
$opt = @{ DnsTimeoutMs = 2000; PingTimeoutMs = 500; PortTimeoutMs = 500; WinRmPort = 15985 }
$res = Invoke-ParallelWork -Items $items -Work $script:NetworkWork -Options $opt -Threads 5 -TimeoutSec 30 -Activity 'test'
Check 'worker resolves' $res['L'].Resolved $true
Check 'worker ping' $res['L'].Ping $true
Check 'worker port' $res['L'].Port $true
Check 'worker no dns' "$($res['N'].Resolved)|$($res['N'].DnsError)" 'False|not resolved in DNS'
$opt.WinRmPort = 15986
$res = Invoke-ParallelWork -Items $items -Work $script:NetworkWork -Options $opt -Threads 5 -TimeoutSec 30 -Activity 'test'
Check 'worker closed port' "$($res['L'].Ping)|$($res['L'].Port)" 'True|False'
$ptrRes = Invoke-ParallelWork -Items @([pscustomobject]@{ Key = 'P'; Ips = @('127.0.0.1') }) -Work $script:PtrWork -Options @{ DnsTimeoutMs = 2000 } -Threads 2 -TimeoutSec 30 -Activity 'test'
Check 'ptr worker returns' $ptrRes.ContainsKey('P') $true

# --- Stage limit: a stuck worker must not hang the run ------------------------
$slow = { param($Item, $Opt) Start-Sleep -Seconds 30; [pscustomobject]@{ Key = $Item.Key } }
$watch = [Diagnostics.Stopwatch]::StartNew()
$res = Invoke-ParallelWork -Items @([pscustomobject]@{ Key = 'S' }) -Work $slow -Options @{} -Threads 2 -TimeoutSec 2 -Activity 'stuck'
Check 'stuck worker absent' $res.ContainsKey('S') $false
Check 'stuck worker limited' ($watch.Elapsed.TotalSeconds -lt 10) $true

# --- 1.2.0: RDP certificate, GPO DC, Confidence, DC check -------------------------
Check 'rdp cn fqdn' (Get-RdpCertName 'CN=PC-008.corp.example.local') 'PC-008.corp.example.local'
Check 'rdp cn among other parts' (Get-RdpCertName 'O=x, cn=PC1, OU=y') 'PC1'
Check 'rdp cn quoted' (Get-RdpCertName 'CN="PC2.x"') 'PC2.x'
Check 'rdp cn missing' (Get-RdpCertName 'O=x') ''
Check 'rdp cn empty' (Get-RdpCertName '') ''
Check 'rdp cn hostile is refused' (Get-RdpCertName 'CN=<script>alert(1)</script>') ''
Check 'rdp cn with spaces is refused' (Get-RdpCertName 'CN=PC 1') ''
Check 'gpo dc from registry form' (Get-GpoDcName '\\DC03.corp.example.local') 'DC03'
Check 'gpo dc short' (Get-GpoDcName 'DC01') 'DC01'
Check 'gpo dc hostile is refused' (Get-GpoDcName '\\dc<b>') ''
Check 'gpo dc empty' (Get-GpoDcName '') ''

$rdpLabels = $real
function RdpItem($Ip, $Subject = '', $Err = '', $Connected = $true) { [pscustomobject]@{ Ip = $Ip; Connected = $Connected; Subject = $Subject; Error = $Err } }
function RdpRow($Name = 'A', $Pwd = 1, $Ips = @('10.20.9.21'), [switch]$NoWinRm) {
    $r = New-HealthRow -Computer (Pc $Name $Pwd 1) -Cfg $cfg -Now $now
    $r._Ips = @($Ips); $r.IP = $Ips[0]
    if ($NoWinRm) {
        Set-NetworkResult -Row $r -Net ([pscustomobject]@{ Ip = $Ips[0]; Ips = @($Ips); Resolved = $true; Port = $false; Ping = $true })
    } else {
        Set-RemoteFailure -Row $r -Message 'WinRM cannot process the request. The following error with errorcode 0x80090322 occurred' -ErrorCode '-2144108387'
    }
    $r
}
function RdpOf($Row, $Items) { Set-RdpResult -Row $Row -Result ([pscustomobject]@{ Key = $Row.Name; Items = @($Items) }) -Cfg $cfg }

# A field case: PC-009 has an old password and a stale A record
# to 10.20.9.21; the RDP certificate on that address says PC-008.
$r = RdpRow 'PC-009' 50
Check 'rdp candidate: remote failure' (Test-RdpCandidate -Row $r) $true
Check 'rdp other answer' (RdpOf $r @(RdpItem '10.20.9.21' 'CN=PC-008.corp.example.local')) 'Other'
Set-Confidence -Rows @($r) -NoneText $real.Labels.VerifiedNone
Check 'rdp PC-009 status, confidence, VerifiedBy' "$($r.Status)|$($r.Confidence)|$($r.VerifiedBy)|$($r._NeedsPtr)" "NO_AD_CONTACT_OFFLINE|Confirmed|$($real.Labels.VerifiedNone)|False"
Check 'rdp PC-009 reason is the proof only' (Get-ReasonText -Row $r -Texts $real -Cfg $cfg) $real.Reasons['RdpOther'].Replace('{0}', '10.20.9.21').Replace('{1}', 'PC-008')
Check 'rdp PC-009 reason text' (Get-ReasonText -Row $r -Texts $real -Cfg $cfg) ('IP 10.20.9.21 ' + [char]0x0435 + ' ' + [char]0x043D + [char]0x0430 + ' PC-008 (RDP ' + (-join [char[]](0x0441, 0x0435, 0x0440, 0x0442, 0x0438, 0x0444, 0x0438, 0x043A, 0x0430, 0x0442)) + ')')
Check 'rdp PC-009 details' ((@($r._Details) -join ';') -match 'IP 10\.20\.9\.21 is PC-008 \(RDP certificate\)') $true
# PC-008 itself: WinRM failed, the certificate has its own name.
$r = RdpRow 'PC-008' 1
Check 'rdp self answer' (RdpOf $r @(RdpItem '10.20.9.21' 'CN=PC-008.corp.example.local')) 'Self'
Set-Confidence -Rows @($r) -NoneText 'none'
Check 'rdp self keeps status, Confirmed by RDP' "$($r.Status)|$($r.Confidence)|$($r.VerifiedBy)|$($r._NeedsPtr)" 'ACCESS_ERROR|Confirmed|RDP|False'
Check 'rdp self reason' ((Get-ReasonText -Row $r -Texts $real -Cfg $cfg).EndsWith($real.Reasons['RdpSelf'].Replace('{0}', '10.20.9.21'))) $true
# Old password, certificate with its own name: confirmed, so NO_AD_CONTACT_ONLINE stays.
$r = RdpRow 'A' 50
[void](RdpOf $r @(RdpItem '10.20.9.21' 'CN=a.corp.example.local'))
Set-Confidence -Rows @($r) -NoneText 'none'
Check 'rdp self with old password and 0x80090322 is Confirmed' "$($r.Status)|$($r.Confidence)" 'NO_AD_CONTACT_ONLINE|Confirmed'
# Old password, no RDP: not confirmed.
$r = RdpRow 'A' 50
Check 'rdp no answer' (RdpOf $r @(RdpItem '10.20.9.21' '' 'no answer' $false)) 'None'
Set-Confidence -Rows @($r) -NoneText 'none'
Check 'rdp none with old password is unverified' "$($r.Status)|$($r.Confidence)|$($r.VerifiedBy)" 'NO_AD_CONTACT_UNVERIFIED|Unverified|none'
Check 'rdp none note in Details' ((@($r._Details) -join ';') -match 'RDP on IP 10\.20\.9\.21: no answer on port 3389') $true
$reason = Get-ReasonText -Row $r -Texts $real -Cfg $cfg
Check 'unverified reason starts with the doubt' $reason.StartsWith($real.Reasons['Unconfirmed'].Replace('{0}', '10.20.9.21')) $true
Check 'unverified reason has no RDP note' ($reason -match 'RDP') $false
# No old password: other name gives DNS_MISMATCH with the proof as Reason.
$r = RdpRow 'A' 1
[void](RdpOf $r @(RdpItem '10.20.9.21' 'CN=OTHER'))
Set-Confidence -Rows @($r) -NoneText 'none'
Check 'rdp other without old password' "$($r.Status)|$($r.Confidence)" 'DNS_MISMATCH|Likely'
Check 'rdp other DNS_MISMATCH reason' (Get-ReasonText -Row $r -Texts $real -Cfg $cfg) $real.Reasons['RdpOther'].Replace('{0}', '10.20.9.21').Replace('{1}', 'OTHER')
# NO_WINRM with RDP.
$r = RdpRow 'A' 1 -NoWinRm
Check 'rdp candidate: NO_WINRM' (Test-RdpCandidate -Row $r) $true
[void](RdpOf $r @(RdpItem '10.20.9.21' 'CN=A.x'))
Set-Confidence -Rows @($r) -NoneText 'none'
Check 'rdp NO_WINRM confirmed' "$($r.Status)|$($r.Confidence)|$($r.VerifiedBy)" 'NO_WINRM|Confirmed|RDP'
$r = RdpRow 'A' 50 -NoWinRm
Check 'rdp candidate: NO_AD_CONTACT_ONLINE' "$($r.Status)|$(Test-RdpCandidate -Row $r)" 'NO_AD_CONTACT_ONLINE|True'
[void](RdpOf $r @(RdpItem '10.20.9.21' 'CN=B.x'))
Check 'rdp NO_AD_CONTACT_ONLINE with other name goes offline' $r.Status 'NO_AD_CONTACT_OFFLINE'
# Two addresses: proof only when both answer with another name; one is enough to confirm.
$r = RdpRow 'A' 1 @('10.0.0.1', '10.0.0.2')
Check 'rdp partial' (RdpOf $r @((RdpItem '10.0.0.1' 'CN=B'), (RdpItem '10.0.0.2' '' 'no answer' $false))) 'Partial'
Check 'rdp partial keeps status' "$($r.Status)|$([bool]$r._ProofItem)" 'ACCESS_ERROR|False'
$r = RdpRow 'A' 1 @('10.0.0.1', '10.0.0.2')
Check 'rdp both other' (RdpOf $r @((RdpItem '10.0.0.1' 'CN=B'), (RdpItem '10.0.0.2' 'CN=C'))) 'Other'
Check 'rdp both other is proof' $r.Status 'DNS_MISMATCH'
$r = RdpRow 'A' 1 @('10.0.0.1', '10.0.0.2')
Check 'rdp self wins over other' (RdpOf $r @((RdpItem '10.0.0.1' 'CN=B'), (RdpItem '10.0.0.2' 'CN=A'))) 'Self'
Check 'rdp self wins status' "$($r.Status)|$($r._RdpSelf)" 'ACCESS_ERROR|True'
# Errors and unreadable names never change the status.
$r = RdpRow 'A' 1
Check 'rdp tls error' (RdpOf $r @(RdpItem '10.20.9.21' '' 'RDP without TLS (standard RDP security)')) 'None'
Check 'rdp tls error note' "$($r.Status)|$((@($r._Details) -join ';') -match 'RDP on IP 10\.20\.9\.21: RDP without TLS')" 'ACCESS_ERROR|True'
$r = RdpRow 'A' 1
Check 'rdp hostile name' (RdpOf $r @(RdpItem '10.20.9.21' 'CN=<b>x</b>')) 'None'
Check 'rdp hostile name note' ((@($r._Details) -join ';') -match 'certificate name not readable') $true
$r = RdpRow 'A' 1
Check 'rdp no result' (Set-RdpResult -Row $r -Result $null -Cfg $cfg) 'None'
Check 'rdp no result note' ((@($r._Details) -join ';') -match 'RDP check returned no result') $true
# Who is no candidate.
$r = Remote (Data)
Check 'rdp not for WinRM confirmed' (Test-RdpCandidate -Row $r) $false
$r = RdpRow 'A' 1; $r._ProofItem = 'x'
Check 'rdp not for proven rows' (Test-RdpCandidate -Row $r) $false
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net ([pscustomobject]@{ Ip = '10.0.0.1'; Ips = @('10.0.0.1'); Resolved = $true; Port = $false; Ping = $false })
Check 'rdp not for OFFLINE' (Test-RdpCandidate -Row $r) $false
$r = RdpRow 'A' 1; $r._Ips = @()
Check 'rdp not without an address' (Test-RdpCandidate -Row $r) $false
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
$r._Ips = @('10.0.0.1'); $r.IP = '10.0.0.1'; Set-RemoteFailure -Row $r -Message '' -Timeout
Check 'rdp for a timeout too' (Test-RdpCandidate -Row $r) $true

# Confidence for the other paths.
$r = Remote (Data); Set-Confidence -Rows @($r) -NoneText 'none'
Check 'confidence WinRM' "$($r.Status)|$($r.Confidence)|$($r.VerifiedBy)" 'OK|Confirmed|WinRM'
$r = Remote (Data) 40; Set-Confidence -Rows @($r) -NoneText 'none'
Check 'confidence WinRM with old password stays online' "$($r.Status)|$($r.Confidence)" 'NO_AD_CONTACT_ONLINE|Unverified'
$r = Remote (Data 'B'); Set-Confidence -Rows @($r) -NoneText 'none'
Check 'confidence answers as other' "$($r.Status)|$($r.Confidence)" 'DNS_MISMATCH|Likely'
$r = Remote (Data 'B') 40; Set-Confidence -Rows @($r) -NoneText 'none'
Check 'answers as other with old password is offline' "$($r.Status)|$($r.Confidence)" 'NO_AD_CONTACT_OFFLINE|Confirmed'
$r = Failed 40; Set-PtrResult -Row $r -Names @('OTHER.x'); Set-Confidence -Rows @($r) -NoneText 'none'
Check 'ptr with old password is unverified' "$($r.Status)|$($r.Confidence)" 'NO_AD_CONTACT_UNVERIFIED|Unverified'
$r = New-HealthRow -Computer (Pc 'A' 400 400) -Cfg $cfg -Now $now; Set-Confidence -Rows @($r) -NoneText 'none'
Check 'confidence DEAD' "$($r.Status)|$($r.Confidence)" 'DEAD|Likely'
Check 'unverified status is in config' "$(@($cfg.StatusOrder) -contains 'NO_AD_CONTACT_UNVERIFIED')|$(@($cfg.ActionStatuses) -contains 'NO_AD_CONTACT_UNVERIFIED')" 'True|True'
Check 'unverified action text' ($real.Actions['NO_AD_CONTACT_UNVERIFIED'].Length -gt 50) $true

# GPO DC from the remote data.
$d = (Data); $d | Add-Member -NotePropertyName GpoDc -NotePropertyValue '\\DC03.corp.example.local'
$r = Remote $d
Check 'gpo dc column' "$($r.GpoDC)|$((@($r._Details) -join ';') -match 'GPO DC')" 'DC03|False'
$d = (Data); $d | Add-Member -NotePropertyName GpoDcError -NotePropertyValue 'no DCName'
$r = Remote $d
Check 'gpo dc error note, not in Reason' "$($r.GpoDC)|$((@($r._Details) -join ';') -match 'GPO DC: no DCName')|$((Get-ReasonText -Row $r -Texts $real -Cfg $cfg) -match 'DCName')" '|True|False'
$d = (Data); $d | Add-Member -NotePropertyName GpoDc -NotePropertyValue '\\x<y>'
Check 'gpo dc hostile value' ((@((Remote $d)._Details) -join ';') -match 'GPO DC: name not readable') $true

# --- 1.2.0 additions: second port try, DEAD on the network, cleanup, SecureChannelDC, IP input ---
# Second port try: the rescued machine goes on to the remote stage with a note only.
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net ([pscustomobject]@{ Ip = '10.0.0.1'; Ips = @('10.0.0.1'); Resolved = $true; Ping = $true; Port = $true; PortRetried = $true; PortRescued = $true })
Check 'port rescued goes on' "$($r.Status)|$($r._Done)|$($r._Responds)" '|False|True'
Check 'port rescued note, not in Reason' "$((@($r._Details) -join ';') -match 'WinRM port answered on the second try')|$($r._NoReason.Count)" 'True|1'
Check 'config PortTimeoutMs' $cfg.PortTimeoutMs 3000
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net (Net $true $false $false)
Check 'offline does not respond' $r._Responds $false
# DEAD gets the network result, keeps its status, and answers mean "not for cleanup".
function DeadRow($Net, $Pwd = 400) { $x = New-HealthRow -Computer (Pc 'D' $Pwd 400) -Cfg $cfg -Now $now; Set-DeadNetworkResult -Row $x -Net $Net; $x }
$r = DeadRow (Net $true $true $false)
Check 'dead ping responds' "$($r.Status)|$($r._Responds)|$($r.IP)|$((@($r._Details) -join ';') -match 'Answers on the network \(ping\): not a cleanup candidate')" 'DEAD|True|10.0.0.1|True'
$r = DeadRow (Net $true $false $true)
Check 'dead port responds' ((@($r._Details) -join ';') -match '\(WinRM port\)') $true
$r = DeadRow (Net $true $false $false)
Check 'dead silent' "$($r.Status)|$($r._Responds)|$(@($r._Details).Count)" 'DEAD|False|1'
$r = DeadRow (Net $false $false $false)
Check 'dead no dns' "$($r.Status)|$($r._Responds)" 'DEAD|False'
$r = DeadRow $null
Check 'dead no result fails closed' "$($r.Status)|$($r._Responds)|$((@($r._Details) -join ';') -match 'no result: not a cleanup candidate')" 'DEAD|True|True'
Check 'dead reason unchanged' ((Get-ReasonText -Row $r -Texts $real -Cfg $cfg) -match 'cleanup') $false
# RDP for DEAD: only when it answers.
$r = DeadRow (Net $true $false $false)
Check 'rdp not for silent DEAD' (Test-RdpCandidate -Row $r) $false
$r = DeadRow (Net $true $true $false)
Check 'rdp for answering DEAD' (Test-RdpCandidate -Row $r) $true
Check 'dead rdp self' (RdpOf $r @(RdpItem '10.0.0.1' 'CN=D.corp.example.local')) 'Self'
Set-Confidence -Rows @($r) -NoneText 'none'
Check 'dead confirmed by RDP is NO_AD_CONTACT_ONLINE' "$($r.Status)|$($r.Confidence)|$($r.VerifiedBy)" 'NO_AD_CONTACT_ONLINE|Likely|RDP'
Check 'dead confirmed reason has the password age' ((Get-ReasonText -Row $r -Texts $real -Cfg $cfg).Contains($real.Reasons['PwdAge'].Replace('{0}', '400'))) $true
$r = DeadRow (Net $true $true $false) 5
[void](RdpOf $r @(RdpItem '10.0.0.1' 'CN=D'))
Set-Confidence -Rows @($r) -NoneText 'none'
Check 'dead confirmed with fresh password stays DEAD' "$($r.Status)|$($r.Confidence)|$((@($r._Details) -join ';') -match 'password is recent')" 'DEAD|Unverified|True'
$r = DeadRow (Net $true $true $false)
Check 'dead rdp other' (RdpOf $r @(RdpItem '10.0.0.1' 'CN=OTHER')) 'Other'
Set-Confidence -Rows @($r) -NoneText 'none'
Check 'dead rdp other stays DEAD, Confirmed (no logon + RDP of another machine)' "$($r.Status)|$($r.Confidence)|$($r._Responds)" 'DEAD|Confirmed|True'
$r = DeadRow (Net $true $true $false)
Check 'dead rdp none' (RdpOf $r @(RdpItem '10.0.0.1' '' 'no answer' $false)) 'None'
Set-Confidence -Rows @($r) -NoneText 'none'
Check 'dead rdp none stays DEAD' "$($r.Status)|$($r.Confidence)" 'DEAD|Unverified'
# Cleanup: only what does not answer.
$cleanInput = @(
    [pscustomobject]@{ Status = 'DEAD'; Name = 'S'; OS = 'w'; OU = 'x'; DaysSinceLogon = 400; DaysSincePwdSet = 400 }
    [pscustomobject]@{ Status = 'DEAD'; Name = 'R'; OS = 'w'; OU = 'x'; DaysSinceLogon = 400; DaysSincePwdSet = 400 }
    [pscustomobject]@{ Status = 'NO_AD_CONTACT_OFFLINE'; Name = 'P'; OS = 'w'; OU = 'x'; DaysSinceLogon = 100; DaysSincePwdSet = 100 }
)
$cr = Get-CleanupRows -ReportRows $cleanInput -Cfg $cfg -Descriptions @{} -Responds @{ R = $true; P = $true }
Check 'cleanup leaves out answering machines' (($cr | ForEach-Object { $_.Name }) -join ',') 'S'
$cr = Get-CleanupRows -ReportRows $cleanInput -Cfg $cfg -Descriptions @{}
Check 'cleanup without Responds keeps all' (($cr | ForEach-Object { $_.Name }) -join ',') 'S,R,P'
# SecureChannelDC: from the nltest output, also when the channel is not OK.
$okOut = (@('Trusted DC Name \\DC01.corp.example.local', 'Trusted DC Connection Status Status = 0 0x0 NERR_Success') -join [string][char]0x1E)
$badOut = (@('Trusted DC Name \\DC02.corp.example.local', 'Trusted DC Connection Status Status = 1311 0x51f ERROR_NO_LOGON_SERVERS') -join [string][char]0x1E)
Check 'channel dc ok' (Get-SecureChannelState -ExitCode 0 -Output $okOut -RunError '' -BrokenCodes @(0x6fb)).Dc 'DC01.corp.example.local'
Check 'channel dc on error' (Get-SecureChannelState -ExitCode 1 -Output $badOut -RunError '' -BrokenCodes @(0x6fb)).Dc 'DC02.corp.example.local'
Check 'channel dc on run error' (Get-SecureChannelState -ExitCode $null -Output '' -RunError 'boom' -BrokenCodes @(0x6fb)).Dc ''
$r = Remote (Data)
Check 'SecureChannelDC column, short name' $r.SecureChannelDC 'DC1'
$sumRows = @(
    [pscustomobject]@{ SecureChannel = 'True'; SecureChannelDC = 'DC2' }
    [pscustomobject]@{ SecureChannel = 'True'; SecureChannelDC = 'dc1' }
    [pscustomobject]@{ SecureChannel = 'Error'; SecureChannelDC = 'DC1' }
    [pscustomobject]@{ SecureChannel = 'Error'; SecureChannelDC = '' }
    [pscustomobject]@{ SecureChannel = ''; SecureChannelDC = '' }
)
Check 'secure channel DC summary' (Get-SecureChannelDcSummary -Rows $sumRows) 'Secure channel DC: DC1 2, DC2 1; DC not known 1 (of 4 machines with remote data).'
Check 'secure channel DC summary empty' (Get-SecureChannelDcSummary -Rows @([pscustomobject]@{ SecureChannel = ''; SecureChannelDC = '' })) 'Secure channel DC: no machine with remote data.'
# -ComputerName with an IP address.
$msg = ''; try { Resolve-IpComputerName -Ip '999.1.1.1' -TimeoutMs 500 } catch { $msg = $_.Exception.Message }
Check 'ip input invalid' $msg '-ComputerName: 999.1.1.1 is not a valid IPv4 address.'
$msg = ''; try { Resolve-IpComputerName -Ip '10.01.1.1' -TimeoutMs 500 } catch { $msg = $_.Exception.Message }
Check 'ip input leading zero' ($msg -match 'not a valid IPv4') $true
$localName = Resolve-IpComputerName -Ip '127.0.0.1' -TimeoutMs 3000
Check 'ip input real PTR of 127.0.0.1' ($localName -match '^[A-Za-z0-9_-]{1,63}$') $true
Write-Host "PTR of 127.0.0.1 on this machine: [$localName]"
$global:PtrAnswer = ''
function Get-PtrHostName { param($Address, $TimeoutMs) $global:PtrAnswer }
$msg = ''; try { Resolve-IpComputerName -Ip '10.9.9.9' -TimeoutMs 500 } catch { $msg = $_.Exception.Message }
Check 'ip input without PTR stops' $msg '-ComputerName: no PTR record with a computer name for IP 10.9.9.9. Give the computer name instead of the address.'
$global:PtrAnswer = '10.9.9.9'
$msg = ''; try { Resolve-IpComputerName -Ip '10.9.9.9' -TimeoutMs 500 } catch { $msg = $_.Exception.Message }
Check 'ip input PTR equal to the IP stops' ($msg -match 'no PTR record') $true
$global:PtrAnswer = 'bad<name>.x'
$msg = ''; try { Resolve-IpComputerName -Ip '10.9.9.9' -TimeoutMs 500 } catch { $msg = $_.Exception.Message }
Check 'ip input hostile PTR stops' ($msg -match 'no PTR record') $true
$global:PtrAnswer = 'DEADPC.corp.example.local'
Check 'ip input short name' (Resolve-IpComputerName -Ip '10.9.9.9' -TimeoutMs 500) 'DEADPC'

# --- 1.2.1: scope key, script machine ---------------------------------------------
Check 'scope key domain' (Get-ScopeKey -Names $null -Base '' -MockFile '' -Cfg $cfg) 'Domain: corp.example.local'
Check 'scope key OU' (Get-ScopeKey -Names $null -Base ' OU=Office1,DC=x ' -MockFile '' -Cfg $cfg) 'OU: OU=Office1,DC=x'
Check 'scope key names sorted, upper, unique' (Get-ScopeKey -Names @('b', 'A', ' a ') -Base 'OU=x' -MockFile '' -Cfg $cfg) 'Computers: A, B'
Check 'scope key mock' (Get-ScopeKey -Names $null -Base '' -MockFile 'C:\x\m.json' -Cfg $cfg) 'MOCK DATA: m.json'
# No @(): the function returns the array with the unary comma.
$localIps = Get-LocalIPv4
Check 'local IPv4 only' "$($localIps -is [string[]])|$(@($localIps | Where-Object { ($_ -notmatch '^\d{1,3}(\.\d{1,3}){3}$') -or ($_ -like '127.*') }).Count)" 'True|0'
Write-Host "Local IPv4 on this machine: [$($localIps -join ', ')]"
$script:ScriptHostName = 'MYPC'
Check 'script machine is out of scope' (Test-InScope -Computer (Pc 'mypc' 1 1) -Cfg $cfg) 'this is the machine running the script'
Check 'other machine stays in scope' (Test-InScope -Computer (Pc 'MYPC2' 1 1) -Cfg $cfg) ''
$script:ScriptHostName = ''
Check 'no script machine name, no exclusion' (Test-InScope -Computer (Pc 'MYPC' 1 1) -Cfg $cfg) ''
function HostRow($Pwd, $Ips, $Logon = 1) {
    $x = New-HealthRow -Computer (Pc 'OLDPC' $Pwd $Logon) -Cfg $cfg -Now $now
    $net = [pscustomobject]@{ Ip = $Ips[0]; Ips = @($Ips); Resolved = $true; Ping = $true; Port = $true }
    if ($x._Dead) { Set-DeadNetworkResult -Row $x -Net $net } else { Set-NetworkResult -Row $x -Net $net }
    $x
}
$r = HostRow 50 @('10.20.11.23')
Check 'script machine IP marks one' (Set-ScriptHostIpResults -Rows @($r) -HostName 'MYPC' -HostIps @('10.20.11.23', '10.1.1.1')) 1
Set-Confidence -Rows @($r) -NoneText 'none'
Check 'script machine IP with old password' "$($r.Status)|$($r._Done)|$($r.Confidence)|$(Test-RdpCandidate -Row $r)|$($r._NeedsPtr)" 'NO_AD_CONTACT_OFFLINE|True|Confirmed|False|False'
Check 'script machine IP reason' (Get-ReasonText -Row $r -Texts $real -Cfg $cfg) $real.Reasons['ScriptHostIp'].Replace('{0}', '10.20.11.23').Replace('{1}', 'MYPC')
$r = HostRow 1 @('10.20.11.23')
[void](Set-ScriptHostIpResults -Rows @($r) -HostName 'MYPC' -HostIps @('10.20.11.23'))
Check 'script machine IP without old password' "$($r.Status)|$($r._Done)" 'DNS_MISMATCH|True'
$r = HostRow 400 @('10.20.11.23') 400
[void](Set-ScriptHostIpResults -Rows @($r) -HostName 'MYPC' -HostIps @('10.20.11.23'))
Check 'script machine IP keeps DEAD, no RDP' "$($r.Status)|$(Test-RdpCandidate -Row $r)|$($r._Responds)" 'DEAD|False|True'
$r = HostRow 1 @('10.20.11.23', '10.5.5.5')
Check 'script machine IP partly is a note' "$(Set-ScriptHostIpResults -Rows @($r) -HostName 'MYPC' -HostIps @('10.20.11.23'))|$($r.Status)|$((@($r._Details) -join ';') -match 'is an address of the machine running the script')" '0||True'
$r = HostRow 1 @('10.5.5.5')
Check 'script machine IP no match' "$(Set-ScriptHostIpResults -Rows @($r) -HostName 'MYPC' -HostIps @('10.20.11.23'))|$($r.Status)" '0|'
Check 'script machine no local IPs' (Set-ScriptHostIpResults -Rows @($r) -HostName 'MYPC' -HostIps @()) 0

# Action rows: Confirmed first, then the rest, each in report order.
$ar2 = Get-ActionRows -ReportRows @(
    [pscustomobject]@{ Status = 'NO_AD_CONTACT_UNVERIFIED'; Name = 'U'; IP = '1'; OU = 'x'; Details = ''; Confidence = 'Unverified' }
    [pscustomobject]@{ Status = 'ACCESS_ERROR'; Name = 'C'; IP = '2'; OU = 'x'; Details = ''; Confidence = 'Confirmed' }
    [pscustomobject]@{ Status = 'DNS_MISMATCH'; Name = 'L'; IP = '3'; OU = 'x'; Details = ''; Confidence = 'Likely' }
    [pscustomobject]@{ Status = 'GPO_ERROR'; Name = 'G'; IP = '4'; OU = 'x'; Details = ''; Confidence = 'Confirmed' }
) -RowsByName @{} -Cfg $cfg -Texts $real -Previous $null
Check 'action sections order' (($ar2 | ForEach-Object { "$($_.Name):$($_.Confidence)" }) -join ',') 'C:Confirmed,G:Confirmed,U:Unverified,L:Likely'
$sections = Get-HtmlActionBlocks -ActionRows $ar2 -Labels $real.Labels -Cfg $cfg
Check 'html two sections' (($sections.IndexOf('<details class="block" id="action" open><summary>' + $real.Labels.ActionTitle + ' (2)</summary>') -ge 0) -and ($sections.IndexOf('<details class="block" id="check"><summary>' + $real.Labels.CheckTitle + ' (2)</summary>') -gt $sections.IndexOf('<h2 id="action">'))) $true
Check 'html section status groups' ([regex]::Matches($sections, '<details class="status" id="(action|check)-st-[A-Z_]+">').Count) 4

# DC check lines.
$portsSample = ConvertFrom-PortsText -Text ('DC1.X' + [char]0x1F + '1' + [char]0x1E + 'dc2.x' + [char]0x1F + '0' + [char]0x1E + 'junk')
$portsShown = @($portsSample.Keys | Sort-Object | ForEach-Object { '{0}={1}' -f $_, $portsSample[$_] }) -join ','
Check 'ports text' $portsShown 'dc1.x=True,dc2.x=False'
function DcR($Name, $Here, $Kind = 'Data', $Ports = @{}, $Message = '') {
    [pscustomobject]@{ HostName = $Name; Here = $Here; Remote = $(if ($Kind) { [pscustomobject]@{ Kind = $Kind; Message = $Message; Ports = $Ports } }) }
}
$dcLines = @(Get-DcCheckLines -Dcs @(
    (DcR 'DC01.x' $true 'Data' @{ 'dc02.x' = $true; 'dc03.x' = $true })
    (DcR 'DC02.x' $true 'Failed' @{} 'Access is denied.')
    (DcR 'DC03.x' $false 'Data' @{ 'dc01.x' = $true })
    (DcR 'DC04.x' $false 'Data' @{})
) -Port 389)
$dcText = ($dcLines | ForEach-Object { "$($_.Level) $($_.Text)" }) -join "`n"
Check 'dc header' $dcLines[0].Text 'DC check: 4 domain controllers, TCP 389, from this machine and from each DC.'
Check 'dc no remote access' ($dcText -match 'WARN DC check: no check from DC02: Access is denied\.') $true
Check 'dc open everywhere' ($dcText -match 'INFO DC check: DC01: open from this machine; from DC03 open, DC04 no result\.') $true
Check 'dc path blocked' ($dcText -match 'WARN DC check: DC03 is closed on port 389 from this machine but open from DC01: the path from this machine is blocked, the DC answers\.') $true
Check 'dc closed line' ($dcText -match 'WARN DC check: DC03: CLOSED from this machine; from DC01 open, DC04 no result\.') $true
Check 'dc closed without any proof' ($dcText -match 'DC04 is closed') $false
$dcLines = @(Get-DcCheckLines -Dcs @((DcR 'A.x' $false 'Data' @{}), (DcR 'B.x' $true 'Data' @{ 'a.x' = $false })) -Port 389)
Check 'dc closed from everywhere' ((($dcLines | ForEach-Object { $_.Text }) -join "`n") -match 'A is closed on port 389 from this machine and from every DC that checked it\.') $true
Check 'dc none found' (@(Get-DcCheckLines -Dcs @() -Port 389))[0].Text 'DC check: no domain controllers found.'
Check 'dc not checked from DCs' (@(Get-DcCheckLines -Dcs @((DcR 'A.x' $true $null)) -Port 389))[1].Text 'DC check: A: open from this machine.'

# The port check block, run here against a listener.
$dcListener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 15390
$dcListener.Start()
$dcLocal = & $script:DcPortCheck @('127.0.0.1', 'no-such-host-zz.invalid') 15390 500
$dcListener.Stop()
$dcPorts = ConvertFrom-PortsText -Text $dcLocal.PortsText
Check 'dc block open and unresolved' "$($dcPorts['127.0.0.1'])|$($dcPorts['no-such-host-zz.invalid'])|$($dcLocal.Hostname -eq $env:COMPUTERNAME)" 'True|False|True'
$dcBlock = ($script:DcPortCheck.ToString() -split "`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
Check 'dc block only connects' ($dcBlock -match 'Set-|Remove-|New-Item|Invoke-Expression|Start-Process') $false

# RDP worker against a fake RDP server on this machine: real sockets and a real TLS handshake.
# In-memory self-signed certificate (.NET 4.7.2+), nothing goes to the certificate store.
function New-TestPfx([string]$Subject) {
    $rsa = [System.Security.Cryptography.RSA]::Create(2048)
    $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new($Subject, $rsa,
        [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
    $cert = $request.CreateSelfSigned([DateTimeOffset]::Now.AddDays(-1), [DateTimeOffset]::Now.AddDays(1))
    $pfx = $cert.Export([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx)
    $cert.Dispose(); $rsa.Dispose()
    , $pfx
}
$script:RdpPfx = New-TestPfx 'CN=RDPPEER.mock.invalid'
$script:FakeRdp = {
    param($Address, $Port, $Mode, $Pfx)
    $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Parse($Address)), $Port
    $listener.Start()
    try {
        if (-not $listener.Server.Poll(60000000, [System.Net.Sockets.SelectMode]::SelectRead)) { return 'no client' }
        $client = $listener.AcceptTcpClient()
        $stream = $client.GetStream(); $stream.ReadTimeout = 10000
        $buffer = New-Object byte[] 19; $read = 0
        while ($read -lt 19) { $n = $stream.Read($buffer, $read, 19 - $read); if ($n -le 0) { break }; $read += $n }
        $seen = ($buffer | ForEach-Object { '{0:X2}' -f $_ }) -join ' '
        switch ($Mode) {
            'tls' {
                [byte[]]$answer = 3, 0, 0, 19, 14, 0xD0, 0, 0, 0x12, 0x34, 0, 2, 0, 8, 0, 1, 0, 0, 0
                $stream.Write($answer, 0, 19)
                $cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, $Pfx)
                $ssl = New-Object System.Net.Security.SslStream($stream, $false)
                try { $ssl.AuthenticateAsServer($cert, $false, [System.Security.Authentication.SslProtocols]::Tls12, $false) } finally { $ssl.Dispose(); $cert.Dispose() }
            }
            'fail' { [byte[]]$answer = 3, 0, 0, 19, 14, 0xD0, 0, 0, 0x12, 0x34, 0, 3, 0, 8, 0, 5, 0, 0, 0; $stream.Write($answer, 0, 19) }
            'legacy' { [byte[]]$answer = 3, 0, 0, 11, 6, 0xD0, 0, 0, 0x12, 0x34, 0; $stream.Write($answer, 0, 11) }
            'http' { $bytes = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 400 Bad Request`r`n`r`n"); $stream.Write($bytes, 0, $bytes.Length) }
        }
        $client.Close()
        return $seen
    } finally {
        $listener.Stop()
    }
}
function Start-FakeRdp($Mode, $Address, $Port, $Pfx) {
    $server = [powershell]::Create().AddScript($script:FakeRdp.ToString()).AddArgument($Address).AddArgument($Port).AddArgument($Mode).AddArgument($Pfx)
    [pscustomobject]@{ Shell = $server; Handle = $server.BeginInvoke() }
}
function Invoke-FakeRdp($Mode, $Address = '127.0.0.9', $Port = 13389) {
    $server = [powershell]::Create().AddScript($script:FakeRdp.ToString()).AddArgument($Address).AddArgument($Port).AddArgument($Mode).AddArgument($script:RdpPfx)
    $handle = $server.BeginInvoke()
    Start-Sleep -Milliseconds 500
    $res = Invoke-ParallelWork -Items @([pscustomobject]@{ Key = 'R'; Ips = @($Address) }) -Work $script:RdpWork `
        -Options @{ RdpPort = $Port; RdpTimeoutMs = 3000 } -Threads 2 -TimeoutSec 30 -Activity 'test'
    $seen = @($server.EndInvoke($handle)) -join ''
    $server.Dispose()
    [pscustomobject]@{ Item = @($res['R'].Items)[0]; Seen = $seen }
}
$x = Invoke-FakeRdp 'tls'
Check 'rdp worker sends the 19 byte request' $x.Seen '03 00 00 13 0E E0 00 00 00 00 00 01 00 08 00 03 00 00 00'
Check 'rdp worker reads the certificate' "$($x.Item.Connected)|$($x.Item.Subject)|$($x.Item.Error)" 'True|CN=RDPPEER.mock.invalid|'
$x = Invoke-FakeRdp 'fail'
Check 'rdp worker negotiation failure' "$($x.Item.Connected)|$($x.Item.Subject)|$($x.Item.Error)" 'True||RDP negotiation failure code 5'
$x = Invoke-FakeRdp 'legacy'
Check 'rdp worker legacy RDP' $x.Item.Error 'RDP without TLS (standard RDP security)'
$x = Invoke-FakeRdp 'http'
Check 'rdp worker not RDP' $x.Item.Error 'not an RDP answer'
$res = Invoke-ParallelWork -Items @([pscustomobject]@{ Key = 'R'; Ips = @('127.0.0.9') }) -Work $script:RdpWork -Options @{ RdpPort = 13388; RdpTimeoutMs = 1000 } -Threads 2 -TimeoutSec 30 -Activity 'test'
$item = @($res['R'].Items)[0]
Check 'rdp worker closed port' "$($item.Connected)|$([bool]$item.Error)|$($item.Subject)" 'False|True|'
$rdpBlock = ($script:RdpWork.ToString() -split "`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
Check 'rdp worker sends no credentials' ($rdpBlock -match 'Credential|Password|NetworkCredential|AuthenticateAsServer') $false

# The remote block returns the GPO DC fields (this workgroup machine has no GPO history).
$gpoLocal = & $script:RemoteCheck 'Microsoft-Windows-GroupPolicy/Operational' @($cfg.GpoSuccessEventIds) @(1, 2) @(3) 24 10 '' 123 100 $cfg.DomainFqdn `
    $cfg.GpoLogReadEvents @(@($cfg.GpoEmptyCycleEventIds) + @($cfg.GpoEmptyCycleCodeEventIds)) $cfg.GpoCycleWindowSec
Check 'block GPO DC fields' "$($null -ne $gpoLocal.PSObject.Properties['GpoDc'])|$([bool]($gpoLocal.GpoDc -or $gpoLocal.GpoDcError))" 'True|True'
Write-Host ("block GPO DC on this machine: dc=[{0}] source=[{1}] error=[{2}]" -f $gpoLocal.GpoDc, $gpoLocal.GpoDcSource, $gpoLocal.GpoDcError)
Check 'block GPO DC is read only' ($blockCode -match 'Set-ItemProperty|New-ItemProperty|Remove-ItemProperty') $false

# --- 1.2.1: last boot and uptime ------------------------------------------------------
Check 'block boot minutes on this machine' (($null -ne $gpoLocal.BootMinutes) -and ([double]$gpoLocal.BootMinutes -ge 0)) $true
$dcLocal = & $script:DcPortCheck @('127.0.0.1') 1 200
Check 'DC block boot minutes on this machine' "$(($null -ne $dcLocal.BootMinutes) -and ([double]$dcLocal.BootMinutes -ge 0))|$($dcLocal.BootError)" 'True|'
$fixed = [datetime]'2026-11-09T21:00:00'
$b = Get-BootInfo -BootMinutes 720000 -Now $fixed
Check 'boot info DC03 case' "$($b.LastBoot)|$($b.UptimeDays)" "$($fixed.AddMinutes(-720000).ToString('dd.MM.yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture))|500"
Check 'boot info day boundary' (Get-BootInfo -BootMinutes 1439 -Now $fixed).UptimeDays 0
Check 'boot info string value' (Get-BootInfo -BootMinutes '2880' -Now $fixed).UptimeDays 2
Check 'boot info empty' "$($null -eq (Get-BootInfo -BootMinutes $null -Now $fixed))|$($null -eq (Get-BootInfo -BootMinutes '' -Now $fixed))|$($null -eq (Get-BootInfo -BootMinutes -5 -Now $fixed))|$($null -eq (Get-BootInfo -BootMinutes 'x' -Now $fixed))" 'True|True|True|True'
function BootRow($Os, $Minutes, $Answer = 'A') {
    $c = Pc 'A' 1 1; $c.OperatingSystem = $Os
    $x = New-HealthRow -Computer $c -Cfg $cfg -Now $now
    $d = (Data $Answer); $d | Add-Member -NotePropertyName BootMinutes -NotePropertyValue $Minutes
    Set-RemoteResult -Row $x -Data $d -Cfg $cfg -Now $now
    $x
}
$r = BootRow 'Windows Server 2019 Standard' (36 * 1440)
Check 'server over the limit: note, status stays' "$($r.Status)|$($r.UptimeDays)|$((@($r._Details) -join ';') -match 'No restart for 36 days \(updates are probably missing\)')" 'OK|36|True'
Check 'server uptime Reason label' ((Get-ReasonText -Row $r -Texts $real -Cfg $cfg).Contains($real.Reasons['NoRestart'].Replace('{0}', '36'))) $true
$r = BootRow 'Windows Server 2019 Standard' (35 * 1440 + 100)
Check 'server at the limit: no note' "$($r.UptimeDays)|$((@($r._Details) -join ';') -match 'No restart')" '35|False'
$r = BootRow 'Windows 11 Pro' (300 * 1440)
Check 'workstation: column only (Fast Startup)' "$($r.Status)|$($r.UptimeDays)|$((@($r._Details) -join ';') -match 'No restart')" 'OK|300|False'
$r = BootRow 'Windows Server 2019 Standard' (300 * 1440) 'OTHER'
Check 'wrong host: no boot data' "$($r.Status)|$($r.LastBoot)|$($null -eq $r.UptimeDays)" 'DNS_MISMATCH||True'
$r = BootRow 'Windows Server 2019 Standard' $null
Check 'no boot time: empty columns' "$($r.LastBoot)|$($null -eq $r.UptimeDays)" '|True'
$upRows = @(
    [pscustomobject]@{ Name = 'S1'; OS = 'Windows Server 2016'; UptimeDays = 10; LastBoot = 'b1' }
    [pscustomobject]@{ Name = 'S2'; OS = 'Windows Server 2019'; UptimeDays = 500; LastBoot = 'b2' }
    [pscustomobject]@{ Name = 'W1'; OS = 'Windows 10 Pro'; UptimeDays = 900; LastBoot = 'b3' }
    [pscustomobject]@{ Name = 'S3'; OS = 'Windows Server 2022'; UptimeDays = $null; LastBoot = '' }
    [pscustomobject]@{ Name = 'S0'; OS = 'Windows Server 2022'; UptimeDays = 10; LastBoot = 'b4' }
)
$up = @(Get-UptimeTopLines -Rows $upRows -Max 2 -WarnDays 35)
Check 'uptime top lines' (($up | ForEach-Object { "$($_.Level) $($_.Text)" }) -join ' / ') 'INFO Uptime: 3 servers with a boot time, 1 over UptimeWarnDays (35). Top 2: / WARN Uptime 1: S2, 500 days, last boot b2 / INFO Uptime 2: S0, 10 days, last boot b4'
Check 'uptime top lines without servers' (@(Get-UptimeTopLines -Rows @($upRows[2]) -Max 10 -WarnDays 35))[0].Text 'Uptime: no server with a boot time.'
$dcBoot = @(
    [pscustomobject]@{ HostName = 'dc03.x'; Here = $true; Remote = [pscustomobject]@{ Kind = 'Data'; Message = ''; Ports = @{}; BootMinutes = 720000; BootError = '' } }
    [pscustomobject]@{ HostName = 'dc01.x'; Here = $true; Remote = [pscustomobject]@{ Kind = 'Data'; Message = ''; Ports = @{}; BootMinutes = 1440; BootError = '' } }
    [pscustomobject]@{ HostName = 'dc02.x'; Here = $true; Remote = [pscustomobject]@{ Kind = 'Data'; Message = ''; Ports = @{}; BootMinutes = $null; BootError = 'Access denied' } }
    [pscustomobject]@{ HostName = 'dc04.x'; Here = $true; Remote = [pscustomobject]@{ Kind = 'Failed'; Message = 'no access'; Ports = @{} } }
)
$dcText = (@(Get-DcCheckLines -Dcs $dcBoot -Port 389 -UptimeWarnDays 35 -Now $fixed) | ForEach-Object { "$($_.Level) $($_.Text)" }) -join "`n"
Check 'DC uptime over the limit' ($dcText -match "WARN DC check: dc03: last boot \d\d\.\d\d\.\d{4} \d\d:\d\d, uptime 500 days, over UptimeWarnDays \(35\): updates are probably missing\.") $true
Check 'DC uptime fine' ($dcText -match 'INFO DC check: dc01: last boot 08\.11\.2026 21:00, uptime 1 days\.') $true
Check 'DC uptime not readable' ($dcText -match 'WARN DC check: dc02: last boot not readable: Access denied\.') $true
Check 'DC uptime not for a failed DC' ($dcText -match 'dc04: last boot') $false
$t = Get-TombstoneLine -Value $null
Check 'tombstone not set' "$($t.Level)|$($t.Text)" 'WARN|DC check: tombstoneLifetime is not set, so 60 days (legacy default); DCs offline longer than that must not be reconnected.'
$t = Get-TombstoneLine -Value 60
Check 'tombstone 60' "$($t.Level)|$($t.Text)" 'WARN|DC check: tombstoneLifetime is 60 days (under 180, the default since Windows Server 2003 SP1); DCs offline longer than that must not be reconnected.'
Check 'tombstone 179 warns, 180 not' "$((Get-TombstoneLine -Value 179).Level)|$((Get-TombstoneLine -Value 180).Level)|$((Get-TombstoneLine -Value 180).Text)" 'WARN|INFO|DC check: tombstoneLifetime is 180 days.'
Check 'tombstone hostile value' (Get-TombstoneLine -Value 'x<y>').Text 'DC check: tombstoneLifetime is not readable: x<y>.'
Check 'DC uptime off without the limit'((@(Get-DcCheckLines -Dcs $dcBoot -Port 389) | ForEach-Object { $_.Text }) -join '|' -match 'last boot') $false

# --- 1.3.1: second WinRM try, RPC/SMB check, GPO time from the registry ---
Check 'retry: no outcome' (Test-RemoteRetry -Outcome $null) $true
Check 'retry: data never' (Test-RemoteRetry -Outcome ([pscustomobject]@{ Kind = 'Data'; Message = ''; ErrorCode = '' })) $false
Check 'retry: timeout' (Test-RemoteRetry -Outcome ([pscustomobject]@{ Kind = 'Timeout'; Message = ''; ErrorCode = '' })) $true
Check 'retry: access denied' (Test-RemoteRetry -Outcome ([pscustomobject]@{ Kind = 'Failed'; Message = 'Access is denied'; ErrorCode = '5' })) $true
Check 'retry: not for Kerberos skew by hex' (Test-RemoteRetry -Outcome ([pscustomobject]@{ Kind = 'Failed'; Message = 'errorcode 0x80090324 skew'; ErrorCode = '-2144108387' })) $false
Check 'retry: not for Kerberos skew by 1398' (Test-RemoteRetry -Outcome ([pscustomobject]@{ Kind = 'Failed'; Message = 'clock'; ErrorCode = '1398' })) $false
# 2.2.1: Kerberos 0x80090322 is the second exception; every other failure keeps its second try.
$krbFail = [pscustomobject]@{ Kind = 'Failed'; Data = $null; Message = 'The following error with errorcode 0x80090322 occurred'; ErrorCode = '-2144108387' }
Check '2.2.1 retry: not for Kerberos 0x80090322 in the message' (Test-RemoteRetry -Outcome $krbFail) $false
Check '2.2.1 retry: not for 0x80090322 as the code' (Test-RemoteRetry -Outcome ([pscustomobject]@{ Kind = 'Failed'; Message = 'x'; ErrorCode = '0x80090322' })) $false
Check '2.2.1 retry: another Kerberos error still gets it' (Test-RemoteRetry -Outcome ([pscustomobject]@{ Kind = 'Failed'; Message = 'errorcode 0x80090311 occurred'; ErrorCode = '-2144108387' })) $true
Check '2.2.1 retry: the transport code alone still gets it' (Test-RemoteRetry -Outcome ([pscustomobject]@{ Kind = 'Failed'; Message = 'WinRM cannot process the request'; ErrorCode = '-2144108387' })) $true
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-RemoteOutcome -Row $r -Outcome $krbFail -Cfg $cfg -Now $now
Check '2.2.1 no retry: status, no second try marked, the RPC/SMB check still runs' "$($r.Status)|$($r._WinRmRetried)|$($r._RpcCheck)" 'ACCESS_ERROR|False|True'
Check '2.2.1 no retry: Reason says it' (Get-ReasonText -Row $r -Texts ([pscustomobject]@{ Reasons = $real.Reasons }) -Cfg $cfg) ($real.Reasons['0x80090322'] + '; ' + $real.Reasons['WinRmNoRetry'])
Set-SoftwareOutcome -Row $r -Outcome $krbFail
Check '2.2.1 no retry: the software is not checked, with its own reason' $r._SwState 'Kerberos'
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now; $r._WinRmRetried = $true
Set-SoftwareOutcome -Row $r -Outcome $krbFail
Check '2.2.1 0x80090322 on the second try: the reason does not say there was none' $r._SwState 'Failed'
# The whole remote stage: which targets go to the second pass.
$passes = & {
    $script:PassTargets = @()
    function Invoke-RemotePass {
        param($Targets, $Cfg, $Arguments, $ThrottleLimit, $OpenTimeoutSec, $MachineTimeoutSec, $Label)
        $script:PassTargets += , (@($Targets | Sort-Object) -join ',')
        $answers = @{}
        foreach ($x in $Targets) {
            $answers[$x] = switch -regex ($x) {
                '^krb'    { $krbFail }
                '^denied' { [pscustomobject]@{ Kind = 'Failed'; Data = $null; Message = 'Access is denied.'; ErrorCode = '5' } }
                '^clock'  { [pscustomobject]@{ Kind = 'Failed'; Data = $null; Message = 'errorcode 0x80090324 clock'; ErrorCode = '' } }
                '^slow'   { [pscustomobject]@{ Kind = 'Timeout'; Data = $null; Message = ''; ErrorCode = '' } }
            }
        }
        $answers
    }
    $stageRows = @(foreach ($n in 'krb', 'denied', 'clock', 'slow') { $x = New-HealthRow -Computer (Pc $n 1 1) -Cfg $cfg -Now $now; $x._DnsName = "$n.x"; $x })
    Invoke-RemoteStage -Rows $stageRows -Cfg $cfg -ClockReference 'dc' -Now $now | Out-Null
    $script:PassTargets
}
Check '2.2.1 remote stage: the second pass is without 0x80090322' ($passes -join ' / ') 'clock.x,denied.x,krb.x,slow.x / denied.x,slow.x'
Check 'no answer code' (Test-WinRmNoAnswer -Outcome ([pscustomobject]@{ Message = 'x'; ErrorCode = '-2144108250' })) $true
Check 'no answer hex in message' (Test-WinRmNoAnswer -Outcome ([pscustomobject]@{ Message = 'failed: 0x80338126 timed out'; ErrorCode = '' })) $true
Check 'no answer not for 5' (Test-WinRmNoAnswer -Outcome ([pscustomobject]@{ Message = 'Access is denied'; ErrorCode = '5' })) $false
$retryTexts = [pscustomobject]@{ Reasons = $real.Reasons }
function RetryRow($Outcome, $Pwd = 1) {
    $r = New-HealthRow -Computer (Pc 'A' $Pwd 1) -Cfg $cfg -Now $now
    Set-RetryOutcome -Row $r -Outcome $Outcome -Cfg $cfg -Now $now
    $r.Details = $r._Details -join '; '
    $r
}
$r = RetryRow ([pscustomobject]@{ Kind = 'Data'; Data = (Data); Message = ''; ErrorCode = '' })
Check 'retry answered: real status and note' "$($r.Status)|$($r._WinRmRetried)|$($r._WinRmRescued)|$($r._RpcCheck)|$($r.Details -match 'WinRM slow: answered on the second try \(OpenTimeout 120 sec\)')" 'OK|True|True|False|True'
$r = RetryRow ([pscustomobject]@{ Kind = 'Data'; Data = (Data 'A' 30); Message = ''; ErrorCode = '' })
Check 'retry answered: reason says WinRM is slow' ((Get-ReasonText -Row $r -Texts $retryTexts -Cfg $cfg).Contains($real.Reasons['WinRmSlow'])) $true
$r = RetryRow ([pscustomobject]@{ Kind = 'Failed'; Data = $null; Message = 'The WinRM client cannot complete the operation within the time specified.'; ErrorCode = '-2144108250' })
Check 'retry no answer: status, PTR, RPC' "$($r.Status)|$($r._NeedsPtr)|$($r._RpcCheck)|$($r._WinRmRescued)" 'ACCESS_ERROR|True|True|False'
Check 'retry no answer: details' $r.Details 'WinRM did not answer within 120 sec on the second try: [-2144108250] The WinRM client cannot complete the operation within the time specified.'
Check 'retry no answer: reason' (Get-ReasonText -Row $r -Texts $retryTexts -Cfg $cfg) $real.Reasons['WinRmNoAnswer']
Check 'retry no answer: label has the retry limit' ($real.Reasons['WinRmNoAnswer'] -match ' 120 ') $true
$r = RetryRow ([pscustomobject]@{ Kind = 'Timeout'; Data = $null; Message = ''; ErrorCode = ''; TimeoutKind = 'Machine' })
Check 'retry machine timeout' "$($r.Status)|$($r._NeedsPtr)|$($r._RpcCheck)|$($r.Details)" 'ACCESS_ERROR|False|True|timeout: did not finish within 300 sec on the second try either'
Check 'retry machine timeout reason' (Get-ReasonText -Row $r -Texts $retryTexts -Cfg $cfg) $real.Reasons['WinRmRetryTimeout']
$r = RetryRow ([pscustomobject]@{ Kind = 'Timeout'; Data = $null; Message = ''; ErrorCode = ''; TimeoutKind = 'Stage' })
Check 'retry stage timeout' "$($r.Details)|$((Get-ReasonText -Row $r -Texts $retryTexts -Cfg $cfg) -eq $real.Reasons['WinRmRetryNotRun'])" 'timeout: the second try did not finish before the stage limit (2400 sec)|True'
$r = RetryRow ([pscustomobject]@{ Kind = 'Failed'; Data = $null; Message = 'Access is denied.'; ErrorCode = '5' })
Check 'retry other error: label and the same failure' (Get-ReasonText -Row $r -Texts $retryTexts -Cfg $cfg) ($real.Reasons['5'] + '; ' + $real.Reasons['WinRmRetryFailed'])
$r = RetryRow ([pscustomobject]@{ Kind = 'Failed'; Data = $null; Message = 'errorcode 0x80090324 clock'; ErrorCode = '' })
Check 'retry Kerberos skew on the second try' "$($r.Status)|$($r._RpcCheck)" 'TIME_SKEW|False'
$r = RetryRow $null
Check 'retry no outcome' "$($r.Status)|$($r._RpcCheck)|$($r.Details)" 'ACCESS_ERROR|True|second WinRM try: no data returned on the second try'
$r = RetryRow ([pscustomobject]@{ Kind = 'Timeout'; Data = $null; Message = ''; ErrorCode = ''; TimeoutKind = 'Machine' }) 50
Check 'retry with old password stays NO_AD_CONTACT' $r.Status 'NO_AD_CONTACT_ONLINE'
# RPC/SMB result
function RpcRow($Result) {
    $r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
    $kind = Set-RpcResult -Row $r -Result $Result -Cfg $cfg
    [pscustomobject]@{ Kind = $kind; Details = ($r._Details -join '; '); Reason = (Get-ReasonText -Row $r -Texts $retryTexts -Cfg $cfg); Status = $r.Status }
}
$x = RpcRow $null
Check 'rpc no result' "$($x.Kind)|$($x.Details)|$($x.Reason)" "NoResult|RPC/SMB check returned no result|$($real.Reasons['RpcNoResult'])"
$x = RpcRow ([pscustomobject]@{ Rpc = $false; Smb = $false; Service = ''; ServiceError = '' })
Check 'rpc none' "$($x.Kind)|$($x.Details)" 'None|no answer on RPC/SMB either (TCP 135 and 445 closed)'
Check 'rpc none reason' $x.Reason $real.Reasons['RpcNone']
Check 'rpc none label has the ports' ($real.Reasons['RpcNone'] -match '135' -and $real.Reasons['RpcNone'] -match '445') $true
$x = RpcRow ([pscustomobject]@{ Rpc = $true; Smb = $true; Service = 'Running, Automatic'; ServiceError = '' })
Check 'rpc service' "$($x.Kind)|$($x.Details)" 'Service|RPC/SMB answer (TCP 135, 445 open), WinRM service: Running, Automatic'
Check 'rpc service reason' $x.Reason ($real.Reasons['RpcService'].Replace('{0}', 'Running, Automatic').Replace('{1}', '135, 445'))
$x = RpcRow ([pscustomobject]@{ Rpc = $false; Smb = $true; Service = ''; ServiceError = "Cannot open Service Control Manager on computer 'x'.`r`nAccess is denied" })
Check 'rpc service not read' "$($x.Kind)|$($x.Details)" "Unread|RPC/SMB answer (TCP 445 open), WinRM service not read: Cannot open Service Control Manager on computer 'x'. Access is denied"
$x = RpcRow ([pscustomobject]@{ Rpc = $true; Smb = $false; Service = '<b>Running</b>'; ServiceError = '' })
Check 'rpc hostile service text is not shown' "$($x.Kind)|$($x.Details)" 'Unread|RPC/SMB answer (TCP 135 open), WinRM service not read: state not readable'
Check 'rpc never changes the status' $x.Status ''
# The worker itself: closed ports give no service read; an open port and a name that is this
# machine read the real service, read only.
$w = & $script:RpcWork ([pscustomobject]@{ Key = 'K'; Ip = '127.0.0.1'; DnsName = 'localhost' }) @{ RpcPort = 13136; SmbPort = 13446; TimeoutMs = 300 }
Check 'rpc worker closed ports' "$($w.Rpc)|$($w.Smb)|$($w.Service)|$($w.ServiceError)" 'False|False||'
$w = & $script:RpcWork ([pscustomobject]@{ Key = 'K'; Ip = ''; DnsName = 'localhost' }) @{ RpcPort = 13136; SmbPort = 13446; TimeoutMs = 300 }
Check 'rpc worker without an address' "$($w.Rpc)|$($w.Smb)" 'False|False'
$rpcListener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Parse('127.0.0.1')), 13446
$rpcListener.Start()
$w = & $script:RpcWork ([pscustomobject]@{ Key = 'K'; Ip = '127.0.0.1'; DnsName = 'localhost' }) @{ RpcPort = 13136; SmbPort = 13446; TimeoutMs = 1000 }
$rpcListener.Stop()
Check 'rpc worker open port reads the service' "$($w.Rpc)|$($w.Smb)|$(($w.Service -match '^(Running|Stopped|Paused|StartPending|StopPending), ') -or [bool]$w.ServiceError)" 'False|True|True'
Write-Host ("rpc worker here: service=[{0}] error=[{1}]" -f $w.Service, $w.ServiceError)
Check 'rpc worker is read only' ($script:RpcWork.ToString() -match '(Start|Stop|Set|Restart)-Service|\.Start\(|\.Stop\(\)') $false
# GPO time from the registry
function RegData($HoursAgo, $Status = $null, $RegError = '') {
    $d = (Data 'A' $null)
    $d | Add-Member -NotePropertyName GpoRegistryUtc -NotePropertyValue $(if ($null -ne $HoursAgo) { $now.AddHours(-$HoursAgo).ToUniversalTime() })
    $d | Add-Member -NotePropertyName GpoRegistryStatus -NotePropertyValue $Status
    $d | Add-Member -NotePropertyName GpoRegistryError -NotePropertyValue $RegError
    $d
}
$r = Remote (RegData 30)
Check 'registry: stale from the registry time' "$($r.Status)|$($r.LastGpoSuccess -eq $now.AddHours(-30).ToString('yyyy-MM-dd HH:mm'))|$(@($r._Details) -contains 'Last GPO run from the registry: no success event in the log')|$(@($r._Details) -contains 'No successful computer GPO event in the log')" 'GPO_STALE|True|True|False'
$reason = Get-ReasonText -Row $r -Texts $retryTexts -Cfg $cfg
Check 'registry: reason has the date and the source' (($reason -match [regex]::Escape($now.AddHours(-30).ToString('dd.MM.yyyy HH:mm', [Globalization.CultureInfo]::InvariantCulture))) -and $reason.Contains($real.Reasons['GpoRegistry'])) $true
Check 'registry: fresh time is OK' (Remote (RegData 1 0)).Status 'OK'
$r = Remote (RegData 1 1)
Check 'registry: failed run is not a success' "$($r.Status)|$($r.LastGpoSuccess)|$(@($r._Details) -contains 'GPO registry: the last run ended with status 0x1, not a success')" 'GPO_STALE||True'
$r = Remote (RegData $null $null 'Cannot find path')
Check 'registry: error is a note, no success' "$($r.Status)|$(@($r._Details) -contains 'GPO registry: Cannot find path')|$($r._NoReason.Contains('GPO registry: Cannot find path'))" 'GPO_STALE|True|True'
$d = RegData 1 0
$d.LastSuccessUtc = $now.AddHours(-40).ToUniversalTime()
# 2.0.1: the newer of the two dates counts; the older log date stays in Details.
$r = Remote $d
Check 'registry: a newer registry run wins over an older event' "$($r.Status)|$($r.LastGpoSuccess -eq $now.AddHours(-1).ToString('yyyy-MM-dd HH:mm'))|$(@($r._Details | Where-Object { $_ -like 'Last GPO run from the registry (*), newer than the log (*)' }).Count)" 'OK|True|1'
$d = RegData 50 0
$d.LastSuccessUtc = $now.AddHours(-40).ToUniversalTime()
$r = Remote $d
Check 'registry: an older registry run, the event wins' "$($r.Status)|$($r.LastGpoSuccess -eq $now.AddHours(-40).ToString('yyyy-MM-dd HH:mm'))|$(@($r._Details | Where-Object { $_.StartsWith('Last GPO run from the registry ') -and $_.Contains('newer than the log') }).Count)" 'GPO_STALE|True|0'
$d = RegData 1 1
$d.LastSuccessUtc = $now.AddHours(-40).ToUniversalTime()
Check 'registry: a newer failed registry run does not win' (Remote $d).LastGpoSuccess $now.AddHours(-40).ToString('yyyy-MM-dd HH:mm')
$d = RegData 1 0
$d.LastSuccessUtc = $now.AddHours(-1).AddSeconds(-30).ToUniversalTime()
Check 'registry: within GpoRegistryMatchSec it is the same run, the event stays' (Remote $d).LastGpoSuccess $now.AddHours(-1).AddSeconds(-30).ToString('yyyy-MM-dd HH:mm')
$d = RegData 1 0
$d.LogError = 'access denied'
Check 'registry: not used when the log is not readable' (Remote $d).Status 'ACCESS_ERROR'
# Fresh errors count against the registry time: an error newer than the registry run is GPO_ERROR.
$d = RegData 5 0
$d.EventsText = ConvertTo-EventsText -Events @([pscustomobject]@{ HoursAgo = 1; Level = 2; Id = 1058; Message = 'boom' }) -NowUtc $now.ToUniversalTime()
Check 'registry: error after the registry run' (Remote $d).Status 'GPO_ERROR'
Check 'block reads the registry state key read-only' ($blockCode.Contains('Group Policy\State\Machine\Extension-List\{00000000-0000-0000-0000-000000000000}')) $true
# The HTML line for the second tries
$line = Get-HtmlRetryLine -Stats ([pscustomobject]@{ WinRmRetried = 7; WinRmRescued = 3; PortRetried = 2; PortRescued = 1; RpcChecked = 5; RpcAnswered = 4; RpcServiceRead = 2 }) -Labels @{ RetrySummary = 'a {0} b {1} c {2} d {3} e {4} f {5} g {6} <x>' }
Check 'html retry line' $line '<p class="retry">a 7 b 3 c 2 d 1 e 5 f 4 g 2 &lt;x&gt;</p>'
Check 'html retry line without stats' (Get-HtmlRetryLine -Stats $null -Labels @{ RetrySummary = 'x' }) ''
# 1.3.1: @() around an empty List[object] throws "Argument types do not match" on 5.1; the
# cleanup at the end of every run must not.
$script:RemoteJobs.Clear()
$cleanup = 'ok'
try { Stop-RemoteJob } catch { $cleanup = $_.Exception.Message }
Check 'job cleanup with no remote job' $cleanup 'ok'


# --- End to end with mocked AD and WinRM --------------------------------------
$machines = @(
    (Pc 'GOOD' 5 1 515 $null $true 'localhost')
    (Pc 'SLOW' 5 1 515 $null $true 'LOCALHOST.')
    (Pc 'DENIED' 5 1 515 $null $true '127.0.0.1')
    (Pc 'FORMULA' 5 1 515 $null $true '127.0.0.2')
    (Pc 'EMPTY' 5 1 515 $null $true '127.0.0.3')
    (Pc 'BROKEN' 50 2 515 $null $true '127.0.0.4')
    (Pc 'TWIN' 5 1 515 $null $true 'localhost')
    (Pc 'LOST' 5 1 515 $null $true '127.0.0.5')
    (Pc 'QUEUED' 5 1 515 $null $true '127.0.0.6')
    (Pc 'DEADPC' 400 400)
    (Pc 'NODNS' 5 1 515 $null $true 'no-such-host-zz.invalid')
    (Pc 'STALEPWD' 50 2 515 $null $true 'no-such-host-zy.invalid')
    (Pc 'DC1' 5 1 516)
    (Pc 'OLD' 5 1 515 'CN=OLD,OU=Disabled Computers,DC=corp,DC=local')
)
function global:Get-ADComputer {
    param($Filter, $Server, $Properties, $SearchBase, $ResultPageSize)
    $global:MockNameQueries++
    if ($Filter -match "Name -eq '(.+)'") { return $machines | Where-Object Name -EQ $Matches[1] }
}
# The domain scope goes through one LDAP search. Same scope as the script functions, so
# this replaces the real search; the conversion is the real one.
function Invoke-AdComputerSearch {
    param($Server, $Base, $Cfg)
    $global:MockDomainQueries++
    $global:MockLdap = "$Server|$Base|$($Cfg.AdPageSize)"
    return , (ConvertFrom-AdSearchResults -Results @(foreach ($m in $machines) { FakeLdap $m }))
}
# The DC list: 127.0.0.7 (listener on the LDAP port) and 127.0.0.8 (closed).
function global:Get-ADDomainController {
    param([switch]$Discover, $DomainName, $Filter, $Server)
    if ($Filter) {
        $global:MockDcServer = $Server
        return @([pscustomobject]@{ HostName = '127.0.0.8' }, [pscustomobject]@{ HostName = '127.0.0.7' }, [pscustomobject]@{ HostName = 'bad/name' })
    }
    [pscustomobject]@{ HostName = @('dc1.corp.example.local') }
}
function global:Import-Module { param($Name) }
# tombstoneLifetime: RootDSE and the Directory Service object, with the value not set.
function global:Get-ADRootDSE { param($Server) $global:MockRootDseServer = $Server; [pscustomobject]@{ configurationNamingContext = 'CN=Configuration,DC=corp,DC=example,DC=local' } }
function global:Get-ADObject { param($Identity, $Properties, $Server) $global:MockDsIdentity = $Identity; [pscustomobject]@{ DistinguishedName = $Identity } }
function global:Invoke-Command {
    param($ComputerName, $Port, $ScriptBlock, $ArgumentList, $ThrottleLimit, $SessionOption, [switch]$AsJob)
    # The DC check: 127.0.0.7 sees both DCs open, 127.0.0.8 refuses remote access.
    if ([object]::ReferenceEquals($ScriptBlock, $script:DcPortCheck)) {
        $global:MockDcArgs = $ArgumentList
        $global:MockDcTargets = $ComputerName
        $sep = [string][char]0x1E; $fs = [string][char]0x1F
        $dcChildren = foreach ($target in $ComputerName) {
            if ($target -eq '127.0.0.7') {
                Child 'Completed' @([pscustomobject]@{ Hostname = 'DC7'; PortsText = ('127.0.0.7' + $fs + '1' + $sep + '127.0.0.8' + $fs + '1') })
            } else {
                Child 'Failed' @() ([Exception]'Connecting to remote server 127.0.0.8 failed: Access is denied.')
            }
        }
        $i = 0
        foreach ($c in @($dcChildren)) { $c.Location = @($ComputerName)[$i]; $i++ }
        return [pscustomobject]@{ ChildJobs = @($dcChildren) }
    }
    # 1.3.1: two passes; the first one is kept for the old checks, every call is recorded.
    $global:MockRemoteCalls += , ([pscustomobject]@{ Targets = @($ComputerName); Throttle = $ThrottleLimit; OpenMs = $SessionOption.OpenTimeout.TotalMilliseconds; Args = $ArgumentList })
    if ($global:MockRemoteCalls.Count -eq 1) {
        $global:MockArgs = $ArgumentList
        $global:MockTargets = $ComputerName
        $global:MockThrottle = $ThrottleLimit
    }
    $children = foreach ($target in $ComputerName) {
        switch -Regex ($target) {
            '^localhost$' { Child 'Completed' @((Data 'GOOD' 1 1)); break }
            '^LOCALHOST\.$' { Child 'Running'; break }
            '^127\.0\.0\.6$' { Child 'NotStarted'; break }
            '^127\.0\.0\.1$' { Child 'Failed' @() ([Exception]"Connecting to remote server failed`r`nAccess is denied"); break }
            '^127\.0\.0\.2$' {
                $d = (Data 'FORMULA' 1 1)
                $hostile = [pscustomobject]@{ HoursAgo = 0.1; Level = 2; Id = 1058; Message = '=cmd|calc <script>alert(1)</script>' }
                $d.EventsText = ConvertTo-EventsText -Events @($hostile) -NowUtc $now.ToUniversalTime()
                Child 'Completed' @($d); break
            }
            '^127\.0\.0\.4$' { Child 'Failed' @() ([Exception]'Kerberos: trust is broken'); break }
            default { Child 'Completed' @() }
        }
    }
    $i = 0
    $list = @($ComputerName)
    foreach ($c in @($children)) { $c.Location = $list[$i]; $i++ }
    # A child job whose Location matches none of the names that were passed in.
    # 1.3.1: on the second pass LOST answers as itself (rescued by the second try).
    foreach ($c in @($children)) {
        if ($c.Location -eq '127.0.0.5') {
            if ($global:MockRemoteCalls.Count -eq 1) { $c.Location = 'renamed.invalid' } else { $c.Output = @((Data 'LOST' 1 0)); $c.JobStateInfo = [pscustomobject]@{ State = 'Completed'; Reason = $null } }
        }
    }
    [pscustomobject]@{ ChildJobs = @($children) }
}
function global:Stop-Job { param($Job) }
function global:Remove-Job { param($Job, [switch]$Force) }
function global:Write-Progress { param($Activity, $Status, $PercentComplete, [switch]$Completed) }

$script:Listeners = @()
foreach ($last in 2..6) {
    $extra = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Parse("127.0.0.$last")), 15985
    $extra.Start()
    $script:Listeners += $extra
}
$e2eConfig = Join-Path $Sandbox 'e2e.psd1'
$text = Get-Content (Join-Path $Sandbox 'config.psd1') -Raw
$text = $text.Replace('WinRmPort          = 5985', 'WinRmPort          = 15985').Replace('RemoteBatchTimeoutSec  = 2400', 'RemoteBatchTimeoutSec  = 3').Replace('MachineTimeoutSec      = 180', 'MachineTimeoutSec      = 1').Replace('RetryMachineTimeoutSec = 300', 'RetryMachineTimeoutSec = 1')
# 1.3.1: RPC and SMB on ports nobody listens on, except a listener for EMPTY (see below).
$text = $text.Replace('RpcPort                = 135', 'RpcPort                = 13135').Replace('SmbPort                = 445', 'SmbPort                = 13445')
# RDP on a port nobody listens on, except the fake server for EMPTY; LDAP for the DC check.
$text = $text.Replace('RdpPort            = 3389', 'RdpPort            = 13390').Replace('LdapPort           = 389', 'LdapPort           = 15389')
Set-Content -LiteralPath $e2eConfig -Value $text -Encoding ASCII

# New column: an earlier real report, plus a mock and a future one that must be ignored.
Copy-Item -LiteralPath $projectActions -Destination (Join-Path $Sandbox 'actions.json')
$reportsDir = Join-Path $Sandbox 'Reports'
[void](New-Item -ItemType Directory -Force -Path $reportsDir)
$utf8Bom = New-Object Text.UTF8Encoding($true)
# 1.2.1: only the report with the same scope counts. The newer ones have another scope
# (a -ComputerName run) or no Scope column (before 1.2.1) and must be skipped.
[IO.File]::WriteAllText((Join-Path $reportsDir 'ADComputerHealth_20000101_000000.csv'), "`"Status`",`"Name`",`"Scope`"`r`n`"GPO_ERROR`",`"GOOD`",`"Domain: corp.example.local`"`r`n`"OK`",`"SLOW`",`"Domain: corp.example.local`"`r`n", $utf8Bom)
[IO.File]::WriteAllText((Join-Path $reportsDir 'ADComputerHealth_20000102_000000.csv'), "`"Status`",`"Name`",`"Scope`"`r`n`"OK`",`"GOOD`",`"Computers: GOOD, SLOW`"`r`n", $utf8Bom)
[IO.File]::WriteAllText((Join-Path $reportsDir 'ADComputerHealth_20000103_000000.csv'), "`"Status`",`"Name`"`r`n`"OK`",`"DENIED`"`r`n`"OK`",`"GOOD`"`r`n", $utf8Bom)
[IO.File]::WriteAllText((Join-Path $reportsDir 'ADComputerHealth_MOCK_20990101_000000.csv'), "`"Status`",`"Name`"`r`n`"OK`",`"GOOD`"`r`n", $utf8Bom)
[IO.File]::WriteAllText((Join-Path $reportsDir 'ADComputerHealth_29991231_000000.csv'), "garbage", $utf8Bom)
$global:MockDomainQueries = 0
# DC check: LDAP listener for 127.0.0.7 only. RDP: a fake server for EMPTY on 127.0.0.3 whose
# certificate carries its own name; every other address has nothing on the RDP port.
$ldapListener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Parse('127.0.0.7')), 15389
$ldapListener.Start()
$emptyRdp = Start-FakeRdp 'tls' '127.0.0.3' 13390 (New-TestPfx 'CN=EMPTY.corp.example.local')
Start-Sleep -Milliseconds 500
$global:MockNameQueries = 0
$global:MockRemoteCalls = @()
# 1.3.1: SMB open on 127.0.0.3 (EMPTY), so the RPC/SMB check reads the service of that name.
$smbListener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Parse('127.0.0.3')), 13445
$smbListener.Start()
$code = Invoke-HealthCheck -Names $null -Base '' -ConfigFile $e2eConfig
$smbListener.Stop()
Check 'exit code' $code 0
Check 'e2e one LDAP query for the domain' "$($global:MockDomainQueries)|$($global:MockNameQueries)" '1|0'
Check 'e2e LDAP server, base and page size' $global:MockLdap 'dc1.corp.example.local||1000'
$csv = Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'ADComputerHealth_2026*.csv' | Sort-Object LastWriteTime | Select-Object -Last 1
$html = Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'ADComputerHealth_2026*.html' | Sort-Object LastWriteTime | Select-Object -Last 1
$actionCsv = Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'Action_*.csv' | Sort-Object LastWriteTime | Select-Object -Last 1
$cleanupCsv = Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'Cleanup_*.csv' | Sort-Object LastWriteTime | Select-Object -Last 1
$log = Get-ChildItem (Join-Path $Sandbox 'Logs') -Filter '*.log' | Sort-Object LastWriteTime | Select-Object -Last 1
$rows = @(Import-Csv -LiteralPath $csv.FullName)
$actionRows = @(Import-Csv -LiteralPath $actionCsv.FullName)
$newOf = @{}; foreach ($x in $actionRows) { $newOf[$x.Name] = $x.New }
Check 'e2e action files share the stamp' ($actionCsv.BaseName.Substring(7) -eq $csv.BaseName.Substring(17)) $true
Check 'e2e action only action statuses' (@($actionRows | Where-Object { @($cfg.ActionStatuses) -notcontains $_.Status }).Count) 0
Check 'e2e action count' $actionRows.Count (@($rows | Where-Object { @($cfg.ActionStatuses) -contains $_.Status }).Count)
Check 'e2e New: was in action before' $newOf['GOOD'] ''
Check 'e2e New: was OK before' $newOf['SLOW'] $real.Labels.NewValue
Check 'e2e New: not in the earlier report' $newOf['DENIED'] $real.Labels.NewValue
$reasonOf = @{}; foreach ($x in $actionRows) { $reasonOf[$x.Name] = $x.Reason }
# SLOW: cut by the 1 sec machine limit, and LOCALHOST. resolves to 127.0.0.1 like the others.
$slowNote = $real.Reasons['SharedIpNote'].Replace('{0}', '127.0.0.1').Replace('{1}', '')
$rpcNone = $real.Reasons['RpcNone'].Replace(' 135 ', ' 13135 ').Replace(' 445)', ' 13445)')
Check 'e2e timeout reason after the second try' $reasonOf['SLOW'] ($real.Reasons['WinRmRetryTimeout'].Replace(" $($cfg.RetryMachineTimeoutSec) ", ' 1 ') + '; ' + $rpcNone + '; ' + $slowNote + 'DENIED, GOOD, TWIN')
Check 'e2e timeout Details starts with timeout' (@($rows | Where-Object { $_.Name -eq 'SLOW' })[0].Details) 'timeout: did not finish within 1 sec on the second try either; RDP on IP 127.0.0.1: no answer on port 13390; no answer on RPC/SMB either (TCP 13135 and 13445 closed)'
Check 'e2e DNS_MISMATCH reason is the proof' $reasonOf['DENIED'] $real.Reasons['SharedIpProof'].Replace('{0}', '127.0.0.1').Replace('{1}', 'GOOD')
Check 'e2e action text from actions.json'(@($actionRows | Where-Object { $_.Status -eq 'GPO_ERROR' })[0].Action) $real.Actions['GPO_ERROR']
$cleanupRows = @(Import-Csv -LiteralPath $cleanupCsv.FullName)
Check 'e2e cleanup' (($cleanupRows | ForEach-Object { $_.Name }) -join ',') 'DEADPC'
Check 'e2e csv version column' (@($rows | Where-Object { $_.ScriptVersion -ne $script:VersionText }).Count) 0
Check 'e2e nobody disappears (14 minus DC and OLD)' $rows.Count 12
$st = @{}; $de = @{}; foreach ($x in $rows) { $st[$x.Name] = $x.Status; $de[$x.Name] = $x.Details }
Check 'e2e dead' $st['DEADPC'] 'DEAD'
Check 'e2e nodns' $st['NODNS'] 'NO_DNS'
Check 'e2e pwd offline' $st['STALEPWD'] 'NO_AD_CONTACT_OFFLINE'
Check 'e2e gpo error' $st['GOOD'] 'GPO_ERROR'
Check 'e2e timeout status' $st['SLOW'] 'ACCESS_ERROR'
Check 'e2e timeout details' $de['SLOW'] 'timeout: did not finish within 1 sec on the second try either; RDP on IP 127.0.0.1: no answer on port 13390; no answer on RPC/SMB either (TCP 13135 and 13445 closed)'
Check 'e2e no data text' ($de['EMPTY'] -match 'no data returned') $true
# localhost, LOCALHOST. and 127.0.0.1 share 127.0.0.1; GOOD answers there as itself.
Check 'e2e denied matched by shared IP' "$($st['DENIED'])|$($de['DENIED'] -match 'IP 127\.0\.0\.1 answers as GOOD')|$($de['DENIED'] -match 'PTR')" 'DNS_MISMATCH|True|False'
Check 'e2e shared IP owner note' ($de['GOOD'] -match 'IP 127\.0\.0\.1 is also in DNS for DENIED') $true
Check 'e2e broken trust without confirmation' $st['BROKEN'] 'NO_AD_CONTACT_UNVERIFIED'
Check 'e2e broken trust reason' ($de['BROKEN'] -match 'trust is broken') $true
Check 'e2e shared DNS name keeps both' "$($st['GOOD'])|$($st['TWIN'])" 'GPO_ERROR|DNS_MISMATCH'
Check 'e2e shared DNS name reason' ($de['TWIN'] -match 'Answers as GOOD') $true
# 1.3.1: LOST had no matching child job in the first pass and answered on the second try.
Check 'e2e unmatched job rescued by the second try' "$($st['LOST'])|$($de['LOST'] -match 'WinRM slow: answered on the second try \(OpenTimeout 120 sec\)')|$($de['LOST'] -match 'no remote result')" 'OK|True|False'
Check 'e2e two remote passes' $global:MockRemoteCalls.Count 2
$secondCall = $global:MockRemoteCalls[1]
Check 'e2e second pass: only the failed targets' ((@($secondCall.Targets) | Sort-Object) -join ',') '127.0.0.1,127.0.0.3,127.0.0.4,127.0.0.5,127.0.0.6,LOCALHOST.'
Check 'e2e pass limits: throttle and open timeout' "$($global:MockRemoteCalls[0].Throttle)|$($global:MockRemoteCalls[0].OpenMs)|$($secondCall.Throttle)|$($secondCall.OpenMs)" '30|60000|10|120000'
Check 'e2e second pass same arguments' ((@($secondCall.Args[1]) -join ',') + '|' + $secondCall.Args[9]) '8000,8004,8006|corp.example.local'
Check 'e2e RPC/SMB reads the service where SMB answers' ($de['EMPTY'] -match 'RPC/SMB answer \(TCP 13445 open\), WinRM service(: (Running|Stopped)| not read: )') $true
Check 'e2e RPC/SMB skipped for proven DNS_MISMATCH' ($de['DENIED'] -match 'RPC/SMB') $false
Check 'e2e unverified reason says nothing answers' $reasonOf['BROKEN'].Contains($rpcNone) $true
Check 'e2e targets are unique strings' "$($global:MockTargets -is [string[]])|$(@($global:MockTargets).Count)" 'True|8'
Check 'e2e throttle from config' $global:MockThrottle $cfg.ThrottleLimit
Check 'e2e success IDs passed' (@($global:MockArgs[1]) -join ',') '8000,8004,8006'
$logText = Get-Content $log.FullName -Raw -Encoding UTF8
Check 'e2e log AD query time' ($logText -match 'AD: 1 LDAP query returned 14 objects in \d+\.\d sec, copy included\.') $true
Check 'e2e log no separate copy line' ($logText -match 'AD: copied') $false
Check 'e2e log version' ($logText -match ([regex]::Escape("ADComputerHealth $($script:VersionText) started (read-only)."))) $true
Check 'e2e log New against the earlier report' ($logText -match 'For action: \d+ machines, \d+ new against ADComputerHealth_20000101_000000\.csv \(same scope\)\.') $true
Check 'e2e log cleanup' $logText.Contains('Cleanup candidates: 1 (DEAD or NO_AD_CONTACT_OFFLINE, password older than 90 days).') $true
$htmlText0 = Get-Content $html.FullName -Raw -Encoding UTF8
$e2eOrder = @($htmlText0.IndexOf('<h2 id="summary">'), $htmlText0.IndexOf('id="dccheck"'), $htmlText0.IndexOf('id="servers"'), $htmlText0.IndexOf('id="subnet"'), $htmlText0.IndexOf('id="workstations"'), $htmlText0.IndexOf('id="all"'))
Check 'e2e html summary first, then DC, servers, offices, workstations, all' ((@($e2eOrder | Where-Object { $_ -lt 0 }).Count -eq 0) -and (($e2eOrder -join ',') -eq (@($e2eOrder | Sort-Object) -join ','))) $true
Check 'e2e log scope filter time' ($logText -match 'AD: scope filter took \d+\.\d sec\.') $true
Check 'e2e success channel in details' ($de['GOOD'] -match 'Secure channel DC: DC1\.corp\.example\.local') $true
Check 'e2e domain passed to nltest' $global:MockArgs[9] 'corp.example.local'
Check 'e2e log stage settings' ($logText -match 'Remote stage: 8 targets, ThrottleLimit 30, OpenTimeout 60 sec, OperationTimeout 60 sec, machine limit 1 sec, stage limit 3 sec\.') $true
Check 'e2e log retry stage settings' ($logText -match 'Remote retry stage: 6 targets, ThrottleLimit 10, OpenTimeout 120 sec, OperationTimeout 60 sec, machine limit 1 sec, stage limit 3 sec\.') $true
Check 'e2e log open limit over the machine limit' ($logText -match 'Remote: the machine limit \(1 sec\) is not above OpenTimeout \(60 sec\)') $true
Check 'e2e log retry announce' ($logText -match 'Remote retry: 6 of 8 targets failed in the first pass \(any error except the Kerberos clock refusal and 0x80090322\) and get a second try now\.') $true
Check 'e2e log retry result' ($logText -match 'Remote retry: 6 machines got a second try \(ThrottleLimit 10, OpenTimeout 120 sec\), 1 answered on it, 5 failed again\.') $true
Check 'e2e log retry pass results' ($logText -match 'Remote retry results: data 1, failed 3, timeout 2\.') $true
Check 'e2e log RPC/SMB' ($logText -match 'RPC/SMB check: 4 machines, 1 answer on RPC or SMB \(WinRM service read on [01]: [^;]*; not read on [01]\), 3 answer on neither, 0 without a result\.') $true
$htmlRetry = [regex]::Match((Get-Content $html.FullName -Raw -Encoding UTF8), '<p class="retry">([^<]*)</p>').Groups[1].Value
$retryExpected = $real.Labels.RetrySummary.Replace('{0}', '6').Replace('{1}', '1').Replace('{2}', '0').Replace('{3}', '0').Replace('{4}', '4').Replace('{5}', '1')
Check 'e2e html retry line' ($htmlRetry.StartsWith([System.Net.WebUtility]::HtmlEncode($retryExpected.Split('{')[0]))) $true
Check 'e2e log shared DNS' ($logText -match '1 DNS names belong to more than one computer object') $true
Check 'e2e log job states' ($logText -match 'Remote job states after \d+ sec: ') $true
Check 'e2e log unmatched' ($logText -match '1 child jobs have a Location that matches no target, e\.g\. \[renamed\.invalid\]') $true
Check 'e2e log results' ($logText -match 'Remote results: data 2, failed 4, timeout 2\.') $true
# Bug 7: SLOW (Running) is cut by the machine limit; QUEUED (NotStarted) only by the stage limit.
Check 'e2e machine limit hit' ($logText -match 'Remote: LOCALHOST\. did not finish within 1 sec \(state Running\), marked as timeout\.') $true
Check 'e2e machine limit count' ($logText -match 'Remote: 1 machines over the 1 sec machine limit\.') $true
Check 'e2e not started is not a machine timeout' ($logText -match '127\.0\.0\.6 did not finish') $false
Check 'e2e stage limit still works' ($logText -match 'Remote stage limit reached: 1 machines marked as timeout\.') $true
Check 'e2e machine timeout details' "$($st['SLOW'])|$($de['SLOW'].StartsWith('timeout: '))" 'ACCESS_ERROR|True'
Check 'e2e queued timeout details' "$($st['QUEUED'])|$($de['QUEUED'])" 'ACCESS_ERROR|timeout: the second try did not finish before the stage limit (3 sec); RDP on IP 127.0.0.6: no answer on port 13390; no answer on RPC/SMB either (TCP 13135 and 13445 closed)'
Check 'e2e log error summary' ($logText -match 'Remote errors: 4 failed machines, 4 distinct errors\. First 4 by time:') $true
Check 'e2e log full error text' ($logText -match 'Remote error \d: 1 machines, time unknown, first 127\.0\.0\.1: State Failed \| System\.Exception \| Connecting to remote server failed Access is denied') $true
Check 'e2e excluded DC' $st.ContainsKey('DC1') $false
Check 'e2e excluded OU' $st.ContainsKey('OLD') $false
Write-Host ''
$rows | Format-Table Status, Name, IP, GpoErrors, Details -AutoSize | Out-String -Width 170 | Write-Host
$bytes = [IO.File]::ReadAllBytes($csv.FullName)
Check 'csv has BOM' ($bytes[0] -eq 0xEF) $true
$htmlText = Get-Content $html.FullName -Raw -Encoding UTF8
# 2.0.0 (stage 5): one static script (search and filter of "All machines"), nothing loaded from outside.
Check 'html has only the static filter script' (([regex]::Matches($htmlText, '<script').Count -eq 1) -and $htmlText.Contains('<script>' + $script:HtmlFilterScript + $script:HtmlJumpScript + '</script>') -and ($htmlText -notmatch '<link|<img|<iframe|src=')) $true
Check 'html kept encoded text' ($htmlText -match '&lt;script&gt;') $true
$rank = @{}; $i = 0; foreach ($s in @($cfg.StatusOrder)) { $rank[$s] = $i++ }
$sorted = $true
for ($i = 1; $i -lt $rows.Count; $i++) { if ($rank[$rows[$i].Status] -lt $rank[$rows[$i - 1].Status]) { $sorted = $false } }
Check 'report sorted by severity' $sorted $true
Check 'mock clock reference' $global:MockArgs[6] 'dc1.corp.example.local'
Check 'mock error levels' (@($global:MockArgs[2]) -join ',') '1,2'
Check 'log file written' ($log.Length -gt 0) $true
[void]$emptyRdp.Shell.EndInvoke($emptyRdp.Handle); $emptyRdp.Shell.Dispose()
$ldapListener.Stop()
# --- 1.2.0 end to end: RDP, Confidence, GPO DC column, DC check ---
$cf = @{}; $vb = @{}; $ev = @{}; foreach ($x in $rows) { $cf[$x.Name] = $x.Confidence; $vb[$x.Name] = $x.VerifiedBy; $ev[$x.Name] = $x.Evidence }
Check 'e2e csv columns' ((Get-Content -LiteralPath $csv.FullName -TotalCount 1)) '"Status","Name","OS","OU","DaysSincePwdSet","DaysSinceLogon","IP","VerifiedBy","Confidence","Evidence","LastGpoSuccess","GpoDC","GpoErrors","SecureChannel","SecureChannelDC","TimeOffsetSec","LastBoot","UptimeDays","Details","Verify","VerifyHint","ScriptVersion","Scope"'
Check 'e2e log DC uptime without data' ($logText -match 'DC check: 127.0.0.7: last boot not readable.') $true
Check 'e2e csv scope column' (@($rows | Where-Object { $_.Scope -ne 'Domain: corp.example.local' }).Count) 0
$scd = @{}; foreach ($x in $rows) { $scd[$x.Name] = $x.SecureChannelDC }
Check 'e2e SecureChannelDC column' "$($scd['GOOD'])|$($scd['DENIED'])" 'DC1|'
Check 'e2e log secure channel DC' ($logText -match 'Secure channel DC: DC1 4; DC not known 0 \(of 4 machines with remote data\)\.') $true
Check 'e2e log timeout start times' ($logText -match 'Remote: LOCALHOST\. did not finish within 1 sec \(state Running\), marked as timeout\. Since the stage start: now \+\d+ sec, first seen running at \+\d+ sec, job begin time unknown\.') $true
Check 'e2e log polling' ($logText -match 'Remote polling: \d+ rounds, every 2 sec plus the round itself, longest gap \d+\.\d sec\.') $true
Check 'e2e log second port try' ($logText -match 'Network: 0 machines answered ping but not TCP 15985 within 3000 ms; second try with 10000 ms: 0 answered and go to the remote stage\.') $true
Check 'e2e log DEAD network' ($logText -match 'Network: 0 of 1 DEAD answer on the network \(or gave no result\) and are not cleanup candidates\.') $true
Check 'e2e log AD stage with DEAD' ($logText -match 'AD stage done: 0 finished, 12 go to the network stage \(1 of them DEAD, network and RDP only\)\.') $true
Check 'e2e log cleanup kept' ($logText -match 'Cleanup: 0 more left out because something answers on their address\.') $true
Check 'e2e RDP confirms EMPTY' "$($st['EMPTY'])|$($cf['EMPTY'])|$($vb['EMPTY'])|$($de['EMPTY'] -match 'RDP confirms: IP 127\.0\.0\.3 is the machine itself')" 'ACCESS_ERROR|Confirmed|RDP|True'
Check 'e2e WinRM confirms GOOD, GPO_ERROR from the log only is Likely' "$($cf['GOOD'])|$($vb['GOOD'])|$($ev['GOOD'])" ("Likely|WinRM|" + $real.Evidence['EvGpoLastFailed'])
Check 'e2e shared IP proof is Likely' "$($cf['DENIED'])|$($vb['DENIED'])" "Likely|$($real.Labels.VerifiedNone)"
Check 'e2e broken trust unconfirmed' "$($cf['BROKEN'])|$($de['BROKEN'] -match 'not confirmed that IP 127\.0\.0\.4 is this machine')" 'Unverified|True'
Check 'e2e DEAD without DNS is Confirmed' "$($cf['DEADPC'])|$($ev['DEADPC'])" ("Confirmed|" + $real.Evidence['EvNoLogon'].Replace('{0}', '400') + ', ' + $real.Evidence['EvNoDns'])
Check 'e2e every row has a confidence' (@($rows | Where-Object { @('Confirmed', 'Likely', 'Unverified') -notcontains $_.Confidence }).Count) 0
$flags = ($actionRows | ForEach-Object { if ($_.Confidence -eq 'Confirmed') { 'C' } else { 'x' } }) -join ''
Check 'e2e action Confirmed first' ($flags -match 'xC') $false
Check 'e2e action CSV has Confidence' ((Get-Content -LiteralPath $actionCsv.FullName -TotalCount 1)) '"Status","Name","IP","OU","Confidence","Evidence","LastBoot","UptimeDays","Reason","Action","New","Verify","VerifyHint"'
Check 'e2e unverified is in the action report to check' (@($actionRows | Where-Object { $_.Name -eq 'BROKEN' -and $_.Status -eq 'NO_AD_CONTACT_UNVERIFIED' -and $_.Confidence -eq 'Unverified' }).Count) 1
Check 'e2e log RDP counts' ($logText -match 'RDP check: 4 checked, 1 confirmed as themselves, 0 answered as another machine, 0 partly, 3 without a name; 0 statuses changed\.') $true
Check 'e2e log confidence' ($logText -match 'Confidence: Confirmed \d+, Likely \d+, Unverified \d+; 1 NO_AD_CONTACT_ONLINE without confirmation are NO_AD_CONTACT_UNVERIFIED\.') $true
Check 'e2e log action sections' ($logText -match 'Action sections: for action \(Confirmed\) \d+, to check \(Likely or Unverified\) \d+\.') $true
Check 'e2e DC list from the discovered DC' $global:MockDcServer 'dc1.corp.example.local'
Check 'e2e DC check targets, sorted, bad name dropped' (@($global:MockDcTargets) -join ',') '127.0.0.7,127.0.0.8'
Check 'e2e DC check port from config' $global:MockDcArgs[1] 15389
Check 'e2e tombstone read from the configuration partition' "$($global:MockRootDseServer)|$($global:MockDsIdentity)" 'dc1.corp.example.local|CN=Directory Service,CN=Windows NT,CN=Services,CN=Configuration,DC=corp,DC=example,DC=local'
Check 'e2e log tombstone not set' $logText.Contains('[WARN] DC check: tombstoneLifetime is not set, so 60 days (legacy default); DCs offline longer than that must not be reconnected.') $true
Check 'e2e log DC header' ($logText -match 'DC check: 2 domain controllers, TCP 15389, from this machine and from each DC\.') $true
Check 'e2e log DC no remote access' ($logText -match 'DC check: no check from 127\.0\.0\.8: Connecting to remote server 127\.0\.0\.8 failed: Access is denied\.') $true
Check 'e2e log DC blocked path' ($logText -match 'DC check: 127\.0\.0\.8 is closed on port 15389 from this machine but open from 127\.0\.0\.7: the path from this machine is blocked, the DC answers\.') $true
Check 'e2e log DC open' ($logText -match 'DC check: 127\.0\.0\.7: open from this machine\.') $true
Check 'e2e DC check comes before the AD search' ($logText.IndexOf('DC check: 2 domain') -lt $logText.IndexOf('AD: 1 LDAP query')) $true
$htmlE2e = Get-Content $html.FullName -Raw -Encoding UTF8
Check 'e2e html check section' ($htmlE2e -match ('<details class="block" id="(ws|srv)-check"><summary>' + [regex]::Escape($real.Labels.CheckTitle) + ' \(')) $true
Check 'e2e html DC table from the real check' (($htmlE2e -match '<section class="sec" id="dccheck"><h2>[^<]+ \(2\)</h2>') -and $htmlE2e.Contains('<td>127.0.0.7</td>')) $true

Start-Sleep -Seconds 1
$code = Invoke-HealthCheck -Names @('DEADPC', 'nosuchpc', "bad'name", 'DC1') -Base '' -ConfigFile $e2eConfig
Check 'by-name exit code' $code 0
$csv = Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'ADComputerHealth_2026*.csv' | Sort-Object LastWriteTime | Select-Object -Last 1
$rows = @(Import-Csv -LiteralPath $csv.FullName)
Check 'by-name keeps only valid in-scope' (($rows | ForEach-Object { $_.Name }) -join ',') 'DEADPC'
# No machine in an action status: the Action file still has its header.
$actionCsv = Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'Action_*.csv' | Sort-Object LastWriteTime | Select-Object -Last 1
Check 'by-name empty action file has the header' ([IO.File]::ReadAllText($actionCsv.FullName).Trim()) '"Status","Name","IP","OU","Confidence","Evidence","LastBoot","UptimeDays","Reason","Action","New","Verify","VerifyHint"'
$log = Get-ChildItem (Join-Path $Sandbox 'Logs') -Filter '*.log' | Sort-Object LastWriteTime | Select-Object -Last 1
# 1.2.1: the domain run before has another scope, so it is not compared.
Check 'by-name does not compare with the domain run' ((Get-Content $log.FullName -Raw) -match "New: no earlier report with the same scope \(Computers: BAD'NAME, DC1, DEADPC, NOSUCHPC\), the New column is empty\.") $true
Check 'by-name scope column' (@(Import-Csv -LiteralPath $csv.FullName)[0].Scope) "Computers: BAD'NAME, DC1, DEADPC, NOSUCHPC"
# The same names in another order and case: same scope, so this run compares with that one.
Start-Sleep -Seconds 1
[void](Invoke-HealthCheck -Names @('nosuchpc', 'DC1', 'deadpc', "bad'name") -Base '' -ConfigFile $e2eConfig)
$log = Get-ChildItem (Join-Path $Sandbox 'Logs') -Filter '*.log' | Sort-Object LastWriteTime | Select-Object -Last 1
Check 'by-name same list compares' ((Get-Content $log.FullName -Raw) -match 'For action: 0 machines, 0 new against ADComputerHealth_2026\d{4}_\d{6}\.csv \(same scope\)\.') $true
$log = Get-ChildItem (Join-Path $Sandbox 'Logs') -Filter '*.log' | Sort-Object LastWriteTime | Select-Object -Last 1
Check 'single machine count in log' ((Get-Content $log.FullName -Raw) -match ', 1 computers') $true

Start-Sleep -Seconds 1
$many = @('DEADPC') + @(1..14 | ForEach-Object { "MISSING$_" })
$code = Invoke-HealthCheck -Names $many -Base '' -ConfigFile $e2eConfig
$log = Get-ChildItem (Join-Path $Sandbox 'Logs') -Filter '*.log' | Sort-Object LastWriteTime | Select-Object -Last 1
$scopeLine = @(Get-Content $log.FullName | Where-Object { $_ -match 'Scope: Computers: ' })
Check 'scope line in log' $scopeLine.Count 1
Check 'scope line is cut' ($scopeLine[0] -match 'Scope: Computers: DEADPC, MISSING1, .*, MISSING9 \.\.\. and 5 more\. Domain controller') $true

# 1.2.0: -ComputerName with an IP address. The PTR record names the machine.
Start-Sleep -Seconds 1
$global:PtrAnswer = 'DEADPC.corp.example.local'
$global:MockNameQueries = 0
$code = Invoke-HealthCheck -Names @('10.9.9.9') -Base '' -ConfigFile $e2eConfig
$csv = Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'ADComputerHealth_2026*.csv' | Sort-Object LastWriteTime | Select-Object -Last 1
$log = Get-ChildItem (Join-Path $Sandbox 'Logs') -Filter '*.log' | Sort-Object LastWriteTime | Select-Object -Last 1
Check 'ip input run' "$code|$((@(Import-Csv -LiteralPath $csv.FullName) | ForEach-Object { $_.Name }) -join ',')|$($global:MockNameQueries)" '0|DEADPC|1'
Check 'ip input log' ((Get-Content $log.FullName -Raw) -match 'IP 10\.9\.9\.9 is DEADPC by its PTR record; checked as DEADPC\.') $true
Check 'ip input no "not found: 10"' ((Get-Content $log.FullName -Raw) -match 'not found in AD: 10') $false
Start-Sleep -Seconds 1
$global:PtrAnswer = ''
$msg = ''; try { [void](Invoke-HealthCheck -Names @('10.9.9.9') -Base '' -ConfigFile $e2eConfig) } catch { $msg = $_.Exception.Message }
Check 'ip input without PTR stops the run' $msg '-ComputerName: no PTR record with a computer name for IP 10.9.9.9. Give the computer name instead of the address.'


# 2.2.0 end to end: the software options go in the same remote call (no second connection).
Start-Sleep -Seconds 1
$global:MockRemoteCalls = @()
$code = Invoke-HealthCheck -Names $null -Base '' -ConfigFile $e2eConfig -Inventory -FindSoftware 'AnyDesk'
$swCalls = @($global:MockRemoteCalls)
$swArgs = @($swCalls[0].Args)
Check '2.2.0 e2e: one remote call per pass, the software options in it' "$code|$($swArgs.Count)|$($swArgs[13])|$(@($swArgs[14]) -join ',')|$($swArgs[15])|$($swArgs[16])" '0|17|1||False|5000'
$swLog = Get-ChildItem (Join-Path $Sandbox 'Logs') -Filter '*.log' | Sort-Object LastWriteTime | Select-Object -Last 1
$swLogText = Get-Content -LiteralPath $swLog.FullName -Raw
Check '2.2.0 e2e: the time of the reading in the log' ($swLogText -match 'Software: the reading took [\d.]+ sec in total on the machines \(in the same remote session\)') $true
Check '2.2.0 e2e: an answer without software is not "not installed"' ($swLogText -match 'Software: read on 0 machines; not checked \d+') $true
$swFiles = @(Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'Software_2026*.csv') + @(Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'FindSoftware_2026*.csv')
Check '2.2.0 e2e: Software and FindSoftware CSV written' $swFiles.Count 2
Start-Sleep -Seconds 1
$swActionBefore = @(Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'Action_2026*.csv').Count
$global:MockRemoteCalls = @()
$code = Invoke-HealthCheck -Names $null -Base '' -ConfigFile $e2eConfig -FindSoftware 'AnyDesk', 'IObit*' -SoftwareOnly
$swArgs = @($global:MockRemoteCalls[0].Args)
# The sandbox has no Software-Denylist.txt next to the script: no denylist, only the searches.
Check '2.2.0 e2e SoftwareOnly: the machine filters, reads nothing else' "$code|$($swArgs[13])|$(@($swArgs[14]) -join ',')|$($swArgs[15])" '0|2|*AnyDesk*,IObit*|True'
Check '2.2.0 e2e SoftwareOnly: no new Action file' "$(@(Get-ChildItem (Join-Path $Sandbox 'Reports') -Filter 'Action_2026*.csv').Count -eq $swActionBefore)" 'True'
# --- 2.2.0: installed software (-Inventory, -FindSoftware, -SoftwareOnly, Software-Denylist.txt) ---
# Read only and never Win32_Product: it is slow and makes Windows Installer check and repair the
# MSI programs. The script must not hold the name at all, not even in a comment.
$swScriptText = [IO.File]::ReadAllText((Join-Path $Sandbox 'ADComputerHealth.ps1'))
Check '2.2.0 no Win32_Product in the script' ($swScriptText -match '(?i)Win32_Product') $false
$swBlock = ($script:RemoteCheck.ToString() -split "`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
Check '2.2.0 the remote block writes nothing to the registry' ($swBlock -match 'Set-ItemProperty|New-ItemProperty|Remove-ItemProperty|Remove-Item|New-Item\b|\.SetValue\(|\.DeleteValue\(|\.CreateSubKey\(|\.DeleteSubKey') $false
Check '2.2.0 the remote block reads the Uninstall keys (64, 32 bit, loaded user profiles)' "$($swBlock.Contains('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'))|$($swBlock.Contains('HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'))|$($swBlock.Contains('Registry::HKEY_USERS\{0}\Software\Microsoft\Windows\CurrentVersion\Uninstall'))" 'True|True|True'

# The filter of the remote block, with ready entries instead of the registry (as for the mock data).
function SwRead($Entries, [int]$Mode = 1, [string[]]$Like = @(), [int]$Max = 5000, [bool]$Only = $true) {
    & $script:RemoteCheck '' @() @() @() 0 0 '' 0 0 '' 0 @() 0 $Mode $Like $Only $Max @($Entries)
}
function SwEntry($Name, $Scope = 'M', $Account = '', $Version = '1.0', $Extra = @{}) {
    $e = @{ Scope = $Scope; Account = $Account; KeyName = [string]$Name; DisplayName = $Name; DisplayVersion = $Version; Publisher = 'Pub'; InstallDate = '20261101'; InstallLocation = ''; SystemComponent = $null; ParentKeyName = $null; ReleaseType = $null }
    foreach ($k in $Extra.Keys) { $e[$k] = $Extra[$k] }
    $e
}
$swEntries = @(
    (SwEntry 'Google Chrome'), (SwEntry 'Google Chrome'),
    (SwEntry 'AnyDesk' 'U' 'CORP\user01'), (SwEntry 'AnyDesk' 'U' 'CORP\user02'),
    (SwEntry $null), (SwEntry '   '),
    (SwEntry 'Security Update for Office (KB5002050)'),
    (SwEntry 'Update Helper' 'M' '' '1' @{ KeyName = 'KB5034441' }),
    (SwEntry 'Proofing Tools' 'M' '' '1' @{ ParentKeyName = 'Office16.PROPLUS' }),
    (SwEntry 'VC Runtime' 'M' '' '1' @{ SystemComponent = 1 }),
    (SwEntry 'Visible Runtime' 'M' '' '1' @{ SystemComponent = 0 }),
    (SwEntry 'Some Hotfix' 'M' '' '1' @{ ReleaseType = 'Hotfix' }),
    (SwEntry 'Some Patch' 'M' '' '1' @{ ReleaseType = 'Security Update' }),
    (SwEntry ('Bad' + [char]1 + 'Name' + [char]0x1E + 'X')),
    (SwEntry 'KB Tool Kit')
)
$sw = SwRead $swEntries
$swParsed = ConvertFrom-SoftwareText -Text $sw.SoftwareText
Check '2.2.0 filter: no name, SystemComponent 1, ParentKeyName, Update/Hotfix and KB entries left out; 64/32 bit once; one row per user' `
    ((@($swParsed.Records | ForEach-Object { '{0}|{1}' -f $_.Program, $_.Scope }) -join ';')) 'Bad Name X|Machine;Google Chrome|Machine;KB Tool Kit|Machine;Visible Runtime|Machine;AnyDesk|User (CORP\user01);AnyDesk|User (CORP\user02)'
Check '2.2.0 filter: counts, read, nothing cut' "$($sw.SoftwareRead)|$($sw.SoftwareCount)|$($sw.SoftwareTotal)|$($sw.SoftwareTruncated)|$($sw.SoftwareError)|$($swParsed.Bad)" 'True|6|6|False||0'
Check '2.2.0 filter: the date as yyyy-MM-dd' $swParsed.Records[1].InstallDate '2026-11-01'
$sw = SwRead $swEntries 2 @('*anydesk*')
Check '2.2.0 filter on the machine (only -FindSoftware): only the matches come back' "$($sw.SoftwareCount)|$($sw.SoftwareTotal)|$((@((ConvertFrom-SoftwareText -Text $sw.SoftwareText).Records | ForEach-Object { $_.Program }) -join ','))" '2|6|AnyDesk,AnyDesk'
$sw = SwRead $swEntries 1 @() 2
Check '2.2.0 limit per machine: the list is cut and marked' "$($sw.SoftwareCount)|$($sw.SoftwareTruncated)" '2|True'
$sw = SwRead $swEntries 0
Check '2.2.0 mode 0: nothing read' "$($sw.SoftwareRead)|$($sw.SoftwareText)" 'False|'
$sw = SwRead @() 1
Check '2.2.0 a machine without programs is read' "$($sw.SoftwareRead)|$($sw.SoftwareCount)|$($sw.SoftwareText)" 'True|0|'
# SoftwareOnly returns right after the software: no log read (LogName '' would be an error), no nltest.
$sw = SwRead $swEntries 1
Check '2.2.0 SoftwareOnly reads nothing else' "$($sw.LogError)|$($null -eq $sw.NltestExit)|$($sw.NltestError)|$($sw.AwakeSource)|$($null -eq $sw.OffsetSec)" '|True|||True'
Check '2.2.0 the answer is flat text for remoting' "$($sw.SoftwareText -is [string])|$($sw.SoftwareMs -ge 0)" 'True|True'

# The real registry of this machine, read only, through the same block.
$swLocal = & $script:RemoteCheck '' @() @() @() 0 0 '' 0 0 '' 0 @() 0 1 @() $true 5000
Check '2.2.0 this machine: the software is read or the error is said' ($swLocal.SoftwareRead -or [bool]$swLocal.SoftwareError) $true
Write-Host ("2.2.0 software on this machine: read=[{0}] programs=[{1}] ms=[{2}] error=[{3}] notes=[{4}]" -f $swLocal.SoftwareRead, $swLocal.SoftwareCount, $swLocal.SoftwareMs, $swLocal.SoftwareError, $swLocal.SoftwareNotes)
if ($swLocal.SoftwareRead) {
    $swLocalParsed = ConvertFrom-SoftwareText -Text $swLocal.SoftwareText
    Check '2.2.0 this machine: every record reads back' "$($swLocalParsed.Records.Count)|$($swLocalParsed.Bad)" "$($swLocal.SoftwareCount)|0"
    Check '2.2.0 this machine: no KB update in the list' (@($swLocalParsed.Records | Where-Object { $_.Program -match '\bKB\d{6,8}\b' }).Count) 0
    # Independent read of HKLM: a name that exists only with SystemComponent 1 must not be listed;
    # a plain program (name, no SystemComponent 1, no parent, no update) must be.
    $swKeys = @(Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSObject.Properties['DisplayName'] -and ([string]$_.DisplayName).Trim() })
    $swSystem = @{}; $swPlain = @{}
    foreach ($k in $swKeys) {
        $n = ([string]$k.DisplayName -replace '[\x00-\x1F\x7F]+', ' ').Trim()
        $isSystem = $k.PSObject.Properties['SystemComponent'] -and ("$($k.SystemComponent)" -eq '1')
        $isUpdate = ($k.PSObject.Properties['ParentKeyName'] -and [string]$k.ParentKeyName) -or ($k.PSObject.Properties['ReleaseType'] -and ([string]$k.ReleaseType -match '^(Update|Security Update|Hotfix)$')) -or ($n -match '\bKB\d{6,8}\b') -or ([string]$k.PSChildName -match '^KB\d{6,8}\b')
        if ($isSystem) { $swSystem[$n] = $true } elseif (-not $isUpdate) { $swPlain[$n] = $true }
    }
    $swListed = @{}; foreach ($x in $swLocalParsed.Records) { if ($x.Scope -eq 'Machine') { $swListed[$x.Program] = $true } }
    Check '2.2.0 this machine: no SystemComponent-only program listed' (@($swSystem.Keys | Where-Object { (-not $swPlain.ContainsKey($_)) -and $swListed.ContainsKey($_) }).Count) 0
    Check '2.2.0 this machine: every plain program of HKLM is listed' ((@($swPlain.Keys | Where-Object { -not $swListed.ContainsKey($_) }) | Select-Object -First 5) -join ', ') ''
}

# Search names: * is the only wildcard; without * the name only has to contain the text.
$s = ConvertTo-SoftwareSearch -Text 'AnyDesk' -Where 't'
Check '2.2.0 search without *: contains, any case' "$($s.Like)|$($s.Pattern.IsMatch('AnyDesk 8'))|$($s.Pattern.IsMatch('my anydesk'))|$($s.Pattern.IsMatch('Any Desk'))" '*AnyDesk*|True|True|False'
$s = ConvertTo-SoftwareSearch -Text 'IObit*' -Where 't'
Check '2.2.0 search with *: the pattern as given' "$($s.Like)|$($s.Pattern.IsMatch('IObit Unlocker'))|$($s.Pattern.IsMatch('iobit'))|$($s.Pattern.IsMatch('Smart IObit'))" 'IObit*|True|True|False'
$s = ConvertTo-SoftwareSearch -Text '  Tool [x]? ' -Where 't'
Check '2.2.0 search: [ ] and ? are plain text, spaces trimmed' "$($s.Text)|$($s.Pattern.IsMatch('My Tool [x]? 2'))|$($s.Pattern.IsMatch('My Tool x 2'))|$('My Tool [x]? 2' -like $s.Like)|$('My Tool x 2' -like $s.Like)" 'Tool [x]?|True|False|True|False'
foreach ($bad in @('A', '**', '*a*', "'AnyDesk'", '"AnyDesk"', 'Any`Desk', ('Any' + [char]9 + 'Desk'), ('x' * 101), '')) {
    $msg = ''; try { [void](ConvertTo-SoftwareSearch -Text $bad -Where '-FindSoftware') } catch { $msg = $_.Exception.Message }
    Check "2.2.0 search refused: [$bad]" ($msg -match '^-FindSoftware must') $true
}
$list = Get-SoftwareSearches -Texts @('AnyDesk', 'anydesk', 'TeamViewer')
Check '2.2.0 searches: no repeats, any case' ((@($list | ForEach-Object { $_.Text })) -join ',') 'AnyDesk,TeamViewer'
$list = Get-SoftwareSearches -Texts @()
Check '2.2.0 searches: none is an empty list' "$($null -ne $list)|$(@($list).Count)" 'True|0'
$msg = ''; try { [void](Get-SoftwareSearches -Texts @('ok', 'x')) } catch { $msg = $_.Exception.Message }
Check '2.2.0 searches: a bad name stops with BG and EN' "$($msg -match '[\u0400-\u04FF]')|$($msg -match 'Invalid software search name: -FindSoftware must have 2 to 100 characters')" 'True|True'
$msg = ''; try { [void](Get-SoftwareSearches -Texts @(1..51 | ForEach-Object { "prog$_" })) } catch { $msg = $_.Exception.Message }
Check '2.2.0 searches: at most 50' ($msg -match 'at most 50 names') $true

# -SoftwareOnly alone stops with a clear message in both languages.
$msg = ''; try { Test-SoftwareParameters -SoftwareOnly } catch { $msg = $_.Exception.Message }
Check '2.2.0 -SoftwareOnly alone stops (BG and EN)' "$($msg -match '^-SoftwareOnly [\u0400-\u04FF ]+-Inventory [\u0400-\u04FF]+ -FindSoftware / -SoftwareOnly works only together with -Inventory or -FindSoftware$')" 'True'
$msg = ''; try { [void](Get-SoftwareSearches -Texts @('')) } catch { $msg = $_.Exception.Message }
Check '2.2.0 an empty -FindSoftware stops' ($msg -match 'Invalid software search name: -FindSoftware must have 2 to 100 characters: \[\]$') $true
$ok = 'ok'; try { Test-SoftwareParameters -SoftwareOnly -Inventory; Test-SoftwareParameters -SoftwareOnly -FindSoftware 'AnyDesk'; Test-SoftwareParameters -Inventory; Test-SoftwareParameters } catch { $ok = $_.Exception.Message }
Check '2.2.0 -SoftwareOnly with -Inventory or -FindSoftware runs' $ok 'ok'
$msg = ''; try { [void](Invoke-HealthCheck -Names $null -Base '' -ConfigFile (Join-Path $Sandbox 'no-such-config.psd1') -SoftwareOnly) } catch { $msg = $_.Exception.Message }
Check '2.2.0 Invoke-HealthCheck checks it before the config' ($msg -match 'works only together') $true
Check '2.2.0 no software asked: no software run' ($null -eq (New-SoftwareRun -Root $Sandbox)) $true

# Software-Denylist.txt: the package file, then broken ones.
$projectDeny = Join-Path (Split-Path -Parent $projectActions) 'Software-Denylist.txt'
$deny = Import-SoftwareDenylist -Path $projectDeny
Check '2.2.0 denylist of the package' ((@($deny.Entries | ForEach-Object { $_.Text })) -join ',') 'Ammyy,AnyDesk,TeamViewer,Remote Utilities,IObit,Driver Booster,Advanced SystemCare,Revo Uninstaller,CCleaner,Reimage,uTorrent,BitTorrent,Bright VPN'
$denyBytes = [IO.File]::ReadAllBytes($projectDeny)
$denyText = [IO.File]::ReadAllText($projectDeny, [Text.Encoding]::UTF8)
Check '2.2.0 denylist of the package: UTF-8 with BOM, CRLF, note in BG and EN on top' "$($denyBytes[0] -eq 0xEF)|$(-not ($denyText -match '[^\r]\n'))|$($denyText.StartsWith('# Software-Denylist.txt'))|$($denyText -match '[\u0400-\u04FF]')|$($denyText -match 'policy of your organization')" 'True|True|True|True|True'
Check '2.2.0 denylist: no file, no list' ($null -eq (Import-SoftwareDenylist -Path (Join-Path $Sandbox 'none.txt'))) $true
$denyTmp = Join-Path $Sandbox 'deny.tmp.txt'
[IO.File]::WriteAllText($denyTmp, "# note`nAnyDesk   # remote`n`n  anydesk  `nTeam*Viewer`n", (New-Object Text.UTF8Encoding($false)))
$deny = Import-SoftwareDenylist -Path $denyTmp
Check '2.2.0 denylist: notes, blank lines, repeats; without BOM' ((@($deny.Entries | ForEach-Object { '{0}={1}' -f $_.Text, $_.Like })) -join ',') 'AnyDesk=*AnyDesk*,Team*Viewer=Team*Viewer'
foreach ($case in @(@('star', "AnyDesk`r`n*`r`n", 'line 2'), @('short', "x`r`n", 'line 1'), @('quote', "'AnyDesk'`r`n", 'line 1'))) {
    [IO.File]::WriteAllText($denyTmp, $case[1], (New-Object Text.UTF8Encoding($true)))
    $msg = ''; try { [void](Import-SoftwareDenylist -Path $denyTmp) } catch { $msg = $_.Exception.Message }
    Check "2.2.0 denylist refused ($($case[0])): BG and EN, path and line" "$($msg -match '[\u0400-\u04FF]')|$($msg.Contains('The list of software that is not allowed is broken'))|$($msg.Contains($denyTmp))|$($msg.Contains($case[2]))" 'True|True|True|True'
}
[IO.File]::WriteAllBytes($denyTmp, [byte[]](0x41, 0x6E, 0x79, 0xFF, 0xFE, 0x0D, 0x0A))
$msg = ''; try { [void](Import-SoftwareDenylist -Path $denyTmp) } catch { $msg = $_.Exception.Message }
Check '2.2.0 denylist refused: not UTF-8' ($msg -match 'not UTF-8') $true
[IO.File]::WriteAllText($denyTmp, ('AnyDesk' + "`r`n") * 9400, (New-Object Text.UTF8Encoding($false)))
$msg = ''; try { [void](Import-SoftwareDenylist -Path $denyTmp) } catch { $msg = $_.Exception.Message }
Check '2.2.0 denylist refused: over 64 KB' ($msg -match 'larger than 64 KB') $true
[IO.File]::WriteAllText($denyTmp, ((1..501 | ForEach-Object { "prog$_" }) -join "`r`n"), (New-Object Text.UTF8Encoding($false)))
$msg = ''; try { [void](Import-SoftwareDenylist -Path $denyTmp) } catch { $msg = $_.Exception.Message }
Check '2.2.0 denylist refused: over 500 entries' ($msg -match 'more than 500 entries') $true
Remove-CheckedItem -Path $denyTmp -AllowedRoots @($Sandbox) -Force

# The text from the machine is checked again here.
$fs = [string][char]0x1F; $rs = [string][char]0x1E
$swText = @(
    (@('M', '', 'Prog A', '1.0', 'Pub', '20261101', 'C:\A') -join $fs),
    (@('U', 'CORP\u1', 'Prog B', '2', '', '20261340', '') -join $fs),
    (@('U', '', 'Prog C', '', '', 'June 2026', '') -join $fs),
    (@('X', '', 'Bad scope', '', '', '', '') -join $fs),
    (@('M', '', 'Too few') -join $fs),
    (@('M', '', '   ', '', '', '', '') -join $fs),
    (@('M', '', ('L' * 300), ('v' * 70), '', '', '') -join $fs)
) -join $rs
$swParsed = ConvertFrom-SoftwareText -Text $swText
Check '2.2.0 text from the machine: wrong records skipped' "$($swParsed.Records.Count)|$($swParsed.Bad)" '4|3'
Check '2.2.0 text from the machine: scope, dates, limits' ((@($swParsed.Records | ForEach-Object { '{0}|{1}|{2}|{3}' -f $_.Program.Length, $_.Scope, $_.InstallDate, $_.Version.Length })) -join ';') '6|Machine|2026-11-01|3;6|User (CORP\u1)|20261340|1;6|User|June 2026|0;256|Machine||64'
Check '2.2.0 text from the machine: empty' "$(@((ConvertFrom-SoftwareText -Text '').Records).Count)|$((ConvertFrom-SoftwareText -Text $null).Bad)" '0|0'

# The software of one remote outcome: only an answer of the machine itself counts.
function SwRow($Name = 'A') { New-HealthRow -Computer (Pc $Name 1 1) -Cfg $cfg -Now $now }
function SwData($Hostname = 'A', $Props = @{}) {
    $d = [pscustomobject]@{ Hostname = $Hostname; SoftwareRead = $true; SoftwareText = (@('M', '', 'Prog A', '1', '', '', '') -join $fs); SoftwareError = ''; SoftwareNotes = ''; SoftwareCount = 1; SoftwareTotal = 3; SoftwareTruncated = $false; SoftwareMs = 250 }
    foreach ($k in $Props.Keys) { $d.$k = $Props[$k] }
    [pscustomobject]@{ Kind = 'Data'; Data = $d }
}
$r = SwRow; Set-SoftwareOutcome -Row $r -Outcome (SwData); Check '2.2.0 outcome: read' "$($r._SwState)|$($r._SwTotal)|$($r._SwMs)|$($r._SwText.Contains('Prog A'))" 'Read|3|250|True'
$r = SwRow; Set-SoftwareOutcome -Row $r -Outcome (SwData 'A.corp.example.local'); Check '2.2.0 outcome: FQDN of the machine itself' $r._SwState 'Read'
$r = SwRow; Set-SoftwareOutcome -Row $r -Outcome (SwData 'OTHER'); Check '2.2.0 outcome: another machine answers, its programs are not listed' "$($r._SwState)|$($r._SwText)" 'OtherHost|'
$r = SwRow; Set-SoftwareOutcome -Row $r -Outcome (SwData 'A' @{ SoftwareRead = $false; SoftwareError = "Access`r`ndenied" }); Check '2.2.0 outcome: read error' "$($r._SwState)|$($r._SwError)" 'ReadError|Access denied'
$r = SwRow; Set-SoftwareOutcome -Row $r -Outcome ([pscustomobject]@{ Kind = 'Data'; Data = [pscustomobject]@{ Hostname = 'A' } }); Check '2.2.0 outcome: an answer without software' $r._SwState 'ReadError'
$r = SwRow; Set-SoftwareOutcome -Row $r -Outcome ([pscustomobject]@{ Kind = 'Failed'; Data = $null; Message = 'x' }); Check '2.2.0 outcome: failed' $r._SwState 'Failed'
$r = SwRow; Set-SoftwareOutcome -Row $r -Outcome $null; Check '2.2.0 outcome: none' $r._SwState 'Failed'

# The machines that did not reach the remote stage.
function SwNet($Resolved, $Ping, $Port) { [pscustomobject]@{ Resolved = $Resolved; Ip = '10.20.3.1'; Ips = @('10.20.3.1'); Ping = $Ping; Port = $Port; PortRescued = $false; DnsError = $(if ($Resolved) { '' } else { 'not resolved in DNS' }) } }
$skip = @{}
$r = SwRow 'NODNS'; Set-NetworkResult -Row $r -Net (SwNet $false $false $false); $skip['NODNS'] = $r
$r = SwRow 'OFF'; Set-NetworkResult -Row $r -Net (SwNet $true $false $false); $skip['OFF'] = $r
$r = SwRow 'NOWINRM'; Set-NetworkResult -Row $r -Net (SwNet $true $true $false); $skip['NOWINRM'] = $r
$r = SwRow 'NONET'; Set-NetworkResult -Row $r -Net $null; $skip['NONET'] = $r
$r = New-HealthRow -Computer (Pc 'DEADONE' 400 400) -Cfg $cfg -Now $now; Set-DeadNetworkResult -Row $r -Net (SwNet $true $true $true); $skip['DEADONE'] = $r
$r = SwRow 'HOSTIP'; Set-NetworkResult -Row $r -Net (SwNet $true $true $true); [void](Set-ScriptHostIpResults -Rows @($r) -HostName 'ADMIN' -HostIps @('10.20.3.1')); $skip['HOSTIP'] = $r
$r = SwRow 'READ'; $r._SwState = 'Read'; $skip['READ'] = $r
Set-SoftwareSkipped -Rows @($skip.Values)
Check '2.2.0 not checked: the reason from the earlier stages' ((@('NODNS', 'OFF', 'NOWINRM', 'NONET', 'DEADONE', 'HOSTIP', 'READ') | ForEach-Object { $skip[$_]._SwState }) -join ',') 'NoDns,Offline,NoWinRm,Failed,Dead,OtherHost,Read'
$cfgEnSw = $cfg.Clone(); $cfgEnSw['Language'] = 'en'
$enTextsSw = Import-ActionTexts -Path $projectActions -Cfg $cfgEnSw
Check '2.2.0 not checked: every reason has a label (bg, en)' (@($script:SoftwareSkipKeys | Where-Object { (-not $real.Labels[('SwSkip' + $_)]) -or (-not $enTextsSw.Labels[('SwSkip' + $_)]) }).Count) 0
Check '2.2.0 labels: bg and en differ, en has no Cyrillic' (@($script:ActionLabelKeys | Where-Object { ($_ -match '^(Software|Sw|ColSearched|ColMachine|ColDeny|ColFound)') -and ((-not $enTextsSw.Labels[$_]) -or ($enTextsSw.Labels[$_] -match '[\u0400-\u04FF]') -or ($enTextsSw.Labels[$_] -ceq $real.Labels[$_])) }).Count) 0

# One pass: the inventory CSV, the searches, the denylist, the machines not checked.
$swRows = @()
$r = SwRow 'PC2'; Set-SoftwareOutcome -Row $r -Outcome (SwData 'PC2' @{ SoftwareText = ((@((@('M', '', '=cmd|calc', '1', '@evil', '20260101', '') -join $fs), (@('M', '', 'Tool <script>alert(1)</script>', '2', 'A "B" C', '', '') -join $fs), (@('U', 'CORP\u9', 'AnyDesk', '8', '', '', '') -join $fs))) -join $rs); SoftwareMs = 1500 }); $swRows += $r
$r = SwRow 'PC1'; Set-SoftwareOutcome -Row $r -Outcome (SwData 'PC1' @{ SoftwareText = ((@((@('M', '', 'AnyDesk', '7', '', '', '') -join $fs), (@('M', '', 'IObit Unlocker', '1', '', '', '') -join $fs))) -join $rs); SoftwareNotes = 'HKEY_USERS\S-1-5-21-1: denied'; SoftwareTruncated = $true }); $swRows += $r
$r = SwRow 'PC3'; Set-SoftwareOutcome -Row $r -Outcome $null; $swRows += $r
$swRun = [pscustomobject]@{ Inventory = $true; Searches = (Get-SoftwareSearches -Texts @('AnyDesk', 'IObit*', 'Nothing Here')); Deny = [pscustomobject]@{ Path = 'C:\x\Software-Denylist.txt'; Entries = @((ConvertTo-SoftwareSearch -Text 'IObit' -Where 't'), (ConvertTo-SoftwareSearch -Text 'TeamViewer' -Where 't')) }; SoftwareOnly = $false; Mode = 1; Like = @(); Max = 5000 }
$swCsv = Join-Path $Sandbox 'software.tmp.csv'
$sum = Get-SoftwareSummary -Rows $swRows -Software $swRun -InventoryPath $swCsv -Cfg $cfg
Check '2.2.0 summary: counts' "$($sum.Checked)|$($sum.Programs)|$($sum.NotChecked.Count)|$($sum.NotChecked[0].Name)|$($sum.MaxName)|$($sum.Ms)|$($sum.Truncated -join ',')|$($sum.Notes.Count)" '2|5|1|PC3|PC2|1750|PC1|1'
Check '2.2.0 summary: found per search, by machine name' ((@($sum.Find | ForEach-Object { '{0}={1}' -f $_.Search.Text, ($_.Machines -join '+') })) -join ';') 'AnyDesk=PC1+PC2;IObit*=PC1;Nothing Here='
$swFindRows = Get-SoftwareFindRows -Summary $sum -Labels $enTextsSw.Labels
Check '2.2.1 groups: found, missing, not checked for every search' ((@($swFindRows | ForEach-Object { '{0}/{1}={2}' -f $_.Search, $_.Computer, $_.Result })) -join ';') 'AnyDesk/PC1=Found;AnyDesk/PC2=Found;AnyDesk/PC3=Not checked;IObit*/PC1=Found;IObit*/PC2=Missing;IObit*/PC3=Not checked;Nothing Here/PC2=Missing;Nothing Here/PC1=Not checked;Nothing Here/PC3=Not checked'
Check '2.2.1 groups: the reason of a machine read only in part' (@($swFindRows | Where-Object { ($_.Search -eq 'Nothing Here') -and ($_.Computer -eq 'PC1') })[0].Reason) ($enTextsSw.Labels.SwSkipPartial + ': HKEY_USERS\S-1-5-21-1: denied; more than 5000 programs, the list is cut')
# Each way to be read only in part, alone: a note, a cut list, a record in a wrong form.
foreach ($case in @(
    @('note', @{ SoftwareNotes = 'HKLM: denied' }, 'P=Not checked'), @('cut list', @{ SoftwareTruncated = $true }, 'P=Not checked'),
    @('wrong record', @{ SoftwareText = 'junk' }, 'P=Not checked'), @('read in full', @{}, 'P=Missing'), @('read in full, no programs', @{ SoftwareText = '' }, 'P=Missing'),
    @('note, but the program is there', @{ SoftwareNotes = 'HKLM: denied'; SoftwareText = (@('M', '', 'AnyDesk', '7', '', '', '') -join $fs) }, 'P=Found'))) {
    $r = SwRow 'P'; Set-SoftwareOutcome -Row $r -Outcome (SwData 'P' $case[1])
    $one = Get-SoftwareSummary -Rows @($r) -Software ([pscustomobject]@{ Searches = (Get-SoftwareSearches -Texts @('AnyDesk')); Deny = $null; Max = 5000 }) -Cfg $cfg
    Check "2.2.1 group: $($case[0])" ((@(Get-SoftwareFindRows -Summary $one -Labels $enTextsSw.Labels | ForEach-Object { $_ } | ForEach-Object { '{0}={1}' -f $_.Computer, $_.Result })) -join ';') $case[2]
}
$many = [pscustomobject]@{ Checked = 51; Programs = 0; NotChecked = @(); Partial = @(); InventoryPath = ''; Deny = @(); Find = [System.Collections.Generic.List[object]]::new() }
$many.Find.Add([pscustomobject]@{ Search = (ConvertTo-SoftwareSearch -Text 'abc' -Where 't'); Machines = [System.Collections.Generic.List[string]]::new(); Missing = [System.Collections.Generic.List[string]]::new([string[]](1..51 | ForEach-Object { "N$_" })); NotChecked = @() })
$swManyHtml = Get-HtmlSoftwareSections -Summary $many -Software ([pscustomobject]@{ Inventory = $false; Searches = @(1); Deny = $null }) -Labels $enTextsSw.Labels
Check '2.2.1 HTML: a long list of missing machines is closed' $swManyHtml.Contains('<td><details><summary>missing on 51</summary>N1, N2, ') $true
Check '2.2.1 the remote block says when a machine key is not there' $swBlock.Contains('{0}: key not found') $true
Check '2.2.0 summary: the hits by search and machine' ((@($sum.Find | ForEach-Object { $_.Hits } | ForEach-Object { '{0}/{1}/{2}' -f $_.Search, $_.Computer, $_.Scope })) -join ';') 'AnyDesk/PC1/Machine;AnyDesk/PC2/User (CORP\u9);IObit*/PC1/Machine'
Check '2.2.0 summary: denylist' ((@($sum.Deny | ForEach-Object { '{0}={1}:{2}' -f $_.Entry.Text, ($_.Machines -join '+'), (@($_.Programs) -join '+') })) -join ';') 'IObit=PC1:IObit Unlocker;TeamViewer=:'
$csvBytes = [IO.File]::ReadAllBytes($swCsv)
$csvLines = @([IO.File]::ReadAllText($swCsv, [Text.Encoding]::UTF8) -split "`r`n")
Check '2.2.0 inventory CSV: BOM, header, rows by machine' "$($csvBytes[0] -eq 0xEF)|$($csvLines[0])|$($csvLines.Count)" ('True|"Computer","Program","Version","Publisher","InstallDate","Scope","InstallLocation"|7')
Check '2.2.0 inventory CSV: formula guard and quotes' "$($csvLines[3])|$($csvLines[4])" ('"PC2","''=cmd|calc","1","''@evil","2026-01-01","Machine",""|"PC2","Tool <script>alert(1)</script>","2","A ""B"" C","","Machine",""')
$csvRows = @(Import-Csv -LiteralPath $swCsv)
Check '2.2.0 inventory CSV: Import-Csv reads it' "$($csvRows.Count)|$($csvRows[4].Scope)|$($csvRows[2].Program)" '5|User (CORP\u9)|''=cmd|calc'
Remove-CheckedItem -Path $swCsv -AllowedRoots @($Sandbox) -Force

$swIdSkipped = 'id=' + [char]34 + 'software-skipped' + [char]34
$swIdDeny = 'id=' + [char]34 + 'software-deny' + [char]34
# The HTML sections: encoded, "not found" said clearly, the machines not checked apart.
$swHtml = Get-HtmlSoftwareSections -Summary $sum -Software $swRun -Labels $real.Labels
Check '2.2.0 HTML: the inventory line with the counts and the CSV path' $swHtml.Contains('<p class="sw">' + [System.Net.WebUtility]::HtmlEncode((Format-LabelText -Text $real.Labels.SoftwareInventoryLine -Values @('5', '2', '1', $swCsv))) + '</p>') $true
function SwCounts($F, $Y, $Z, $N) { '<td class="nw">' + ((@((Format-LabelText -Text $real.Labels.SoftwareFindCount -Values @("$F", "$Y")), (Format-LabelText -Text $real.Labels.SoftwareMissingCount -Values @("$Z")), (Format-LabelText -Text $real.Labels.SoftwareUncheckedCount -Values @("$N"))) | ForEach-Object { [System.Net.WebUtility]::HtmlEncode($_) }) -join '<br>') + '</td>' }
Check '2.2.1 HTML: found, with the three numbers and the machines' $swHtml.Contains('<tr><td class="nw">AnyDesk</td>' + (SwCounts 2 2 0 1) + '<td>PC1, PC2</td><td></td></tr>') $true
Check '2.2.1 HTML: found and missing' $swHtml.Contains('<tr><td class="nw">IObit*</td>' + (SwCounts 1 2 1 1) + '<td>PC1</td><td>PC2</td></tr>') $true
Check '2.2.1 HTML: not found anywhere is said; the partly read machine is not missing' $swHtml.Contains((SwCounts 0 1 1 2) + '<td class="swnone">' + [System.Net.WebUtility]::HtmlEncode((Format-LabelText -Text $real.Labels.SoftwareFindNone -Values @('1'))) + '</td><td>PC2</td></tr>') $true
$swA = $swHtml.Contains('<td class=' + [char]34 + 'nw' + [char]34 + '>PC3</td><td>' + [System.Net.WebUtility]::HtmlEncode($real.Labels.SwSkipFailed) + '</td>')
$swB = $swHtml.Contains([System.Net.WebUtility]::HtmlEncode((Format-LabelText -Text $real.Labels.SoftwareNotCheckedNote -Values @('1'))))
Check '2.2.0 HTML: not checked is not not found' ('{0}|{1}|{2}' -f $swHtml.Contains($swIdSkipped), $swA, $swB) 'True|True|True'
$swA = $swHtml.Contains('<td class=' + [char]34 + 'nw' + [char]34 + '>IObit</td><td>IObit Unlocker</td><td class=' + [char]34 + 'num' + [char]34 + '>1</td><td>PC1</td>')
Check '2.2.0 HTML: denylist found and its file' ('{0}|{1}|{2}|{3}' -f $swHtml.Contains($swIdDeny), $swA, $swHtml.Contains('TeamViewer</td>'), $swHtml.Contains('Software-Denylist.txt (2 ')) 'True|True|False|True'
Check '2.2.0 HTML: no full list of programs in the HTML' $swHtml.Contains('script&gt;alert') $false
$sumHostile = [pscustomobject]@{ Checked = 1; Programs = 1; Partial = @(); NotChecked = [System.Collections.Generic.List[object]]::new(); InventoryPath = 'C:\r\<x>.csv'; Find = [System.Collections.Generic.List[object]]::new(); Deny = [System.Collections.Generic.List[object]]::new() }
$hostileSearch = ConvertTo-SoftwareSearch -Text '<b>x</b>' -Where 't'
$sumHostile.Find.Add([pscustomobject]@{ Search = $hostileSearch; Machines = [System.Collections.Generic.List[string]]::new(); Missing = [System.Collections.Generic.List[string]]::new(); NotChecked = @() })
$sumHostile.Find[0].Machines.Add('PC<1>'); $sumHostile.Find[0].Missing.Add('PC<2>')
$swHtml = Get-HtmlSoftwareSections -Summary $sumHostile -Software ([pscustomobject]@{ Inventory = $true; Searches = @($hostileSearch); Deny = $null }) -Labels $real.Labels
Check '2.2.1 HTML: a missing machine name encoded' "$($swHtml.Contains('PC&lt;2&gt;'))|$($swHtml.Contains('PC<2>'))" 'True|False'
Check '2.2.0 HTML: every value encoded' "$($swHtml.Contains('<b>x'))|$($swHtml.Contains('&lt;b&gt;x&lt;/b&gt;'))|$($swHtml.Contains('PC&lt;1&gt;'))|$($swHtml.Contains('C:\r\&lt;x&gt;.csv'))|$($swHtml.Contains('software-deny'))|$($swHtml.Contains('software-skipped'))" 'False|True|True|True|False|False'
$swHtml = Get-HtmlSoftwareSections -Summary $sum -Software ([pscustomobject]@{ Inventory = $false; Searches = @(); Deny = $null }) -Labels $real.Labels
Check '2.2.0 HTML: no inventory line without -Inventory' $swHtml.Contains('<p class="sw">') $false
$swDenyNone = $sum.PSObject.Copy(); $swDenyNone.Deny = [System.Collections.Generic.List[object]]::new()
$swDenyNone.Deny.Add([pscustomobject]@{ Entry = (ConvertTo-SoftwareSearch -Text 'Ammyy' -Where 't'); Machines = [System.Collections.Generic.List[string]]::new(); Programs = [System.Collections.Generic.SortedSet[string]]::new() })
$swHtml = Get-HtmlSoftwareSections -Summary $swDenyNone -Software ([pscustomobject]@{ Inventory = $false; Searches = @(); Deny = [pscustomobject]@{ Path = 'C:\x\Software-Denylist.txt'; Entries = @('a') } }) -Labels $real.Labels
Check '2.2.0 HTML: denylist with nothing found says so' $swHtml.Contains('<p class="none">' + [System.Net.WebUtility]::HtmlEncode((Format-LabelText -Text $real.Labels.SoftwareDenyNone -Values @('1'))) + '</p>') $true

# The mock entries: Machine or User, 32 or 64 bit, an account for a user.
$mockSw = ConvertTo-MockSoftwareEntries -Entries @([pscustomobject]@{ Scope = 'User'; Account = 'CORP\u1'; DisplayName = 'X' }, [pscustomobject]@{ Scope = 'Machine'; Bits = 32; DisplayName = 'Y'; SystemComponent = 1 }) -Name 'M'
Check '2.2.0 mock entries' "$(@($mockSw).Count)|$($mockSw[0].Scope)|$($mockSw[1].Scope)|$($mockSw[1].SystemComponent)|$($null -eq $mockSw[0].Publisher)" '2|U|M|1|True'
foreach ($badEntry in @([pscustomobject]@{ Scope = 'Everyone'; DisplayName = 'X' }, [pscustomobject]@{ Scope = 'User'; DisplayName = 'X' }, [pscustomobject]@{ Scope = 'Machine'; Bits = 16; DisplayName = 'X' })) {
    $msg = ''; try { [void](ConvertTo-MockSoftwareEntries -Entries @($badEntry) -Name 'M') } catch { $msg = $_.Exception.Message }
    Check "2.2.0 mock entry refused: $($badEntry.Scope) $($badEntry.PSObject.Properties['Bits'] -ne $null)" ($msg -match 'in mock data for M') $true
}
Check '2.2.0 mock entries: none, an empty list' (ConvertTo-MockSoftwareEntries -Entries $null -Name 'M').Count 0

# --- 1.3.2: GPO runs, recurring errors, codes, RPC log, services, broken trust ----------------
$utc = $now.ToUniversalTime()
function Tk([double]$MinutesAgo) { $utc.AddMinutes(-$MinutesAgo).Ticks }
function RunsText([object[]]$Runs) { (@($Runs | ForEach-Object { '{0}{1}{2}' -f (Tk $_[0]), [char]0x1F, $_[1] }) -join [string][char]0x1E) }
function MarksText([object[]]$Marks) { (@($Marks | ForEach-Object { '{0}{1}{2}{1}{3}' -f ((Tk $_[0]) + [long]($_[3] * 10000000)), [char]0x1F, $_[1], $_[2] }) -join [string][char]0x1E) }

# Get-GpoCycles: 7326 within 5 sec makes a run empty; 7320/7017 only with 0x54B; 6 sec is outside.
$c = Get-GpoCycles -SuccessText (RunsText @(@(10, 8004), @(100, 8004))) -MarkersText '' -Cfg $cfg
Check 'cycles: no markers, newest is the last good run' "$($c.LastGoodUtc.Ticks -eq (Tk 10))|$($c.LastGoodId)|$($c.NewestEmpty)|$($c.EmptyAfter)|$($c.LastGoodUtc.Kind)" 'True|8004|False|0|Utc'
$c = Get-GpoCycles -SuccessText (RunsText @(@(10, 8004), @(100, 8004))) -MarkersText (MarksText @(, @(10, 7326, '0x54B', 0))) -Cfg $cfg
Check 'cycles: 7326 in the same second, empty' "$($c.LastGoodUtc.Ticks -eq (Tk 100))|$($c.NewestEmpty)|$($c.EmptyAfter)|$($c.Newest.Why)" 'True|True|1|7326 0x54B'
$c = Get-GpoCycles -SuccessText (RunsText @(@(10, 8004), @(100, 8004))) -MarkersText (MarksText @(, @(10, 7326, '', 5))) -Cfg $cfg
Check 'cycles: 7326 5 sec later, empty' "$($c.NewestEmpty)|$($c.Newest.Why)" 'True|7326'
$c = Get-GpoCycles -SuccessText (RunsText @(@(10, 8004), @(100, 8004))) -MarkersText (MarksText @(, @(10, 7326, '', 6))) -Cfg $cfg
Check 'cycles: 7326 6 sec later, not this run' "$($c.NewestEmpty)|$($c.LastGoodUtc.Ticks -eq (Tk 10))" 'False|True'
$c = Get-GpoCycles -SuccessText (RunsText @(, @(10, 8006))) -MarkersText (MarksText @(, @(10, 7320, '0x5', 1))) -Cfg $cfg
Check 'cycles: 7320 0x5 next to a run does not empty it' "$($c.NewestEmpty)|$($null -ne $c.LastGoodUtc)" 'False|True'
$c = Get-GpoCycles -SuccessText (RunsText @(, @(10, 8006))) -MarkersText (MarksText @(, @(10, 7017, '0x54B', -2))) -Cfg $cfg
Check 'cycles: 7017 0x54B 2 sec before, empty' "$($c.NewestEmpty)|$($null -eq $c.LastGoodUtc)|$($c.Newest.Why)" 'True|True|7017 0x54B'
$c = Get-GpoCycles -SuccessText (RunsText @(, @(10, 8006))) -MarkersText (MarksText @(, @(10, 7320, '1355', 0))) -Cfg $cfg
Check 'cycles: code as a decimal number' $c.NewestEmpty $true
$c = Get-GpoCycles -SuccessText ('junk' + [char]0x1E + (RunsText @(, @(10, 8006)))) -MarkersText ('x' + [char]0x1F + 'y') -Cfg $cfg
Check 'cycles: unreadable records are skipped' "$($c.Runs)|$($c.NewestEmpty)" '1|False'
$c = Get-GpoCycles -SuccessText '' -MarkersText '' -Cfg $cfg
Check 'cycles: none' "$($c.Runs)|$($null -eq $c.LastGoodUtc)|$($c.NewestEmpty)" '0|True|False'
Check 'code number hex' (ConvertTo-GpoCodeNumber -Code '0x54B') 1355
Check 'code number decimal' (ConvertTo-GpoCodeNumber -Code '1355') 1355
Check 'code number junk' ($null -eq (ConvertTo-GpoCodeNumber -Code 'abc')) $true

# Format of one kind of error: the code instead of "Completed..." for 7016/7017/7320/7326.
Check 'error item 7016 with code' (Format-GpoErrorItem -Id 7016 -Code '0x5' -Message 'Completed Registry Extension Processing' -Count 2 -Cfg $cfg) '7016 x2 [0x5]'
Check 'error item other id with code' (Format-GpoErrorItem -Id 1058 -Code '0x35' -Message 'boom' -Count 1 -Cfg $cfg) '1058 x1 [0x35]: boom'
Check 'error item without code' (Format-GpoErrorItem -Id 7016 -Code '' -Message 'Completed' -Count 1 -Cfg $cfg) '7016 x1: Completed'

# Classification: recurring kinds are notes, a new kind after the last good run counts.
function Ev([double]$MinutesAgo, [int]$Id, [string]$Code, [int]$Level = 2, [string]$Message = 'msg') {
    [pscustomobject]@{ MinutesAgo = $MinutesAgo; Level = $Level; Id = $Id; Code = $Code; Message = $Message }
}
$ev = @((Ev 5 7320 '0x5'), (Ev 20 7320 '0x5'), (Ev 50 7320 '0x5'), (Ev 65 7320 '0x5'))
$g = Get-GpoClassification -LastSuccessUtc $utc.AddMinutes(-40) -EventsText (ConvertTo-EventsText -Events $ev -NowUtc $utc) -Cfg $cfg
Check 'classify: 7320 0x5 also before the run is recurring' "$($g.ErrorCount)|$($g.OlderErrors)|$(@($g.Recurring).Count)|$($g.Recurring[0].Kind)|$($g.Recurring[0].Count)" '0|2|1|7320 0x5|4'
$g = Get-GpoClassification -LastSuccessUtc $utc.AddMinutes(-40) -EventsText (ConvertTo-EventsText -Events @((Ev 5 7320 '0x54B'), (Ev 50 7320 '0x5')) -NowUtc $utc) -Cfg $cfg
Check 'classify: another code is another kind' "$($g.ErrorCount)|$(@($g.Summary) -join '|')" '1|7320 x1 [0x54B]'
$g = Get-GpoClassification -LastSuccessUtc $null -EventsText (ConvertTo-EventsText -Events @((Ev 5 7320 '0x5'), (Ev 50 7320 '0x5')) -NowUtc $utc) -Cfg $cfg
Check 'classify: without a good run nothing is recurring' "$($g.ErrorCount)|$(@($g.Recurring).Count)" '2|0'
$old4 = (Tk 5).ToString() + [char]0x1F + '2' + [char]0x1F + '1058' + [char]0x1F + 'four fields'
$g = Get-GpoClassification -LastSuccessUtc $utc.AddMinutes(-40) -EventsText $old4 -Cfg $cfg
Check 'classify: the 4-field record still reads' "$($g.ErrorCount)|$(@($g.Summary) -join '|')" '1|1058 x1: four fields'
$bad = (Tk 5).ToString() + [char]0x1F + '2' + [char]0x1F + '7326' + [char]0x1F + '<b>' + [char]0x1F + 'Completed'
$g = Get-GpoClassification -LastSuccessUtc $utc.AddMinutes(-40) -EventsText $bad -Cfg $cfg
Check 'classify: a code that is not 0x... is dropped' (@($g.Summary) -join '|') '7326 x1: Completed'
$g = Get-GpoClassification -LastSuccessUtc $utc.AddMinutes(-40) -EventsText (ConvertTo-EventsText -Events @((Ev 5 6016 '' 2), (Ev 6 7320 '0x5' 3)) -NowUtc $utc) -Cfg $cfg
Check 'classify: ignored id and warnings stay as before' "$($g.ErrorCount)|$($g.Ignored)|$($g.Warnings)" '0|1|1'

# Set-RemoteResult with runs: empty last run, recurring note, boot note, registry and empty runs.
function CycleData($Runs, $Marks, $Events, $Awake = 5000, $RegMinutes = $null, $RegStatus = $null, $LogErr = '', $LogCode = '', $StateDc = '') {
    $d = (Data 'A' $null)
    $d.EventsText = ConvertTo-EventsText -Events @($Events) -NowUtc $utc
    $d | Add-Member -NotePropertyName SuccessText -NotePropertyValue (RunsText $Runs)
    $d | Add-Member -NotePropertyName MarkersText -NotePropertyValue (MarksText $Marks)
    $d | Add-Member -NotePropertyName AwakeMinutes -NotePropertyValue $Awake
    $d | Add-Member -NotePropertyName AwakeSource -NotePropertyValue 'boot'
    $d | Add-Member -NotePropertyName GpoRegistryUtc -NotePropertyValue $(if ($null -ne $RegMinutes) { $utc.AddMinutes(-$RegMinutes) })
    $d | Add-Member -NotePropertyName GpoRegistryStatus -NotePropertyValue $RegStatus
    $d | Add-Member -NotePropertyName GpoRegistryError -NotePropertyValue ''
    $d | Add-Member -NotePropertyName LogErrorCode -NotePropertyValue $LogCode
    $d | Add-Member -NotePropertyName GpoStateDc -NotePropertyValue $StateDc
    $d.LogError = $LogErr
    $d
}
# PC-010: 7320 0x5 every 15 min, 8004 runs between them: OK with the note.
$ev = @(5, 20, 35, 50, 65, 80, 95, 110, 125, 140, 155 | ForEach-Object { Ev $_ 7320 '0x5' 2 'Access check based on security descriptor failed 0x5' })
$r = Remote (CycleData @(@(40, 8004), @(140, 8004)) @() $ev)
$reason = Get-ReasonText -Row $r -Texts $real -Cfg $cfg
Check 'PC-010 shape: OK, recurring note' "$($r.Status)|$($r.GpoErrors)|$(@($r._Details) -contains 'Recurring GroupPolicy error 7320 0x5 (x11 in 24 h), policies still apply')" 'OK||True'
Check 'PC-010 shape: reason label' $reason.Contains($real.Reasons['GpoRecurring'].Replace('{0}', '7320 0x5').Replace('{1}', '11')) $true
# PC-011: newest 8004 empty with 7326, the real run is old: GPO_STALE with that date and the note.
$r = Remote (CycleData @(@(30, 8004), @(20000, 8004)) @(, @(30, 7326, '0x54B', 0)) @((Ev 30 7326 '0x54B' 2 'Group Policy failed to discover the Domain Controller details')))
Check 'PC-011 shape: GPO_STALE from the old real run' "$($r.Status)|$($r.LastGpoSuccess -eq $now.AddMinutes(-20000).ToString('yyyy-MM-dd HH:mm'))" 'GPO_STALE|True'
Check 'PC-011 shape: the empty run is in the reason' ((Get-ReasonText -Row $r -Texts $real -Cfg $cfg) -match '8004.*7326 0x54B') $true
# Empty last run, a good run within 24 h before it: GPO_ERROR.
$r = Remote (CycleData @(@(30, 8004), @(130, 8004)) @(, @(30, 7326, '0x54B', 1)) @((Ev 30 7326 '0x54B')))
Check 'empty last run: GPO_ERROR' "$($r.Status)|$($r.GpoErrors)" 'GPO_ERROR|8004 empty run [7326 0x54B] | 7326 x1 [0x54B]'
# The same with 7326 also before the good run (recurring): still GPO_ERROR, the last run failed.
$r = Remote (CycleData @(@(30, 8004), @(130, 8004)) @(, @(30, 7326, '0x54B', 1)) @((Ev 30 7326 '0x54B'), (Ev 230 7326 '0x54B')))
Check 'empty last run with recurring 7326: GPO_ERROR' "$($r.Status)|$($r.GpoErrors)" 'GPO_ERROR|8004 empty run [7326 0x54B]'
# A new kind of error after the last good run: GPO_ERROR, code in front of the reason.
$r = Remote (CycleData @(, @(60, 8006)) @() @((Ev 10 7016 '0x5' 2 'Completed Security Extension Processing in 120 milliseconds')))
Check 'new error after the run: GPO_ERROR with the code' "$($r.Status)|$($r.GpoErrors)" 'GPO_ERROR|7016 x1 [0x5]'
Check 'reason has the code, not Completed' (((Get-ReasonText -Row $r -Texts $real -Cfg $cfg) -match '7016 x1 \[0x5\]') -and -not ((Get-ReasonText -Row $r -Texts $real -Cfg $cfg) -match 'Completed')) $true
# Point 4: started 40 min ago, 7326 0x54B at the start (empty 8000), then a good 8004: OK, boot note.
$r = Remote (CycleData @(@(10, 8004), @(39, 8000)) @(, @(39, 7326, '0x54B', 0)) @((Ev 39 7326 '0x54B'), (Ev 39 7017 '0x54B')) 40)
Check 'boot errors then a good run: OK with the note' "$($r.Status)|$(@($r._Details | Where-Object { $_ -like 'Errors after the start 40 min ago (7326 0x54B, 7017 0x54B), a successful run followed: transient' }).Count)" 'OK|1'
Check 'boot note replaces the older errors count' (@($r._Details | Where-Object { $_ -like 'Older GroupPolicy errors*' }).Count) 0
# Started 40 min ago, empty boot run and nothing after it: the last run failed.
$r = Remote (CycleData @(, @(39, 8000)) @(, @(39, 7326, '0x54B', 0)) @((Ev 39 7326 '0x54B')) 40)
Check 'boot run empty, no run after: GPO_ERROR' $r.Status 'GPO_ERROR'
# Registry: a date that is the time of an empty run is not a success.
$r = Remote (CycleData @(, @(30, 8004)) @(, @(30, 7326, '0x54B', 0)) @((Ev 30 7326 '0x54B')) 5000 30 0)
Check 'registry date of an empty run is not a success' "$($r.Status)|$($r.LastGpoSuccess)|$(@($r._Details | Where-Object { $_ -like 'GPO registry: the last run (*) is an empty run in the log (7326 0x54B), not a success' }).Count)" 'GPO_STALE||1'
$r = Remote (CycleData @(, @(30, 8004)) @(, @(30, 7326, '0x54B', 0)) @() 5000 200 0)
Check 'registry date older than the empty run counts' "$($r.Status)|$($r.LastGpoSuccess -eq $now.AddMinutes(-200).ToString('yyyy-MM-dd HH:mm'))" 'GPO_ERROR|True'
# DCName of Group Policy\State\Machine: a note; a hostile value is not shown.
$r = Remote (CycleData @(, @(30, 8004)) @() @() 5000 $null $null '' '' '\\DC01.corp.example.local')
Check 'state DC note' "$($r.Status)|$(@($r._Details) -contains 'GPO state DC: DC01')|$($r._NoReason.Contains('GPO state DC: DC01'))" 'OK|True|True'
$r = Remote (CycleData @(, @(30, 8004)) @() @() 5000 $null $null '' '' '<script>')
Check 'state DC hostile value not shown' (@($r._Details | Where-Object { $_ -like 'GPO state DC*' }).Count) 0
# PC-013: the event log does not answer over RPC. Not ACCESS_ERROR when the registry has a date.
$rpcMsg = 'The RPC server is unavailable'
Check 'rpc unavailable by text' (Test-RpcUnavailable -Message $rpcMsg -Code '') $true
Check 'rpc unavailable by code' (Test-RpcUnavailable -Message 'x' -Code '0x80131500 0x800706BA') $true
Check 'rpc unavailable other error' (Test-RpcUnavailable -Message 'Access is denied' -Code '0x80070005') $false
$r = Remote (CycleData @() @() @() 5000 60 0 $rpcMsg '0x80131500')
Check 'PC-013 shape: registry date, OK, own label' "$($r.Status)|$((Get-ReasonText -Row $r -Texts $real -Cfg $cfg).Contains($real.Reasons['GpoLogRpc']))" 'OK|True'
$r = Remote (CycleData @() @() @() 5000 3000 0 $rpcMsg '')
Check 'PC-013 shape: old registry date, GPO_STALE' $r.Status 'GPO_STALE'
$r = Remote (CycleData @() @() @() 5000 $null $null $rpcMsg '')
Check 'PC-013 shape: no registry, ACCESS_ERROR with the RPC label' "$($r.Status)|$((Get-ReasonText -Row $r -Texts $real -Cfg $cfg).Contains($real.Reasons['GpoLogRpc']))|$(@($r._Details | Where-Object { $_ -like 'GroupPolicy log: *' }).Count)" 'ACCESS_ERROR|True|0'
$r = Remote (CycleData @() @() @() 5000 60 0 'Access is denied' '0x80070005')
Check 'other log error stays ACCESS_ERROR' "$($r.Status)|$(@($r._Details) -contains 'GroupPolicy log: Access is denied')" 'ACCESS_ERROR|True'

# Get-Service "Cannot find any service": its own label.
$x = RpcRow ([pscustomobject]@{ Rpc = $true; Smb = $true; Service = ''; ServiceError = "Cannot find any service with service name 'WinRM'."; ServiceErrorId = 'NoServiceFoundForGivenName,Microsoft.PowerShell.Commands.GetServiceCommand' })
Check 'rpc services not readable' "$($x.Kind)|$($x.Reason)" ('Unread|' + $real.Reasons['RpcServiceDenied'].Replace('{0}', '135, 445'))
$x = RpcRow ([pscustomobject]@{ Rpc = $false; Smb = $true; Service = ''; ServiceError = "Cannot find any service with service name 'WinRM'."; ServiceErrorId = '' })
Check 'rpc services not readable by text' $x.Reason $real.Reasons['RpcServiceDenied'].Replace('{0}', '445')

# 0x80090322 and RDP with the machine's own name: broken trust.
$r = RdpRow 'PC-008' 1
Check 'wrong principal + rdp self' (RdpOf $r @(RdpItem '10.20.9.21' 'CN=PC-008.corp.example.local')) 'Self'
$reason = Get-ReasonText -Row $r -Texts $real -Cfg $cfg
Check 'wrong principal + rdp self: broken trust label' "$($r.Status)|$($reason.Contains($real.Reasons['BrokenTrustSelf']))|$($reason.Contains($real.Reasons['0x80090322']))" 'ACCESS_ERROR|True|False'
$r = RdpRow 'PC-009' 1
[void](RdpOf $r @(RdpItem '10.20.9.21' 'CN=PC-008.corp.example.local'))
Check 'wrong principal + rdp other: no broken trust label' ((Get-ReasonText -Row $r -Texts $real -Cfg $cfg).Contains($real.Reasons['BrokenTrustSelf'])) $false

# Every new label exists in the project actions.json.
foreach ($key in 'GpoRecurring', 'GpoEmptyCycle', 'GpoRegistryEmpty', 'GpoBootTransient', 'GpoLogRpc', 'RpcServiceDenied', 'BrokenTrustSelf') {
    Check "label $key" ([bool]$real.Reasons[$key]) $true
}

# Config: the new keys are checked.
$text132 = Get-Content -LiteralPath (Join-Path $Sandbox 'config.psd1') -Raw
$bad132 = Join-Path $Sandbox 'bad132.psd1'
$cases132 = @(
    @{ From = 'GpoLogReadEvents   = 3000'; To = 'GpoLogReadEvents   = 0'; Hint = 'positive integer: GpoLogReadEvents' }
    @{ From = 'GpoLogReadEvents   = 3000'; To = 'GpoLogReadEvents   = 100'; Hint = 'GpoLogReadEvents must not be less than GpoScanMaxEvents' }
    @{ From = 'GpoCycleWindowSec  = 5'; To = 'GpoCycleWindowSec  = -1'; Hint = 'positive integer: GpoCycleWindowSec' }
    @{ From = 'GpoEmptyCycleEventIds     = @(7326)'; To = 'GpoEmptyCycleEventIds     = @(7326, 8004)'; Hint = 'GpoEmptyCycleEventIds must not contain a success ID \(8004\)' }
    @{ From = 'GpoEmptyCycleCodeEventIds = @(7320, 7017)'; To = "GpoEmptyCycleCodeEventIds = @(7320, 'x')"; Hint = 'GpoEmptyCycleCodeEventIds must contain only positive integers' }
    @{ From = 'GpoEmptyCycleCodes        = @(1355)'; To = 'GpoEmptyCycleCodes        = @(0)'; Hint = 'GpoEmptyCycleCodes must contain only positive integers' }
    @{ From = 'GpoCodeEventIds    = @(7016, 7017, 7320, 7326)'; To = ''; Hint = 'Config setting is missing: GpoCodeEventIds' }
    @{ From = 'GpoRegistryMatchSec = 60'; To = ''; Hint = 'Config setting is missing: GpoRegistryMatchSec' }
)
foreach ($case in $cases132) {
    Check "cfg 1.3.2 has [$($case.From)]" $text132.Contains($case.From) $true
    Set-Content -LiteralPath $bad132 -Value ($text132.Replace($case.From, $case.To)) -Encoding ASCII
    $msg = ''
    try { [void](Import-HealthConfig -Path $bad132) } catch { $msg = $_.Exception.Message }
    Check "cfg rejects $($case.Hint)" ($msg -match $case.Hint) $true
}
Remove-CheckedItem -Path $bad132 -AllowedRoots @($Sandbox)

# Point 3: the block reads the GroupPolicy log with -LogName (no FilterHashtable) and finds what
# Get-WinEvent -LogName ... | Where-Object finds, on this machine's real log.
Check 'block uses no FilterHashtable on the GPO log' ($blockCode -match 'FilterHashtable @\{ LogName = \$LogName') $false
$gpLog = 'Microsoft-Windows-GroupPolicy/Operational'
$refSuccess = @(Get-WinEvent -LogName $gpLog -ErrorAction SilentlyContinue | Where-Object { @($cfg.GpoSuccessEventIds) -contains $_.Id } | Select-Object -First 1)
$block132 = & $script:RemoteCheck $gpLog @($cfg.GpoSuccessEventIds) @(1, 2) @(3) 24 500 '' 123 100 $cfg.DomainFqdn `
    $cfg.GpoLogReadEvents @(@($cfg.GpoEmptyCycleEventIds) + @($cfg.GpoEmptyCycleCodeEventIds)) $cfg.GpoCycleWindowSec
$blockNewest = $null
if ($block132.SuccessText) { $blockNewest = [long](($block132.SuccessText -split [string][char]0x1E)[0] -split [string][char]0x1F)[0] }
$refNewest = if ($refSuccess.Count -gt 0) { $refSuccess[0].TimeCreated.ToUniversalTime().Ticks } else { $null }
Check 'block finds the same newest success as -LogName | Where-Object' "$blockNewest" "$refNewest"
$since = (Get-Date).AddHours(-24)
$ref7320 = @(Get-WinEvent -LogName $gpLog -MaxEvents 3000 -ErrorAction SilentlyContinue | Where-Object { ($_.Id -eq 7320) -and ($_.TimeCreated -ge $since) -and (@(1, 2) -contains $_.Level) }).Count
$block7320 = @($block132.EventsText -split [string][char]0x1E | Where-Object { ($_ -split [string][char]0x1F)[2] -eq '7320' }).Count
Check 'block finds the same 7320 errors in 24 h as -LogName | Where-Object (within 2, new events may come)' ([math]::Abs($block7320 - $ref7320) -le 2) $true
$codes = @($block132.EventsText -split [string][char]0x1E | Where-Object { $_ } | ForEach-Object { ($_ -split [string][char]0x1F)[3] } | Where-Object { $_ })
Check 'block codes are 0x...' (@($codes | Where-Object { $_ -notmatch '^0x[0-9A-F]{1,8}$' }).Count) 0
Check 'block log fields' "$($block132.LogError)|$($block132.SuccessText -is [string])|$($block132.MarkersText -is [string])" '|True|True'
Write-Host ("block 1.3.2 here: successes=[{0}] full read=[{1}] newest success=[{2}] 7320 in 24 h: block {3}, Where-Object {4}; codes: {5}; state DC=[{6}]" -f
    @($block132.SuccessText -split [string][char]0x1E | Where-Object { $_ }).Count, $block132.LogFullRead,
    $(if ($blockNewest) { [datetime]::new($blockNewest, 'Utc').ToLocalTime() }), $block7320, $ref7320, (($codes | Select-Object -Unique) -join ' '), $block132.GpoStateDc)
# The full read happens only without any success among the newest events.
$small = & $script:RemoteCheck $gpLog @(99999) @(1, 2) @(3) 24 5 '' 123 100 $cfg.DomainFqdn 10 @(7326) 5
Check 'block reads the whole log once without a success' "$($small.LogFullRead)|$($small.LogError)" 'True|'
Check 'block problems capped at MaxEvents' (@($small.EventsText -split [string][char]0x1E | Where-Object { $_ }).Count -le 5) $true


# --- 2.0.0: Confidence by verdict, Evidence ---------------------------------------------
# Every rule from README "Confidence rules": what supports the status, what speaks against it.
# The machine names are made up (99xx-xxx); the cases follow real ones from a domain.
function Lb([string]$Key, [object[]]$Values = @()) {
    $text = [string]$real.Evidence[$Key]
    for ($i = 0; $i -lt $Values.Count; $i++) { $text = $text.Replace('{' + $i + '}', [string]$Values[$i]) }
    $text
}
function Verdict($Row) {
    Set-Confidence -Rows @($Row) -NoneText 'none' -Cfg $cfg -Texts $real -Now $now
    "$($Row.Status)|$($Row.Confidence)"
}
$but = $real.Evidence['EvBut']; $and = $real.Evidence['EvAnd']
$hhmm = { param($HoursAgo) Format-EvidenceTime -Time $now.AddHours(-$HoursAgo) -Now $now }

Check 'evidence: every name has a label in actions.json' (@($script:EvidenceNames | Where-Object { -not $real.Evidence.ContainsKey($_) }) -join ',') ''
Check 'evidence: confidence labels' "$($real.Labels.ConfConfirmed.Length -gt 0)|$($real.Labels.ConfLikely.Length -gt 0)|$($real.Labels.ConfUnverified.Length -gt 0)" 'True|True|True'
Check 'evidence: time today' (Format-EvidenceTime -Time ([datetime]'2026-11-21 13:12') -Now ([datetime]'2026-11-21 18:00')) '13:12'
Check 'evidence: time another day' (Format-EvidenceTime -Time ([datetime]'2026-11-20 13:12') -Now ([datetime]'2026-11-21 08:00')) '20.11.2026 13:12'

# SECURE_CHANNEL_BROKEN: nltest 0x5, but GPO ran 1 h ago and the password is 4 days old (PC-019).
function ScData($AgeHours) {
    $d = (Data 'A' $AgeHours)
    $d.NltestExit = 0; $d.NltestOutput = (NltestText 'Status = 5 0x5 ERROR_ACCESS_DENIED')
    $d
}
$r = Remote (ScData 1) 4
Check 'scb: nltest 0x5, GPO today, password 4 days is Unverified' (Verdict $r) 'SECURE_CHANNEL_BROKEN|Unverified'
Check 'scb: evidence names both contradictions' $r.Evidence ((Lb 'EvNltestBroken' @($r._ScCodes)) + $but + (Lb 'EvGpoRecent' @((& $hhmm 1))) + $and + (Lb 'EvPwdRecent' @(4)))
Check 'scb: the code is kept' $r._ScCodes '0x5'
$r = Remote (ScData 30) 29
Check 'scb: GPO old but password 29 days is Unverified' (Verdict $r) 'SECURE_CHANNEL_BROKEN|Unverified'
$r = Remote (ScData 1) 32
Check 'scb: password 32 days but GPO today is Unverified' (Verdict $r) 'SECURE_CHANNEL_BROKEN|Unverified'
$r = Remote (ScData 30) 32
Check 'scb: nltest and old GPO, password 32 days is Confirmed' (Verdict $r) 'SECURE_CHANNEL_BROKEN|Confirmed'
Check 'scb: confirmed evidence' $r.Evidence ((Lb 'EvNltestBroken' @('0x5')) + ', ' + (Lb 'EvGpoOld' @((& $hhmm 30))))
$r = Remote (ScData $null) 32
Check 'scb: nltest and no GPO success is Confirmed' (Verdict $r) 'SECURE_CHANNEL_BROKEN|Confirmed'
$d = ScData 30; $d.LogError = 'The event log is not readable'
$r = Remote $d 32
Check 'scb: GPO log not read is Likely' (Verdict $r) 'SECURE_CHANNEL_BROKEN|Likely'

# OK
$r = Remote (Data)
Check 'ok: GPO today and nltest 0x0 is Confirmed' (Verdict $r) 'OK|Confirmed'
Check 'ok: evidence' $r.Evidence ((Lb 'EvGpoRecent' @((& $hhmm 1))) + ', ' + (Lb 'EvNltestOk'))
$d = (Data); $d.NltestError = 'nltest.exe not found'
Check 'ok: nltest not read is Likely' (Verdict (Remote $d)) 'OK|Likely'

# TIME_SKEW: whole hours point to the time zone.
$r = Remote (Data 'A' 1 0 -3600.3)
Check 'skew: SNTP only is Likely' (Verdict $r) 'TIME_SKEW|Likely'
Check 'skew: one hour note' $r.Evidence ((Lb 'EvClockOffset' @('-3600.3')) + '; ' + (Lb 'EvHourOffset' @(1)))
$r = Remote (Data 'A' 1 0 7230); Verdict $r | Out-Null
Check 'skew: two hours within 60 sec' ($r.Evidence.EndsWith((Lb 'EvHourOffset' @(2)))) $true
$r = Remote (Data 'A' 1 0 -7140); Verdict $r | Out-Null
Check 'skew: minus two hours within 60 sec' ($r.Evidence.EndsWith((Lb 'EvHourOffset' @(2)))) $true
$r = Remote (Data 'A' 1 0 7261); Verdict $r | Out-Null
Check 'skew: 61 sec off two hours has no hour note' ($r.Evidence -match ';') $false
$r = Remote (Data 'A' 1 0 3500)
Verdict $r | Out-Null
Check 'skew: 3500 sec has no hour note' ($r.Evidence -match ';') $false
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
$r.Status = 'TIME_SKEW'; $r._KerberosSkew = $true; $r.TimeOffsetSec = 0.5
Check 'skew: Kerberos refusal but SNTP 0.5 sec is Unverified' (Verdict $r) 'TIME_SKEW|Unverified'
Check 'skew: contradiction text' $r.Evidence ((Lb 'EvKerberosSkew') + $but + (Lb 'EvClockOk' @('0.5')))
$r.TimeOffsetSec = 400
Check 'skew: Kerberos and SNTP 400 sec is Confirmed' (Verdict $r) 'TIME_SKEW|Confirmed'
$r.TimeOffsetSec = $null
Check 'skew: Kerberos only is Likely' (Verdict $r) 'TIME_SKEW|Likely'

# GPO_STALE: the log and the registry are two records of the same runs.
$r = Remote (Data 'A' 30)
Check 'stale: log only is Likely' (Verdict $r) 'GPO_STALE|Likely'
$d = (Data 'A' 30); $d | Add-Member -NotePropertyName GpoRegistryUtc -NotePropertyValue $now.AddHours(-30).ToUniversalTime(); $d | Add-Member -NotePropertyName GpoRegistryStatus -NotePropertyValue 0
$r = Remote $d
Check 'stale: log and old registry is Confirmed' (Verdict $r) 'GPO_STALE|Confirmed'
Check 'stale: evidence' $r.Evidence ((Lb 'EvGpoOld' @((& $hhmm 30))) + ', ' + (Lb 'EvRegOld' @((& $hhmm 30))))
$d = (Data 'A' 30); $d | Add-Member -NotePropertyName GpoRegistryUtc -NotePropertyValue $now.AddHours(-1).ToUniversalTime(); $d | Add-Member -NotePropertyName GpoRegistryStatus -NotePropertyValue 0
$r = Remote $d
# 2.0.1: the newer registry run is the last run: not GPO_STALE.
Check 'stale: registry ran 1 h ago after an old log run is OK' "$($r.Status)|$($r.LastGpoSuccess -eq $now.AddHours(-1).ToString('yyyy-MM-dd HH:mm'))" 'OK|True'
$d = (Data 'A' 30); $d | Add-Member -NotePropertyName GpoRegistryUtc -NotePropertyValue $now.AddHours(-1).ToUniversalTime(); $d | Add-Member -NotePropertyName GpoRegistryStatus -NotePropertyValue 1
Check 'stale: registry run failed is Confirmed' (Verdict (Remote $d)) 'GPO_STALE|Confirmed'
$r = Remote (RegData 30)
Check 'stale: no success in the log, registry old is Confirmed' (Verdict $r) 'GPO_STALE|Confirmed'
Check 'stale: from the registry evidence' $r.Evidence ((Lb 'EvGpoNone') + ', ' + (Lb 'EvRegOld' @((& $hhmm 30))))

# GPO_ERROR: the last run failed in the log; the registry agrees or speaks against it.
$r = Remote (Data 'A' 5 1)
Check 'error: log only is Likely' (Verdict $r) 'GPO_ERROR|Likely'
$d = (Data 'A' 5 1); $d | Add-Member -NotePropertyName GpoRegistryUtc -NotePropertyValue $now.AddHours(-0.1).ToUniversalTime(); $d | Add-Member -NotePropertyName GpoRegistryStatus -NotePropertyValue 1355
$r = Remote $d
Check 'error: registry status 0x54b is Confirmed' (Verdict $r) 'GPO_ERROR|Confirmed'
Check 'error: evidence' $r.Evidence ((Lb 'EvGpoLastFailed') + ', ' + (Lb 'EvRegFailed' @('0x54b')))
$d = (Data 'A' 5 1); $d | Add-Member -NotePropertyName GpoRegistryUtc -NotePropertyValue $now.AddMinutes(-1).ToUniversalTime(); $d | Add-Member -NotePropertyName GpoRegistryStatus -NotePropertyValue 0
$r = Remote $d
# 2.0.1: a successful registry run after the error is the last run: the error is older, not GPO_ERROR.
Check 'error: registry success after the error is OK' "$($r.Status)|$($r.GpoErrors)|$($r.LastGpoSuccess -eq $now.AddMinutes(-1).ToString('yyyy-MM-dd HH:mm'))" 'OK||True'

# NO_AD_CONTACT_OFFLINE: a logon while the password was overdue (PC-022: password 133 days,
# logon today) speaks against "no contact".
$r = New-HealthRow -Computer (Pc 'PC-022' 133 0) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net (Net $true $false $false)
Check 'adc offline: logon today with password 133 days is Unverified' (Verdict $r) 'NO_AD_CONTACT_OFFLINE|Unverified'
# 2.1.1: short Evidence for NO_AD_CONTACT_OFFLINE (what confirms, what contradicts); the long
# texts with the machine password note are in Reason.
Check 'adc offline: evidence' $r.Evidence ((Lb 'EvPwdOldShort' @(133)) + ', ' + (Lb 'EvNoAnswer') + $but + (Lb 'EvLogonRecentShort' @(0)))
Check 'adc offline: evidence without the password note' $r.Evidence.Contains($real.Labels.MachinePwdNote) $false
$r = New-HealthRow -Computer (Pc 'A' 133 84) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net (Net $true $false $false)
Check 'adc offline: logon 84 days (inside the sync window of 133-35) is Confirmed' (Verdict $r) 'NO_AD_CONTACT_OFFLINE|Confirmed'
$r = New-HealthRow -Computer (Pc 'A' 133 83) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net (Net $true $false $false)
Check 'adc offline: logon 83 days (83+14 < 98) is Unverified' (Verdict $r) 'NO_AD_CONTACT_OFFLINE|Unverified'
$r = New-HealthRow -Computer (Pc 'A' 124 120) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net (Net $false $false $false)
Check 'adc offline: no DNS is Confirmed' (Verdict $r) 'NO_AD_CONTACT_OFFLINE|Confirmed'
$r = Failed 40; Set-PtrResult -Row $r -Names @('OTHER.x')
$r.Status = 'NO_AD_CONTACT_OFFLINE'
Check 'adc offline: PTR only is Likely' (Verdict $r) 'NO_AD_CONTACT_OFFLINE|Likely'

# NO_AD_CONTACT_ONLINE: identity confirmed; the second method is nltest, GPO or 0x80090322.
$d = (Data 'A' 30); $d.NltestExit = 1; $d.NltestOutput = (NltestText 'Status = 1787 0x6fb ERROR_NO_TRUST_SAM_ACCOUNT')
$r = Remote $d 40
Check 'adc online: nltest 0x6fb and old GPO is Confirmed' (Verdict $r) 'NO_AD_CONTACT_ONLINE|Confirmed'
$r = Remote (Data) 40
Check 'adc online: GPO today and nltest 0x0 is Unverified' (Verdict $r) 'NO_AD_CONTACT_ONLINE|Unverified'
Check 'adc online: evidence' $r.Evidence ((Lb 'EvPwdOld' @(40)) + ', ' + (Lb 'EvSelfWinRm') + $but + (Lb 'EvGpoRecent' @((& $hhmm 1))) + $and + (Lb 'EvNltestOk'))
$r = RdpRow 'A' 50 -NoWinRm
[void](RdpOf $r @(RdpItem '10.20.9.21' 'CN=a.corp.example.local'))
Check 'adc online: RDP self only is Likely' (Verdict $r) 'NO_AD_CONTACT_ONLINE|Likely'
$r = RdpRow 'A' 50
Check 'adc unverified: always Unverified' (Verdict $r) 'NO_AD_CONTACT_UNVERIFIED|Unverified'
Check 'adc unverified: says what is not confirmed' ($r.Evidence.Contains((Lb 'EvUnconfirmed' @('10.20.9.21')))) $true

# DEAD
$r = DeadRow (Net $true $false $false)
Check 'dead: nothing answers is Confirmed' (Verdict $r) 'DEAD|Confirmed'
$r = DeadRow (Net $true $true $false)
Check 'dead: the address answers is Unverified' (Verdict $r) 'DEAD|Unverified'
Check 'dead: answers evidence' $r.Evidence ((Lb 'EvNoLogon' @(400)) + $but + (Lb 'EvAnswers' @('ping')))
$r = DeadRow (Net $true $false $false) 10
Check 'dead: fresh password is Unverified' (Verdict $r) 'DEAD|Unverified'
$r = DeadRow $null
Check 'dead: no network result is Likely' (Verdict $r) 'DEAD|Likely'

# ACCESS_ERROR
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-RemoteFailure -Row $r -Message '' -Timeout
Check 'access: timeout without a second try is Unverified' (Verdict $r) 'ACCESS_ERROR|Unverified'
Check 'access: timeout evidence' $r.Evidence ((Lb 'EvWinRmFailed') + $but + (Lb 'EvTimeout'))
$r = RetryRow ([pscustomobject]@{ Kind = 'Failed'; Data = $null; Message = 'Access is denied.'; ErrorCode = '5' })
Check 'access: failed twice, no second method is Likely' (Verdict $r) 'ACCESS_ERROR|Likely'
[void](Set-RpcResult -Row $r -Result ([pscustomobject]@{ Rpc = $true; Smb = $true; Service = 'Running, Automatic'; ServiceError = '' }) -Cfg $cfg)
Check 'access: failed twice and RPC reads WinRM is Confirmed' (Verdict $r) 'ACCESS_ERROR|Confirmed'
Check 'access: evidence' $r.Evidence ((Lb 'EvWinRmFailedTwice') + ', ' + (Lb 'EvRpcService' @('Running, Automatic')))
$r = RdpRow 'PC-009' 1
Check 'access: 0x80090322 without RDP self is Unverified' (Verdict $r) 'ACCESS_ERROR|Unverified'
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net $null
Check 'access: no network result is Unverified' (Verdict $r) 'ACCESS_ERROR|Unverified'

# NO_WINRM, OFFLINE, NO_DNS, DNS_MISMATCH
$r = RdpRow 'A' 1 -NoWinRm
Check 'no winrm: port closed twice is Likely' (Verdict $r) 'NO_WINRM|Likely'
[void](Set-RpcResult -Row $r -Result ([pscustomobject]@{ Rpc = $true; Smb = $false; Service = 'Stopped, Manual'; ServiceError = '' }) -Cfg $cfg)
Check 'no winrm: and RPC reads the service is Confirmed' (Verdict $r) 'NO_WINRM|Confirmed'
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net (Net $true $false $false)
Check 'offline is Likely' (Verdict $r) 'OFFLINE|Likely'
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-NetworkResult -Row $r -Net (Net $false $false $false)
Check 'no dns is Likely' (Verdict $r) 'NO_DNS|Likely'
$r = Remote (Data 'B')
Check 'dns mismatch: one method is Likely' (Verdict $r) 'DNS_MISMATCH|Likely'
[void](RdpOf $r @(RdpItem '10.0.0.1' 'CN=B'))
$r.Status = 'DNS_MISMATCH'
Check 'dns mismatch: WinRM and RDP is Confirmed' (Verdict $r) 'DNS_MISMATCH|Confirmed'

# Every status gives a confidence level; HTML shows the words from actions.json.
foreach ($status in $script:RequiredStatuses) {
    $x = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
    $x.Status = $status
    Set-Confidence -Rows @($x) -NoneText 'none' -Cfg $cfg -Texts $real -Now $now
    Check "evidence: $status has a level" ($script:ConfidenceLevels -contains $x.Confidence) $true
}
$html = Get-HtmlMachineTable -Rows @([pscustomobject]@{ Status = 'OK'; Name = 'A'; Confidence = 'Unverified'; Evidence = '<b>' }) -Columns @('Name', 'Confidence', 'Evidence') -Cfg $cfg -Labels $real.Labels
Check 'evidence: html shows the confidence word and encodes evidence' (($html.Contains('<td class="nw">' + [System.Net.WebUtility]::HtmlEncode($real.Labels.ConfUnverified) + '</td>')) -and $html.Contains('&lt;b&gt;')) $true
Check 'evidence: without texts the English text' (Format-EvidenceText -Verdict (Get-VerdictEvidence -Row (Remote (ScData 1) 4) -Cfg $cfg -Now $now) -Texts $null) ('nltest 0x5, but GPO runs at {0} and the password was changed 4 days ago' -f (& $hhmm 1))

# actions.json: the evidence section is checked like the others.
foreach ($case in @(
    @{ Json = '{ ' + $labelsJson + ', "actions": {}, "evidence": { "EvBogus": "x" } }'; Hint = 'unknown evidence EvBogus' }
    @{ Json = '{ ' + $labelsJson + ', "actions": {}, "evidence": { "EvBut": "" } }'; Hint = 'evidence EvBut \(bg\) must be' }
    @{ Json = '{ ' + $labelsJson + ', "actions": {}, "evidence": { "EvBut": "x {Nope}" } }'; Hint = 'unknown placeholder \{Nope\}' })) {
    Set-TestActions $case.Json
    $message = ''
    try { [void](Import-ActionTexts -Path $aj -Cfg $cfg) } catch { $message = $_.Exception.Message }
    Check "actions evidence refused: $($case.Hint)" ($message -match $case.Hint) $true
}
Set-TestActions ('{ ' + $labelsJson + ', "actions": {}, "evidence": { "EvPortClosed": "port {WinRmPort}" } }')
Check 'actions evidence with a config key' (Import-ActionTexts -Path $aj -Cfg $cfg).Evidence['EvPortClosed'] 'port 5985'

# Speed: 6000 rows (accuracy over speed, but the step must not add minutes).
$many = New-Object System.Collections.Generic.List[object]
for ($i = 0; $i -lt 6000; $i++) { $many.Add((Remote (Data))) }
$sw = [Diagnostics.Stopwatch]::StartNew()
Set-Confidence -Rows $many.ToArray() -NoneText 'none' -Cfg $cfg -Texts $real -Now $now
$sw.Stop()
Write-Host ('Set-Confidence for 6000 rows: {0:0.0} sec' -f $sw.Elapsed.TotalSeconds)
Check 'evidence: 6000 rows under 15 sec' ($sw.Elapsed.TotalSeconds -lt 15) $true

# --- 2.0.0 stage 2: Verify commands and the Verify script --------------------------------
$vCfg = Import-HealthConfig -Path (Join-Path $Sandbox 'config.psd1')
$forbidden = 'Set-|Remove-|Repair|Reset-|Restart-|Stop-|Start-|Enable-|Disable-|New-Item|New-ItemProperty|Rename-|Clear-|/sc_verify|/sc_reset|gpupdate|/resync|Invoke-WmiMethod|Invoke-CimMethod|Unregister-|Register-'
foreach ($kind in @($script:VerifyTemplates.Keys)) {
    Check ('verify template ' + $kind + ' is read-only') ((@($script:VerifyTemplates[$kind]) -join "`n") -match $forbidden) $false
}
Check 'verify script body is read-only' ($script:VerifyScriptBody -match $forbidden) $false
Check 'verify script body does not use FilterHashtable' ($script:VerifyScriptBody -match 'FilterHashtable') $false
Check 'every action status has a verify kind' (@($vCfg.ActionStatuses | Where-Object { -not $script:VerifyKinds.ContainsKey([string]$_) }).Count) 0
Check 'every verify kind has a template' (@($script:VerifyKinds.Values | Where-Object { -not $script:VerifyTemplates.ContainsKey($_) }).Count) 0
foreach ($status in @($script:VerifyKinds.Keys)) {
    $cmd = Get-VerifyCommand -Status $status -Names @('PC-001', 'PC-002') -Cfg $vCfg
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseInput($cmd, [ref]$null, [ref]$errs)
    Check ('verify command of ' + $status + ' parses') @($errs).Count 0
    Check ('verify command of ' + $status + ' starts with the names array') $cmd.StartsWith("`$names = 'PC-001','PC-002'`n") $true
    Check ('verify command of ' + $status + ' has no placeholder left') ($cmd -match '\{(DOMAIN|LOG|IDS|MAX|WINRM|RPC|SMB|RDP|TIMEOUT|NAMES)\}') $false
}
Check 'verify command OK is empty' (Get-VerifyCommand -Status 'OK' -Names @('PC-001') -Cfg $vCfg) ''
Check 'verify names: unsafe names are left out (fail closed)' ((Get-VerifyNames -Names @("a'b", 'x;y', 'PC-001', 'a b', '(name=*)', '-', ('a' * 64), 'PC-001')) -join ',') 'PC-001'
Check 'verify command with only unsafe names is empty' (Get-VerifyCommand -Status 'DEAD' -Names @("x'); Remove-ADComputer y; ('") -Cfg $vCfg) ''
$gpoCmd = Get-VerifyCommand -Status 'GPO_STALE' -Names @('PC-001') -Cfg $vCfg
Check 'verify GPO_STALE uses -LogName and Where-Object with the success IDs' ($gpoCmd.Contains("Get-WinEvent -LogName '" + $vCfg.GpoLogName + "' -MaxEvents " + $vCfg.GpoLogReadEvents) -and $gpoCmd.Contains('@(' + (@($vCfg.GpoSuccessEventIds) -join ', ') + ') -contains $_.Id')) $true
Check 'verify TIME_SKEW is stripchart with 3 samples and the time zone' ((Get-VerifyCommand -Status 'TIME_SKEW' -Names @('PC-001') -Cfg $vCfg).Contains('w32tm /stripchart /computer:' + $vCfg.DomainFqdn + ' /samples:3 /dataonly') ) $true
Check 'verify NO_AD_CONTACT asks every DC for both dates' ((Get-VerifyCommand -Status 'NO_AD_CONTACT_OFFLINE' -Names @('PC-001') -Cfg $vCfg) -match 'Get-ADDomainController -Filter \*.*PasswordLastSet, LastLogonTimestamp') $true
Check 'verify ACCESS_ERROR checks 5985, 135, 445 and the WinRM service' ($($ac = Get-VerifyCommand -Status 'ACCESS_ERROR' -Names @('PC-001') -Cfg $vCfg; ($ac -match "Port $($vCfg.WinRmPort).*Port $($vCfg.RpcPort).*Port $($vCfg.SmbPort)") -and ($ac -match "ServiceController\]::new\('WinRM'"))) $true
$vRows = @(
    [pscustomobject]@{ Status = 'SECURE_CHANNEL_BROKEN'; Name = 'PC-001'; Confidence = 'Confirmed' }
    [pscustomobject]@{ Status = 'SECURE_CHANNEL_BROKEN'; Name = 'PC-002'; Confidence = 'Unverified' }
    [pscustomobject]@{ Status = 'GPO_STALE'; Name = 'PC-003'; Confidence = 'Likely' }
    [pscustomobject]@{ Status = 'GPO_STALE'; Name = "bad'name"; Confidence = 'Likely' }
)
$vLabels = [pscustomobject]@{ VerifyConfirms = "co'n"; VerifyRefutes = 're'; VerifyNoAnswer = 'na' }
$vs = Get-VerifyScript -ActionRows $vRows -Cfg $vCfg -Labels $vLabels -CsvName 'Verify_20261121_120000.csv'
$errs = $null
[void][System.Management.Automation.Language.Parser]::ParseInput($vs.Text, [ref]$null, [ref]$errs)
Check 'verify script parses' @($errs).Count 0
Check 'verify script counts' ('{0} {1} {2}' -f $vs.Groups, $vs.Names, $vs.Skipped) '2 2 1'
Check 'verify script leaves out Confirmed' $vs.Text.Contains("'PC-001'") $false
Check 'verify script groups' (([regex]::Matches($vs.Text, "(?m)^    @\{ Status = '([A-Z_]+)'") | ForEach-Object { $_.Groups[1].Value }) -join ',') 'SECURE_CHANNEL_BROKEN,GPO_STALE'
Check 'verify script quotes the labels' $vs.Text.Contains("`$Confirms = 'co''n'") $true
Check 'verify script is read-only' ($vs.Text -match $forbidden) $false
Check 'verify script has LF only' $vs.Text.Contains("`r") $false
$vRow = [pscustomobject]@{ Status = 'TIME_SKEW'; Name = 'PC-004'; Verify = ''; VerifyHint = '' }
$okRow = [pscustomobject]@{ Status = 'OK'; Name = 'PC-005'; Verify = 'x'; VerifyHint = 'x' }
Set-VerifyColumns -Rows @($vRow, $okRow) -Cfg $vCfg -Texts ([pscustomobject]@{ Verify = @{ TIME_SKEW = 'hint' } })
Check 'Verify column is one line' (($vRow.Verify -notmatch "`n") -and $vRow.Verify.StartsWith("`$names = 'PC-004'; ")) $true
Check 'VerifyHint from actions.json' $vRow.VerifyHint 'hint'
Check 'OK has no Verify' ('{0}|{1}' -f $okRow.Verify, $okRow.VerifyHint) '|'
# HTML: encoding of hostile values, the single static script
$hLabels = [pscustomobject]@{ ConfConfirmed = 'C'; ConfLikely = 'L'; ConfUnverified = 'U'; VerifyWhatToDo = 'W'; VerifyHowToCheck = 'H'; VerifyCopy = 'cp'; VerifyCopied = 'ok'; VerifyNoCommand = 'none'; VerifyWarnUnverified = 'warn'; NewMarker = 'N'; ColReason = 'R'; ColEvidence = 'E'; ColIp = 'I'; ColLastBoot = 'B' }
$hRows = @(
    [pscustomobject]@{ Status = 'DNS_MISMATCH'; Name = 'PC-006'; OU = '<b>ou</b>'; Confidence = 'Unverified'; Reason = '<script>x</script>'; Evidence = '"e"'; IP = '10.20.1.6'; LastBoot = ''; New = '' }
    [pscustomobject]@{ Status = 'DNS_MISMATCH'; Name = 'bad<name>'; OU = ''; Confidence = 'Likely'; Reason = 'r'; Evidence = 'e'; IP = ''; LastBoot = ''; New = '' }
)
$hHtml = Get-HtmlVerifyGroups -ActionRows $hRows -Labels $hLabels -Cfg $vCfg -StatusTexts @{ DNS_MISMATCH = 'm' } -ActionTexts @{ DNS_MISMATCH = 'a<b>' } -VerifyHints @{ DNS_MISMATCH = 'h&' }
Check 'verify HTML encodes values' (($hHtml -notmatch '<script>') -and ($hHtml -notmatch '<b>ou') -and $hHtml.Contains('&lt;script&gt;') -and $hHtml.Contains('a&lt;b&gt;') -and $hHtml.Contains('h&amp;')) $true
Check 'verify HTML: unsafe name stays in the list but not in the command' (($hHtml.Contains('bad&lt;name&gt;')) -and ([regex]::Match($hHtml, '<pre[^>]*>(.*?)</pre>', 'Singleline').Groups[1].Value -notmatch 'bad')) $true
Check 'verify HTML: Unverified warning' $hHtml.Contains('<p class="lwarn">warn</p>') $true
Check 'verify HTML: levels Likely before Unverified' ($hHtml.IndexOf('level likely') -lt $hHtml.IndexOf('level unverified')) $true
Check 'copy script has no data' (($script:HtmlCopyScript -notmatch 'PC-0|innerHTML|eval|src=') -and $script:HtmlCopyScript.Contains('textContent')) $true
# --- 2.0.0 stage 3: Cleanup safety ----------------------------------------------------------
Check 'keep word: whole word, case ignored' (Test-CleanupKeepWord -Description 'Please KEEP!' -Words @('keep')) 'keep'
Check 'keep word: not inside another word' (Test-CleanupKeepWord -Description 'housekeeping printer' -Words @('keep')) ''
Check 'keep word: phrase with several spaces' (Test-CleanupKeepWord -Description 'test - do  NOT delete' -Words @('do not delete')) 'do not delete'
Check 'keep word: Cyrillic from JSON' (Test-CleanupKeepWord -Description ('X ' + $real.KeepWords[0].ToUpper() + '.') -Words $real.KeepWords) $real.KeepWords[0]
Check 'keep word: Cyrillic not inside another word' (Test-CleanupKeepWord -Description ('X' + $real.KeepWords[0]) -Words $real.KeepWords) ''
Check 'keep word: empty description' (Test-CleanupKeepWord -Description '' -Words @('keep')) ''
Check 'manual: server' ((Get-CleanupManualKeys -Name 'A' -OS 'Windows Server 2019' -Description '' -Spns @() -Cfg $cfg) -join ',') 'Server'
Check 'manual: cluster by description' ((Get-CleanupManualKeys -Name 'CL1' -OS '' -Description 'Failover cluster virtual network name account' -Spns @() -Cfg $cfg) -join ',') 'Cluster'
Check 'manual: cluster by SPN' ((Get-CleanupManualKeys -Name 'B' -OS 'Windows 10' -Description '' -Spns @('HOST/B', 'msclustervirtualserver/B') -Cfg $cfg) -join ',') 'Cluster'
Check 'manual: DC name' ((Get-CleanupManualKeys -Name 'OLD-DC-02' -OS 'Windows 10' -Description '' -Spns @() -Cfg $cfg) -join ',') 'DcName'
Check 'manual: all three' ((Get-CleanupManualKeys -Name 'DC9' -OS 'Windows Server 2016' -Description 'Failover cluster' -Spns @() -Cfg $cfg) -join ',') 'Server,Cluster,DcName'
Check 'manual: plain workstation' ((Get-CleanupManualKeys -Name 'PC-001' -OS 'Windows 11 Pro' -Description 'keep' -Spns @('HOST/PC-001') -Cfg $cfg) -join ',') ''
$cRows = @(
    [pscustomobject]@{ Status = 'DEAD'; Name = 'AUTO1'; OS = 'Windows 10'; OU = 'o'; IP = '10.20.2.1'; DaysSinceLogon = 400; DaysSincePwdSet = 400 }
    [pscustomobject]@{ Status = 'NO_AD_CONTACT_OFFLINE'; Name = 'USED'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 89; DaysSincePwdSet = 100 }
    [pscustomobject]@{ Status = 'NO_AD_CONTACT_OFFLINE'; Name = 'EDGE90'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 90; DaysSincePwdSet = 100 }
    [pscustomobject]@{ Status = 'NO_AD_CONTACT_OFFLINE'; Name = 'OVERDUE'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 100; DaysSincePwdSet = 300 }
    [pscustomobject]@{ Status = 'NO_AD_CONTACT_OFFLINE'; Name = 'SYNCEDGE'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 120; DaysSincePwdSet = 169 }
    [pscustomobject]@{ Status = 'DEAD'; Name = 'KEEPME'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 400; DaysSincePwdSet = 400 }
    [pscustomobject]@{ Status = 'DEAD'; Name = 'SRV1'; OS = 'Windows Server 2016'; OU = 'o'; IP = ''; DaysSinceLogon = 400; DaysSincePwdSet = 400 }
    [pscustomobject]@{ Status = 'DEAD'; Name = 'ANSWERS'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 400; DaysSincePwdSet = 400 }
    [pscustomobject]@{ Status = 'NO_AD_CONTACT_OFFLINE'; Name = 'USEDANSWERS'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 5; DaysSincePwdSet = 200 }
)
$cFull = @{ AUTO1 = [pscustomobject]@{ _Enabled = $true; _LastLogonDate = [datetime]'2025-10-17 08:05'; _PwdLastSet = [datetime]'2025-10-16 07:00'; _Spns = @() } }
$cKept = [System.Collections.Generic.List[object]]::new()
$cr = Get-CleanupRows -ReportRows $cRows -Cfg $cfg -Descriptions @{ KEEPME = 'do not delete'; AUTO1 = '=x' } -Responds @{ ANSWERS = $true; USEDANSWERS = $true } -RowsByName $cFull -Texts $real -Kept $cKept
Check 'cleanup stage 3: rows and order (manual last)' (($cr | ForEach-Object { $_.Name }) -join ',') 'AUTO1,EDGE90,SYNCEDGE,SRV1'
Check 'cleanup stage 3: kept and why' (($cKept | ForEach-Object { $_.Name + '=' + $_.Why }) -join ',') 'USED=InUse,OVERDUE=Overdue,KEEPME=KeepWord,ANSWERS=Responds,USEDANSWERS=InUse'
Check 'cleanup stage 3: new columns' ('{0}|{1}|{2}|{3}|{4}' -f $cr[0].Enabled, $cr[0].LastLogonDate, $cr[0].PwdLastSetDate, $cr[0].IP, $cr[0].Section) ('True|17.10.2025 08:05|16.10.2025 07:00|10.20.2.1|' + $real.Labels.CleanupAuto)
Check 'cleanup stage 3: automatic action with the wait days' $cr[0].Action $real.Labels.CleanupActionAuto.Replace('{0}', '30')
Check 'cleanup stage 3: manual section' ('{0}|{1}|{2}' -f $cr[3].Section, $cr[3].ManualReason, $cr[3].Action) ($real.Labels.CleanupManual + '|' + $real.Labels.CleanupManualServer + '|' + $real.Labels.CleanupActionManual)
Check 'cleanup stage 3: works without Kept, RowsByName and Texts' ((Get-CleanupRows -ReportRows $cRows -Cfg $cfg -Descriptions @{} -Responds @{ ANSWERS = $true } | ForEach-Object { $_.Name }) -join ',') 'AUTO1,EDGE90,SYNCEDGE,KEEPME,SRV1'
$ka = Get-CleanupKeptActionRows -Kept $cKept.ToArray() -ReportRows @($cRows | ForEach-Object { $x = $_.PSObject.Copy(); $x | Add-Member Details 'd'; $x | Add-Member Evidence 'e'; $x | Add-Member Confidence 'Confirmed'; $x | Add-Member LastBoot ''; $x | Add-Member UptimeDays $null; $x | Add-Member Verify 'v'; $x | Add-Member VerifyHint 'h'; $x }) -RowsByName @{} -Cfg $cfg -Texts $real -Previous $null
Check 'kept action rows: only used and overdue' (($ka | ForEach-Object { $_.Name }) -join ',') 'USED,OVERDUE,USEDANSWERS'
# 2.1.1: the label only in Reason; Evidence keeps its own text and, with nothing against the
# status in it, gets the recent logon as the contradiction.
Check 'kept action rows: Unverified, label first' ('{0}|{1}|{2}' -f $ka[0].Confidence, $ka[0].Reason, $ka[0].Evidence) ('Unverified|' + $real.Labels.CleanupKeptInUse + '; d|e' + $real.Evidence['EvBut'] + $real.Evidence['EvLogonRecentShort'].Replace('{0}', '89'))
Check 'kept action rows: overdue label' $ka[1].Reason.StartsWith($real.Labels.CleanupKeptOverdue) $true
Check 'kept action rows: action with the limit' $ka[0].Action $real.Labels.CleanupKeptAction.Replace('{0}', '90')
$vs = Get-VerifyScript -ActionRows @() -CleanupRows @($cr + @([pscustomobject]@{ Name = "bad'one" })) -Cfg $vCfg -Labels $vLabels -CsvName 'Verify_20261121_130000.csv'
$errs = $null
[void][System.Management.Automation.Language.Parser]::ParseInput($vs.Text, [ref]$null, [ref]$errs)
Check 'verify script with Cleanup parses' @($errs).Count 0
Check 'verify script: CLEANUP group with all candidates' $vs.Text.Contains("    @{ Status = 'CLEANUP'; Kind = 'Cleanup'; Names = @('AUTO1', 'EDGE90', 'SYNCEDGE', 'SRV1') }") $true
Check 'verify script: unsafe Cleanup name left out' ('{0} {1}' -f $vs.Names, $vs.Skipped) '4 1'
Check 'verify script: CleanupLogonDays from config' $vs.Text.Contains('$CleanupLogonDays = 90') $true
Check 'verify script with Cleanup is read-only' ($vs.Text -match $forbidden) $false
$vs0 = Get-VerifyScript -ActionRows @() -Cfg $vCfg -Labels $vLabels -CsvName 'Verify_20261121_130000.csv'
Check 'verify script without Cleanup has no CLEANUP group' ($vs0.Text -match "Status = 'CLEANUP'") $false
Check 'real actions.json has Cyrillic keep words' (@($real.KeepWords).Count -ge 1) $true
# --- 2.0.0 stage 4: domain, machine password age, language independence, DC flags --------------
$dCfg = @{ DomainFqdn = 'corp.example.local' }
Resolve-HealthDomain -Cfg $dCfg
Check 'domain from config stays' $dCfg.DomainFqdn 'corp.example.local'
$dCfg = @{ DomainFqdn = '' }
Resolve-HealthDomain -Cfg $dCfg -Mock
Check 'domain in mock mode' $dCfg.DomainFqdn 'mock.invalid'
$dCfg = @{ DomainFqdn = '' }
Resolve-HealthDomain -Cfg $dCfg -Reader { 'Corp.Example.LOCAL' }
Check 'domain of this computer, lower case' $dCfg.DomainFqdn 'corp.example.local'
$msg = ''
try { Resolve-HealthDomain -Cfg @{ DomainFqdn = '' } -Reader { throw 'not joined' } } catch { $msg = $_.Exception.Message }
Check 'domain not readable stops the run' ($msg -match 'Set DomainFqdn in config') $true
$msg = ''
try { Resolve-HealthDomain -Cfg @{ DomainFqdn = '' } -Reader { 'bad name; x' } } catch { $msg = $_.Exception.Message }
Check 'domain not a DNS name stops the run' ($msg -match 'Set DomainFqdn in config') $true
$msg = ''
try { Resolve-HealthDomain -Cfg @{ DomainFqdn = '' } } catch { $msg = $_.Exception.Message }
Check 'domain on this workgroup machine stops the run' ($msg -match 'Set DomainFqdn in config') $true
$pCfg = @{ MachinePasswordAgeDays = 45; PwdDays = 50; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $pCfg -RegistryReader { throw 'must not read' } -GpoReader { throw 'must not read' }
Check 'machine password age from config' $pCfg.MachinePasswordAgeDays 45
$pCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 35; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $pCfg -RegistryReader { [pscustomobject]@{ MaximumPasswordAge = 60; DisablePasswordChange = 0 } } -GpoReader { @([pscustomobject]@{ Gpo = '{G1}'; Age = 60; Disabled = $null }) }
Check 'machine password age from the registry' $pCfg.MachinePasswordAgeDays 60
$pCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 35; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $pCfg -RegistryReader { [pscustomobject]@{ DisablePasswordChange = 0 } } -GpoReader { @() }
Check 'machine password age default 30' $pCfg.MachinePasswordAgeDays 30
$pCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 35; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $pCfg -RegistryReader { [pscustomobject]@{ MaximumPasswordAge = 0 } } -GpoReader { throw 'SYSVOL down' }
Check 'machine password age 0 in the registry gives 30' $pCfg.MachinePasswordAgeDays 30
$pCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 35; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $pCfg -Mock
Check 'machine password age in mock mode' $pCfg.MachinePasswordAgeDays 30
Check 'machine password age helper: 0 gives 30' (Get-MachinePasswordAgeDays -Cfg @{ MachinePasswordAgeDays = 0 }) 30
Check 'machine password age helper: value' (Get-MachinePasswordAgeDays -Cfg @{ MachinePasswordAgeDays = 42 }) 42
# GptTmpl.inf in a fake SYSVOL tree (UTF-16 like the real files)
$fakeDomain = Join-Path $Sandbox 'fake-sysvol'
$gptRoot = Join-Path $fakeDomain 'Policies'
foreach ($gpo in @(@('{11111111-1111-1111-1111-111111111111}', "[Registry Values]`r`nMACHINE\System\CurrentControlSet\Services\Netlogon\Parameters\MaximumPasswordAge=4,45`r`n"), @('{22222222-2222-2222-2222-222222222222}', "[Registry Values]`r`nMACHINE\System\CurrentControlSet\Services\Netlogon\Parameters\DisablePasswordChange=4,1`r`n"), @('{33333333-3333-3333-3333-333333333333}', "[System Access]`r`nMinimumPasswordAge = 1`r`n"))) {
    $dir = Join-Path $gptRoot ($gpo[0] + '\MACHINE\Microsoft\Windows NT\SecEdit')
    [void](New-Item -ItemType Directory -Force -Path $dir)
    [System.IO.File]::WriteAllText((Join-Path $dir 'GptTmpl.inf'), $gpo[1], [System.Text.Encoding]::Unicode)
}
[void](New-Item -ItemType Directory -Force -Path (Join-Path $gptRoot '{44444444-4444-4444-4444-444444444444}'))
Check 'Get-GptMachinePasswordAge on a missing SYSVOL throws (caught by the caller)' $(try { [void](Get-GptMachinePasswordAge -Domain 'no-such-host.invalid'); 'no' } catch { 'yes' }) 'yes'
$fn = (Get-Command Get-GptMachinePasswordAge).ScriptBlock.ToString()
Check 'Get-GptMachinePasswordAge only reads files' (($fn -notmatch 'Set-|Remove-|New-Item|WriteAll|Copy-|Move-') -and $fn.Contains('ReadAllText')) $true
$gptResult = Get-GptMachinePasswordAge -Domain 'x' -Root $gptRoot
Check 'GPO scan: two GPOs set it' (($gptResult | ForEach-Object { '{0}={1}/{2}' -f $_.Gpo.Substring(1, 1), $_.Age, $_.Disabled }) -join ',') '1=45/,2=/True'
# Language independent Reason
$rr = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now (Get-Date)
$cd = (Data); $cd.OffsetSec = $null; $cd.ClockError = 'Exception calling "Receive" with "1" argument(s): "A connection attempt failed"'; $cd | Add-Member ClockErrorCode '10060' -Force
Set-RemoteResult -Row $rr -Data $cd -Cfg $cfg -Now (Get-Date)
Check 'clock 10060: label, no English' ((Get-ReasonText -Row $rr -Texts $real -Cfg $cfg).Contains((Expand-ConfigPlaceholders -Text $real.Reasons['ClockNoAnswer'] -Cfg $cfg -Where 't')) -and ((Get-ReasonText -Row $rr -Texts $real -Cfg $cfg) -notmatch 'Exception|Receive')) $true
Check 'clock text stays in Details' ((@($rr._Details) -join ';') -match 'Exception calling') $true
foreach ($case in @(@('10054', 'ClockClosed'), @('Unsync', 'ClockUnsync'), @('NoDc', 'ClockNoDc'), @('10065', 'ClockCheck'), @('', 'ClockCheck'))) {
    $rr = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now (Get-Date)
    $cd = (Data); $cd.OffsetSec = $null; $cd.ClockError = 'some local text'; $cd | Add-Member ClockErrorCode $case[0] -Force
    Set-RemoteResult -Row $rr -Data $cd -Cfg $cfg -Now (Get-Date)
    $expect = (Expand-ConfigPlaceholders -Text $real.Reasons[$case[1]] -Cfg $cfg -Where 't').Replace('{0}', $(if ($case[0]) { $case[0] } else { '?' }))
    Check ('clock code [' + $case[0] + '] label') ((Get-ReasonText -Row $rr -Texts $real -Cfg $cfg).Contains($expect) -and ((Get-ReasonText -Row $rr -Texts $real -Cfg $cfg) -notmatch 'local text')) $true
}
$sntp = $script:RemoteCheck.ToString()
Check 'remote block keeps the socket error code' ($sntp.Contains('SocketException') -and $sntp.Contains('ClockErrorCode')) $true
foreach ($case in @(@('5', 'Unread', 'RpcServiceDenied'), @('1060', 'Unread', 'RpcServiceDenied'), @('1722', 'Unread', 'RpcServiceUnread'))) {
    $rr = New-HealthRow -Computer (Pc 'RPC' 1 1) -Cfg $cfg -Now (Get-Date)
    $kind = Set-RpcResult -Row $rr -Result ([pscustomobject]@{ Key = 'RPC'; Rpc = $true; Smb = $false; Service = ''; ServiceError = 'local language text'; ServiceErrorId = 'System.InvalidOperationException'; ServiceErrorCode = $case[0] }) -Cfg $cfg
    $reason = Get-ReasonText -Row $rr -Texts $real -Cfg $cfg
    Check ('rpc service code ' + $case[0]) ('{0}|{1}|{2}' -f $kind, ($reason -notmatch 'local language'), $reason.Contains(($real.Reasons[$case[2]] -replace '\{\d\}.*$', ''))) ($case[1] + '|True|True')
}
Check 'rpc worker: ServiceController, no Get-Service' (($script:RpcWork.ToString() -match 'ServiceController') -and ($script:RpcWork.ToString() -notmatch 'Get-Service')) $true
Check 'rpc worker: Win32 code' $script:RpcWork.ToString().Contains('NativeErrorCode') $true
$rr = New-HealthRow -Computer (Pc 'DNS' 1 1) -Cfg $cfg -Now (Get-Date)
Set-NetworkResult -Row $rr -Net ([pscustomobject]@{ Key = 'DNS'; Resolved = $false; DnsError = 'not resolved in DNS'; Ips = @(); Ip = ''; Ping = $false; Port = $false })
Check 'NO_DNS reason is a label' ((Get-ReasonText -Row $rr -Texts $real -Cfg $cfg) -ceq $real.Reasons['DnsNotResolved']) $true
# CSV: BOM on 5.1 and 7, without Export-Csv
$bomCsv = Join-Path $Sandbox 'bom-test.csv'
Export-ReportCsv -Rows @([pscustomobject]@{ Name = 'A'; Note = ([string][char]0x0436) }) -Columns @('Name', 'Note') -TextColumns @('Name') -Path $bomCsv -Cfg $cfg
$bomBytes = [IO.File]::ReadAllBytes($bomCsv)
Check 'CSV has a BOM (5.1 and 7)' "$($bomBytes[0] -eq 0xEF)|$($bomBytes[1] -eq 0xBB)|$((Import-Csv -LiteralPath $bomCsv)[0].Note -eq [string][char]0x0436)" 'True|True|True'
Remove-CheckedItem -Path $bomCsv -AllowedRoots @($Sandbox)
Check 'no Export-Csv in the script (no BOM on PowerShell 7)' ((Get-Content -LiteralPath (Join-Path $Sandbox 'ADComputerHealth.ps1') -Raw) -match '(?m)^[^#\r\n]*\bExport-Csv\b') $false
Check 'no Get-Service -ComputerName (missing on PowerShell 7)' ((Get-Content -LiteralPath (Join-Path $Sandbox 'ADComputerHealth.ps1') -Raw) -match 'Get-Service -ComputerName') $false
# DC objects in Cleanup
Check 'manual: DC by SERVER_TRUST_ACCOUNT' ((Get-CleanupManualKeys -Name 'X1' -OS 'Windows 10' -Description '' -Spns @() -Uac 0x2000 -PrimaryGroupId 515 -Cfg $cfg) -join ',') 'DcFlag'
Check 'manual: RODC by PARTIAL_SECRETS_ACCOUNT' ((Get-CleanupManualKeys -Name 'X2' -OS 'Windows 10' -Description '' -Spns @() -Uac 0x4001000 -PrimaryGroupId 515 -Cfg $cfg) -join ',') 'RodcFlag'
Check 'manual: DC by group 516' ((Get-CleanupManualKeys -Name 'X3' -OS 'Windows 10' -Description '' -Spns @() -Uac 4096 -PrimaryGroupId 516 -Cfg $cfg) -join ',') 'DcGroup'
Check 'manual: RODC group 521 and flag' ((Get-CleanupManualKeys -Name 'X4' -OS 'Windows 10' -Description '' -Spns @() -Uac 0x4001000 -PrimaryGroupId 521 -Cfg $cfg) -join ',') 'RodcFlag,DcGroup'
Check 'manual: workstation flag 4096 is not a DC' ((Get-CleanupManualKeys -Name 'X5' -OS 'Windows 10' -Description '' -Spns @() -Uac 4096 -PrimaryGroupId 515 -Cfg $cfg) -join ',') ''
$dcRows = @([pscustomobject]@{ Status = 'DEAD'; Name = 'OLDBOX'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 400; DaysSincePwdSet = 400 })
$dcFull = @{ OLDBOX = [pscustomobject]@{ _Enabled = $true; _LastLogonDate = $null; _PwdLastSet = $null; _Spns = @(); _Uac = 0x2000; _PrimaryGroupId = 516 } }
$dcr = Get-CleanupRows -ReportRows $dcRows -Cfg $cfg -Descriptions @{} -RowsByName $dcFull -Texts $real
Check 'cleanup: ManualReason names each DC rule' $dcr[0].ManualReason ($real.Labels.CleanupManualDcFlag + ', ' + $real.Labels.CleanupManualDcGroup.Replace('{0}', '516'))
$dcRows = @([pscustomobject]@{ Status = 'DEAD'; Name = 'OLD-DC-9'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 400; DaysSincePwdSet = 400 })
$dcr = Get-CleanupRows -ReportRows $dcRows -Cfg $cfg -Descriptions @{} -Texts $real
Check 'cleanup: DC name pattern named' $dcr[0].ManualReason $real.Labels.CleanupManualDcName.Replace('{0}', '*DC*')
Check 'LDAP record carries userAccountControl' ((Get-Command ConvertFrom-AdSearchResults).ScriptBlock.ToString().Contains('UserAccountControl   = $uac')) $true
# Verify: fresh password threshold is the machine password age + 5
$vs = Get-VerifyScript -ActionRows @() -CleanupRows @([pscustomobject]@{ Name = 'A1' }) -Cfg @{ GpoLogName = 'x'; GpoSuccessEventIds = @(8000); SecureChannelBrokenCodes = @(5); GpoLogReadEvents = 1; GpoStaleHours = 24; PwdDays = 35; TimeOffsetFailSec = 300; CleanupRecentLogonDays = 90; MachinePasswordAgeDays = 60; WinRmPort = 5985; RpcPort = 135; SmbPort = 445; RdpPort = 3389; PortRetryTimeoutMs = 1000; RetryThrottleLimit = 10; DomainFqdn = 'corp.example.local'; StatusOrder = @() } -Labels $vLabels -CsvName 'Verify_x.csv'
Check 'verify: FreshPwdDays = machine password age + 5' $vs.Text.Contains('$FreshPwdDays = 65') $true
Check 'verify: Cleanup uses FreshPwdDays, not PwdDays' ($vs.Text.Contains('-le $FreshPwdDays') -and -not $vs.Text.Contains('$pwdAge -le $PwdDays')) $true
# --- 2.0.0 after stage 4: PwdDays 0 automatic, machine password changes disabled ---------------
$aCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 0; LogonSyncDays = 14; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $aCfg -RegistryReader { [pscustomobject]@{ MaximumPasswordAge = 60 } } -GpoReader { @() }
Check 'PwdDays 0 = machine password age + 5' "$($aCfg.PwdDays)|$($aCfg.PasswordChangeDisabled)" '65|False'
$aCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 50; LogonSyncDays = 14; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $aCfg -RegistryReader { [pscustomobject]@{ MaximumPasswordAge = 60 } } -GpoReader { @() }
Check 'PwdDays from config stays' $aCfg.PwdDays 50
$aCfg = @{ MachinePasswordAgeDays = 45; PwdDays = 0; LogonSyncDays = 14; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $aCfg -RegistryReader { [pscustomobject]@{ DisablePasswordChange = 1 } } -GpoReader { @() }
Check 'disabled on this computer, also with the age from config' "$($aCfg.MachinePasswordAgeDays)|$($aCfg.PwdDays)|$($aCfg.PasswordChangeDisabled)" '45|50|True'
$aCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 0; LogonSyncDays = 14; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $aCfg -RegistryReader { [pscustomobject]@{ DisablePasswordChange = 0 } } -GpoReader { @([pscustomobject]@{ Gpo = '{G9}'; Age = $null; Disabled = $true }) }
Check 'disabled by a GPO in SYSVOL' $aCfg.PasswordChangeDisabled $true
$aCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 0; LogonSyncDays = 14; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $aCfg -RegistryReader { [pscustomobject]@{ DisablePasswordChange = 0 } } -GpoReader { @([pscustomobject]@{ Gpo = '{G8}'; Age = 30; Disabled = $false }) }
Check 'not disabled: DisablePasswordChange 0 and a GPO with an age only' $aCfg.PasswordChangeDisabled $false
$fakeGpt = Join-Path $Sandbox 'fake-sysvol2\Policies'
$dir = Join-Path $fakeGpt '{55555555-5555-5555-5555-555555555555}\MACHINE\Microsoft\Windows NT\SecEdit'
[void](New-Item -ItemType Directory -Force -Path $dir)
[System.IO.File]::WriteAllText((Join-Path $dir 'GptTmpl.inf'), "[Registry Values]`r`nMACHINE\System\CurrentControlSet\Services\Netlogon\Parameters\DisablePasswordChange=4,1`r`n", [System.Text.Encoding]::Unicode)
$aCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 0; LogonSyncDays = 14; DomainFqdn = 'corp.example.local' }
Resolve-MachinePasswordAge -Cfg $aCfg -RegistryReader { [pscustomobject]@{} } -GpoReader ([scriptblock]::Create("Get-GptMachinePasswordAge -Domain 'x' -Root '" + $fakeGpt.Replace("'", "''") + "'"))
Check 'disabled by GptTmpl.inf DisablePasswordChange=4,1' $aCfg.PasswordChangeDisabled $true
$mockPolicy = Join-Path $Sandbox 'mock-policy.json'
[System.IO.File]::WriteAllText($mockPolicy, '{ "MachinePassword": { "MaximumPasswordAge": 40, "DisablePasswordChange": 1 }, "computers": [] }', (New-Object System.Text.UTF8Encoding($false)))
$aCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 0; LogonSyncDays = 14; DomainFqdn = 'mock.invalid' }
Resolve-MachinePasswordAge -Cfg $aCfg -Mock -MockFile $mockPolicy
Check 'mock file MachinePassword' "$($aCfg.MachinePasswordAgeDays)|$($aCfg.PwdDays)|$($aCfg.PasswordChangeDisabled)" '40|45|True'
$aCfg = @{ MachinePasswordAgeDays = 0; PwdDays = 0; LogonSyncDays = 14; DomainFqdn = 'mock.invalid' }
Resolve-MachinePasswordAge -Cfg $aCfg -Mock -MockFile ''
Check 'mock without MachinePassword: defaults' "$($aCfg.MachinePasswordAgeDays)|$($aCfg.PwdDays)|$($aCfg.PasswordChangeDisabled)" '30|35|False'
Remove-CheckedItem -Path $mockPolicy -AllowedRoots @($Sandbox)
# The age rule in both modes (PwdDays 35, LogonSyncDays 14: logon limit 49).
$onCfg = $cfg.Clone(); $onCfg.PwdDays = 35; $onCfg.LogonSyncDays = 14; $onCfg.PasswordChangeDisabled = $false
$offCfg = $cfg.Clone(); $offCfg.PwdDays = 35; $offCfg.LogonSyncDays = 14; $offCfg.PasswordChangeDisabled = $true
foreach ($case in @(@(400, 3, 'on', $true), @(400, 3, 'off', $false), @(10, 50, 'off', $true), @(10, 49, 'off', $false), @(36, 1, 'on', $true), @(35, 1, 'on', $false))) {
    $useCfg = if ($case[2] -eq 'off') { $offCfg } else { $onCfg }
    $row = New-HealthRow -Computer (Pc 'AGE' $case[0] $case[1]) -Cfg $useCfg -Now (Get-Date)
    Check ('age rule pwd ' + $case[0] + ' logon ' + $case[1] + ' ' + $case[2]) ([bool]$row._NoAdContact) $case[3]
}
$row = New-HealthRow -Computer (Pc 'AGE' 10 50) -Cfg $offCfg -Now (Get-Date)
Check 'pwd off: logon reason label' ((Get-ReasonText -Row $row -Texts $real -Cfg $offCfg).Contains($real.Reasons['LogonAge'].Replace('{0}', '50'))) $true
# Cleanup in both modes: CL-A password 5, logon 120 (off: over 90 + 14); CL-B password 400, logon 360
# (not overdue: 360 + 14 is not under 400 - 35).
$cRows = @(
    [pscustomobject]@{ Status = 'DEAD'; Name = 'CL-A'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 120; DaysSincePwdSet = 5 }
    [pscustomobject]@{ Status = 'NO_AD_CONTACT_OFFLINE'; Name = 'CL-B'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 360; DaysSincePwdSet = 400 }
)
$onCfg.CleanupDays = 90; $offCfg.CleanupDays = 90
Check 'cleanup by password (on)' ((@(Get-CleanupRows -ReportRows $cRows -Cfg $onCfg -Descriptions @{} -Texts $real) | ForEach-Object { $_.Name }) -join ',') 'CL-B'
Check 'cleanup by logon (off)' ((@(Get-CleanupRows -ReportRows $cRows -Cfg $offCfg -Descriptions @{} -Texts $real) | ForEach-Object { $_.Name }) -join ',') 'CL-A,CL-B'
$keptOff = [System.Collections.Generic.List[object]]::new()
$cRows2 = @([pscustomobject]@{ Status = 'DEAD'; Name = 'CL-C'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 200; DaysSincePwdSet = 900 })
[void](Get-CleanupRows -ReportRows $cRows2 -Cfg $offCfg -Descriptions @{} -Texts $real -Kept $keptOff)
Check 'cleanup off: no Overdue rule' $keptOff.Count 0
# Evidence: no password items when off.
$er = New-HealthRow -Computer (Pc 'EV' 400 60) -Cfg $offCfg -Now (Get-Date)
$er.Status = 'NO_AD_CONTACT_OFFLINE'; $er.IP = '10.20.2.1'
$ev = Get-VerdictEvidence -Row $er -Cfg $offCfg -Now (Get-Date)
$evText = (@($ev.For) + @($ev.Against) | ForEach-Object { $_.Key }) -join ','
Check 'evidence off: EvNoLogon, no EvPwdOld or EvLogonRecent' (($evText -match 'EvNoLogon') -and ($evText -notmatch 'EvPwdOld|EvPwdRecent|EvLogonRecent')) $true
$vsOff = Get-VerifyScript -ActionRows @([pscustomobject]@{ Status = 'NO_AD_CONTACT_OFFLINE'; Name = 'A2'; Confidence = 'Likely' }) -CleanupRows @() -Cfg @{ GpoLogName = 'x'; GpoSuccessEventIds = @(8000); SecureChannelBrokenCodes = @(5); GpoLogReadEvents = 1; GpoStaleHours = 24; PwdDays = 35; TimeOffsetFailSec = 300; CleanupRecentLogonDays = 90; MachinePasswordAgeDays = 30; LogonSyncDays = 14; PasswordChangeDisabled = $true; WinRmPort = 5985; RpcPort = 135; SmbPort = 445; RdpPort = 3389; PortRetryTimeoutMs = 1000; RetryThrottleLimit = 10; DomainFqdn = 'corp.example.local'; StatusOrder = @() } -Labels $vLabels -CsvName 'Verify_x.csv'
Check 'verify off: header' $vsOff.Text.Contains('$PwdOff = $true; $LogonSyncDays = 14') $true
Check 'verify off: NoAdContact by the newest logon' $vsOff.Text.Contains('if ($logonAge -gt ($PwdDays + $LogonSyncDays))') $true
Check 'verify off: script parses' $(try { [void][scriptblock]::Create($vsOff.Text); $true } catch { $false }) $true
Check 'verify on: header' $vs.Text.Contains('$PwdOff = $false') $true
# HTML notice only when off.
Check 'HTML head notice off' ((Get-HtmlHead -Title 'T' -Scope 's' -Started (Get-Date) -Count 1 -Cfg $offCfg -Labels $real.Labels).Contains('<p class="notice">' + [System.Net.WebUtility]::HtmlEncode($real.Labels.PwdChangeDisabledNotice) + '</p>')) $true
Check 'HTML head no notice on' ((Get-HtmlHead -Title 'T' -Scope 's' -Started (Get-Date) -Count 1 -Cfg $onCfg -Labels $real.Labels).Contains('class="notice"')) $false
# --- 2.0.0 stage 5: reports ---------------------------------------------------------------------
foreach ($case in @(@('OU=B,OU=A', 'A / B'), @('OU=C,OU=B,OU=A', 'A / B'), @('OU=X', 'X'), @('', ''), @('OU=Last\, First,OU=A', 'A / Last, First'), @('CN=Computers', 'Computers'))) {
    Check ('short office [' + $case[0] + ']') (Get-ShortOu -Ou $case[0]) $case[1]
}
Check 'column title from the labels' (Get-HtmlColumnTitle -Column 'OU' -Labels $real.Labels) $real.Labels.ColOffice
Check 'column title without a label: the name' (Get-HtmlColumnTitle -Column 'Whatever' -Labels $real.Labels) 'Whatever'
# Problems by office or network
function New-NetRow($Name, $Ip, $Remote = $true, $Gpo = '', $Sc = 'True', $Status = 'OK', $ClockKey = '') {
    $r = New-HealthRow -Computer (Pc $Name 1 1) -Cfg $cfg -Now (Get-Date)
    $r.IP = $Ip; $r._HasRemoteData = $Remote; $r.GpoErrors = $Gpo; $r.SecureChannel = $Sc; $r.Status = $Status
    if ($ClockKey) { Add-ReasonDetail -Row $r -Text 'Clock check: x' -Keys @($ClockKey) -Values @('1') }
    $r
}
Check 'DC link: 0x54B' (Test-DcLinkProblem -Row (New-NetRow 'L1' '10.9.1.1' $true '7017 x1 [0x54B]')) $true
Check 'DC link: 0x51F' (Test-DcLinkProblem -Row (New-NetRow 'L2' '10.9.1.2' $true '1058 x1 [0x51F]: x')) $true
Check 'DC link: nltest' (Test-DcLinkProblem -Row (New-NetRow 'L3' '10.9.1.3' $true '' 'False')) $true
Check 'DC link: SNTP no answer' (Test-DcLinkProblem -Row (New-NetRow 'L4' '10.9.1.4' $true '' 'True' 'OK' 'ClockNoAnswer')) $true
Check 'DC link: SNTP unsync is not' (Test-DcLinkProblem -Row (New-NetRow 'L5' '10.9.1.5' $true '' 'True' 'OK' 'ClockUnsync')) $false
Check 'DC link: other GPO code is not' (Test-DcLinkProblem -Row (New-NetRow 'L6' '10.9.1.6' $true '7016 x1 [0x5]')) $false
# 3 of 10 checked (30 %): alert; the SCB row there gets the contradiction.
$netRows = @(
    (New-NetRow 'N1' '10.9.2.1' $true '7017 x1 [0x54B]'), (New-NetRow 'N2' '10.9.2.2' $true '' 'False' 'SECURE_CHANNEL_BROKEN'), (New-NetRow 'N3' '10.9.2.3' $true '' 'True' 'OK' 'ClockNoAnswer')
)
for ($i = 4; $i -le 10; $i++) { $netRows += (New-NetRow ('N' + $i) ('10.9.2.' + $i)) }
$netRows += (New-NetRow 'N11' '10.9.2.11' $false '7017 x1 [0x54B]')
# another /24: 2 of 2 (count too low), and a third: 3 of 11 (27 %, too low)
$netRows += (New-NetRow 'M1' '10.9.3.1' $true '7017 x1 [0x54B]'), (New-NetRow 'M2' '10.9.3.2' $true '7017 x1 [0x54B]')
$netRows += (New-NetRow 'P1' '10.9.4.1' $true '7017 x1 [0x54B]'), (New-NetRow 'P2' '10.9.4.2' $true '7017 x1 [0x54B]'), (New-NetRow 'P3' '10.9.4.3' $true '7017 x1 [0x54B]')
for ($i = 4; $i -le 11; $i++) { $netRows += (New-NetRow ('P' + $i) ('10.9.4.' + $i)) }
$alerts = Get-SubnetAlerts -Rows $netRows -Cfg $cfg
Check 'subnet: only the /24 over both thresholds' (($alerts | ForEach-Object { '{0} {1}/{2} {3}' -f $_.Net, $_.Count, $_.Total, ($_.Names -join ',') }) -join ';') '10.9.2.0/24 3/10 N1,N2,N3'
Check 'subnet: SCB row marked, the others not' "$($null -ne $netRows[1]._SubnetAlert)|$($null -eq $netRows[0]._SubnetAlert)" 'True|True'
Check 'subnet: statuses stay' (($netRows[0..2] | ForEach-Object { $_.Status }) -join ',') 'OK,SECURE_CHANNEL_BROKEN,OK'
$scb = $netRows[1]
$ev = Get-VerdictEvidence -Row $scb -Cfg $cfg -Now (Get-Date)
Check 'subnet: contradiction in the evidence of SCB' "$(@($ev.Against | Where-Object { $_.Key -eq 'EvSubnet' }).Count)|$(@($ev.Against | Where-Object { $_.Key -eq 'EvSubnet' })[0].Values -join ' ')|$($ev.Level)" '1|3 10 10.9.2.0/24|Unverified'
$sbHtml = Get-HtmlSubnetBlock -Alerts $alerts -Labels $real.Labels
Check 'subnet block text' $sbHtml.Contains([System.Net.WebUtility]::HtmlEncode($real.Labels.SubnetAlert.Replace('{0}', '3').Replace('{1}', '10').Replace('{2}', '10.9.2.0/24'))) $true
Check 'subnet block title' $sbHtml.StartsWith('<section class="sec" id="subnet"><h2>' + [System.Net.WebUtility]::HtmlEncode($real.Labels.SubnetTitle) + ' (1)</h2><div class="subnet">') $true
Check 'subnet block without alerts: No problems' (Get-HtmlSubnetBlock -Alerts @() -Labels $real.Labels) ('<section class="sec" id="subnet"><h2>' + [System.Net.WebUtility]::HtmlEncode($real.Labels.SubnetTitle) + '</h2><p class="none">' + [System.Net.WebUtility]::HtmlEncode($real.Labels.NoProblems) + '</p></section>')
Check 'subnet label is the expected text' ($real.Labels.SubnetAlert.Replace('{0}', 'N').Replace('{1}', 'M').Replace('{2}', 'X')) ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('TiDQvtGCIE0g0LzQsNGI0LjQvdC4INCyIFgg0LjQvNCw0YIg0L/RgNC+0LHQu9C10Lwg0YEg0LLRgNGK0LfQutCw0YLQsCDQtNC+IERDOiDQstC10YDQvtGP0YLQvdC+INC80YDQtdC20L7QsiDQv9GA0L7QsdC70LXQvCDQsiDRgtC+0LfQuCDQvtGE0LjRgS4g0J/RgNC+0LLQtdGA0Lgg0LLRgNGK0LfQutCw0YLQsCDQtNC+IERDLCDQv9GA0LXQtNC4INC00LAg0LvQtdC60YPQstCw0Ygg0LzQsNGI0LjQvdC40YLQtSDQv9C+0L7RgtC00LXQu9C90L4u')))
# Promo card
$promoCfg = $cfg.Clone(); $promoCfg.ShowPromo = $true
$promoExpected = '<div class="promo"><p>' + [System.Net.WebUtility]::HtmlEncode($real.Labels.PromoText) + '</p><a class="promo-btn" href="https://vindexultra.pro/apps?utm_source=adcomputerhealth&amp;utm_medium=report&amp;utm_campaign=free_tools" target="_blank" rel="noopener noreferrer">' + [System.Net.WebUtility]::HtmlEncode($real.Labels.PromoButtonText) + '</a></div>'
Check 'promo card' (Get-HtmlPromo -Cfg $promoCfg -Labels $real.Labels) $promoExpected
Check 'promo texts' "$($real.Labels.PromoText)|$($real.Labels.PromoButtonText)" ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0KHRgtC40LPQsCDRgdC60YPRh9C90Lgg0LLQuNC00LXQsCAtINC/0YDQtdCy0YrRgNC90Lgg0YHRg9GA0L7QstC40YLQtSDRgdC4INC60LDQtNGA0Lgg0LLRitCyINCy0LjRgNCw0LvQtdC9INC60LvQuNC/INGBIFZJTkRFWHVsdHJhfNCS0LjQtiDQv9GA0LjQu9C+0LbQtdC90LjRj9GC0LA=')))
$hRows = @([pscustomobject]@{ Status = 'OK'; Name = 'H1'; OS = 'Windows 11'; OU = 'OU=B,OU=A'; IP = '10.9.9.1'; Confidence = 'Confirmed'; LastGpoSuccess = 'g'; UptimeDays = 3; LastBoot = 'b'; Details = 'd' })
$hAction = @([pscustomobject]@{ Status = 'GPO_ERROR'; Name = 'H1'; IP = '10.9.9.1'; OU = 'OU=B,OU=A'; Confidence = 'Confirmed'; Evidence = 'e'; LastBoot = 'b'; UptimeDays = 3; Reason = 'r'; Action = 'a'; New = '' })
foreach ($show in @($true, $false)) {
    $promoCfg.ShowPromo = $show
    $full = Get-HtmlReport -ReportRows $hRows -ActionRows $hAction -Labels $real.Labels -Cfg $promoCfg -Scope 's' -Started (Get-Date) -Lang $real.Language
    $act = Get-HtmlActionReport -ActionRows $hAction -ReportRows $hRows -Cfg $promoCfg -Labels $real.Labels -Scope 's' -Started (Get-Date) -SubnetAlerts $alerts
    if ($show) {
        Check 'promo last in the full HTML' (($full.IndexOf($promoExpected) -gt $full.IndexOf('id="all"')) -and $full.EndsWith($promoExpected + '<script>' + $script:HtmlFilterScript + $script:HtmlJumpScript + '</script></body></html>')) $true
        Check 'promo last in the action HTML' (($act.IndexOf($promoExpected) -gt $act.IndexOf('id="dccheck"')) -and $act.EndsWith($promoExpected + '<script>' + $script:HtmlCopyScript + $script:HtmlJumpScript + '</script></body></html>')) $true
    } else {
        Check 'ShowPromo false: no vindexultra and no utm_ in the full HTML' ($full -match 'vindexultra|utm_') $false
        Check 'ShowPromo false: no vindexultra and no utm_ in the action HTML' ($act -match 'vindexultra|utm_') $false
        Check 'ShowPromo false: no card' (($full + $act).Contains('class="promo"')) $false
    }
}
$promoCfg.ShowPromo = $true
# 2.0.2: Action HTML order: DC check, servers, offices, workstations (the promo after them is checked above)
$order = @($act.IndexOf('id="dccheck"'), $act.IndexOf('id="servers"'), $act.IndexOf('id="subnet"'), $act.IndexOf('id="workstations"'))
Check 'action HTML order: DC, servers, offices, workstations' (($order -join ',') -eq ((@($order | Sort-Object) -join ',')) -and (@($order | Where-Object { $_ -lt 0 }).Count -eq 0)) $true
Check 'action HTML: short office on the line, full OU in the title' $act.Contains('<span class="o" title="OU=B,OU=A">A / B</span>') $true
Check 'action HTML: uptime of a workstation with the star' $act.Contains('3*') $true
Check 'action HTML: legend once' ([regex]::Matches($act, [regex]::Escape([System.Net.WebUtility]::HtmlEncode($real.Labels.FastStartupLegend))).Count) 1
Check 'full HTML: all machines without StatusRows' $full.Contains('<tr data-s="OK"><td class="bar" style="border-left-color:' + $cfg.StatusColors['OK'] + '">OK</td><td class="nw">H1</td><td title="OU=B,OU=A">A / B</td>') $true
Check 'full HTML: language bg' $full.StartsWith('<!DOCTYPE html><html lang="bg">') $true
Check 'filter script is static' (($script:HtmlFilterScript -notmatch 'http|src|innerHTML|eval|fetch|XMLHttpRequest') -and $script:HtmlFilterScript.Contains("getElementById('all-t')")) $true
Check 'CSS: nothing loaded from outside' ($script:HtmlStyle -match '@import|url\(|http') $false
Check 'CSS: print rules' ($script:HtmlStyle.Contains('@media print') -and $script:HtmlStyle.Contains('break-inside: avoid')) $true
Check 'CSS: names do not wrap' $script:HtmlStyle.Contains('td.nw, th.nw { white-space: nowrap;') $true
# --- 2.0.2: sections, servers apart, DNS_MISMATCH advice, password policy line ------------------
$sRows = @(
    [pscustomobject]@{ Status = 'NO_WINRM'; Name = 'SRV1'; OS = 'Windows Server 2019 Standard'; OU = 'OU=S,OU=A'; IP = '10.9.8.1'; Confidence = 'Confirmed'; LastGpoSuccess = ''; UptimeDays = 10; LastBoot = 'b'; Details = 'd' }
    [pscustomobject]@{ Status = 'DNS_MISMATCH'; Name = 'WS1'; OS = 'Windows 11 Pro'; OU = 'OU=W,OU=A'; IP = '10.9.8.2'; Confidence = 'Likely'; LastGpoSuccess = ''; UptimeDays = 2; LastBoot = 'b'; Details = 'd' }
    [pscustomobject]@{ Status = 'DNS_MISMATCH'; Name = 'WS2'; OS = 'Windows 10 Pro'; OU = 'OU=W,OU=A'; IP = '10.9.8.3'; Confidence = 'Likely'; LastGpoSuccess = ''; UptimeDays = 2; LastBoot = 'b'; Details = 'd' }
    [pscustomobject]@{ Status = 'GPO_STALE'; Name = 'WS3'; OS = ''; OU = 'OU=W,OU=A'; IP = '10.9.8.4'; Confidence = 'Confirmed'; LastGpoSuccess = ''; UptimeDays = 2; LastBoot = 'b'; Details = 'd' }
)
$sAction = @($sRows | ForEach-Object { [pscustomobject]@{ Status = $_.Status; Name = $_.Name; IP = $_.IP; OU = $_.OU; Confidence = $_.Confidence; Evidence = 'e'; LastBoot = 'b'; UptimeDays = $_.UptimeDays; Reason = 'r'; Action = 'a'; New = '' } })
$split = Split-ActionRowsByOs -ActionRows $sAction -OsByName (Get-OsByName -ReportRows $sRows)
Check '2.0.2 split: servers by OS' (($split.Servers | ForEach-Object { $_.Name }) -join ',') 'SRV1'
Check '2.0.2 split: workstations (empty OS too)' (($split.Workstations | ForEach-Object { $_.Name }) -join ',') 'WS1,WS2,WS3'
$sCfg = $cfg.Clone(); $sCfg.ShowPromo = $false
$sAct = Get-HtmlActionReport -ActionRows $sAction -ReportRows $sRows -Cfg $sCfg -Labels $real.Labels -Scope 's' -Started (Get-Date)
$sFull = Get-HtmlReport -ReportRows $sRows -ActionRows $sAction -Labels $real.Labels -Cfg $sCfg -Scope 's' -Started (Get-Date)
function Get-SectionHtml([string]$Html, [string]$Id) {
    $start = $Html.IndexOf('<section class="sec" id="' + $Id + '">')
    if ($start -lt 0) { return '' }
    $end = $Html.IndexOf('</section>', $start)
    # Sections do not nest; the servers and workstations hold only details and tables.
    return $Html.Substring($start, $end - $start)
}
foreach ($pair in @(@{ Name = 'action'; Html = $sAct }, @{ Name = 'full'; Html = $sFull })) {
    $h = $pair.Html
    $order = @($h.IndexOf('id="dccheck"'), $h.IndexOf('id="servers"'), $h.IndexOf('id="subnet"'), $h.IndexOf('id="workstations"'))
    Check "2.0.2 $($pair.Name): sections DC, servers, offices, workstations" ((@($order | Where-Object { $_ -lt 0 }).Count -eq 0) -and (($order -join ',') -eq (@($order | Sort-Object) -join ','))) $true
    $srv = Get-SectionHtml $h 'servers'
    $ws = Get-SectionHtml $h 'workstations'
    Check "2.0.2 $($pair.Name): NO_WINRM server only in Servers" "$($srv.Contains('SRV1'))|$($ws.Contains('SRV1'))" 'True|False'
    Check "2.0.2 $($pair.Name): workstations not in Servers" "$($srv.Contains('WS1'))|$($ws.Contains('WS1'))|$($ws.Contains('WS3'))" 'False|True|True'
    Check "2.0.2 $($pair.Name): servers section title with count" $srv.StartsWith('<section class="sec" id="servers"><h2>' + [System.Net.WebUtility]::HtmlEncode($real.Labels.ServersTitle) + ' (1)</h2>') $true
    Check "2.0.2 $($pair.Name): empty offices section says No problems" (Get-SectionHtml $h 'subnet').Contains('<p class="none">' + [System.Net.WebUtility]::HtmlEncode($real.Labels.NoProblems) + '</p>') $true
    Check "2.0.2 $($pair.Name): DNS advice on top" (($h.IndexOf('<div class="advice" id="dns-advice">') -gt 0) -and ($h.IndexOf('<div class="advice"') -lt $h.IndexOf('id="dccheck"'))) $true
    Check "2.0.2 $($pair.Name): DNS advice with the count" $h.Contains([System.Net.WebUtility]::HtmlEncode($real.Labels.DnsAdvice.Replace('{Count}', '2'))) $true
    $link = [regex]::Match($h, '<a class="jump" href="#([^"]+)">').Groups[1].Value
    Check "2.0.2 $($pair.Name): DNS advice links to the DNS_MISMATCH group" (($link -match 'DNS_MISMATCH$') -and $h.Contains('id="' + $link + '"') -and $ws.Contains('id="' + $link + '"')) $true
    Check "2.0.2 $($pair.Name): ids are unique" (@([regex]::Matches($h, ' id="([^"]+)"') | ForEach-Object { $_.Groups[1].Value } | Group-Object | Where-Object { $_.Count -gt 1 }).Count) 0
}
Check '2.0.2 full: summary before the DC section' ($sFull.IndexOf('<h2 id="summary">') -lt $sFull.IndexOf('id="dccheck"')) $true
Check '2.0.2 full: server blocks with prefix' "$($sFull.Contains('id="srv-action"'))|$($sFull.Contains('id="ws-check"'))" 'True|True'
Check '2.0.2 full: link to the first DNS_MISMATCH group' ([regex]::Match($sFull, '<a class="jump" href="#([^"]+)">').Groups[1].Value) 'ws-check-st-DNS_MISMATCH'
Check '2.0.2 action: link to the workstation group' ([regex]::Match($sAct, '<a class="jump" href="#([^"]+)">').Groups[1].Value) 'ws-st-DNS_MISMATCH'
# A DNS_MISMATCH server comes first in the page: the link goes there.
$sAction2 = @($sAction | ForEach-Object { $_.PSObject.Copy() }); $sAction2[0].Status = 'DNS_MISMATCH'
Check '2.0.2 action: link to the server group when a server has DNS_MISMATCH' ([regex]::Match((Get-HtmlActionReport -ActionRows $sAction2 -ReportRows $sRows -Cfg $sCfg -Labels $real.Labels -Scope 's' -Started (Get-Date)), '<a class="jump" href="#([^"]+)">').Groups[1].Value) 'srv-st-DNS_MISMATCH'
# Without DNS_MISMATCH no advice at all.
$noDns = @($sAction | Where-Object { $_.Status -ne 'DNS_MISMATCH' })
$noDnsAct = Get-HtmlActionReport -ActionRows $noDns -ReportRows $sRows -Cfg $sCfg -Labels $real.Labels -Scope 's' -Started (Get-Date)
$noDnsFull = Get-HtmlReport -ReportRows $sRows -ActionRows $noDns -Labels $real.Labels -Cfg $sCfg -Scope 's' -Started (Get-Date)
Check '2.0.2 no DNS_MISMATCH: no advice block' (($noDnsAct + $noDnsFull).Contains('class="advice"') -or ($noDnsAct + $noDnsFull).Contains('class="jump"')) $false
Check '2.0.2 Get-HtmlDnsAdvice empty without DNS_MISMATCH' (Get-HtmlDnsAdvice -ActionRows $noDns -Labels $real.Labels -TargetId 'x') ''
Check '2.0.2 advice text' ($real.Labels.DnsAdvice.Replace('{Count}', 'N')) ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0JfQsCDQvdCw0Lkt0YLQvtGH0L3QuCDRgNC10LfRg9C70YLQsNGC0Lgg0LfQsNC/0L7Rh9C90LXRgtC1INGBIEROU19NSVNNQVRDSCAoTiDQvNCw0YjQuNC90LgpLiDQodGC0LDRgNC40YLQtSBETlMg0LfQsNC/0LjRgdC4INC60LDRgNCw0YIg0LjQvdGB0YLRgNGD0LzQtdC90YLQsCDQtNCwINC/0YDQvtCy0LXRgNGP0LLQsCDQs9GA0LXRiNC90LDRgtCwINC80LDRiNC40L3QsCwg0LAg0L7RgtGC0LDQvCDQuNC00LLQsNGCINCz0L7Qu9GP0LzQsCDRh9Cw0YHRgiDQvtGCINC00YDRg9Cz0LjRgtC1INCz0YDQtdGI0LrQuC4g0J/RgNC+0LLQtdGA0LXRgtC1INC30LDQv9C40YHQuNGC0LUg0YEg0LrQvtC80LDQvdC00LDRgtCwINCyINGB0LXQutGG0LjRj9GC0LAsINC40LfRgtGA0LjQudGC0LUg0YHRgtCw0YDQuNGC0LUg0Lgg0L/Rg9GB0L3QtdGC0LUg0LjQvdGB0YLRgNGD0LzQtdC90YLQsCDQvtGC0L3QvtCy0L4uINCS0LrQu9GO0YfQtdGC0LUg0Lggc2NhdmVuZ2luZyDQvdCwIEROUyDQt9C+0L3QsNGC0LAsINC30LAg0LTQsCDQvdC1INGB0LUg0LLRgNGK0YnQsNGCLg==')))
# Empty sections: no action rows and no server over the restart threshold.
$emptyAct = Get-HtmlActionReport -ActionRows @() -ReportRows @($sRows[1]) -Cfg $sCfg -Labels $real.Labels -Scope 's' -Started (Get-Date)
$noneLine = '<p class="none">' + [System.Net.WebUtility]::HtmlEncode($real.Labels.NoProblems) + '</p>'
Check '2.0.2 empty servers and workstations say No problems' "$((Get-SectionHtml $emptyAct 'servers').Contains($noneLine))|$((Get-SectionHtml $emptyAct 'workstations').Contains($noneLine))" 'True|True'
Check '2.0.2 no restart list only with servers over the threshold' $emptyAct.Contains('id="norestart"') $false
$oldSrv = @([pscustomobject]@{ Status = 'OK'; Name = 'OLDSRV'; OS = 'Windows Server 2016'; OU = 'OU=S'; IP = '10.9.8.9'; Confidence = 'Confirmed'; LastGpoSuccess = ''; UptimeDays = 400; LastBoot = 'b'; Details = 'd' })
$oldAct = Get-HtmlActionReport -ActionRows @() -ReportRows $oldSrv -Cfg $sCfg -Labels $real.Labels -Scope 's' -Started (Get-Date)
Check '2.0.2 servers without restart inside Servers, no "No problems"' "$((Get-SectionHtml $oldAct 'servers').Contains('id="norestart"'))|$((Get-SectionHtml $oldAct 'servers').Contains($noneLine))" 'True|False'
Check '2.0.2 jump script is static' (($script:HtmlJumpScript -notmatch 'http|src|innerHTML|eval|fetch|XMLHttpRequest') -and $script:HtmlJumpScript.Contains("contains('jump')")) $true
Check '2.0.2 one script element per report' "$([regex]::Matches($sAct, '<script').Count)|$([regex]::Matches($sFull, '<script').Count)" '1|1'
# Password policy line.
$pCfg = $cfg.Clone(); $pCfg.UserMaxPwdAgeDays = 180; $pCfg.PasswordChangeDisabled = $false
$pLine = Get-HtmlPwdPolicyLine -Cfg $pCfg -Labels $real.Labels
$machinePart = $real.Labels.PwdPolicyMachine
$userPart = $real.Labels.PwdPolicyUser.Replace('{UserMaxPwdAgeDays}', '180')
Check '2.0.2 policy line: machine and user' $pLine ('<p class="policy"><b>' + [System.Net.WebUtility]::HtmlEncode($real.Labels.PwdPolicyTitle) + ':</b> ' + [System.Net.WebUtility]::HtmlEncode($machinePart + ' | ' + $userPart) + '</p>')
Check '2.0.2 policy line: machine part with the age of the run' ($machinePart -match '\b30\b') $true
$pCfg.UserMaxPwdAgeDays = $null
Check '2.0.2 policy line: user part left out when not read' (Get-HtmlPwdPolicyLine -Cfg $pCfg -Labels $real.Labels).Contains(' | ') $false
$pCfg.UserMaxPwdAgeDays = -1
Check '2.0.2 policy line: user passwords never expire' (Get-HtmlPwdPolicyLine -Cfg $pCfg -Labels $real.Labels).Contains([System.Net.WebUtility]::HtmlEncode($real.Labels.PwdPolicyUserNever)) $true
$pCfg.PasswordChangeDisabled = $true
Check '2.0.2 policy line: machine password changes disabled' (Get-HtmlPwdPolicyLine -Cfg $pCfg -Labels $real.Labels).Contains([System.Net.WebUtility]::HtmlEncode($real.Labels.PwdPolicyMachineOff)) $true
Check '2.0.2 policy line in both reports' "$($sAct.Contains('<p class="policy">'))|$($sFull.Contains('<p class="policy">'))" 'True|True'
# maxPwdAge: one base query, conversion and failures.
Check '2.0.2 maxPwdAge 180 days' (ConvertFrom-MaxPwdAge -Value ([int64](-180 * 864000000000))) 180
Check '2.0.2 maxPwdAge never' "$(ConvertFrom-MaxPwdAge -Value 0)|$(ConvertFrom-MaxPwdAge -Value ([int64]::MinValue))" '-1|-1'
Check '2.0.2 maxPwdAge unreadable' "$($null -eq (ConvertFrom-MaxPwdAge -Value $null))|$($null -eq (ConvertFrom-MaxPwdAge -Value 'abc'))|$($null -eq (ConvertFrom-MaxPwdAge -Value 5))|$($null -eq (ConvertFrom-MaxPwdAge -Value -1))" 'True|True|True|True'
$uCfg = $cfg.Clone()
Resolve-UserMaxPwdAge -Cfg $uCfg -Reader { [int64](-90 * 864000000000) }
Check '2.0.2 Resolve-UserMaxPwdAge reads the value' $uCfg.UserMaxPwdAgeDays 90
Resolve-UserMaxPwdAge -Cfg $uCfg -Reader { throw 'The server is not operational.' }
Check '2.0.2 Resolve-UserMaxPwdAge failure is not fatal' $uCfg.UserMaxPwdAgeDays $null
Resolve-UserMaxPwdAge -Cfg $uCfg -Server 'bad name/x'
Check '2.0.2 Resolve-UserMaxPwdAge refuses a bad DC name' $uCfg.UserMaxPwdAgeDays $null
$resolveText = (Get-Command Resolve-UserMaxPwdAge).Definition
Check '2.0.2 Resolve-UserMaxPwdAge: one base-scope read, no write' (($resolveText -match 'SearchScope\]::Base') -and ($resolveText -match 'FindOne\(\)') -and ($resolveText -cnotmatch 'FindAll|CommitChanges|\.Put\(|Set-AD|New-ADObject|Remove-AD')) $true
# --- 2.0.1 (domain test of 2.0.0) -------------------------------------------------------------
# 1. A logon after the overdue password counts only when it is recent (CleanupRecentLogonDays 90 + LogonSyncDays 14).
Check 'overdue logon: recent logon counts' (Test-LogonAfterOverdue -LogonDays 103 -PwdDays 300 -Cfg $cfg) $true
Check 'overdue logon: at CleanupRecentLogonDays + LogonSyncDays it does not' (Test-LogonAfterOverdue -LogonDays 104 -PwdDays 300 -Cfg $cfg) $false
Check 'overdue logon: logon 400 days ago, password 500 days' (Test-LogonAfterOverdue -LogonDays 400 -PwdDays 500 -Cfg $cfg) $false
Check 'overdue logon: no logon date' (Test-LogonAfterOverdue -LogonDays $null -PwdDays 500 -Cfg $cfg) $false
Check 'overdue logon: before the password was overdue' (Test-LogonAfterOverdue -LogonDays 10 -PwdDays 40 -Cfg $cfg) $false
$offCfg = $cfg.Clone(); $offCfg.PasswordChangeDisabled = $true
Check 'overdue logon: off when password changes are disabled' (Test-LogonAfterOverdue -LogonDays 10 -PwdDays 300 -Cfg $offCfg) $false
$oldDead = [pscustomobject]@{ Status = 'DEAD'; Name = 'OLDLOGON'; OS = 'Windows 10'; OU = 'o'; IP = ''; DaysSinceLogon = 400; DaysSincePwdSet = 500 }
$oldKept = [System.Collections.Generic.List[object]]::new()
$oldRows = @(Get-CleanupRows -ReportRows @($oldDead) -Cfg $cfg -Descriptions @{} -Kept $oldKept)
Check 'overdue logon: DEAD with a logon 400 days ago is in Cleanup, not kept' "$(@($oldRows | ForEach-Object { $_.Name }) -join ',')|$($oldKept.Count)" 'OLDLOGON|0'
$r = New-HealthRow -Computer (Pc 'OLDLOGON' 500 400) -Cfg $cfg -Now $now
$r.Status = 'DEAD'
$ev = Get-VerdictEvidence -Row $r -Cfg $cfg -Now $now
Check 'overdue logon: no EvLogonRecent for a logon 400 days ago' (@($ev.Against | Where-Object { $_.Key -eq 'EvLogonRecent' }).Count) 0
# 2. One contradiction, one "but": no label of the "evidence" section carries its own "but".
$butWord = $real.Evidence['EvBut'].Trim(' ', ',')
Check 'evidence labels: no second but inside a label' (@($real.Evidence.Keys | Where-Object { ($_ -ne 'EvBut') -and ((' ' + [string]$real.Evidence[$_] + ' ') -match ('[ ,]' + [regex]::Escape($butWord) + ' ')) }) -join ',') ''
$r = New-HealthRow -Computer (Pc 'A' 133 0) -Cfg $cfg -Now $now
$r.Status = 'NO_AD_CONTACT_OFFLINE'
$r._Net = [pscustomobject]@{ Resolved = $false; Ping = $false; Port = $false }
Set-Confidence -Rows @($r) -NoneText '-' -Cfg $cfg -Texts $real -Now $now
Check 'evidence: one contradiction, one but' ([regex]::Matches($r.Evidence, [regex]::Escape($real.Evidence['EvBut'])).Count.ToString() + '|' + ([regex]::Matches(' ' + $r.Evidence + ' ', '[ ,]' + [regex]::Escape($butWord) + ' ').Count)) '1|1'
# 3. The newer date of the log and the registry: see "registry:" checks above.
# 4. User policy errors are a note, never GPO_ERROR.
$g = Get-GpoClassification -LastSuccessUtc $utc.AddMinutes(-40) -EventsText (ConvertTo-EventsText -Events @((Ev 5 7001 '0x4C6'), (Ev 6 7005 '0x5'), (Ev 8 1085 '' 2 'User Group Policy processing failed: x')) -NowUtc $utc) -Cfg $cfg
Check 'user policy: no computer error' "$($g.ErrorCount)|$(@($g.Summary).Count)|$(@($g.Recurring).Count)|$($g.OlderErrors)" '0|0|0|0'
Check 'user policy: kinds with counts' ((@($g.UserKinds | ForEach-Object { '{0}={1}' -f $_.Kind, $_.Count }) | Sort-Object) -join ',') '1085=1,7001 0x4C6=1,7005 0x5=1'
$g = Get-GpoClassification -LastSuccessUtc $utc.AddMinutes(-40) -EventsText (ConvertTo-EventsText -Events @((Ev 5 7001 '0x4C6'), (Ev 6 7016 '0x5' 2 'Completed Registry Extension Processing')) -NowUtc $utc) -Cfg $cfg
Check 'user policy: a computer error next to it still counts' "$($g.ErrorCount)|$(@($g.Summary) -join '|')" '1|7016 x1 [0x5]'
$noPatternCfg = $cfg.Clone(); $noPatternCfg.GpoUserMessagePattern = ''
$g = Get-GpoClassification -LastSuccessUtc $utc.AddMinutes(-40) -EventsText (ConvertTo-EventsText -Events @((Ev 8 1085 '' 2 'User Group Policy processing failed: x')) -NowUtc $utc) -Cfg $noPatternCfg
Check 'user policy: without the pattern only by ID' $g.ErrorCount 1
$g = Get-GpoClassification -LastSuccessUtc $utc.AddMinutes(-40) -EventsText (ConvertTo-EventsText -Events @((Ev 8 1085 '' 2 'Computer policy processing failed: x')) -NowUtc $utc) -Cfg $cfg
Check 'user policy: computer text is not user' $g.ErrorCount 1
$d = CycleData -Runs @(, @(30, 8004)) -Marks @() -Events @((Ev 5 7001 '0x4C6'))
$r = New-HealthRow -Computer (Pc 'A' 1 1) -Cfg $cfg -Now $now
Set-RemoteResult -Row $r -Data $d -Cfg $cfg -Now $now
Check 'user policy: only 7001 is not GPO_ERROR' "$($r.Status)|$($r.GpoErrors)" 'OK|'
Check 'user policy: the note in Reason' (Get-ReasonText -Row $r -Texts $real -Cfg $cfg).Contains($real.Reasons['GpoUserErrors'].Replace('{0}', '7001 0x4C6 (x1)')) $true
$vs = Get-VerifyScript -ActionRows @([pscustomobject]@{ Status = 'GPO_ERROR'; Name = 'V1'; Confidence = 'Likely' }) -CleanupRows @() -Cfg $cfg -Labels $real.Labels -CsvName 'v.csv'
Check 'user policy: the Verify script leaves them out too' ($vs.Text.Contains('$UserIds = @(7001, 7005, 7007); $UserPattern = ') -and $vs.Text.Contains('-not (($UserIds -contains $_.Id)')) $true
# 5. WinRM 0x2: the WSMan service could not launch a host process.
Check 'reason WinRM 0x2' (ReasonOf 'The WSMan service could not launch a host process to process the given request.' '2') $real.Reasons['2']
Check 'reason WinRM 0x2: the expected text' $real.Reasons['2'] ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('V2luUk0g0L3QtSDQvNC+0LbQtSDQtNCwINGB0YLQsNGA0YLQuNGA0LAg0L/RgNC+0YbQtdGB0LAg0YHQuCAod3NtcHJvdmhvc3QpOiDRgNC10YHRgtCw0YDRgiDQvdCwINGD0YHQu9GD0LPQsNGC0LAgV2luUk0g0LjQu9C4INC90LAg0LzQsNGI0LjQvdCw0YLQsA==')))
# 7. No numbers of one domain in actions.json: the machine password age comes from config.
$actionsRaw = [IO.File]::ReadAllText($projectActions, [Text.Encoding]::UTF8)
Check 'actions.json: no fixed machine password policy' ($actionsRaw -match 'MaximumPasswordAge 30|DisablePasswordChange 0|180 ') $false
Check 'actions.json: NO_AD_CONTACT_ONLINE takes MachinePasswordAgeDays' ([string]$real.Actions['NO_AD_CONTACT_ONLINE']).Contains(' ' + [string]$cfg.MachinePasswordAgeDays + ' ') $true

# --- 2.1.1 -------------------------------------------------------------------------------
# 1a. GPO code 0x3A (ERROR_BAD_NET_RESP) is a DC link problem; a longer code is not.
function LinkRow($Name, $Ip, $GpoErrors) {
    $x = New-HealthRow -Computer (Pc $Name 1 1) -Cfg $cfg -Now $now
    $x.IP = $Ip; $x._HasRemoteData = $true; $x.SecureChannel = 'True'; $x.GpoErrors = $GpoErrors; $x.Status = 'GPO_ERROR'
    $x
}
Check '2.1.1 DC link: 0x3A' (Test-DcLinkProblem -Row (LinkRow 'L1' '10.20.8.5' '8004 empty run [7326 0x3A] | 7326 x1 [0x3A]')) $true
Check '2.1.1 DC link: 0x3A5 is not 0x3A' (Test-DcLinkProblem -Row (LinkRow 'L1' '10.20.8.5' '7016 x1 [0x3A5]')) $false
Check '2.1.1 DC link: 0x54B and 0x51F still' "$(Test-DcLinkProblem -Row (LinkRow 'L1' '10.20.8.5' '7017 x1 [0x54B]'))|$(Test-DcLinkProblem -Row (LinkRow 'L1' '10.20.8.5' '7017 x1 [0x51F]'))" 'True|True'
$linkRows = @((LinkRow 'L1' '10.20.8.5' '7326 x1 [0x3A]'), (LinkRow 'L2' '10.20.8.2' '7326 x1 [0x3A]'), (LinkRow 'L3' '10.20.8.14' '8004 empty run [7326 0x3A]'))
foreach ($i in 1..4) { $ok = LinkRow ('L' + (10 + $i)) ('10.20.8.' + (40 + $i)) ''; $ok.Status = 'OK'; $linkRows += $ok }
$alerts = Get-SubnetAlerts -Rows $linkRows -Cfg $cfg
Check '2.1.1 DC link: 3 of 7 with 0x3A give a note' (($alerts | ForEach-Object { '{0} {1} {2}/{3} {4}' -f $_.Kind, $_.Net, $_.Count, $_.Total, ($_.Names -join ',') }) -join ';') 'DcLink 10.20.8.0/24 3/7 L1,L2,L3'
# 1b. WinRM timeout (or no answer in time) and RPC/SMB closed: a second kind of note, count only.
function DownRow($Name, $Ip, $Key = 'timeout', $Rpc = 'None') {
    $x = New-HealthRow -Computer (Pc $Name 1 1) -Cfg $cfg -Now $now
    $x.IP = $Ip; $x.Status = 'ACCESS_ERROR'; $x._RpcKind = $Rpc
    Add-ReasonDetail -Row $x -Text ('detail ' + $Key) -Keys @($Key)
    $x
}
Check '2.1.1 unreachable: timeout and RPC/SMB closed' (Test-RemoteUnreachable -Row (DownRow 'U1' '10.20.16.3')) $true
Check '2.1.1 unreachable: WinRM no answer counts as a timeout' (Test-RemoteUnreachable -Row (DownRow 'U1' '10.20.16.3' 'WinRmNoAnswer')) $true
Check '2.1.1 unreachable: RPC/SMB answer' (Test-RemoteUnreachable -Row (DownRow 'U1' '10.20.16.3' 'timeout' 'Unread')) $false
Check '2.1.1 unreachable: another error' (Test-RemoteUnreachable -Row (DownRow 'U1' '10.20.16.3' '0x80090322')) $false
$downRows = @((DownRow 'U1' '10.20.16.3'), (DownRow 'U2' '10.20.16.5' 'WinRmNoAnswer'), (DownRow 'U3' '10.20.16.2'), (DownRow 'U4' '10.20.16.4'), (DownRow 'U5' '10.20.10.4'), (DownRow 'U6' '10.20.10.5'))
$alerts = Get-SubnetAlerts -Rows ($downRows + $linkRows) -Cfg $cfg
Check '2.1.1 unreachable: only the /24 with SubnetAlertMinCount machines, after the DC link notes' (($alerts | ForEach-Object { '{0} {1} {2} {3}' -f $_.Kind, $_.Net, $_.Count, ($_.Names -join ',') }) -join ';') 'DcLink 10.20.8.0/24 3 L1,L2,L3;Unreachable 10.20.16.0/24 4 U1,U2,U3,U4'
$scb = LinkRow 'S1' '10.20.16.9' ''; $scb.Status = 'SECURE_CHANNEL_BROKEN'
[void](Get-SubnetAlerts -Rows ($downRows + @($scb)) -Cfg $cfg)
Check '2.1.1 unreachable: no network contradiction for SECURE_CHANNEL_BROKEN' ($null -eq $scb._SubnetAlert) $true
$block = Get-HtmlSubnetBlock -Alerts $alerts -Labels $real.Labels
Check '2.1.1 unreachable: the text in the block' $block.Contains([System.Net.WebUtility]::HtmlEncode($real.Labels.SubnetUnreachable.Replace('{0}', '4').Replace('{1}', '10.20.16.0/24'))) $true
Check '2.1.1 unreachable: the machines in the block' $block.Contains([System.Net.WebUtility]::HtmlEncode($real.Labels.SubnetMachines.Replace('{0}', 'U1, U2, U3, U4'))) $true
$cfgBg211 = $cfg.Clone(); $cfgBg211['Language'] = 'bg'
$bgTexts = Import-ActionTexts -Path $projectActions -Cfg $cfgBg211
function FromB64([string]$Text) { [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Text)) }
Check '2.1.1 unreachable: the expected text' $bgTexts.Labels.SubnetUnreachable (FromB64 'ezB9INC80LDRiNC40L3QuCDQsiB7MX0g0L3QtSDQvtGC0LPQvtCy0LDRgNGP0YIg0L3QuNGC0L4g0L/QviBXaW5STSwg0L3QuNGC0L4g0L/QviBSUEMvU01COiDQstC10YDQvtGP0YLQvdC+INC80YDQtdC20LDRgtCwINC40LvQuCBmaXJld2FsbC3RitGCINC90LAg0YLQvtC30Lgg0L7RhNC40YEu')

# 2. GPO_STALE: the last success at most GpoBootPatternHours before the last restart.
function StaleRow($Name, $GpoHoursAgo, $BootHoursAgo, $Status = 'GPO_STALE') {
    $x = New-HealthRow -Computer (Pc $Name 1 1) -Cfg $cfg -Now $now
    $x.Status = $Status
    if ($null -ne $GpoHoursAgo) { $x._LastGpoTime = $now.AddHours(-$GpoHoursAgo) }
    if ($null -ne $BootHoursAgo) { $x._BootTime = $now.AddHours(-$BootHoursAgo) }
    $x
}
$staleRows = @((StaleRow 'G1' 100 99), (StaleRow 'G2' 50 47), (StaleRow 'G3' 80 79.5), (StaleRow 'G4' 100 97.5), (StaleRow 'G9' 100 96.9), (StaleRow 'G5' 100 101), (StaleRow 'G6' $null 30), (StaleRow 'G7' 100 $null), (StaleRow 'G8' 30 29 'OK'))
$pattern = Get-GpoBootPattern -Rows $staleRows -Cfg $cfg
Check '2.1.1 GPO pattern: within 3 h before the restart, none after it' ('{0}/{1} {2}' -f $pattern.Count, $pattern.Total, ($pattern.Names -join ',')) '4/8 G1,G2,G3,G4'
Check '2.1.1 GPO pattern: under GpoBootPatternMinCount no note' ($null -eq (Get-GpoBootPattern -Rows @($staleRows[0], $staleRows[1], $staleRows[4], $staleRows[5]) -Cfg $cfg)) $true
Check '2.1.1 GPO pattern: exactly 3 h counts, a success after the restart does not' ($null -ne (Get-GpoBootPattern -Rows @((StaleRow 'H1' 3 0), (StaleRow 'H2' 4 1), (StaleRow 'H3' 10 7), (StaleRow 'H4' 1 2)) -Cfg $cfg)) $true
$boot = Get-BootInfo -BootMinutes 90 -Now $now
Check '2.1.1 GPO pattern: Get-BootInfo gives the boot time' ($boot.BootTime -eq $now.AddMinutes(-90)) $true
$note = Get-HtmlGpoBootNote -Pattern $pattern -Labels $real.Labels
Check '2.1.1 GPO pattern: the note' $note.Contains([System.Net.WebUtility]::HtmlEncode($real.Labels.GpoBootPattern.Replace('{0}', '4').Replace('{1}', '8'))) $true
Check '2.1.1 GPO pattern: the expected text' $bgTexts.Labels.GpoBootPattern (FromB64 '0J/RgNC4IHswfSDQvtGCIHsxfSDQvNCw0YjQuNC90Lgg0L/QvtC70LjRgtC40LrQuNGC0LUg0YHQv9C40YDQsNGCINGB0LvQtdC0INGA0LXRgdGC0LDRgNGCOiDQv9C+0YHQu9C10LTQvdC40Y/RgiDRg9GB0L/QtdGFINC1INC80LDQu9C60L4g0L/RgNC10LTQuCDRgNC10YHRgtCw0YDRgtCwLCDQsCDRgdC70LXQtCDQvdC10LPQviDQvdGP0LzQsCDQvdC40YLQviDQtdC00LjQvS4g0JLQtdGA0L7Rj9GC0L3QviDRgdC40YHRgtC10LzQtdC9INC/0YDQvtCx0LvQtdC8ICjQvtCx0L3QvtCy0LvQtdC90LjQtSwg0L/QvtC70LjRgtC40LrQsCksINC90LUg0L7RgtC00LXQu9C90Lgg0LzQsNGI0LjQvdC4Lg==')
$groupRows = @([pscustomobject]@{ Status = 'GPO_STALE'; Name = 'G1'; IP = ''; OU = 'o'; Confidence = 'Likely'; Reason = 'r'; Evidence = 'e'; Action = 'a'; LastBoot = ''; UptimeDays = $null; New = ''; Verify = ''; VerifyHint = '' },
    [pscustomobject]@{ Status = 'OK'; Name = 'K1'; IP = ''; OU = 'o'; Confidence = 'Likely'; Reason = 'r'; Evidence = 'e'; Action = 'a'; LastBoot = ''; UptimeDays = $null; New = ''; Verify = ''; VerifyHint = '' })
$html = Get-HtmlStatusGroups -Rows $groupRows -Columns $script:HtmlMachineColumns -Cfg $cfg -Labels $real.Labels -GroupNotes @{ GPO_STALE = $note }
Check '2.1.1 GPO pattern: in the GPO_STALE group of the summary, once' "$(([regex]::Matches($html, [regex]::Escape($note))).Count)|$($html.IndexOf($note) -gt $html.IndexOf('>GPO_STALE<'))|$($html.IndexOf($note) -lt $html.IndexOf('>OK<'))" '1|True|True'
$html = Get-HtmlVerifyGroups -ActionRows $groupRows -Labels $real.Labels -Cfg $cfg -GroupNotes @{ GPO_STALE = $note }
Check '2.1.1 GPO pattern: in the GPO_STALE group of the action report' ([regex]::Matches($html, [regex]::Escape($note))).Count 1
Check '2.1.1 GPO pattern: no note without one' (Get-HtmlVerifyGroups -ActionRows $groupRows -Labels $real.Labels -Cfg $cfg).Contains('class="subnet"') $false

# 3. The machine password note once per row, for Reason and Evidence together.
$pwdNote = $real.Labels.MachinePwdNote
$pair = Remove-RowRepeatedNote -Reason ("a $pwdNote; b $pwdNote") -Evidence ("c $pwdNote, d $pwdNote") -Texts $real
Check '2.1.1 note: once, in Reason' "$($pair.Reason)|$($pair.Evidence)" "a $pwdNote; b|c, d"
$pair = Remove-RowRepeatedNote -Reason 'a; b' -Evidence ("c $pwdNote, d $pwdNote") -Texts $real
Check '2.1.1 note: once, in Evidence when Reason has none' "$($pair.Reason)|$($pair.Evidence)" "a; b|c $pwdNote, d"
$pair = Remove-RowRepeatedNote -Reason '' -Evidence '' -Texts $real
Check '2.1.1 note: empty texts' "$($pair.Reason)|$($pair.Evidence)" '|'
$keptRow = $ka[0]
Check '2.1.1 note: kept action row has it once' ([regex]::Matches(($keptRow.Reason + '|' + $keptRow.Evidence), [regex]::Escape($pwdNote))).Count 1

# 4. The IP column: every A record of the machine, separated by a comma.
$ipRow = New-HealthRow -Computer (Pc 'IPS' 1 1) -Cfg $cfg -Now $now
Set-NetworkResult -Row $ipRow -Net ([pscustomobject]@{ Resolved = $true; Ip = '10.20.4.22'; Ips = @('10.20.4.22', '10.20.7.25'); Ping = $true; Port = $false; PortRescued = $false; DnsError = '' })
$one = New-HealthRow -Computer (Pc 'ONE' 1 1) -Cfg $cfg -Now $now
Set-NetworkResult -Row $one -Net ([pscustomobject]@{ Resolved = $true; Ip = '10.20.4.26'; Ips = @('10.20.4.26'); Ping = $true; Port = $false; PortRescued = $false; DnsError = '' })
$none = New-HealthRow -Computer (Pc 'NONE' 1 1) -Cfg $cfg -Now $now; $none.Status = 'NO_DNS'
$rep = @(Get-ReportRows -Rows @($ipRow, $one, $none) -Cfg $cfg -ScopeKey 's')
$repBy = @{}; foreach ($x in $rep) { $repBy[$x.Name] = $x }
Check '2.1.1 IP column: all addresses' "$($repBy['IPS'].IP)|$($repBy['ONE'].IP)|$($repBy['NONE'].IP)" '10.20.4.22, 10.20.7.25|10.20.4.26|'
Check '2.1.1 IP column: the checks keep the address they used' $ipRow.IP '10.20.4.22'
Check '2.1.1 IP column: the column order stays' ((@($rep[0].PSObject.Properties.Name) -join ',') -ceq ((@($script:ReportColumns) + @('ScriptVersion', 'Scope')) -join ',')) $true

# 5. Verify is beta in the line of the HTML report.
Check '2.1.1 Verify beta: in the HTML line, both languages' "$($bgTexts.Labels.VerifyScriptLine.Contains('beta'))|$($real.Labels.VerifyScriptLine.Contains('beta'))" 'True|True'

Write-Host "PASS=$($script:Pass) FAIL=$($script:Fail)"
if ($script:Fail) { exit 1 }
