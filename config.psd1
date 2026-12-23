# ADComputerHealth configuration.
# All settings live here; nothing is hard-coded in the script.
# Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less files as ANSI.
@{
    # --- Domain -------------------------------------------------------------
    # 2.0.0: empty = the domain of the computer that runs the script. Set it only to check
    # another domain than the one of this computer (DNS name, for example corp.example.local).
    DomainFqdn         = ''

    # Domain controller for AD queries and the clock reference.
    # Empty = discover one automatically.
    DomainController   = ''

    # Objects per page of the LDAP search for the domain or OU. The DC caps it at its MaxPageSize (1000 by default).
    AdPageSize         = 1000

    # Default search root. Empty = domain root.
    # The -SearchBase parameter overrides this value.
    SearchBase         = ''

    # Domain controllers are excluded by primaryGroupID: 516 = DC, 521 = read-only DC.
    ExcludedPrimaryGroupIds = @(516, 521)

    # Additional exclusion: computers whose DistinguishedName matches any of these patterns.
    ExcludedDnPatterns = @(
        '*,OU=Domain Controllers,*'
        '*,OU=Disabled Computers,*'
    )

    # Computers whose name matches any of these patterns (* and ?) are not checked.
    # For devices that are not Windows machines, such as appliances.
    ExcludedNames      = @(
        'vcsa-*'
    )

    # --- Thresholds ---------------------------------------------------------
    # PasswordLastSet older than this: NO_AD_CONTACT_*. 2.0.0: 0 = machine password age + 5
    # (MachinePasswordAgeDays below, read from the policy). When machine password changes are
    # disabled (DisablePasswordChange on this computer or in a GPO), lastLogonTimestamp older than
    # PwdDays + LogonSyncDays is used instead, and Cleanup uses CleanupDays + LogonSyncDays.
    PwdDays            = 0
    # 2.0.0: how often a machine changes its own password (Netlogon MaximumPasswordAge, 30 days by
    # default). A password changed less than this many days ago speaks against a broken trust
    # (SECURE_CHANNEL_BROKEN becomes Unverified) and against DEAD.
    # 0 = read it from the policy of this computer (Netlogon MaximumPasswordAge, set by the GPO
    # "Domain member: Maximum machine account password age"; not maxPwdAge of the users), and
    # list the GPOs in SYSVOL that set it; without a value 30. A number from 1 to 999 is used as it is.
    MachinePasswordAgeDays = 0
    # 2.0.0: lastLogonTimestamp is replicated up to this many days late (ms-DS-Logon-Time-Sync-Interval,
    # 14 by default). A logon newer than the day the password became overdue, by more than this,
    # speaks against NO_AD_CONTACT: the machine authenticated to the domain.
    LogonSyncDays      = 14
    DeadDays           = 180    # LastLogonDate older than this: DEAD
    GpoStaleHours      = 24     # Last successful computer GPO older than this: GPO_STALE
    GpoGraceMinutes    = 120    # Started or woken up less than this ago: OK with a note instead of GPO_STALE
    GpoErrorHours      = 24     # How far back to scan the GroupPolicy log for problems
    TimeOffsetWarnSec  = 120    # Clock offset above this: note in Details only
    TimeOffsetFailSec  = 300    # Clock offset above this: TIME_SKEW
    # 2.0.0: a TIME_SKEW offset this close to whole hours (3600, 7200 ...) gets the note "probably
    # a wrong time zone or a local time set by hand" in Evidence. The status does not change.
    HourOffsetToleranceSec = 60

    # --- GroupPolicy event log ----------------------------------------------
    GpoLogName         = 'Microsoft-Windows-GroupPolicy/Operational'
    GpoSuccessEventIds = @(8000, 8004, 8006)  # Computer policy done: 8000 = at startup, 8004 = manual (gpupdate), 8006 = periodic
    GpoErrorLevels     = @(1, 2)        # Critical, Error: GPO_ERROR if newer than the last success
    GpoWarningLevels   = @(3)           # Warning: Details only, never changes the status
    GpoIgnoredEventIds = @(6035, 6016)  # Normal events, never counted at any level: Software Installation 6035 deferred, 6016 completed
    # 2.0.1: errors of the user policy processing: a note only, never GPO_ERROR (the status is about the computer).
    GpoUserEventIds    = @(7001, 7005, 7007)
    GpoUserMessagePattern = 'User\b.*\bpolicy processing'  # on the event text (English Windows); '' = by ID only
    GpoScanMaxEvents   = 500            # Max events read per machine in the scan window
    GpoErrorMaxItems   = 3              # Distinct errors listed in the GpoErrors column
    GpoErrorMaxChars   = 200            # Max length of the GpoErrors column
    # 1.3.2: the log is read once with -LogName and -MaxEvents (FilterHashtable with an array of IDs
    # found nothing on some machines). Newest events first; without a real run in them, the registry date.
    GpoLogReadEvents   = 3000
    # A success event is an empty run, not a success, when within GpoCycleWindowSec of it there is
    # an event from GpoEmptyCycleEventIds, or one from GpoEmptyCycleCodeEventIds with a code from
    # GpoEmptyCycleCodes. 7326: no DC found; 1355 = 0x54B (ERROR_NO_SUCH_DOMAIN).
    GpoCycleWindowSec  = 5
    GpoEmptyCycleEventIds     = @(7326)
    GpoEmptyCycleCodeEventIds = @(7320, 7017)
    GpoEmptyCycleCodes        = @(1355)
    GpoCodeEventIds    = @(7016, 7017, 7320, 7326)  # GpoErrors shows the error code of these, not their "Completed..." text
    GpoRegistryMatchSec = 60    # A registry date this close to an empty run in the log is that run, not a success

    # --- Network stage (DNS, ping, port), runs in parallel ------------------
    NetworkThreads     = 200    # Parallel workers for the DNS, network and PTR stages
    NetworkStageTimeoutSec = 300 # Hard limit for each parallel stage
    DnsTimeoutMs       = 2000
    PingTimeoutMs      = 1000
    # 1.2.0: 1000 gave false NO_WINRM on slow WAN links (port open, Invoke-Command works).
    PortTimeoutMs      = 3000
    # 1.3.1: a machine that answers ping but not the port gets a second try with this limit.
    PortRetryTimeoutMs = 10000
    WinRmPort          = 5985

    # --- Remote stage (Invoke-Command) --------------------------------------
    # 1.3.1: accuracy over speed. Machines failed with
    # -2144108250 at ThrottleLimit 100 and OpenTimeout 15, but answered a manual Invoke-Command.
    ThrottleLimit          = 30     # Invoke-Command -ThrottleLimit
    RemoteOpenTimeoutSec   = 60     # Opening a WinRM session
    RemoteOperationTimeoutSec = 60  # One remote operation
    MachineTimeoutSec      = 180    # Limit for one machine, from the moment its job starts
    RemoteBatchTimeoutSec  = 2400   # Hard limit for each remote pass (safety net)
    # Second try, after the first pass, for every machine that failed in it (any error except
    # the Kerberos clock refusal, which is proof). Fewer at a time and a longer open limit.
    RetryThrottleLimit     = 10
    RetryOpenTimeoutSec    = 120
    RetryMachineTimeoutSec = 300    # Limit for one machine on the second try
    # Then an independent read-only check by another path: TCP 135 (RPC) and 445 (SMB), and the
    # state of the WinRM service through Get-Service -ComputerName (RPC). Also for NO_WINRM.
    RpcPort                = 135
    SmbPort                = 445
    RpcStageTimeoutSec     = 300    # Hard limit for the whole RPC/SMB check
    RemoteErrorSamples     = 5      # Distinct remote errors written to the log in full, with counts
    RemoteErrorMaxChars    = 1000   # Max length of one remote error text in the log

    # Secure channel (nltest /sc_query): only these status codes mean a broken trust and give
    # SECURE_CHANNEL_BROKEN. Any other non-zero code (such as 0x51f, no DC) goes to Details only.
    SecureChannelBrokenCodes = @(
        0x6fb   # ERROR_NO_TRUST_SAM_ACCOUNT
        0x6fc   # ERROR_TRUSTED_DOMAIN_FAILURE
        0x6fd   # ERROR_TRUSTED_RELATIONSHIP_FAILURE
        0x5     # ERROR_ACCESS_DENIED
    )

    # Duplicate SPN check: these service classes may sit on only one computer object.
    # Kerberos for WinRM uses HTTP/, or HOST/ when no HTTP/ SPN exists.
    DuplicateSpnClasses = @('HOST', 'HTTP')

    # --- Identity by RDP certificate (read only, no logon) --------------------
    # For remote failures, NO_WINRM and NO_AD_CONTACT_ONLINE: the TLS certificate on the RDP
    # port names the machine that holds the address. Runs in parallel with NetworkThreads.
    RdpPort            = 3389
    RdpTimeoutMs       = 3000   # Limit for each step: connect, RDP negotiation, TLS handshake

    # --- DC check at the start (log only, never stops the run) ----------------
    # TCP LdapPort to every DC from this machine and, with DcCheckFromDcs, from each DC to the
    # others through Invoke-Command. That part needs remote access to the DCs; without it the
    # log says so per DC. Not in mock mode, which uses DomainControllers from the mock file.
    LdapPort           = 389
    DcCheckFromDcs     = $true
    DcCheckTimeoutSec  = 60     # Limit for the remote part on all DCs together

    # --- Uptime (1.2.1) ---------------------------------------------------------
    # LastBoot and UptimeDays for every machine with remote data. Above this many days without
    # a restart a server gets a note in Details (updates are probably missing); the status
    # never changes. Workstations get the columns only: with Fast Startup on Windows 10/11 a
    # shutdown does not reset LastBootUpTime. The DC check logs the uptime of each DC too.
    UptimeWarnDays     = 35

    # Clock check: each machine sends one SNTP query to the DC (read-only, no credentials).
    NtpPort            = 123
    NtpTimeoutMs       = 2000

    # --- Output -------------------------------------------------------------
    ReportDir          = 'Reports'  # Relative to the script folder
    LogDir             = 'Logs'     # Relative to the script folder
    ReportFilePrefix   = 'ADComputerHealth'
    DetailsMaxChars    = 600        # Max length of the Details column (1.3.1: 300 cut the second-try and RPC/SMB notes)
    ScopeMaxNames      = 10         # -ComputerName: names shown in the scope line, then "... and N more"
    CsvDelimiter       = ','        # Comma, so Import-Csv reads the report without parameters

    # Action report (Action_yyyyMMdd_HHmmss.csv and .html): only these statuses.
    ActionStatuses     = @(
        'NO_AD_CONTACT_ONLINE'
        'NO_AD_CONTACT_UNVERIFIED'
        'SECURE_CHANNEL_BROKEN'
        'ACCESS_ERROR'
        'DNS_MISMATCH'
        'TIME_SKEW'
        'GPO_ERROR'
        'GPO_STALE'
        'NO_WINRM'
    )
    # Every text of the reports, one per language: actions, labels, Reason, Evidence, Verify
    # hints. UTF-8 with BOM, because this file must stay ASCII. {Key} in a text is replaced
    # with the value of that key here. The run stops when the file is missing or broken.
    ActionsFile        = 'actions.json' # Relative to the script folder
    # Language of the HTML and CSV reports: 'auto', 'bg' or 'en' (any language of actions.json).
    # 'auto': Bulgarian when the Windows display language is bg-BG, otherwise English. The log
    # is always in English.
    Language           = 'auto'
    ConsoleMaxPerStatus = 50            # Action list at the end of the console: rows per status
    ConsoleReasonMaxChars = 100         # Action list at the end of the console: length of Reason
    # Cleanup report (Cleanup_yyyyMMdd_HHmmss.csv): DEAD and NO_AD_CONTACT_OFFLINE with a
    # machine password older than this many days.
    CleanupDays        = 90
    # 2.0.0, Cleanup safety. Never in Cleanup: a logon under CleanupRecentLogonDays (the machine
    # is used; it goes to the action report as "to check"), a logon after the password was
    # overdue, or a keep word in the description. CleanupKeepWords: whole words, case ignored,
    # ASCII only here; words in other languages go to "cleanupKeepWords" in actions.json.
    CleanupRecentLogonDays = 90
    CleanupKeepWords   = @('do not delete', 'dont delete', 'keep')
    # Manual only section: server OS, cluster objects (a word in the description or a cluster
    # SPN class) and names like a DC. Never automatic.
    CleanupManualNamePatterns = @('*DC*')
    CleanupClusterWords = @('Failover cluster')
    CleanupClusterSpnClasses = @('MSClusterVirtualServer', 'MSServerClusterMgmtAPI', 'MSServerCluster')
    # Recommendation: disable, move to a waiting OU, delete after this many days.
    CleanupWaitDays    = 30

    # Manual run in a console window: QuickEdit is switched off for the run and restored at
    # the end, so a click in the window does not pause the script. Only that window is
    # affected; nothing is saved. No effect for the scheduled task (no console window).
    DisableQuickEdit   = $true

    # Report order, most severe first, and row colors.
    StatusOrder        = @(
        'NO_AD_CONTACT_ONLINE'
        'NO_AD_CONTACT_UNVERIFIED'
        'SECURE_CHANNEL_BROKEN'
        'ACCESS_ERROR'
        'DNS_MISMATCH'
        'TIME_SKEW'
        'GPO_ERROR'
        'GPO_STALE'
        'NO_WINRM'
        'NO_AD_CONTACT_OFFLINE'
        'NO_DNS'
        'OFFLINE'
        'DEAD'
        'OK'
    )
    StatusColors       = @{
        NO_AD_CONTACT_ONLINE  = '#f4b6b6'
        NO_AD_CONTACT_UNVERIFIED = '#f7c9a3'
        SECURE_CHANNEL_BROKEN = '#f4b6b6'
        ACCESS_ERROR          = '#f4b6b6'
        DNS_MISMATCH          = '#f7c9a3'
        TIME_SKEW             = '#f7c9a3'
        GPO_ERROR             = '#f7c9a3'
        GPO_STALE             = '#fbe6a2'
        NO_WINRM              = '#fbe6a2'
        NO_AD_CONTACT_OFFLINE = '#e3d7f0'
        NO_DNS                = '#e0e0e0'
        OFFLINE               = '#e0e0e0'
        DEAD                  = '#cfcfcf'
        OK                    = '#c9eccb'
    }

    # --- 2.0.0: reports ------------------------------------------------------------
    # A /24 where at least SubnetAlertMinCount machines and at least SubnetAlertMinPercent % of the
    # machines checked there cannot reach the DC (0x54B, 0x51F, 0x3A, nltest, SNTP) gets a note in
    # "Problems by office or network" (probably the network of that office). Also a /24 with
    # at least SubnetAlertMinCount machines where WinRM timed out and RPC/SMB do not answer either
    # (the percent does not apply there). Notes only: statuses stay.
    SubnetAlertMinCount   = 3
    SubnetAlertMinPercent = 30
    # A note in the GPO_STALE group when at least GpoBootPatternMinCount GPO_STALE machines
    # had their last successful GPO run at most GpoBootPatternHours before their last restart (and
    # none after it): probably one cause, such as an update or a policy. A note only.
    GpoBootPatternMinCount = 3
    GpoBootPatternHours    = 3
    # A small card at the end of the HTML reports (inline HTML/CSS, nothing loaded from outside).
    # $false: no card at all. The texts are PromoText and PromoButtonText in actions.json.
    ShowPromo          = $true
    PromoUrl           = 'https://vindexultra.pro/apps?utm_source=adcomputerhealth&utm_medium=report&utm_campaign=free_tools'

    # --- Mail (optional). Empty SmtpServer = no mail is sent --------------------
    SmtpServer         = ''
    SmtpPort           = 25
    SmtpUseSsl         = $false
    MailFrom           = ''
    MailTo             = @()
    MailSubjectPrefix  = '[ADComputerHealth]'
    MailRetries        = 3          # Attempts, with a growing pause between them
}
