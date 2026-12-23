#Requires -Version 5.1
<#
.SYNOPSIS
    Runs ADComputerHealth.ps1 with -MockData and checks the statuses, the CSV and the HTML.

.DESCRIPTION
    Touches no domain and no machine. Expected values come from mock-computers.json.
    Run with powershell.exe (5.1). Exit code 0 means every check passed.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$here = $PSScriptRoot
$project = Split-Path -Parent $here
$script = Join-Path $project 'ADComputerHealth.ps1'
$mockFile = Join-Path $here 'mock-computers.json'
$reports = Join-Path $project 'Reports'

$script:Passed = 0
$script:Failed = 0
function Test-Value {
    param([string]$Label, $Actual, $Expected)
    if ("$Actual" -ceq "$Expected") {
        $script:Passed++
    } else {
        $script:Failed++
        Write-Host "FAIL $Label : got [$Actual], expected [$Expected]" -ForegroundColor Red
    }
}

if ($PSVersionTable.PSVersion.Major -ne 5) {
    throw 'Run this test with powershell.exe (Windows PowerShell 5.1).'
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

# 2.1.0: Language 'auto' follows the display language of this machine. The runs below use a
# copy of the project config with a fixed language, in this folder, removed at the end.
$projectConfigText = [System.IO.File]::ReadAllText((Join-Path $project 'config.psd1'))
if (-not $projectConfigText.Contains("Language           = 'auto'")) { throw "config.psd1 has no Language = 'auto' line." }
$bgConfig = Join-Path $here 'config-bg.tmp.psd1'
$enConfig = Join-Path $here 'config-en.tmp.psd1'
$asciiNoBom = New-Object System.Text.ASCIIEncoding
[System.IO.File]::WriteAllText($bgConfig, $projectConfigText.Replace("Language           = 'auto'", "Language           = 'bg'"), $asciiNoBom)
[System.IO.File]::WriteAllText($enConfig, $projectConfigText.Replace("Language           = 'auto'", "Language           = 'en'"), $asciiNoBom)
function Remove-TempConfigs {
    foreach ($tempConfig in @($bgConfig, $enConfig)) {
        if (Test-Path -LiteralPath $tempConfig) { Remove-CheckedItem -Path $tempConfig -AllowedRoots @($here) -Force }
    }
}

# --- Run the real script in its own process --------------------------------------
$logs = Join-Path $project 'Logs'
$before = @(Get-ChildItem -LiteralPath $reports -Filter '*_MOCK_*' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
$logsBefore = @(Get-ChildItem -LiteralPath $logs -Filter '*.log' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
$consoleText = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -MockData $mockFile -ConfigPath $bgConfig | Out-String)
Test-Value 'script exit code' $LASTEXITCODE 0

$new = @(Get-ChildItem -LiteralPath $reports -Filter '*_MOCK_*' | Where-Object { $before -notcontains $_.FullName })
$main = @($new | Where-Object { $_.Name -like 'ADComputerHealth_MOCK_*' })
$csvFile = @($main | Where-Object { $_.Extension -eq '.csv' })
$htmlFile = @($main | Where-Object { $_.Extension -eq '.html' })
$actionCsvFile = @($new | Where-Object { $_.Name -like 'Action_MOCK_*.csv' })
$actionHtmlFile = @($new | Where-Object { $_.Name -like 'Action_MOCK_*.html' })
$cleanupFile = @($new | Where-Object { $_.Name -like 'Cleanup_MOCK_*.csv' })
$verifyFile = @($new | Where-Object { $_.Name -like 'Verify_MOCK_*.ps1' })
Test-Value 'one new CSV' $csvFile.Count 1
Test-Value 'one new HTML' $htmlFile.Count 1
Test-Value 'one new Action CSV' $actionCsvFile.Count 1
Test-Value 'one new Action HTML' $actionHtmlFile.Count 1
Test-Value 'one new Cleanup CSV' $cleanupFile.Count 1
Test-Value 'one new Verify script' $verifyFile.Count 1
Test-Value 'six new files in all' $new.Count 6
Test-Value 'all files share the stamp' (@($new | ForEach-Object { $_.BaseName -replace '^.*_MOCK_', '' } | Sort-Object -Unique).Count) 1
if (($csvFile.Count -ne 1) -or ($htmlFile.Count -ne 1) -or ($actionCsvFile.Count -ne 1) -or ($actionHtmlFile.Count -ne 1) -or ($cleanupFile.Count -ne 1)) {
    Write-Host "PASS=$($script:Passed) FAIL=$($script:Failed)"
    Remove-TempConfigs
    exit 1
}


$cfg = Import-PowerShellDataFile -LiteralPath (Join-Path $project 'config.psd1')
# 2.0.0: the values the script resolves in mock mode (no MachinePassword in the main mock file):
# machine password age 30 (Windows default), PwdDays 0 = age + 5.
if ([int]$cfg.MachinePasswordAgeDays -eq 0) { $cfg.MachinePasswordAgeDays = 30 }
if ([int]$cfg.PwdDays -eq 0) { $cfg.PwdDays = [int]$cfg.MachinePasswordAgeDays + 5 }
$expected = @((Get-Content -LiteralPath $mockFile -Raw -Encoding UTF8 | ConvertFrom-Json).computers)
# No -Delimiter and no -Encoding on purpose: the report must open with plain Import-Csv.
$rows = @(Import-Csv -LiteralPath $csvFile[0].FullName)
$byName = @{}
foreach ($row in $rows) { $byName[$row.Name] = $row }

# --- Each machine gets the expected status ---------------------------------------
foreach ($machine in $expected) {
    if ($machine.Expected -eq 'EXCLUDED') {
        Test-Value "$($machine.Name) is excluded" $byName.ContainsKey($machine.Name) $false
        continue
    }
    Test-Value "$($machine.Name) is in the report" $byName.ContainsKey($machine.Name) $true
    if (-not $byName.ContainsKey($machine.Name)) { continue }
    $row = $byName[$machine.Name]
    Test-Value "$($machine.Name) status" $row.Status $machine.Expected
    if ($machine.ExpectedDetails) {
        Test-Value "$($machine.Name) details contain [$($machine.ExpectedDetails)]" $row.Details.Contains($machine.ExpectedDetails) $true
    }
    if ($machine.PSObject.Properties['ExpectedConfidence']) {
        Test-Value "$($machine.Name) confidence" $row.Confidence $machine.ExpectedConfidence
    }
    if ($machine.PSObject.Properties['ExpectedEvidence']) {
        Test-Value "$($machine.Name) evidence contains the expected part" $row.Evidence.Contains([string]$machine.ExpectedEvidence) $true
    }
    if ($machine.PSObject.Properties['ExpectedVerifiedBy']) {
        Test-Value "$($machine.Name) verified by" $row.VerifiedBy $machine.ExpectedVerifiedBy
    }
    if ($machine.PSObject.Properties['ExpectedGpoDC']) {
        Test-Value "$($machine.Name) GPO DC" $row.GpoDC $machine.ExpectedGpoDC
    }
    if ($machine.PSObject.Properties['ExpectedUptimeDays']) {
        Test-Value "$($machine.Name) uptime days" $row.UptimeDays $machine.ExpectedUptimeDays
        Test-Value "$($machine.Name) last boot format" ($row.LastBoot -match '^\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}$') $true
    }
    if ($machine.PSObject.Properties['ExpectedSecureChannelDC']) {
        Test-Value "$($machine.Name) secure channel DC" $row.SecureChannelDC $machine.ExpectedSecureChannelDC
    }
    if ($machine.ExpectedDetailsExact) {
        Test-Value "$($machine.Name) details" $row.Details $machine.ExpectedDetailsExact
    }
    if ($machine.PSObject.Properties['ExpectedGpoErrors']) {
        Test-Value "$($machine.Name) GPO errors" $row.GpoErrors $machine.ExpectedGpoErrors
    }
}

$inScope = @($expected | Where-Object { $_.Expected -ne 'EXCLUDED' }).Count
Test-Value 'row count' $rows.Count $inScope

$seen = @($rows | ForEach-Object { $_.Status } | Sort-Object -Unique)
foreach ($status in @($cfg.StatusOrder)) {
    Test-Value "status $status is covered" ($seen -contains $status) $true
}

# --- CSV ---------------------------------------------------------------------------
$bytes = [System.IO.File]::ReadAllBytes($csvFile[0].FullName)
Test-Value 'CSV has a UTF-8 BOM' (($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) $true
$columns = 'Status,Name,OS,OU,DaysSincePwdSet,DaysSinceLogon,IP,VerifiedBy,Confidence,Evidence,LastGpoSuccess,GpoDC,GpoErrors,SecureChannel,SecureChannelDC,TimeOffsetSec,LastBoot,UptimeDays,Details,Verify,VerifyHint,ScriptVersion,Scope'
$versionLine = @(Select-String -LiteralPath $script -Pattern "^\`$script:Script(Version|Date) = '([^']+)'" | ForEach-Object { $_.Matches[0].Groups[2].Value })
$versionText = '{0} ({1})' -f $versionLine[0], $versionLine[1]
Test-Value 'CSV carries the script version' (@($rows | Where-Object { $_.ScriptVersion -ne $versionText }).Count) 0
Test-Value 'CSV columns' ($rows[0].PSObject.Properties.Name -join ',') $columns
Test-Value 'CSV scope on every row' (@($rows | Where-Object { $_.Scope -ne 'MOCK DATA: mock-computers.json' }).Count) 0
Test-Value 'config CsvDelimiter is a comma' $cfg.CsvDelimiter ','
$header = (Get-Content -LiteralPath $csvFile[0].FullName -TotalCount 1 -Encoding UTF8)
Test-Value 'CSV header is comma separated' $header ('"' + ($columns -replace ',', '","') + '"')
Test-Value 'Import-Csv fills Status' (@($rows | Where-Object { -not $_.Status }).Count) 0
Test-Value 'Import-Csv fills Name' (@($rows | Where-Object { -not $_.Name }).Count) 0
Test-Value 'CSV keeps Cyrillic' $byName['M-OK'].OU ('OU=' + [char]0x041E + [char]0x0444 + [char]0x0438 + [char]0x0441 + '1')
Test-Value 'CSV neutralizes formulas' $byName['M-FORMULA'].Details.StartsWith("'=HYPERLINK") $true
Test-Value 'CSV keeps the event text' ($byName['M-ERR-AFTER'].GpoErrors -match '^1058 x1: =cmd') $true
Test-Value 'GpoErrors empty when errors are older' $byName['M-ERR-BEFORE'].GpoErrors ''
Test-Value 'whenCreated used for empty LastLogonDate' $byName['M-NOLOGON-NEW'].DaysSinceLogon 3
Test-Value 'config success IDs' (@($cfg.GpoSuccessEventIds) -join ',') '8000,8004,8006'
Test-Value 'periodic 8006 counts as success' $byName['M-OK'].LastGpoSuccess.Length 16
Test-Value 'manual 8004 counts as success' $byName['M-SKEW-WARN'].Status 'OK'
Test-Value 'startup 8000 counts as success' $byName['M-NOLOGON-NEW'].Status 'OK'
Test-Value 'other event ID is no success' $byName['M-GPO-OTHER-ID'].LastGpoSuccess ''
Test-Value 'nltest ok gives True' $byName['M-OK'].SecureChannel 'True'
Test-Value 'nltest ok shows the DC' $byName['M-OK'].Details.Contains('Secure channel DC: DC01.mock.invalid') $true
Test-Value 'nltest non-zero code gives False' $byName['M-SECURE-BROKEN'].SecureChannel 'False'
Test-Value 'nltest localized output gives True' $byName['M-NLTEST-BG'].SecureChannel 'True'
Test-Value 'nltest not run gives Error' $byName['M-NLTEST-NORUN'].SecureChannel 'Error'
Test-Value 'nltest unreadable gives Error' $byName['M-NLTEST-UNREADABLE'].SecureChannel 'Error'
Test-Value 'nltest exit code without status gives Error' $byName['M-NLTEST-EXIT'].SecureChannel 'Error'
Test-Value 'nltest 0x51f is no broken trust' "$($byName['M-NLTEST-NODC'].Status)|$($byName['M-NLTEST-NODC'].SecureChannel)" 'GPO_STALE|Error'
Test-Value 'config broken codes' (@($cfg.SecureChannelBrokenCodes | ForEach-Object { '0x{0:x}' -f $_ }) -join ',') '0x6fb,0x6fc,0x6fd,0x5'

# --- Bug 5: shared IP and duplicate SPN ---------------------------------------------
Test-Value 'shared IP proof skips PTR' $byName['M-DUPIP-STALE'].Details.Contains('PTR') $false
Test-Value 'stale DNS with old password skips PTR' $byName['M-DUPIP-OLDPWD'].Details.Contains('PTR') $false
Test-Value 'stale DNS with old password is not online' ($byName['M-DUPIP-OLDPWD'].Status -ne 'NO_AD_CONTACT_ONLINE') $true
Test-Value 'shared IP without proof keeps status' "$($byName['M-DUPIP-A'].Status)|$($byName['M-DUPIP-B'].Status)" 'ACCESS_ERROR|ACCESS_ERROR'
Test-Value 'shared IP with two A records is no proof' $byName['M-DUPIP-MULTI'].Status 'ACCESS_ERROR'
Test-Value 'shared IP owner note only on proof' $byName['M-DUPIP-MULTI-OWNER'].Details.Contains('also in DNS') $false
Test-Value 'SPN only HOST and HTTP classes' $byName['M-SPN-A'].Details.Contains('restrictedkrbhost') $false
Test-Value 'SPN without duplicate has no note' $byName['M-STALE'].Details.Contains('SPN') $false

# --- Log: remote error summary ------------------------------------------------------
$logFile = @(Get-ChildItem -LiteralPath $logs -Filter '*.log' | Where-Object { $logsBefore -notcontains $_.FullName })
Test-Value 'one new log' $logFile.Count 1
if ($logFile.Count -eq 1) {
    $logText = Get-Content -LiteralPath $logFile[0].FullName -Raw -Encoding UTF8
    Test-Value 'log error totals' $logText.Contains('Remote errors: 23 failed machines, 9 distinct errors. First 5 by time:') $true
    Test-Value 'log groups 0x80090322 of seven machines' ($logText -match 'Remote error 5: 7 machines, .*first m-dupip-stale\.mock\.invalid: .*errorcode 0x80090322') $true
    Test-Value 'log shared IPs' $logText.Contains('DNS: 5 IPv4 addresses are in the A records of more than one name, e.g. 10.0.0.40 (') $true
    Test-Value 'log shared IP proof count' $logText.Contains('Shared IP check: 2 connection failures matched to the machine that owns the address (1 of them with an old password, now NO_AD_CONTACT_OFFLINE).') $true
    Test-Value 'log duplicate SPNs' $logText.Contains('AD: 2 SPNs are on more than one computer object, e.g. host/m-ok.mock.invalid (') $true
    Test-Value 'log error 1 is the first by order' ($logText -match 'Remote error 1: 2 machines, time unknown, first m-adc-online-1\.mock\.invalid: The trust relationship') $true
    Test-Value 'log groups the same text' ($logText -match 'Remote error 2: 4 machines, .*first m-access\.mock\.invalid: Connecting to remote server failed: Access is denied\.') $true
    Test-Value 'log groups text with the machine name' ($logText -match 'Remote error 4: 4 machines, .*Connecting to remote server <target> failed with the following error message : WinRM cannot') $true
}

$rank = @{}
$position = 0
foreach ($status in @($cfg.StatusOrder)) { $rank[$status] = $position++ }
$sorted = $true
for ($i = 1; $i -lt $rows.Count; $i++) {
    if ($rank[$rows[$i].Status] -lt $rank[$rows[$i - 1].Status]) { $sorted = $false }
}
Test-Value 'rows are sorted by severity' $sorted $true

# --- Action report -----------------------------------------------------------------
$actionsPath = Join-Path $project 'actions.json'
$actionBytes = [System.IO.File]::ReadAllBytes($actionsPath)
Test-Value 'actions.json has a UTF-8 BOM' (($actionBytes[0] -eq 0xEF) -and ($actionBytes[1] -eq 0xBB) -and ($actionBytes[2] -eq 0xBF)) $true
$actionsJson = [System.IO.File]::ReadAllText($actionsPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
# 2.1.0: every text has one value per language; this run is in Bulgarian (config-bg.tmp.psd1).
$actionsEn = [System.IO.File]::ReadAllText($actionsPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
foreach ($section in 'labels', 'reasons', 'verify', 'evidence', 'statuses', 'actions') {
    foreach ($property in @($actionsJson.$section.PSObject.Properties)) { $property.Value = [string]$property.Value.bg }
    foreach ($property in @($actionsEn.$section.PSObject.Properties)) { $property.Value = [string]$property.Value.en }
}
$labels = $actionsJson.labels
# 2.0.2: labels take {Key} of config too, as the script fills them.
foreach ($property in @($labels.PSObject.Properties)) {
    foreach ($m in [regex]::Matches([string]$property.Value, '\{([A-Za-z]+)\}')) {
        if ($cfg.ContainsKey($m.Groups[1].Value)) { $property.Value = ([string]$property.Value).Replace($m.Value, [string]$cfg[$m.Groups[1].Value]) }
    }
}
$actionRows = @(Import-Csv -LiteralPath $actionCsvFile[0].FullName)
$actionStatuses = @($cfg.ActionStatuses)
$expectedAction = @($rows | Where-Object { $actionStatuses -contains $_.Status })
Test-Value 'Action CSV columns' ((Get-Content -LiteralPath $actionCsvFile[0].FullName -TotalCount 1 -Encoding UTF8)) '"Status","Name","IP","OU","Confidence","Evidence","LastBoot","UptimeDays","Reason","Action","New","Verify","VerifyHint"'
Test-Value 'Action CSV has a UTF-8 BOM' ([System.IO.File]::ReadAllBytes($actionCsvFile[0].FullName)[0] -eq 0xEF) $true
# 2.0.0 stage 3: machines kept out of Cleanup as used are appended, with their own action text.
$keptActionText = $actionsJson.labels.CleanupKeptAction.Replace('{0}', [string]$cfg.CleanupRecentLogonDays)
$keptActionRows = @($actionRows | Where-Object { $_.Action -eq $keptActionText })
$mainActionRows = @($actionRows | Where-Object { $_.Action -ne $keptActionText })
Test-Value 'Action rows are the action statuses plus the kept ones' "$($mainActionRows.Count)|$($actionRows.Count - $keptActionRows.Count)" "$($expectedAction.Count)|$($expectedAction.Count)"
Test-Value 'Action has no other status, except kept DEAD or offline' (@($mainActionRows | Where-Object { $actionStatuses -notcontains $_.Status }).Count) 0
Test-Value 'Action kept rows are DEAD or offline and last' ((@($keptActionRows | Where-Object { @('DEAD', 'NO_AD_CONTACT_OFFLINE') -notcontains $_.Status }).Count -eq 0) -and ((($actionRows | ForEach-Object { if ($_.Action -eq $keptActionText) { 'K' } else { 'A' } }) -join '') -notmatch 'KA')) $true
# Sections: Confirmed rows first, then Likely and Unverified, each in report order.
$expectedOrder = @($expectedAction | Where-Object { $_.Confidence -eq 'Confirmed' }) + @($expectedAction | Where-Object { $_.Confidence -ne 'Confirmed' })
Test-Value 'Action keeps the report order in each section' (($mainActionRows | ForEach-Object { $_.Name }) -join ',') (($expectedOrder | ForEach-Object { $_.Name }) -join ',')
foreach ($status in $actionStatuses) {
    $sample = @($actionRows | Where-Object { $_.Status -eq $status })
    Test-Value "Action covers $status" ($sample.Count -gt 0) $true
    if ($sample.Count -eq 0) { continue }
    Test-Value "Action text for $status has no placeholder" (($sample[0].Action.Length -gt 20) -and ($sample[0].Action -notmatch '\{[A-Za-z]+\}')) $true
}
$byAction = @{}
foreach ($row in $actionRows) { $byAction[$row.Name] = $row }
Test-Value 'Action PwdDays from config' $byAction['M-ADC-ONLINE-1'].Action.Contains(" $($cfg.PwdDays) ") $true
Test-Value 'Action DNS_MISMATCH text' $byAction['M-DUPIP-STALE'].Action $actionsJson.actions.DNS_MISMATCH
Test-Value 'Action LAPS note' $byAction['M-SECURE-BROKEN'].Action.Contains('LAPS') $true
Test-Value 'Action TIME_SKEW threshold' $byAction[@($actionRows | Where-Object { $_.Status -eq 'TIME_SKEW' })[0].Name].Action.Contains(" $($cfg.TimeOffsetFailSec) ") $true
Test-Value 'Action Reason secure channel label' $byAction['M-SECURE-BROKEN'].Reason.StartsWith($actionsJson.reasons.SecureChannelBroken.Replace('{0}', '0x6fb').Replace('{1}', '1').Replace('{2}', '')) $true
Test-Value 'Action Reason drops the secure channel DC note' (@($actionRows | Where-Object { $_.Reason -match 'Secure channel DC:' }).Count) 0
Test-Value 'Action Reason for GPO_ERROR has the errors' $byAction['M-ERR-AFTER'].Reason.Contains($byName['M-ERR-AFTER'].GpoErrors) $true
$staleDate = [datetime]::ParseExact($byName['M-STALE'].LastGpoSuccess, 'yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture).ToString('dd.MM.yyyy HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
Test-Value 'Action Reason for GPO_STALE has the last success as dd.MM.yyyy' $byAction['M-STALE'].Reason.StartsWith($actionsJson.reasons.LastGpoSuccess.Replace('{0}', $staleDate)) $true
Test-Value 'Action Reason without a success' $byAction['M-GPO-OTHER-ID'].Reason $actionsJson.reasons.NoGpoSuccess

# --- 1.3.2: GPO runs, codes, RPC log, services, broken trust ------------------------------
$r132 = $actionsJson.reasons
Test-Value 'PC-010 is not in the action report' $byAction.ContainsKey('PC-010') $false
Test-Value 'PC-010 has no GPO errors' $byName['PC-010'].GpoErrors ''
Test-Value 'PC-010 older errors are not counted twice' $byName['PC-010'].Details.Contains('Older GroupPolicy errors') $false
Test-Value 'PC-012 has no GPO errors' $byName['PC-012'].GpoErrors ''
$old2211 = [datetime]::ParseExact($byName['PC-011'].LastGpoSuccess, 'yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
Test-Value 'PC-011 last success is the old real run, not the empty one (1150 h, +-1 for the clock change)' ([math]::Abs(((Get-Date) - $old2211).TotalHours - 1150) -le 1.1) $true
Test-Value 'PC-011 GPO errors start with the empty run' $byName['PC-011'].GpoErrors.StartsWith('8004 empty run [7326 0x54B]') $true
Test-Value 'PC-011 reason says the run was empty' $byAction['PC-011'].Reason.Contains(($r132.GpoEmptyCycle -split '\{')[0]) $true
Test-Value 'PC-011 state DC in Details' $byName['PC-011'].Details.Contains('GPO state DC: DC02') $true
Test-Value 'PC-011 state DC not in Reason' $byAction['PC-011'].Reason.Contains('DC02') $false
Test-Value 'M-GPO-EMPTY-LAST reason has the empty run' $byAction['M-GPO-EMPTY-LAST'].Reason.Contains('8006 ' + $actionsJson.reasons.GpoEmptyRun + ' [7017 0x54B]') $true
Test-Value 'M-GPO-7016 reason has the code, not Completed' "$($byAction['M-GPO-7016'].Reason.Contains('7016 x1 [0x5]'))|$($byAction['M-GPO-7016'].Reason.Contains('Completed'))" 'True|False'
Test-Value 'M-GPO-BOOT is not in the action report' $byAction.ContainsKey('M-GPO-BOOT') $false
Test-Value 'PC-013 is not ACCESS_ERROR' $byName['PC-013'].Status 'OK'
Test-Value 'M-NOWINRM-NOSVC reason label' $byAction['M-NOWINRM-NOSVC'].Reason.Contains($r132.RpcServiceDenied.Replace('{0}', '135, 445')) $true
Test-Value 'M-KRB-PRINCIPAL-SELF reason: broken trust' "$($byAction['M-KRB-PRINCIPAL-SELF'].Reason.Contains($r132.BrokenTrustSelf))|$($byAction['M-KRB-PRINCIPAL-SELF'].Reason.Contains($r132.'0x80090322'))" 'True|False'

# --- 1.1.0: Reason labels by error code, DNS_MISMATCH proof, shared IP note -------------
$reasons = $actionsJson.reasons
function Expand-Cfg([string]$Text) {
    foreach ($m in [regex]::Matches($Text, '\{([A-Za-z]+)\}')) { $Text = $Text.Replace($m.Value, [string]$cfg[$m.Groups[1].Value]) }
    $Text
}
# 1.3.1: every failure got a second try; without an RPC/SMB result in the mock, Reason says so.
Test-Value 'Reason ErrorCode 5' $byAction['M-ACCESS'].Reason ($reasons.'5' + '; ' + $reasons.WinRmRetryFailed + '; ' + $reasons.RpcNoResult)
Test-Value 'Reason ErrorCode -2144108250 after the second try' $byAction['M-WINRM-1'].Reason ((Expand-Cfg $reasons.WinRmNoAnswer) + '; ' + $reasons.RpcNoResult)
Test-Value 'Reason no answer has the retry limit' $byAction['M-WINRM-1'].Reason.Contains(" $($cfg.RetryOpenTimeoutSec) ") $true
Test-Value 'Reason timeout after the second try' $byAction['M-TIMEOUT'].Reason ((Expand-Cfg $reasons.WinRmRetryTimeout) + '; ' + $reasons.RpcService.Replace('{0}', 'Running, Automatic').Replace('{1}', '135, 445'))
Test-Value 'Reason timeout has the config value' $byAction['M-TIMEOUT'].Reason.Contains(" $($cfg.RetryMachineTimeoutSec) ") $true
Test-Value 'Reason NO_WINRM, service runs' $byAction['M-NOWINRM-SVC'].Reason ((Expand-Cfg $reasons.NoWinRm) + '; ' + $reasons.RpcService.Replace('{0}', 'Running, Automatic').Replace('{1}', '445'))
Test-Value 'Reason NO_WINRM, nothing answers' $byAction['M-NOWINRM-DARK'].Reason ((Expand-Cfg $reasons.NoWinRm) + '; ' + (Expand-Cfg $reasons.RpcNone))
Test-Value 'Reason NO_WINRM has the second port limit' $byAction['M-NOWINRM-DARK'].Reason.Contains(" $($cfg.PortRetryTimeoutMs) ") $true
Test-Value 'Reason service stopped' $byAction['M-RETRY-STOPPED'].Reason ($reasons.'5' + '; ' + $reasons.WinRmRetryFailed + '; ' + $reasons.RpcService.Replace('{0}', 'Stopped, Disabled').Replace('{1}', '135, 445'))
Test-Value 'Reason second try cut by the stage limit' $byAction['M-RETRY-STAGE'].Reason ((Expand-Cfg $reasons.WinRmRetryNotRun) + '; ' + $reasons.RpcServiceUnread.Replace('{0}', '445').Replace('{1}', '?'))
Test-Value 'rescued by the second try is not in the action report' $byAction.ContainsKey('M-WINRM-SLOW') $false
$registryDate = [datetime]::ParseExact($byName['M-GPO-REGISTRY'].LastGpoSuccess, 'yyyy-MM-dd HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)
Test-Value 'GPO registry date is 9 days back' ([math]::Round(((Get-Date) - $registryDate).TotalHours)) 216
Test-Value 'Reason GPO_STALE from the registry' $byAction['M-GPO-REGISTRY'].Reason ($reasons.LastGpoSuccess.Replace('{0}', $registryDate.ToString('dd.MM.yyyy HH:mm', [System.Globalization.CultureInfo]::InvariantCulture)) + '; ' + $reasons.GpoRegistry)
Test-Value 'Reason GPO registry failed run' $byAction['M-GPO-REGISTRY-FAIL'].Reason ($reasons.GpoRegistryFailed.Replace('{0}', '0x54b') + '; ' + $reasons.NoGpoSuccess)
Test-Value 'GPO registry failed run has no date' $byName['M-GPO-REGISTRY-FAIL'].LastGpoSuccess ''
Test-Value 'Reason without a label: a code label, not the English text' (($byAction['M-WINRM-2'].Reason -notmatch 'WinRM cannot complete the operation') -and ($byName['M-WINRM-2'].Details -match 'WinRM cannot complete the operation')) $true
$noteA = $reasons.SharedIpNote.Replace('{0}', '10.0.0.41').Replace('{1}', 'M-DUPIP-B')
Test-Value 'Reason 0x80090322 label and shared IP note' $byAction['M-DUPIP-A'].Reason ($reasons.'0x80090322' + '; ' + $reasons.WinRmNoRetry + '; ' + $noteA + '; ' + $reasons.RpcNoResult)
Test-Value 'Reason has no English WinRM text for 0x80090322' (@($actionRows | Where-Object { $_.Reason -match 'errorcode 0x80090322' }).Count) 0
Test-Value 'Details keeps the error text with its code first' $byName['M-DUPIP-A'].Details.StartsWith('[0x80090322] Connecting to remote server m-dupip-a.mock.invalid failed') $true
Test-Value 'Details shows the transport code' $byName['M-WINRM-1'].Details.StartsWith('WinRM did not answer within 120 sec on the second try: [-2144108250] Connecting to remote server') $true
$proof = [regex]::Match($byName['M-DUPIP-STALE'].Details, 'IP (\S+) answers as (\S+), which')
Test-Value 'Reason DNS_MISMATCH is the shared IP proof only' $byAction['M-DUPIP-STALE'].Reason $reasons.SharedIpProof.Replace('{0}', $proof.Groups[1].Value).Replace('{1}', $proof.Groups[2].Value)
$answers = [regex]::Match($byName['M-MISMATCH-HOST'].Details, 'Answers as (\S+)')
Test-Value 'Reason DNS_MISMATCH host answers as' $byAction['M-MISMATCH-HOST'].Reason $reasons.AnswersAs.Replace('{0}', $answers.Groups[1].Value)
$ptr = [regex]::Match($byName['M-MISMATCH-PTR'].Details, 'PTR points to (\S+)')
Test-Value 'Reason DNS_MISMATCH PTR' $byAction['M-MISMATCH-PTR'].Reason $reasons.PtrPoints.Replace('{0}', $ptr.Groups[1].Value)
Test-Value 'Reason DNS_MISMATCH has no WinRM error' (@($actionRows | Where-Object { $_.Status -eq 'DNS_MISMATCH' -and $_.Reason -match 'Connecting|Access is denied' }).Count) 0

# --- 1.1.1: every part of Reason in Bulgarian, readable durations, dd.MM.yyyy dates -----
$english = 'Machine password|days old|no PTR record|responds to ping|no ping|Last GPO success|woke up|started \d|min ago|GroupPolicy log|Clock offset|Secure channel|stale DNS|timeout|No successful|LastLogonDate is|PasswordLastSet is|network check|GPO warnings|older GPO errors|also has'
$englishRows = @($actionRows | Where-Object { $_.Reason -cmatch $english } | ForEach-Object { $_.Name + ': ' + $_.Reason })
Test-Value 'Reason has no English part' ($englishRows -join ' | ') ''
Test-Value 'Reason has no yyyy-MM-dd date' (@($actionRows | Where-Object { $_.Reason -match '\d{4}-\d{2}-\d{2}' }).Count) 0
Test-Value 'Reason awake long: 300 min as hours' $byAction['M-GPO-AWAKE-LONG'].Reason.EndsWith($reasons.WokeUp.Replace('{0}', $reasons.DurationHours.Replace('{0}', '5').Replace('{1}', '0'))) $true
# 2.0.1: the machine password age from config (resolved), no fixed numbers of one domain.
Test-Value 'NO_AD_CONTACT_ONLINE action has the machine password age' ($byAction['M-SECURE-OLDPWD'].Action.Contains(' ' + $cfg.MachinePasswordAgeDays + ' ') -and ($byAction['M-SECURE-OLDPWD'].Action -notmatch 'MaximumPasswordAge 30|180 ')) $true
# --- 1.1.0: GPO grace after start or wake, excluded names ------------------------------
Test-Value 'config GpoGraceMinutes' $cfg.GpoGraceMinutes 120
Test-Value 'just woke is not in the action report' $byAction.ContainsKey('M-GPO-JUSTWOKE') $false
Test-Value 'awake long is still GPO_STALE in the action report' $byAction['M-GPO-AWAKE-LONG'].Status 'GPO_STALE'
Test-Value 'config ExcludedNames' (@($cfg.ExcludedNames) -join ',') 'vcsa-*'
Test-Value 'Action Reason neutralizes formulas' (@($actionRows | Where-Object { $_.Reason -match '^[=+@]' }).Count) 0
Test-Value 'Action New is empty in mock mode' (@($actionRows | Where-Object { $_.New }).Count) 0
$actionHtml = Get-Content -LiteralPath $actionHtmlFile[0].FullName -Raw -Encoding UTF8
Test-Value 'Action HTML title' $actionHtml.Contains('<h1>' + [System.Net.WebUtility]::HtmlEncode($labels.ReportTitle + ': ' + $labels.ActionTitle) + '</h1>') $true
Test-Value 'Action HTML: one compact line per machine' ([regex]::Matches($actionHtml, '<details class="m">').Count) $actionRows.Count
$rawAction = $byAction['M-SECURE-BROKEN'].Action
Test-Value 'Action HTML encodes the action text' ($rawAction.Contains('<') -and $actionHtml.Contains([System.Net.WebUtility]::HtmlEncode($rawAction)) -and (-not $actionHtml.Contains($rawAction))) $true
Test-Value 'Action HTML has exactly one script (the copy button)' ([regex]::Matches($actionHtml, '<script').Count) 1
$scriptText = [regex]::Match($actionHtml, '<script>(.*?)</script>', 'Singleline').Groups[1].Value
Test-Value 'Action HTML script is static: no machine name inside' (@($actionRows | Where-Object { $scriptText.Contains([string]$_.Name) }).Count) 0
Test-Value 'Action HTML script has no external source or inline handler' (($actionHtml -match '<script[^>]+src') -or ($actionHtml -match '\son[a-z]+=')) $false
Test-Value 'Action HTML shows the version' ($actionHtml -match ('<p class="meta">[^<]* ' + [regex]::Escape($versionText) + '</p>')) $true


# --- 1.2.0: Confidence, VerifiedBy, RDP, GPO DC, action sections, DC check ----------------
Test-Value 'every row has a confidence' (@($rows | Where-Object { @('Confirmed', 'Likely', 'Unverified') -notcontains $_.Confidence }).Count) 0
Test-Value 'NO_AD_CONTACT_ONLINE only with the identity confirmed' (@($rows | Where-Object { $_.Status -eq 'NO_AD_CONTACT_ONLINE' -and @('WinRM', 'RDP') -notcontains $_.VerifiedBy }).Count) 0
Test-Value 'VerifiedBy is WinRM, RDP or the none label from actions.json' (@($rows | Where-Object { @('WinRM', 'RDP', $labels.VerifiedNone) -notcontains $_.VerifiedBy }).Count) 0
Test-Value 'Confidence is one of three levels' (@($rows | Where-Object { @('Confirmed', 'Likely', 'Unverified') -cnotcontains $_.Confidence }).Count) 0
Test-Value 'every row has Evidence' (@($rows | Where-Object { -not $_.Evidence }).Count) 0
Test-Value 'Evidence has no English words' (@($rows | Where-Object { $_.Evidence -match '\b(but|and|the|runs|password|logon|answers|registry|machine|address|days|record|fails)\b' }).Count) 0
Test-Value 'Unverified with a contradiction says it after the but word' (@($rows | Where-Object { $_.Status -eq 'SECURE_CHANNEL_BROKEN' -and $_.Confidence -eq 'Unverified' -and -not $_.Evidence.Contains($actionsJson.evidence.EvBut) }).Count) 0
Test-Value 'PC-009 skips PTR after RDP proof' $byName['PC-009'].Details.Contains('PTR') $false
Test-Value 'RDP note stays out of Reason' (@($actionRows | Where-Object { $_.Reason -match 'RDP on IP|no answer on port|RDP check returned' }).Count) 0
Test-Value 'Reason RDP confirms PC-008' $byAction['PC-008'].Reason.Contains($reasons.RdpSelf.Replace('{0}', '10.20.9.21')) $true
Test-Value 'Reason RDP other is the proof' $byAction['M-RDP-OTHER'].Reason $reasons.RdpOther.Replace('{0}', '10.0.0.62').Replace('{1}', 'm-someone')
Test-Value 'Reason unverified starts with the doubt' $byAction['M-ADC-ONLINE-1'].Reason.StartsWith($reasons.Unconfirmed.Replace('{0}', '10.0.0.3')) $true
Test-Value 'GPO DC empty without data' $byName['M-ACCESS'].GpoDC ''
$flags = ($actionRows | ForEach-Object { if ($_.Confidence -eq 'Confirmed') { 'C' } else { 'x' } }) -join ''
Test-Value 'Action Confirmed rows come first' ($flags -match 'xC') $false
Test-Value 'Action has both sections' (($flags -match 'C') -and ($flags -match 'x')) $true
$confirmedActions = @($actionRows | Where-Object { $_.Confidence -eq 'Confirmed' }).Count
# --- 2.0.0 stage 2: Action HTML per status, one read-only check per group ------------------
# 2.0.2: the groups are per status, once for the servers and once for the workstations.
$groupKey = { param($r) $(if ([string]$byName[[string]$r.Name].OS -match 'Server') { 'srv|' } else { 'ws|' }) + [string]$r.Status }
$statusList = @($actionRows | ForEach-Object { & $groupKey $_ } | Sort-Object -Unique)
Test-Value 'Action HTML: one block per status and kind' ([regex]::Matches($actionHtml, '<details class="vgroup" id="(srv|ws)-st-[A-Z_]+" open>').Count) $statusList.Count
Test-Value 'Action HTML: one command per status and kind' ([regex]::Matches($actionHtml, '<pre id="verify-(srv|ws)-\d+">').Count) $statusList.Count
Test-Value 'Action HTML: one copy button per command' ([regex]::Matches($actionHtml, '<button type="button" class="copy"').Count) $statusList.Count
Test-Value 'Action HTML: what to do once per status and kind' ([regex]::Matches($actionHtml, [regex]::Escape('<h3>' + $labels.VerifyWhatToDo + '</h3>')).Count) $statusList.Count
$unverifiedStatuses = @($actionRows | Where-Object { $_.Confidence -eq 'Unverified' } | ForEach-Object { & $groupKey $_ } | Sort-Object -Unique)
Test-Value 'Action HTML: the Unverified warning once per group with Unverified' ([regex]::Matches($actionHtml, [regex]::Escape('<p class="lwarn">' + [System.Net.WebUtility]::HtmlEncode($labels.VerifyWarnUnverified) + '</p>')).Count) $unverifiedStatuses.Count
$dnsRow = @($actionRows | Where-Object { $_.Status -eq 'DNS_MISMATCH' })[0]
Test-Value 'Action HTML: DNS_MISMATCH shows its proof on the line' $actionHtml.Contains('<span class="inline">' + [System.Net.WebUtility]::HtmlEncode($dnsRow.Reason) + '</span></summary>') $true
$secBlock = $actionHtml.Substring($actionHtml.IndexOf('<b>SECURE_CHANNEL_BROKEN</b>'))
$secEnd = $secBlock.IndexOf('<details class="vgroup"')
if ($secEnd -gt 0) { $secBlock = $secBlock.Substring(0, $secEnd) }
$secNames = @($actionRows | Where-Object { $_.Status -eq 'SECURE_CHANNEL_BROKEN' } | ForEach-Object { "'" + $_.Name + "'" })
Test-Value 'Action HTML: the SCB command lists every SCB machine in one array' $secBlock.Contains('$names = ' + [System.Net.WebUtility]::HtmlEncode(($secNames -join ','))) $true
Test-Value 'Action HTML: the SCB command is nltest /sc_query with Format-Table' ($secBlock.Contains('nltest /sc_query:mock.invalid') -and $secBlock.Contains('Select-Object PSComputerName, Result | Format-Table')) $true
Test-Value 'Action HTML: levels in order Confirmed, Likely, Unverified' (($secBlock.IndexOf('level confirmed') -lt $secBlock.IndexOf('level likely')) -or ($secBlock.IndexOf('level likely') -lt 0)) $true
$forbidden = 'Set-|Remove-|Repair|Reset-|Restart-|Stop-|Start-|Enable-|Disable-|New-Item|New-ItemProperty|Rename-|Clear-|/sc_verify|/sc_reset|gpupdate|/resync|Invoke-WmiMethod|Invoke-CimMethod|Unregister-|Register-'
$pres = @([regex]::Matches($actionHtml, '<pre id="verify-\d+">(.*?)</pre>', 'Singleline') | ForEach-Object { [System.Net.WebUtility]::HtmlDecode($_.Groups[1].Value) })
Test-Value 'Action HTML: every group command is read-only' (@($pres | Where-Object { $_ -match $forbidden }).Count) 0
Test-Value 'Action CSV: every Verify is read-only' (@($actionRows | Where-Object { $_.Verify -match $forbidden }).Count) 0
Test-Value 'Action CSV: every row has a Verify and a hint' (@($actionRows | Where-Object { (-not $_.Verify) -or (-not $_.VerifyHint) }).Count) 0
Test-Value 'CSV: OK rows have no Verify' (@($rows | Where-Object { $_.Status -eq 'OK' -and $_.Verify }).Count) 0
Test-Value 'Action CSV: Verify names only its own machine' (@($actionRows | Where-Object { -not $_.Verify.StartsWith("`$names = '" + $_.Name + "';") }).Count) 0
# Verify_<stamp>.ps1
$vBytes = [System.IO.File]::ReadAllBytes($verifyFile[0].FullName)
Test-Value 'Verify script has a UTF-8 BOM' (($vBytes[0] -eq 0xEF) -and ($vBytes[1] -eq 0xBB) -and ($vBytes[2] -eq 0xBF)) $true
$vText = [System.IO.File]::ReadAllText($verifyFile[0].FullName, [System.Text.Encoding]::UTF8)
$vErrors = $null
[void][System.Management.Automation.Language.Parser]::ParseInput($vText, [ref]$null, [ref]$vErrors)
Test-Value 'Verify script parses' @($vErrors).Count 0
Test-Value 'Verify script is read-only' ($vText -match $forbidden) $false
Test-Value 'Verify script writes the CSV with the same stamp' $vText.Contains("Join-Path `$PSScriptRoot '" + $verifyFile[0].BaseName + ".csv'") $true
$toVerify = @($actionRows | Where-Object { $_.Confidence -ne 'Confirmed' } | ForEach-Object { [string]$_.Name })
Test-Value 'Verify script has every Likely and Unverified machine' (@($toVerify | Where-Object { -not $vText.Contains("'" + $_ + "'") }).Count) 0
$confirmedOnly = @($actionRows | Where-Object { $_.Confidence -eq 'Confirmed' } | ForEach-Object { [string]$_.Name })
$cleanupNameSet = @(Import-Csv -LiteralPath $cleanupFile[0].FullName | ForEach-Object { [string]$_.Name })
Test-Value 'Verify script has no Confirmed machine (unless a Cleanup candidate)' (@($confirmedOnly | Where-Object { ($cleanupNameSet -notcontains $_) -and $vText.Contains("'" + $_ + "'") }).Count) 0
$cleanupLine = [regex]::Match($vText, "(?m)^    @\{ Status = 'CLEANUP'; Kind = 'Cleanup'; Names = @\((.*)\) \}").Groups[1].Value
Test-Value 'Verify script: one CLEANUP group with every Cleanup candidate' ((@([regex]::Matches($cleanupLine, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value }) -join ',') -eq ($cleanupNameSet -join ',')) $true
Test-Value 'Verify script: CLEANUP checks every DC, DNS, ping, RDP and SMB' ($vText.Contains("'Cleanup' {") -and $vText.Contains('SendPingAsync') -and $vText.Contains('@($RdpPort, $SmbPort)') -and $vText.Contains('foreach ($dc in $dcs)') -and $vText.Contains('LastLogonTimestamp')) $true
Test-Value 'Verify script: CLEANUP limit from config' $vText.Contains('$CleanupLogonDays = ' + $cfg.CleanupRecentLogonDays) $true
Test-Value 'Verify script: one group line per status with Likely or Unverified, plus CLEANUP' ([regex]::Matches($vText, "(?m)^    @\{ Status = '").Count) (1 + @($actionRows | Where-Object { $_.Confidence -ne 'Confirmed' } | ForEach-Object { [string]$_.Status } | Sort-Object -Unique).Count)
Test-Value 'Verify script uses the result words from actions.json' $vText.Contains("`$Confirms = '" + $labels.VerifyConfirms + "'; `$Refutes = '" + $labels.VerifyRefutes + "'; `$NoAnswer = '" + $labels.VerifyNoAnswer + "'") $true
Test-Value 'Verify script reads the log with -LogName, not FilterHashtable' (($vText -notmatch 'FilterHashtable') -and $vText.Contains('Get-WinEvent -LogName $GpoLog')) $true
Test-Value 'Verify script is throttled' $vText.Contains('-ThrottleLimit $Throttle') $true
Test-Value 'Action HTML names the Verify script' $actionHtml.Contains($verifyFile[0].Name) $true
$actionTitleAt = $consoleText.IndexOf('=== ' + $labels.ActionTitle + ': ' + $confirmedActions + ' ')
$checkTitleAt = $consoleText.IndexOf('=== ' + $labels.CheckTitle + ': ' + ($actionRows.Count - $confirmedActions) + ' ')
Test-Value 'console has both sections in order' (($actionTitleAt -ge 0) -and ($checkTitleAt -gt $actionTitleAt)) $true
if ($logFile.Count -eq 1) {
    Test-Value 'log RDP counts' $logText.Contains('RDP check: 30 checked, 5 confirmed as themselves, 3 answered as another machine, 0 partly, 22 without a name; 3 statuses changed.') $true
    Test-Value 'log RDP of DEAD' $logText.Contains('RDP check of DEAD that answer on the network: 3 checked, 1 confirmed as themselves, 1 of them now NO_AD_CONTACT_ONLINE.') $true
    Test-Value 'workstation with long uptime has no note' $byName['M-OK'].Details.Contains('No restart') $false
    Test-Value 'server uptime note in Reason only with a label' (@($rows | Where-Object { $_.Details -match 'No restart for' } | ForEach-Object { $_.Name }) -join ',') 'M-SRV-UPTIME,M-SRV-UPTIME-B'
    Test-Value 'config UptimeWarnDays' $cfg.UptimeWarnDays 35
    Test-Value 'log uptime header' $logText.Contains('Uptime: 3 servers with a boot time, 2 over UptimeWarnDays (35). Top 3:') $true
    Test-Value 'log uptime first' ($logText -match '\[WARN\] Uptime 1: M-SRV-UPTIME, 500 days, last boot \d{2}\.\d{2}\.\d{4} \d{2}:\d{2}') $true
    Test-Value 'log uptime second' ($logText -match '\[WARN\] Uptime 2: M-SRV-UPTIME-B, 100 days, last boot ') $true
    Test-Value 'log uptime third' ($logText -match '\[INFO\] Uptime 3: M-SRV-FRESH, 2 days, last boot ') $true
    Test-Value 'log DC uptime over the limit' ($logText -match '\[WARN\] DC check: dc01: last boot \d{2}\.\d{2}\.\d{4} \d{2}:\d{2}, uptime 500 days, over UptimeWarnDays \(35\): updates are probably missing\.') $true
    Test-Value 'log tombstoneLifetime not set' $logText.Contains('[WARN] DC check: tombstoneLifetime is not set, so 60 days (legacy default); DCs offline longer than that must not be reconnected.') $true
    Test-Value 'log DC uptime fine' ($logText -match '\[INFO\] DC check: dc03: last boot \d{2}\.\d{2}\.\d{4} \d{2}:\d{2}, uptime 5 days\.') $true
    Test-Value 'log DC uptime not for a DC without remote access' ($logText -match 'dc02: last boot') $false
    Test-Value 'log RDP another machine breakdown'($logText -match 'RDP another machine, 3 in all: status before [A-Z_ ,0-9]*DEAD 1[A-Z_ ,0-9]*; 2 changed \([^)]*\); 1 DEAD keep DEAD; \d+ on an IP that is in DNS for another name too\.') $true
    Test-Value 'log script machine' $logText.Contains('Script machine: M-SCRIPTHOST, IPv4 10.0.0.250. It is not checked') $true
    Test-Value 'log script machine skipped' $logText.Contains('Skipped M-SCRIPTHOST: this is the machine running the script') $true
    Test-Value 'log script machine address' $logText.Contains('Script machine: 1 objects have only addresses of this machine in DNS: stale DNS records, no remote or RDP check.') $true
    Test-Value 'log second port try'$logText.Contains('Network: 5 machines answered ping but not TCP 5985 within 3000 ms; second try with 10000 ms: 1 answered and go to the remote stage.') $true
    # 1.3.1: second WinRM try and the RPC/SMB check
    # The second WinRM try only (PC-007 has the note of the second port try).
    $retriedRows = @($rows | Where-Object { $_.Details -match 'second WinRM try|on the second try either|the second try did not|on the second try: |answered on the second try \(OpenTimeout' })
    $rpcRows = @($rows | Where-Object { $_.Details -match 'RPC/SMB' })
    Test-Value 'log second WinRM try' $logText.Contains(('Remote retry: {0} machines got a second try (ThrottleLimit 10, OpenTimeout 120 sec), 1 answered on it, {1} failed again.' -f $retriedRows.Count, ($retriedRows.Count - 1))) $true
    Test-Value 'log second WinRM try is not for the Kerberos clock' (@($rows | Where-Object { ($_.Status -eq 'TIME_SKEW') -and ($_.Details -match 'second') }).Count) 0
    Test-Value 'log RPC/SMB check' ($logText -match ('RPC/SMB check: {0} machines, 5 answer on RPC or SMB \(WinRM service read on 3: Running 2, Stopped 1; not read on 2\), 1 answer on neither, {1} without a result\.' -f $rpcRows.Count, ($rpcRows.Count - 6))) $true
    Test-Value 'RPC/SMB not for proven DNS_MISMATCH' (@($rows | Where-Object { ($_.Status -eq 'DNS_MISMATCH') -and ($_.Details -match 'RPC/SMB') }).Count) 0
    $retryLine = [regex]::Match((Get-Content -LiteralPath $htmlFile[0].FullName -Raw -Encoding UTF8), '<p class="retry">([^<]*)</p>').Groups[1].Value
    $retryText = $actionsJson.labels.RetrySummary
    foreach ($pair in @(@(0, $retriedRows.Count), @(1, 1), @(2, 5), @(3, 1), @(4, $rpcRows.Count), @(5, 5), @(6, 3))) { $retryText = $retryText.Replace('{' + $pair[0] + '}', [string]$pair[1]) }
    Test-Value 'HTML second try line' $retryLine ([System.Net.WebUtility]::HtmlEncode($retryText))
    # 2.0.0 stage 4: no raw English (exception text) in Reason. Event log messages after the
    # event ID ("7000 x1: ...") are data from the machine, in its language, and are skipped.
    $englishReasons = @($actionRows | Where-Object { ([regex]::Replace([string]$_.Reason, '\b\d{3,5} x\d+(?: \[[^\]]*\])?: [^|;]*', '')) -cmatch '\b[A-Za-z]{2,}\s+[a-z]{2,}\s+[a-z]{2,}\b' } | ForEach-Object { $_.Name })
    Test-Value 'no raw English in any Reason' ($englishReasons -join ',') ''
    Test-Value 'English check sees the Reasons' (@($actionRows | Where-Object { $_.Reason }).Count -gt 40) $true
    Test-Value 'log DEAD on the network' $logText.Contains('Network: 3 of 15 DEAD answer on the network (or gave no result) and are not cleanup candidates.') $true
    Test-Value 'log secure channel DC' ($logText -match 'Secure channel DC: DC01 \d+, DC02 2; DC not known \d+ \(of \d+ machines with remote data\)\.') $true
    Test-Value 'log confidence demotions' ($logText -match 'Confidence: Confirmed \d+, Likely \d+, Unverified \d+; 3 NO_AD_CONTACT_ONLINE without confirmation are NO_AD_CONTACT_UNVERIFIED\.') $true
    Test-Value 'log DC header' $logText.Contains('DC check: 3 domain controllers, TCP 389, from this machine and from each DC.') $true
    Test-Value 'log DC no remote access' $logText.Contains('DC check: no check from dc02: Connecting to remote server dc02.mock.invalid failed: Access is denied.') $true
    Test-Value 'log DC blocked path' $logText.Contains('DC check: dc03 is closed on port 389 from this machine but open from dc01: the path from this machine is blocked, the DC answers.') $true
    Test-Value 'log DC closed between DCs' $logText.Contains('DC check: dc02: open from this machine; from dc01 open, dc03 CLOSED.') $true
}
# --- Cleanup report ----------------------------------------------------------------
$cleanupRows = @(Import-Csv -LiteralPath $cleanupFile[0].FullName)
# 1.2.0: only machines where nothing answers (no ping, no port, or no DNS record). A missing
# network result counts as an answer: fail closed.
$answers = @{}
foreach ($machine in $expected) {
    $net = $machine.PSObject.Properties['Network']
    if (($null -eq $net) -or ($net.Value.Resolved -and ($net.Value.Ping -or $net.Value.Port))) { $answers[$machine.Name] = $true }
}
# 2.0.0 stage 3, an independent copy of the rules: used (logon under CleanupRecentLogonDays),
# logon after the password was overdue, or a keep word in the description: never in Cleanup.
$keepWords = @(@($cfg.CleanupKeepWords) + @($actionsJson.cleanupKeepWords))
$keptWhy = @{}
foreach ($row in @($rows | Where-Object { (@('DEAD', 'NO_AD_CONTACT_OFFLINE') -contains $_.Status) -and ([int]$_.DaysSincePwdSet -gt $cfg.CleanupDays) })) {
    $logon = [int]$row.DaysSinceLogon
    $pwd = [int]$row.DaysSincePwdSet
    $desc = ''
    $m = @($expected | Where-Object { $_.Name -eq $row.Name })[0]
    if ($m -and $m.PSObject.Properties['Description']) { $desc = [string]$m.Description }
    if ($logon -lt $cfg.CleanupRecentLogonDays) { $keptWhy[$row.Name] = 'InUse' }
    # 2.0.1: only a recent logon, under CleanupRecentLogonDays + LogonSyncDays.
    elseif (($logon -lt ($cfg.CleanupRecentLogonDays + $cfg.LogonSyncDays)) -and (($logon + $cfg.LogonSyncDays) -lt ($pwd - $cfg.PwdDays))) { $keptWhy[$row.Name] = 'Overdue' }
    elseif ($answers.ContainsKey($row.Name)) { $keptWhy[$row.Name] = 'Responds' }
    elseif (@($keepWords | Where-Object { $desc -match ('(?i)(?<![\p{L}\p{N}])' + [regex]::Escape($_).Replace('\ ', '\s+') + '(?![\p{L}\p{N}])') }).Count -gt 0) { $keptWhy[$row.Name] = 'KeepWord' }
}
$allCleanup = @($rows | Where-Object { (@('DEAD', 'NO_AD_CONTACT_OFFLINE') -contains $_.Status) -and ([int]$_.DaysSincePwdSet -gt $cfg.CleanupDays) })
$expectedCleanup = @($allCleanup | Where-Object { -not $keptWhy.ContainsKey($_.Name) })
$keptCount = @{ Responds = 0; InUse = 0; Overdue = 0; KeepWord = 0 }
foreach ($why in $keptWhy.Values) { $keptCount[$why]++ }
Test-Value 'Cleanup CSV columns' ((Get-Content -LiteralPath $cleanupFile[0].FullName -TotalCount 1 -Encoding UTF8)) '"Name","Status","Section","ManualReason","OS","OU","Enabled","LastLogonDate","PwdLastSetDate","DaysSinceLogon","DaysSincePwdSet","IP","Description","Action"'
Test-Value 'Cleanup rows' $cleanupRows.Count $expectedCleanup.Count
Test-Value 'config CleanupDays' $cfg.CleanupDays 90
$byCleanup = @{}
foreach ($row in $cleanupRows) { $byCleanup[$row.Name] = $row }
Test-Value 'Cleanup 90 days is out' $byCleanup.ContainsKey('M-CLEAN-90') $false
$mockDescription = @{}
foreach ($machine in $expected) { if ($machine.PSObject.Properties['Description']) { $mockDescription[$machine.Name] = [string]$machine.Description } }
Test-Value 'Cleanup 91 days is in' "$($byCleanup.ContainsKey('M-CLEAN-91'))|$($byCleanup['M-CLEAN-91'].Description)" "True|$($mockDescription['M-CLEAN-91'])"
Test-Value 'Cleanup DEAD with description' "$($byCleanup['M-DEAD'].Status)|$($byCleanup['M-DEAD'].Description)" "DEAD|'$($mockDescription['M-DEAD'])"
Test-Value 'Cleanup leaves out answering DEAD' "$($byCleanup.ContainsKey('M-DEAD-PING'))|$($byCleanup.ContainsKey('M-DEAD-ALIVE'))" 'False|False'
Test-Value 'Cleanup leaves out at least one answering machine' ($keptCount.Responds -gt 0) $true
Test-Value 'Cleanup kept: each rule is used by the mock' (($keptCount.InUse -gt 0) -and ($keptCount.Overdue -gt 0) -and ($keptCount.KeepWord -ge 2)) $true
Test-Value 'Cleanup: keep word is a whole word (housekeeping stays in)' $byCleanup.ContainsKey('PC-028') $true
$labelsMap = @{ auto = ''; Server = $labels.CleanupManualServer; Cluster = $labels.CleanupManualCluster; DcName = $labels.CleanupManualDcName.Replace('{0}', '*DC*'); DcFlag = $labels.CleanupManualDcFlag; RodcFlag = $labels.CleanupManualRodcFlag }
foreach ($machine in @($expected | Where-Object { $_.PSObject.Properties['ExpectedSection'] })) {
    $c = $byCleanup[$machine.Name]
    $section = if ($machine.ExpectedSection -eq 'auto') { $labels.CleanupAuto } else { $labels.CleanupManual }
    Test-Value "$($machine.Name) cleanup section" "$($c.Section)|$($c.ManualReason)" "$section|$($labelsMap[$machine.ExpectedSection])"
}
Test-Value 'Cleanup: automatic rows first, manual only last' (((@($cleanupRows | ForEach-Object { if ($_.Section -eq $labels.CleanupManual) { 'M' } else { 'A' } }) -join '') -match 'MA')) $false
Test-Value 'Cleanup: every row has a section and an action' (@($cleanupRows | Where-Object { (-not $_.Section) -or (-not $_.Action) }).Count) 0
Test-Value 'Cleanup: automatic action says the wait days' (@($cleanupRows | Where-Object { $_.Section -eq $labels.CleanupAuto -and $_.Action -ne $labels.CleanupActionAuto.Replace('{0}', [string]$cfg.CleanupWaitDays) }).Count) 0
Test-Value 'Cleanup: no server, cluster or DC name in the automatic section' (@($cleanupRows | Where-Object { $_.Section -eq $labels.CleanupAuto -and (($_.OS -match 'Server') -or ($_.Name -like '*DC*') -or ($_.Description -match 'Failover cluster')) }).Count) 0
Test-Value 'Cleanup: new columns filled' "$($byCleanup['M-DEAD'].Enabled)|$($byCleanup['M-DEAD'].IP)|$($byCleanup['M-DEAD'].LastLogonDate -match '^\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}$')|$($byCleanup['M-DEAD'].PwdLastSetDate -match '^\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}$')" 'True|10.0.0.240|True|True'
Test-Value 'Cleanup: no row with a logon under the limit' (@($cleanupRows | Where-Object { [int]$_.DaysSinceLogon -lt $cfg.CleanupRecentLogonDays }).Count) 0
foreach ($machine in @($expected | Where-Object { $_.PSObject.Properties['ExpectedKeptAction'] })) {
    $a = @($actionRows | Where-Object { $_.Name -eq $machine.Name })
    $label = if ($machine.ExpectedKeptAction -eq 'InUse') { $labels.CleanupKeptInUse } else { $labels.CleanupKeptOverdue }
    # 2.1.1: the label only in Reason; Evidence is short and says the recent logon against the status.
    Test-Value "$($machine.Name) kept from Cleanup is in Action, Unverified, with the label" "$($a.Count)|$($a[0].Confidence)|$($a[0].Reason.StartsWith($label))|$($a[0].Evidence.Contains($label))|$($a[0].Evidence.Contains($actionsJson.evidence.EvLogonRecentShort.Substring(0, $actionsJson.evidence.EvLogonRecentShort.IndexOf('{0}'))))" '1|Unverified|True|False|True'
}
Test-Value 'Action: kept rows have the kept action' (@($actionRows | Where-Object { $_.Action -eq $labels.CleanupKeptAction.Replace('{0}', [string]$cfg.CleanupRecentLogonDays) }).Count) ($keptCount.InUse + $keptCount.Overdue)
foreach ($machine in @($expected | Where-Object { $_.PSObject.Properties['ExpectedCleanup'] })) {
    Test-Value "$($machine.Name) cleanup" $byCleanup.ContainsKey($machine.Name) ([bool]$machine.ExpectedCleanup)
}
if ($logFile.Count -eq 1) {
    Test-Value 'log cleanup left out' $logText.Contains("Cleanup: $($keptCount.Responds) more left out because something answers on their address.") $true
    Test-Value 'log cleanup kept as used' $logText.Contains(('Cleanup: left out as used: {0} with a logon under 90 days, {1} logging on after the password was overdue (both in the action report, to check); {2} with a keep word in the description.' -f $keptCount.InUse, $keptCount.Overdue, $keptCount.KeepWord)) $true
    Test-Value 'log cleanup sections' $logText.Contains(('Cleanup: {0} automatic, {1} manual only (server, cluster object or name like a DC).' -f @($cleanupRows | Where-Object { -not $_.ManualReason }).Count, @($cleanupRows | Where-Object { $_.ManualReason }).Count)) $true
}
Test-Value 'Cleanup has only DEAD and offline'(@($cleanupRows | Where-Object { @('DEAD', 'NO_AD_CONTACT_OFFLINE') -notcontains $_.Status }).Count) 0

# --- Log: version, action and cleanup lines ------------------------------------------
if ($logFile.Count -eq 1) {
    $firstLine = @(Get-Content -LiteralPath $logFile[0].FullName -TotalCount 1 -Encoding UTF8)[0]
    Test-Value 'log first line has the version' ($firstLine -match ([regex]::Escape("ADComputerHealth $versionText started (read-only)."))) $true
    Test-Value 'log New is empty in mock mode' $logText.Contains('Mock mode: the New column is empty.') $true
    Test-Value 'log action count' $logText.Contains("For action: $($expectedAction.Count + $keptActionRows.Count) machines.") $true
    Test-Value 'log cleanup count' $logText.Contains("Cleanup candidates: $($expectedCleanup.Count) (DEAD or NO_AD_CONTACT_OFFLINE, password older than 90 days).") $true
    Test-Value 'log excluded name' $logText.Contains('Skipped VCSA-01: excluded name (vcsa-*)') $true
    Test-Value 'log lists the Action and Cleanup files' (($logText -match 'Report: .*Action_MOCK_\d{8}_\d{6}\.csv') -and ($logText -match 'Report: .*Cleanup_MOCK_\d{8}_\d{6}\.csv')) $true
}

# --- HTML --------------------------------------------------------------------------
$html = Get-Content -LiteralPath $htmlFile[0].FullName -Raw -Encoding UTF8
Test-Value 'HTML doctype' $html.StartsWith('<!DOCTYPE html>') $true
Test-Value 'HTML closes' $html.TrimEnd().EndsWith('</html>') $true
Test-Value 'HTML charset' $html.Contains('<meta charset="utf-8">') $true
Test-Value 'HTML says it is mock data' ($html.Contains(' | ' + [System.Net.WebUtility]::HtmlEncode($labels.ScopeMock.Replace('{0}', 'mock-computers.json')) + ' | ') -and $html.Contains('MOCK')) $true
# 2.0.0 (stage 5): one static script, the search and status filter of "All machines" (no machine data in it).
$scriptBodies = @([regex]::Matches($html, '<script>(.*?)</script>', 'Singleline') | ForEach-Object { $_.Groups[1].Value })
Test-Value 'HTML has one static script' ($scriptBodies.Count -eq 1) $true
Test-Value 'HTML script has no machine data' (($scriptBodies -join '') -match 'M-OK|10\.0\.|mock\.invalid') $false
Test-Value 'HTML encodes remote text' $html.Contains('&lt;script&gt;alert(1)&lt;/script&gt; &amp; ') $true
Test-Value 'HTML keeps Cyrillic' $html.Contains('OU=' + [char]0x041E + [char]0x0444) $true
# 1.3.0: every machine once in the status groups, once in all computers, action rows once more.
# 2.0.0 (stage 5): a color bar in the first cell instead of a colored row.
Test-Value 'HTML row count' ([regex]::Matches($html, '<td class="bar').Count) (2 * $inScope + $actionRows.Count)
Test-Value 'HTML no colored rows' ([regex]::Matches($html, '<tr style=').Count) 0
Test-Value 'HTML has no external resource' ($html -match '<link|<img|<iframe|src=|@import|url\(') $false
$statusTexts = $actionsJson.statuses
foreach ($entry in $rows | Group-Object -Property Status) {
    $meaning = [string]$statusTexts.($entry.Name)
    foreach ($m in [regex]::Matches($meaning, '\{([A-Za-z]+)\}')) { $meaning = $meaning.Replace($m.Value, [string]$cfg[$m.Groups[1].Value]) }
    $cell = '<summary style="background-color:{0}"><span>{1}</span><span class="num">{2}</span><span>{3}</span></summary>' -f $cfg.StatusColors[$entry.Name], $entry.Name, $entry.Count, [System.Net.WebUtility]::HtmlEncode($meaning)
    Test-Value "HTML summary $($entry.Name)" $html.Contains($cell) $true
}
Test-Value 'HTML every status has a meaning in actions.json' (@($cfg.StatusOrder | Where-Object { -not $statusTexts.$_ }).Count) 0
Test-Value 'HTML summary total' $html.Contains('<div class="row total"><span></span><span>' + $labels.TotalLabel + '</span><span class="num">' + $inScope + '</span>') $true
Test-Value 'HTML summary header' $html.Contains('<span>' + $labels.ColStatus + '</span><span class="num">' + $labels.ColCount + '</span><span>' + $labels.ColMeaning + '</span>') $true
# 2.0.2: after the summary the sections DC check, servers (with "For action", "To check" and the
# servers without restart), offices, workstations (the same two blocks), then all machines.
$first = $html.IndexOf('<h2 id="summary">' + $labels.SummaryTitle + '</h2>')
$isServerRow = { param($r) [string]$byName[[string]$r.Name].OS -match 'Server' }
$wsConfirmed = @($actionRows | Where-Object { ($_.Confidence -eq 'Confirmed') -and -not (& $isServerRow $_) }).Count
$dcAt = $html.IndexOf('<section class="sec" id="dccheck"><h2>' + $labels.DcCheckTitle + ' (3)</h2>')
$serversAt = $html.IndexOf('<section class="sec" id="servers"><h2>' + $labels.ServersTitle + ' (')
$noRestartAt = $html.IndexOf('<details class="block" id="norestart"><summary>' + $labels.NoRestartTitle + ' (2)</summary>')
$subnetAt = $html.IndexOf('<section class="sec" id="subnet"><h2>' + $labels.SubnetTitle)
$wsAt = $html.IndexOf('<section class="sec" id="workstations"><h2>' + $labels.WorkstationsTitle + ' (')
$actionAt = $html.IndexOf('<details class="block" id="ws-action" open><summary>' + $labels.ActionTitle + ' (' + $wsConfirmed + ')</summary>')
$checkAt = $html.IndexOf('<details class="block" id="ws-check">')
$allAt = $html.IndexOf('<details class="block" id="all"><summary>' + $labels.AllTitle + ' (' + $inScope + ')</summary>')
$order = @($first, $dcAt, $serversAt, $noRestartAt, $subnetAt, $wsAt, $actionAt, $checkAt, $allAt)
Test-Value 'HTML block order: summary, DC, servers, no restart, offices, workstations (action, check), all' (($order -join ',') -eq ((@($order | Sort-Object) -join ','))) $true
Test-Value 'HTML every block is found' (@($order | Where-Object { $_ -lt 0 }).Count) 0
# 2.0.0 (stage 5): only "For action" is open; 2.0.2: once for the servers, once for the workstations.
Test-Value 'HTML only the action blocks are open' (@([regex]::Matches($html, '<details[^>]* open[^>]*>') | ForEach-Object { $_.Value } | Where-Object { $_ -notmatch '^<details class="block" id="(srv|ws)-action" open>$' }).Count) 0
Test-Value 'HTML no server in the workstation section' (@($actionRows | Where-Object { & $isServerRow $_ } | Where-Object { $html.Substring($wsAt, $allAt - $wsAt).Contains('>' + $_.Name + '<') }).Count) 0
$allHeader = '<table class="all" id="all-t"><thead><tr>' + ((@($labels.ColStatus, $labels.ColName, $labels.ColOffice, $labels.ColIp, $labels.ColLevel, $labels.ColLastGpo, $labels.ColUptime, $labels.ColNote) | ForEach-Object { '<th class="nw">' + [System.Net.WebUtility]::HtmlEncode($_) + '</th>' }) -join '') + '</tr></thead>'
Test-Value 'HTML all machines: eight Bulgarian columns, in the last block' ($html.IndexOf($allHeader) -gt $allAt) $true
Test-Value 'HTML all machines: one row per machine' ([regex]::Matches($html.Substring($allAt), '<tr data-s="').Count) $inScope
Test-Value 'HTML all machines: search and status filter' ($html.Contains('<input type="search" id="all-q"') -and $html.Contains('<select id="all-s"><option value="">' + [System.Net.WebUtility]::HtmlEncode($labels.FilterAll) + '</option>')) $true
Test-Value 'HTML all machines: short office' ($html.Substring($allAt).Contains('<td title="OU=' + [char]0x041E + [char]0x0444 + [char]0x0438 + [char]0x0441 + '1">' + [char]0x041E + [char]0x0444 + [char]0x0438 + [char]0x0441 + '1</td>')) $true
$fast = [System.Net.WebUtility]::HtmlEncode($labels.FastStartupNote)
Test-Value 'HTML Fast Startup legend once, no note per row' ([regex]::Matches($html, [regex]::Escape([System.Net.WebUtility]::HtmlEncode($labels.FastStartupLegend))).Count.ToString() + '|' + $html.Contains($fast)) '1|False'
Test-Value 'HTML workstation uptime has the star' $html.Contains('<td class="num">' + $byName['M-OK'].UptimeDays + '*</td>') $true
$srvRows = @([regex]::Matches($html, '<tr[^>]*>(?:(?!</tr>).)*?>M-SRV-UPTIME(?:-B)?</td>(?:(?!</tr>).)*</tr>') | Where-Object { $_.Value.Contains('*</td>') })
Test-Value 'HTML server rows have no Fast Startup note' $srvRows.Count 0
$dc = $html.Substring($dcAt, $serversAt - $dcAt)
Test-Value 'HTML DC tombstone line' $dc.Contains('<p class="tomb warn">' + [System.Net.WebUtility]::HtmlEncode($labels.TombstoneNotSet.Replace('{0}', '60')) + '</p>') $true
Test-Value 'HTML DC header' $dc.Contains('<th>' + $labels.DcColName + '</th><th>' + $labels.DcColHere.Replace('{0}', '389') + '</th><th>' + $labels.DcColOthers + '</th><th>' + $labels.DcColLastBoot + '</th><th>' + $labels.DcColUptime + '</th><th>' + $labels.DcColNote + '</th>') $true
Test-Value 'HTML DC dc01 over the limit' ($dc -match ('<tr class="warn"><td>dc01</td><td>' + $labels.DcYes + '</td><td>dc03 ' + $labels.DcYes + '</td><td>\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}</td><td>500</td><td>' + [regex]::Escape($labels.DcUptimeOver.Replace('{0}', '35')) + '</td></tr>')) $true
Test-Value 'HTML DC dc02 without remote access' $dc.Contains('<tr class="warn"><td>dc02</td><td>' + $labels.DcYes + '</td><td>dc01 ' + $labels.DcYes + ', dc03 ' + $labels.DcNo + '</td><td></td><td></td><td>' + $labels.DcNoRemote + '; ' + $labels.DcClosedFrom.Replace('{0}', 'dc03') + '</td></tr>') $true
Test-Value 'HTML DC dc03 blocked path' ($dc -match ('<tr class="warn"><td>dc03</td><td>' + $labels.DcNo + '</td><td>dc01 ' + $labels.DcYes + '</td><td>[^<]+</td><td>5</td><td>' + [regex]::Escape($labels.DcBlocked) + '</td></tr>')) $true
Test-Value 'HTML shows the version' ($html -match ('<p class="meta">[^<]* ' + [regex]::Escape($versionText) + '</p>')) $true
# --- 1.2.2: ignored GPO IDs, Kerberos clock refusal, broken PowerShell, servers without restart --
Test-Value 'config GpoIgnoredEventIds' (@($cfg.GpoIgnoredEventIds) -join ',') '6035,6016'
Test-Value 'ignored GPO IDs are not in Details' ($byName['M-GPO-IGNORED'].Details -match '6035|6016|Software Installation') $false
Test-Value 'ignored GPO ID with error level gives no GPO_ERROR' $byName['M-GPO-IGNORED'].GpoErrors ''
Test-Value 'Kerberos skew skips PTR' $byName['M-KRB-SKEW'].Details.Contains('PTR') $false
Test-Value 'Kerberos skew skips RDP' ($byName['M-KRB-SKEW'].Details -match 'RDP') $false
Test-Value 'Reason Kerberos skew' $byAction['M-KRB-SKEW'].Reason $reasons.KerberosSkew
Test-Value 'Reason Kerberos skew from ErrorCode 1398' $byAction['M-KRB-SKEW-1398'].Reason $reasons.KerberosSkew
Test-Value 'Kerberos skew with old password keeps the label' $byAction['M-KRB-SKEW-OLDPWD'].Reason.Contains($reasons.KerberosSkew) $true
Test-Value 'Reason broken PowerShell' $byAction['M-PS-BROKEN'].Reason.StartsWith($reasons.'-2141974624') $true
Test-Value 'Action LastBoot and UptimeDays from the report' (@($actionRows | Where-Object { "$($_.LastBoot)|$($_.UptimeDays)" -ne "$($byName[$_.Name].LastBoot)|$($byName[$_.Name].UptimeDays)" }).Count) 0
Test-Value 'Action has a row with LastBoot' (@($actionRows | Where-Object { $_.LastBoot -match '^\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}$' -and $_.UptimeDays -match '^\d+$' }).Count -gt 0) $true
$noRestart = $html.Substring($noRestartAt, $subnetAt - $noRestartAt)
Test-Value 'HTML no restart header' $noRestart.Contains('<tr>' + ((@($labels.ColName, $labels.ColOs, $labels.ColOffice, $labels.ColIp, $labels.ColStatus, $labels.ColLastBoot, $labels.ColUptime) | ForEach-Object { '<th>' + [System.Net.WebUtility]::HtmlEncode($_) + '</th>' }) -join '') + '</tr>') $true
$uptimeA = $noRestart.IndexOf('<td class="nw">M-SRV-UPTIME</td>')
$uptimeB = $noRestart.IndexOf('<td class="nw">M-SRV-UPTIME-B</td>')
Test-Value 'HTML no restart sorted by days' (($uptimeA -ge 0) -and ($uptimeB -gt $uptimeA)) $true
Test-Value 'HTML no restart has no workstation or fresh server' ($noRestart -match 'M-OK<|M-SRV-FRESH') $false
Test-Value 'HTML no restart has no Fast Startup star' $noRestart.Contains('*</td>') $false
Test-Value 'HTML no restart rows' ([regex]::Matches($noRestart, '<tr>').Count) 3
foreach ($status in $seen) {
    Test-Value "HTML color $status" $html.Contains('background-color:' + $cfg.StatusColors[$status]) $true
}

# --- 2.0.1: a DEAD machine with an old logon after an overdue password stays DEAD and in Cleanup ---
Test-Value '2.0.1: PC-033 (password 500 days, logon 400 days) is DEAD, Confirmed, in Cleanup' ($byName['PC-033'].Status + '|' + $byName['PC-033'].Confidence + '|' + $byCleanup.ContainsKey('PC-033')) 'DEAD|Confirmed|True'
Test-Value '2.0.1: PC-033 is not kept as used' (@($actionRows | Where-Object { $_.Name -eq 'PC-033' }).Count) 0
Test-Value '2.0.1: PC-034 with only a user policy error (7001 0x4C6) is OK with a note' ($byName['PC-034'].Status + '|' + $byName['PC-034'].GpoErrors + '|' + $byName['PC-034'].Details.Contains('User policy errors (not the computer, not GPO_ERROR): 7001 0x4C6 (x1)')) 'OK||True'
Test-Value '2.0.1: Evidence has at most one but' (@($rows | Where-Object { [regex]::Matches([string]$_.Evidence, [regex]::Escape($actionsJson.evidence.EvBut)).Count -gt 1 }).Count) 0
# --- 2.0.0 stage 5: reports -----------------------------------------------------------------
$subnetText = $labels.SubnetAlert.Replace('{0}', '4').Replace('{1}', '4').Replace('{2}', '10.20.13.0/24')
# 2.0.2: DC check, servers (the servers without restart inside), offices, workstations, promo.
$aDcAt = $actionHtml.IndexOf('<section class="sec" id="dccheck">')
$aServersAt = $actionHtml.IndexOf('<section class="sec" id="servers">')
$aNoRestartAt = $actionHtml.IndexOf('<details class="block" id="norestart">')
$subnetAt = $actionHtml.IndexOf('<section class="sec" id="subnet">')
$aWsAt = $actionHtml.IndexOf('<section class="sec" id="workstations">')
$aPromoAt = $actionHtml.IndexOf('<div class="promo">')
$aOrder = @($aDcAt, $aServersAt, $aNoRestartAt, $subnetAt, $aWsAt, $aPromoAt)
Test-Value 'Action HTML order: DC, servers (no restart inside), offices, workstations, promo' ((@($aOrder | Where-Object { $_ -lt 0 }).Count -eq 0) -and (($aOrder -join ',') -eq (@($aOrder | Sort-Object) -join ','))) $true
Test-Value 'Action HTML: no "For action" wrapper block any more' $actionHtml.Contains('id="action"') $false
Test-Value 'Action HTML office problem 10.20.13.0/24' $actionHtml.Contains('<p class="sa">' + [System.Net.WebUtility]::HtmlEncode($subnetText)) $true
Test-Value 'Action HTML: one office problem' ([regex]::Matches($actionHtml, '<p class="sa">').Count) 1
Test-Value 'Action HTML: SCB in that /24 is Unverified with the contradiction' ($byAction['PC-020'].Confidence + '|' + $byAction['PC-020'].Evidence.Contains($actionsJson.evidence.EvSubnet.Replace('{0}', '4').Replace('{1}', '4').Replace('{2}', '10.20.13.0/24'))) 'Unverified|True'
Test-Value 'Action HTML: the office note changes no status' $byName['PC-017'].Status 'SECURE_CHANNEL_BROKEN'
# The other side: SCB in a healthy /24, nothing against it: Confirmed, in "For action".
$evSubnetTail = $actionsJson.evidence.EvSubnet.Substring($actionsJson.evidence.EvSubnet.IndexOf('{2}') + 3)
Test-Value 'SCB in a healthy /24: Confirmed, no network contradiction' ($byAction['PC-021'].Confidence + '|' + $byAction['PC-021'].Evidence.Contains($evSubnetTail) + '|' + $byAction['PC-020'].Evidence.Contains($evSubnetTail)) 'Confirmed|False|True'
Test-Value 'SCB in a healthy /24: the same proof as in the problem /24' ($byAction['PC-021'].Evidence.Contains('nltest 0x5') -and $byAction['PC-021'].Status -eq 'SECURE_CHANNEL_BROKEN') $true
Test-Value 'SCB in a healthy /24: no office problem for its /24' $actionHtml.Contains('10.20.14.0/24') $false
$confirmedAt = $actionHtml.LastIndexOf('<h4 class="level', [math]::Max(0, $actionHtml.IndexOf('>PC-021<')))
$confirmedAt = $(if ($confirmedAt -ge 0 -and $actionHtml.Substring($confirmedAt).StartsWith('<h4 class="level confirmed">' + [System.Net.WebUtility]::HtmlEncode($labels.ConfConfirmed))) { $confirmedAt } else { -1 })
$m051 = $actionHtml.IndexOf('>PC-021<')
$m050 = $actionHtml.IndexOf('>PC-020<')
Test-Value 'SCB in a healthy /24: in Workstations, at the Confirmed level, before the Unverified one in the problem /24' (($m051 -gt $aWsAt) -and ($m051 -lt $aPromoAt) -and ($confirmedAt -ge 0) -and ($m051 -gt $confirmedAt) -and ($m051 -lt $m050)) $true
Test-Value 'Action HTML: short office on the lines' ($actionHtml -match '<span class="o" title="OU=Office1">Office1</span>') $true
Test-Value 'Action HTML: legend once, no note per row' ([regex]::Matches($actionHtml, [regex]::Escape([System.Net.WebUtility]::HtmlEncode($labels.FastStartupLegend))).Count.ToString() + '|' + $actionHtml.Contains([System.Net.WebUtility]::HtmlEncode($labels.FastStartupNote))) '1|False'
Test-Value 'Action HTML: no external resource' ($actionHtml -match '<link|<img|<iframe|src=|@import|url\(') $false
$promoCard = '<div class="promo"><p>' + [System.Net.WebUtility]::HtmlEncode($actionsJson.labels.PromoText) + '</p><a class="promo-btn" href="' + [System.Net.WebUtility]::HtmlEncode($cfg.PromoUrl) + '" target="_blank" rel="noopener noreferrer">' + [System.Net.WebUtility]::HtmlEncode($actionsJson.labels.PromoButtonText) + '</a></div>'
Test-Value 'promo: once, at the end of the full HTML' (([regex]::Matches($html, 'class="promo"').Count -eq 1) -and ($html.IndexOf($promoCard) -gt $html.IndexOf('<details class="block" id="all">')) -and ($html.IndexOf('</details>', $html.IndexOf($promoCard)) -lt 0)) $true
Test-Value 'promo: once, at the end of the Action HTML' (([regex]::Matches($actionHtml, 'class="promo"').Count -eq 1) -and ($actionHtml.IndexOf('</details>', $actionHtml.IndexOf($promoCard)) -lt 0)) $true
Test-Value 'promo: config default ShowPromo and the URL' "$($cfg.ShowPromo)|$($cfg.PromoUrl)" 'True|https://vindexultra.pro/apps?utm_source=adcomputerhealth&utm_medium=report&utm_campaign=free_tools'
$plainFiles = @($csvFile[0].FullName, $actionCsvFile[0].FullName, $cleanupFile[0].FullName, $logFile[0].FullName, $verifyFile[0].FullName)
Test-Value 'promo: not in the CSV files, the Verify script or the log' (@($plainFiles | Where-Object { (Get-Content -LiteralPath $_ -Raw -Encoding UTF8) -match 'vindexultra|utm_' }).Count) 0
# --- 2.0.0: machine password changes disabled --------
# The main run has no MachinePassword in the mock file: no notice, no WARN.
$noticeText = [string]$actionsJson.labels.PwdChangeDisabledNotice
Test-Value 'main run: no disabled notice in the HTML' $html.Contains([System.Net.WebUtility]::HtmlEncode($noticeText)) $false
Test-Value 'main run: PwdDays automatic in the log' ($logText -match 'PwdDays: 35 \(automatic: machine password age 30 \+ 5\)') $true
Test-Value 'main run: no disabled WARN in the log' $logText.Contains('Machine password changes are disabled') $false
# --- 2.0.2: DNS_MISMATCH advice and password policy line ----------------------------------------
$dnsCount = @($actionRows | Where-Object { $_.Status -eq 'DNS_MISMATCH' }).Count
Test-Value '2.0.2 mock has DNS_MISMATCH machines' ($dnsCount -gt 0) $true
$adviceHtml = [System.Net.WebUtility]::HtmlEncode(([string]$labels.DnsAdvice).Replace('{Count}', [string]$dnsCount))
foreach ($pair in @(@{ Name = 'full'; Html = $html }, @{ Name = 'action'; Html = $actionHtml })) {
    $h = $pair.Html
    Test-Value "2.0.2 $($pair.Name): DNS advice with the count, before the sections" (($h.IndexOf($adviceHtml) -gt 0) -and ($h.IndexOf($adviceHtml) -lt $h.IndexOf('id="dccheck"'))) $true
    $link = [regex]::Match($h, '<a class="jump" href="#([^"]+)">').Groups[1].Value
    Test-Value "2.0.2 $($pair.Name): advice links to an existing DNS_MISMATCH group" (($link -match '-st-DNS_MISMATCH$') -and $h.Contains('id="' + $link + '"')) $true
    $policy = '<p class="policy"><b>' + [System.Net.WebUtility]::HtmlEncode($labels.PwdPolicyTitle) + ':</b> ' + [System.Net.WebUtility]::HtmlEncode($labels.PwdPolicyMachine + ' | ' + ([string]$labels.PwdPolicyUser).Replace('{UserMaxPwdAgeDays}', '180')) + '</p>'
    Test-Value "2.0.2 $($pair.Name): password policy line (machine 30, users 180 from the mock file)" $h.Contains($policy) $true
}
Test-Value '2.0.2 log: user password policy from the mock file' ($logText -match 'User password policy: maxPwdAge 180 days \(mock file\), for information only\.') $true
$pwdOffFile = Join-Path $here 'mock-pwd-disabled.json'
$pwdOffExpected = @((Get-Content -LiteralPath $pwdOffFile -Raw -Encoding UTF8 | ConvertFrom-Json).computers)
$beforeOff = @(Get-ChildItem -LiteralPath $reports -Filter '*_MOCK_*' | ForEach-Object { $_.FullName })
$logsBeforeOff = @(Get-ChildItem -LiteralPath $logs -Filter '*.log' | ForEach-Object { $_.FullName })
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -MockData $pwdOffFile -ConfigPath $bgConfig | Out-Null
Test-Value 'pwd off: exit code' $LASTEXITCODE 0
$newOff = @(Get-ChildItem -LiteralPath $reports -Filter '*_MOCK_*' | Where-Object { $beforeOff -notcontains $_.FullName })
$offCsv = @($newOff | Where-Object { $_.Name -like 'ADComputerHealth_MOCK_*.csv' })
$offHtml = @($newOff | Where-Object { $_.Name -like 'ADComputerHealth_MOCK_*.html' })
$offActionHtml = @($newOff | Where-Object { $_.Name -like 'Action_MOCK_*.html' })
$offActionCsv = @($newOff | Where-Object { $_.Name -like 'Action_MOCK_*.csv' })
$offCleanup = @($newOff | Where-Object { $_.Name -like 'Cleanup_MOCK_*.csv' })
$offVerify = @($newOff | Where-Object { $_.Name -like 'Verify_MOCK_*.ps1' })
$offLog = @(Get-ChildItem -LiteralPath $logs -Filter '*.log' | Where-Object { $logsBeforeOff -notcontains $_.FullName })
Test-Value 'pwd off: all files' "$($offCsv.Count)|$($offHtml.Count)|$($offActionHtml.Count)|$($offActionCsv.Count)|$($offCleanup.Count)|$($offVerify.Count)|$($offLog.Count)" '1|1|1|1|1|1|1'
if (($offCsv.Count -eq 1) -and ($offHtml.Count -eq 1) -and ($offActionHtml.Count -eq 1) -and ($offActionCsv.Count -eq 1) -and ($offCleanup.Count -eq 1) -and ($offVerify.Count -eq 1) -and ($offLog.Count -eq 1)) {
    $offRows = @{}
    foreach ($row in @(Import-Csv -LiteralPath $offCsv[0].FullName)) { $offRows[[string]$row.Name] = $row }
    foreach ($machine in $pwdOffExpected) {
        Test-Value "pwd off: $($machine.Name) status" $offRows[[string]$machine.Name].Status $machine.Expected
    }
    # An old password alone gives no NO_AD_CONTACT; an old logon does, with its own reason.
    Test-Value 'pwd off: old password, fresh logon, healthy: OK' $offRows['P-OLDPWD-OK'].Status 'OK'
    Test-Value 'pwd off: reason is the logon age' $offRows['P-LOGON-60'].Details.Contains('No logon to the domain for 60 days (machine password changes are disabled)') $true
    Test-Value 'pwd off: no password age in any reason' (@($offRows.Values | Where-Object { $_.Details -match 'Machine password is \d+ days old' }).Count) 0
    $evPwdOld = ([string]$actionsJson.evidence.EvPwdOld) -replace '\{0\}.*$', ''
    $evNoLogon = ([string]$actionsJson.evidence.EvNoLogon).Replace('{0}', '60')
    Test-Value 'pwd off: evidence by logon, not by password' (($offRows['P-LOGON-60-TRUST'].Evidence.Contains($evNoLogon)) -and -not (@($offRows.Values | Where-Object { $_.Evidence.Contains($evPwdOld) }).Count)) $true
    $offCleanupNames = @(Import-Csv -LiteralPath $offCleanup[0].FullName | ForEach-Object { [string]$_.Name } | Sort-Object)
    $offCleanupExpected = @($pwdOffExpected | Where-Object { $_.ExpectedCleanup } | ForEach-Object { [string]$_.Name } | Sort-Object)
    Test-Value 'pwd off: Cleanup by logon over CleanupDays + LogonSyncDays' ($offCleanupNames -join ',') ($offCleanupExpected -join ',')
    $offLogText = Get-Content -LiteralPath $offLog[0].FullName -Raw -Encoding UTF8
    Test-Value 'pwd off: WARN in the log' ($offLogText -match '\[WARN\] Machine password changes are disabled \(DisablePasswordChange on this computer; GPO \{99999999-0000-0000-0000-000000000001\}\)') $true
    Test-Value 'pwd off: Cleanup log line' $offLogText.Contains('no logon for more than 104 days, password changes disabled') $true
    $noticeHtml = '<p class="notice">' + [System.Net.WebUtility]::HtmlEncode($noticeText) + '</p>'
    $offHtmlText = Get-Content -LiteralPath $offHtml[0].FullName -Raw -Encoding UTF8
    $offActionText = Get-Content -LiteralPath $offActionHtml[0].FullName -Raw -Encoding UTF8
    # 2.0.2: "machine password" also in this notice.
Test-Value 'pwd off: notice text' $noticeText ([System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('0KHQvNGP0L3QsNGC0LAg0L3QsCDQvNCw0YjQuNC90L3QuNGC0LUg0L/QsNGA0L7Qu9C4INC1INC30LDQsdGA0LDQvdC10L3QsDog0L/RgNC+0LLQtdGA0LrQuNGC0LUg0L/QviDQstGK0LfRgNCw0YHRgiDQvdCwINC80LDRiNC40L3QvdCw0YLQsCDQv9Cw0YDQvtC70LAg0YHQsCDQuNC30LrQu9GO0YfQtdC90Lgu')))
    Test-Value 'pwd off: notice at the top of the full HTML' (($offHtmlText.IndexOf($noticeHtml) -gt 0) -and ($offHtmlText.IndexOf($noticeHtml) -lt $offHtmlText.IndexOf('<details'))) $true
    Test-Value 'pwd off: notice at the top of the Action HTML' (($offActionText.IndexOf($noticeHtml) -gt 0) -and ($offActionText.IndexOf($noticeHtml) -lt $offActionText.IndexOf('<details'))) $true
    # 2.0.2: the policy line says that machine password changes are disabled; no maxPwdAge in this mock file.
    $offPolicy = '<p class="policy"><b>' + [System.Net.WebUtility]::HtmlEncode($labels.PwdPolicyTitle) + ':</b> ' + [System.Net.WebUtility]::HtmlEncode($labels.PwdPolicyMachineOff) + '</p>'
    Test-Value 'pwd off: policy line says disabled, without users' "$($offHtmlText.Contains($offPolicy))|$($offActionText.Contains($offPolicy))" 'True|True'
    $offVerifyText = Get-Content -LiteralPath $offVerify[0].FullName -Raw -Encoding UTF8
    Test-Value 'pwd off: Verify script knows it' ($offVerifyText.Contains('$PwdOff = $true') -and $offVerifyText.Contains('$LogonSyncDays = 14')) $true
    Test-Value 'pwd off: Verify skips the fresh password' $offVerifyText.Contains('(-not $PwdOff) -and ($pwdAge -le $FreshPwdDays)') $true
}

# --- 2.1.0: the same mock data in English -------------------------------------------
# Language 'en': the same machines, statuses and levels as the Bulgarian run; every text for a
# person from the English texts; Cyrillic only in the data of AD and the machines (names,
# descriptions, OU, event text), which are the Cyrillic words of the mock file.
Test-Value '2.1.0 bg run: language in the log' ($logText -match "Report language: bg \(Language = 'bg', Windows display language: ") $true
Test-Value '2.1.0 bg run: lang bg' "$($html.StartsWith('<!DOCTYPE html><html lang="bg">'))|$($actionHtml.StartsWith('<!DOCTYPE html><html lang="bg">'))" 'True|True'
$beforeEn = @(Get-ChildItem -LiteralPath $reports -Filter '*_MOCK_*' | ForEach-Object { $_.FullName })
$logsBeforeEn = @(Get-ChildItem -LiteralPath $logs -Filter '*.log' | ForEach-Object { $_.FullName })
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -MockData $mockFile -ConfigPath $enConfig | Out-Null
Test-Value '2.1.0 en run: exit code' $LASTEXITCODE 0
$newEn = @(Get-ChildItem -LiteralPath $reports -Filter '*_MOCK_*' | Where-Object { $beforeEn -notcontains $_.FullName })
$enCsv = @($newEn | Where-Object { $_.Name -like 'ADComputerHealth_MOCK_*.csv' })
$enHtml = @($newEn | Where-Object { $_.Name -like 'ADComputerHealth_MOCK_*.html' })
$enActionCsv = @($newEn | Where-Object { $_.Name -like 'Action_MOCK_*.csv' })
$enActionHtml = @($newEn | Where-Object { $_.Name -like 'Action_MOCK_*.html' })
$enCleanup = @($newEn | Where-Object { $_.Name -like 'Cleanup_MOCK_*.csv' })
$enLog = @(Get-ChildItem -LiteralPath $logs -Filter '*.log' | Where-Object { $logsBeforeEn -notcontains $_.FullName })
Test-Value '2.1.0 en run: all files' "$($newEn.Count)|$($enCsv.Count)|$($enHtml.Count)|$($enActionCsv.Count)|$($enActionHtml.Count)|$($enCleanup.Count)|$($enLog.Count)" '6|1|1|1|1|1|1'
if (($newEn.Count -eq 6) -and ($enCsv.Count -eq 1) -and ($enHtml.Count -eq 1) -and ($enActionCsv.Count -eq 1) -and ($enActionHtml.Count -eq 1) -and ($enCleanup.Count -eq 1) -and ($enLog.Count -eq 1)) {
    $enLogText = Get-Content -LiteralPath $enLog[0].FullName -Raw -Encoding UTF8
    Test-Value '2.1.0 en run: language in the log' ($enLogText -match "Report language: en \(Language = 'en', Windows display language: ") $true
    # The same verdicts: the language changes only the texts.
    $bgByName = @{}
    foreach ($row in $rows) { $bgByName[[string]$row.Name] = $row }
    $enRows = @(Import-Csv -LiteralPath $enCsv[0].FullName)
    $sameVerdicts = @($enRows | Where-Object { ($bgByName.ContainsKey([string]$_.Name)) -and ($bgByName[[string]$_.Name].Status -ceq $_.Status) -and ($bgByName[[string]$_.Name].Confidence -ceq $_.Confidence) -and ($bgByName[[string]$_.Name].Details -ceq $_.Details) }).Count
    Test-Value '2.1.0 en run: same machines, statuses, levels and Details' "$($enRows.Count)|$sameVerdicts" "$($rows.Count)|$($rows.Count)"
    Test-Value '2.1.0 en run: CSV columns are the same' (Get-Content -LiteralPath $enCsv[0].FullName -TotalCount 1 -Encoding UTF8) (Get-Content -LiteralPath $csvFile[0].FullName -TotalCount 1 -Encoding UTF8)
    Test-Value '2.1.0 en run: Action CSV columns are the same' (Get-Content -LiteralPath $enActionCsv[0].FullName -TotalCount 1 -Encoding UTF8) (Get-Content -LiteralPath $actionCsvFile[0].FullName -TotalCount 1 -Encoding UTF8)
    Test-Value '2.1.0 en run: the Scope key is the same' (@($enRows | Where-Object { $_.Scope -cne 'MOCK DATA: mock-computers.json' }).Count) 0
    $enActionRows = @(Import-Csv -LiteralPath $enActionCsv[0].FullName)
    $enByName = @{}
    foreach ($row in $enActionRows) { $enByName[[string]$row.Name] = $row }
    Test-Value '2.1.0 en run: Action text in English' $enByName['M-DUPIP-STALE'].Action $actionsEn.actions.DNS_MISMATCH
    Test-Value '2.1.0 en run: Reason label in English' $enByName['M-GPO-OTHER-ID'].Reason $actionsEn.reasons.NoGpoSuccess
    Test-Value '2.1.0 en run: VerifiedBy none in English' (@($enRows | Where-Object { @('WinRM', 'RDP', $actionsEn.labels.VerifiedNone) -notcontains $_.VerifiedBy }).Count) 0
    # Cyrillic only from the data.
    $dataWords = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($m in [regex]::Matches((Get-Content -LiteralPath $mockFile -Raw -Encoding UTF8), '[\u0400-\u04FF]+')) { [void]$dataWords.Add($m.Value) }
    Test-Value '2.1.0 en run: the mock data has Cyrillic (the check sees something)' ($dataWords.Count -gt 5) $true
    foreach ($file in $newEn) {
        $fileText = [System.IO.File]::ReadAllText($file.FullName, [System.Text.Encoding]::UTF8)
        $foreign = @([regex]::Matches($fileText, '[\u0400-\u04FF]+') | Where-Object { -not $dataWords.Contains($_.Value) } | ForEach-Object { $_.Value } | Select-Object -Unique)
        Test-Value "2.1.0 en run: no Cyrillic outside the data in $($file.Extension) $($file.Name.Split('_')[0])" ($foreign -join ' ') ''
    }
    # Every Cyrillic text in the English reports is a value of the mock file (not only its words).
    $enActionText = [System.IO.File]::ReadAllText($enActionCsv[0].FullName, [System.Text.Encoding]::UTF8)
    $bgOnly = @($actionsJson.labels.PSObject.Properties | Where-Object { ([string]$_.Value).Length -gt 12 -and $enActionText.Contains([string]$_.Value) } | ForEach-Object { $_.Name })
    Test-Value '2.1.0 en run: no Bulgarian label in the Action CSV' ($bgOnly -join ',') ''
    $enHtmlText = [System.IO.File]::ReadAllText($enHtml[0].FullName, [System.Text.Encoding]::UTF8)
    $enActionHtmlText = [System.IO.File]::ReadAllText($enActionHtml[0].FullName, [System.Text.Encoding]::UTF8)
    Test-Value '2.1.0 en run: lang en' "$($enHtmlText.StartsWith('<!DOCTYPE html><html lang="en">'))|$($enActionHtmlText.StartsWith('<!DOCTYPE html><html lang="en">'))" 'True|True'
    Test-Value '2.1.0 en run: titles' "$($enHtmlText.Contains('<h1>AD Computer Health</h1>'))|$($enActionHtmlText.Contains('<h1>AD Computer Health: For action</h1>'))" 'True|True'
    Test-Value '2.1.0 en run: meta line' ($enHtmlText -match '<p class="meta">\d{4}-\d\d-\d\d \d\d:\d\d \| MOCK DATA: mock-computers\.json \| \d+ computers \| version ') $true
    Test-Value '2.1.0 en run: levels in English' "$($enActionHtmlText.Contains('>Confirmed<'))|$($enActionHtmlText.Contains('>Likely<'))|$($enActionHtmlText.Contains('>Unverified<'))" 'True|True|True'
    Test-Value '2.1.0 en run: threshold line' $enActionHtmlText.Contains('<p class="meta">Over 35 days without restart</p>') $true
    Test-Value '2.1.0 en run: promo card in English' $enActionHtmlText.Contains('<p>' + [System.Net.WebUtility]::HtmlEncode($actionsEn.labels.PromoText) + '</p>') $true
    Test-Value '2.1.0 en run: status names are not translated' $enHtmlText.Contains('>DNS_MISMATCH<') $true
}
# --- 2.2.0: installed software (-Inventory, -FindSoftware, -SoftwareOnly, the denylist) ----------
$q = [char]34
# mock-software.json: Machine and User entries, 32 and 64 bit, without DisplayName, KB updates,
# SystemComponent, ParentKeyName, a machine without WinRM and the other reasons not to read.
# Software-Denylist.txt of the project is next to the script, so the denylist section is there.
Test-Value '2.2.0 the run without software options has no software section' ('{0}|{1}|{2}' -f $html.Contains('id="software-find"'), $html.Contains('id="software-deny"'), $html.Contains('<p class="sw">')) 'False|False|False'
$swMock = Join-Path $here 'mock-software.json'
function Get-QuotedArg([string]$Text) { "'" + $Text.Replace("'", "''") + "'" }
function Get-NewMockFiles($Before) { @(Get-ChildItem -LiteralPath $reports -Filter '*_MOCK_*' | Where-Object { $Before -notcontains $_.FullName }) }
function Get-NewLogs($Before) { @(Get-ChildItem -LiteralPath $logs -Filter '*.log' | Where-Object { $Before -notcontains $_.FullName }) }
$swLabelsBg = @{}; foreach ($p in $actionsJson.labels.PSObject.Properties) { $swLabelsBg[$p.Name] = [string]$p.Value }
$swLabelsEn = @{}; foreach ($p in $actionsEn.labels.PSObject.Properties) { $swLabelsEn[$p.Name] = [string]$p.Value }
function Get-SwLabel([hashtable]$Labels, [string]$Key, [string[]]$Values = @()) {
    $text = $Labels[$Key]
    for ($i = 0; $i -lt $Values.Count; $i++) { $text = $text.Replace('{' + $i + '}', $Values[$i]) }
    $text.Replace('{DeadDays}', '180')
}
function Get-Enc([string]$Text) { [System.Net.WebUtility]::HtmlEncode($Text) }

# 1. -Inventory and -FindSoftware with three names (with *, without *, one that is nowhere), bg.
Start-Sleep -Seconds 1
$beforeSw = @(Get-ChildItem -LiteralPath $reports -Filter '*_MOCK_*' | ForEach-Object { $_.FullName })
$logsBeforeSw = @(Get-ChildItem -LiteralPath $logs -Filter '*.log' | ForEach-Object { $_.FullName })
$swCommand = '& {0} -MockData {1} -ConfigPath {2} -Inventory -FindSoftware ''AnyDesk'',''IObit*'',''NoSuchProgram''; exit $LASTEXITCODE' -f (Get-QuotedArg $script), (Get-QuotedArg $swMock), (Get-QuotedArg $bgConfig)
& powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $swCommand | Out-Null
Test-Value '2.2.0 inventory run: exit code' $LASTEXITCODE 0
$newSw = Get-NewMockFiles $beforeSw
$swInv = @($newSw | Where-Object { $_.Name -like 'Software_MOCK_*.csv' })
$swFind = @($newSw | Where-Object { $_.Name -like 'FindSoftware_MOCK_*.csv' })
$swHtmlFile = @($newSw | Where-Object { $_.Name -like 'ADComputerHealth_MOCK_*.html' })
$swActionHtml = @($newSw | Where-Object { $_.Name -like 'Action_MOCK_*.html' })
$swStatusCsv = @($newSw | Where-Object { $_.Name -like 'ADComputerHealth_MOCK_*.csv' })
$swLog = Get-NewLogs $logsBeforeSw
Test-Value '2.2.0 inventory run: the usual six files plus Software and FindSoftware' "$($newSw.Count)|$($swInv.Count)|$($swFind.Count)|$($swHtmlFile.Count)|$($swActionHtml.Count)|$($swStatusCsv.Count)|$($swLog.Count)" '8|1|1|1|1|1|1'
if (($swInv.Count -eq 1) -and ($swFind.Count -eq 1) -and ($swHtmlFile.Count -eq 1) -and ($swActionHtml.Count -eq 1) -and ($swStatusCsv.Count -eq 1) -and ($swLog.Count -eq 1)) {
    $stamp = $swStatusCsv[0].BaseName.Substring('ADComputerHealth_MOCK_'.Length)
    Test-Value '2.2.0 inventory run: the files share the stamp' "$($swInv[0].BaseName -eq ('Software_MOCK_' + $stamp))|$($swFind[0].BaseName -eq ('FindSoftware_MOCK_' + $stamp))" 'True|True'
    # The inventory CSV: UTF-8 with BOM, English columns, every program once per machine.
    $invBytes = [System.IO.File]::ReadAllBytes($swInv[0].FullName)
    $invText = [System.IO.File]::ReadAllText($swInv[0].FullName, [System.Text.Encoding]::UTF8)
    Test-Value '2.2.0 Software CSV: BOM and columns' "$($invBytes[0] -eq 0xEF)|$(($invText -split "`r`n")[0])" ('True|"Computer","Program","Version","Publisher","InstallDate","Scope","InstallLocation"')
    $inv = @(Import-Csv -LiteralPath $swInv[0].FullName -Encoding UTF8)
    Test-Value '2.2.0 Software CSV: 15 programs from the machines read (one has none)' "$($inv.Count)|$((@($inv | ForEach-Object { $_.Computer } | Select-Object -Unique)) -join ',')" '15|S-PART-01,S-PART-02,S-READ-01,S-READ-02,S-SLOW'
    Test-Value '2.2.0 Software CSV: S-READ-01 (64 and 32 bit once, Machine and User)' ((@($inv | Where-Object { $_.Computer -eq 'S-READ-01' } | ForEach-Object { '{0}|{1}' -f $_.Program, $_.Scope })) -join ';') '7-Zip 23.01|Machine;Google Chrome|Machine;IObit Unlocker|Machine;AnyDesk|User (MOCK\user01);TeamViewer 15|User (MOCK\user02)'
    Test-Value '2.2.0 Software CSV: no update, no part of a program, no system component, no entry without a name' (@($inv | Where-Object { $_.Program -match 'KB\d|Proofing|Visual C\+\+|Hotfix|Update Helper' -or (-not $_.Program) }).Count) 0
    $chrome = @($inv | Where-Object { ($_.Computer -eq 'S-READ-01') -and ($_.Program -eq 'Google Chrome') })
    Test-Value '2.2.0 Software CSV: fields of a program' "$($chrome.Count)|$($chrome[0].Version)|$($chrome[0].Publisher)|$($chrome[0].InstallDate)|$($chrome[0].InstallLocation)" '1|120.0.6099.110|Google LLC|2026-11-01|C:\Program Files\Google\Chrome\Application'
    $byProgram = @{}; foreach ($x in $inv) { $byProgram[$x.Program] = $x }
    Test-Value '2.2.0 Software CSV: formula guard' "$($byProgram.ContainsKey('''=cmd|calc formula'))|$($byProgram['''=cmd|calc formula'].Publisher)" 'True|''@vendor'
    $cyrName = [regex]::Unescape('\u041f\u0440\u043e\u0433\u0440\u0430\u043c\u0430 \u0437\u0430 \u0441\u0447\u0435\u0442\u043e\u0432\u043e\u0434\u0441\u0442\u0432\u043e')
    Test-Value '2.2.0 Software CSV: Cyrillic and odd text kept as text' "$($byProgram.ContainsKey($cyrName))|$($byProgram[$cyrName].InstallDate)|$($byProgram['IObit Driver Booster 11'].InstallDate)|$($byProgram.ContainsKey('Tool <script>alert(1)</script>'))" 'True|2025-06-30|bad date|True'
    Test-Value '2.2.0 Software CSV: the second WinRM try counts, the others are not listed' "$(@($inv | Where-Object { $_.Computer -eq 'S-SLOW' }).Count)|$(@($inv | Where-Object { @('S-OTHER', 'S-READERR', 'S-FAIL', 'S-NOWINRM', 'S-DEAD', 'S-READ-03') -contains $_.Computer }).Count)" '1|0'
    # The FindSoftware CSV: in the order of the searches, then by machine.
    $find = @(Import-Csv -LiteralPath $swFind[0].FullName -Encoding UTF8)
    Test-Value '2.2.0 FindSoftware CSV: columns' (Get-Content -LiteralPath $swFind[0].FullName -TotalCount 1 -Encoding UTF8) ('"Search","Computer","Program","Version","Scope","' + $swLabelsBg.ColSwResult + '","' + $swLabelsBg.ColReason + '"')
    Test-Value '2.2.0 FindSoftware CSV: rows of the found programs' ((@($find | Where-Object { $_.Program } | ForEach-Object { '{0}|{1}|{2}|{3}|{4}' -f $_.Search, $_.Computer, $_.Program, $_.Version, $_.Scope })) -join ';') 'AnyDesk|S-PART-02|AnyDesk|7.0.1|Machine;AnyDesk|S-READ-01|AnyDesk|8.0.5|User (MOCK\user01);AnyDesk|S-SLOW|AnyDesk|7.1.0|Machine;IObit*|S-READ-01|IObit Unlocker|1.3|Machine;IObit*|S-READ-02|IObit Driver Booster 11|11.2.0|Machine'
    # 2.2.1: every machine is in exactly one group for every search.
    $cResult = $swLabelsBg.ColSwResult; $cReason = $swLabelsBg.ColReason
    Test-Value '2.2.1 bg names of the columns and the values' "$cResult|$cReason|$($swLabelsBg.SwResultFound)|$($swLabelsBg.SwResultMissing)|$($swLabelsBg.SwResultNotChecked)" ([regex]::Unescape('\u0420\u0435\u0437\u0443\u043b\u0442\u0430\u0442|\u041f\u0440\u0438\u0447\u0438\u043d\u0430|\u041d\u0430\u043c\u0435\u0440\u0435\u043d\u0430|\u041b\u0438\u043f\u0441\u0432\u0430|\u041d\u0435 \u0435 \u043f\u0440\u043e\u0432\u0435\u0440\u0435\u043d\u0430'))
    function Get-SwGroup([string]$Search, [string]$Key) { @($find | Where-Object { ($_.Search -eq $Search) -and ($_.$cResult -ceq $swLabelsBg[$Key]) } | ForEach-Object { $_.Computer }) -join ',' }
    $notRead = 'S-DEAD,S-FAIL,S-KRB,S-NODNS,S-NOWINRM,S-OFFLINE,S-OTHER'
    Test-Value '2.2.1 FindSoftware CSV: AnyDesk, the three groups' "$(Get-SwGroup 'AnyDesk' 'SwResultFound')|$(Get-SwGroup 'AnyDesk' 'SwResultMissing')|$(Get-SwGroup 'AnyDesk' 'SwResultNotChecked')" "S-PART-02,S-READ-01,S-SLOW|S-READ-02,S-READ-03|$notRead,S-PART-01,S-READERR"
    Test-Value '2.2.1 FindSoftware CSV: IObit*, the three groups' "$(Get-SwGroup 'IObit*' 'SwResultFound')|$(Get-SwGroup 'IObit*' 'SwResultMissing')|$(Get-SwGroup 'IObit*' 'SwResultNotChecked')" "S-READ-01,S-READ-02|S-READ-03,S-SLOW|$notRead,S-PART-01,S-PART-02,S-READERR"
    Test-Value '2.2.1 FindSoftware CSV: a program that is nowhere' "$(Get-SwGroup 'NoSuchProgram' 'SwResultFound')|$(Get-SwGroup 'NoSuchProgram' 'SwResultMissing')|$(Get-SwGroup 'NoSuchProgram' 'SwResultNotChecked')" "|S-READ-01,S-READ-02,S-READ-03,S-SLOW|$notRead,S-PART-01,S-PART-02,S-READERR"
    Test-Value '2.2.1 FindSoftware CSV: each of the 14 machines in exactly one group per search' ((@('AnyDesk', 'IObit*', 'NoSuchProgram') | ForEach-Object { $s = $_; $pairs = @($find | Where-Object { $_.Search -eq $s } | ForEach-Object { $_.Computer + '/' + $_.$cResult } | Select-Object -Unique); '{0}/{1}' -f $pairs.Count, @($pairs | ForEach-Object { $_.Split('/')[0] } | Select-Object -Unique).Count }) -join ',') '14/14,14/14,14/14'
    Test-Value '2.2.1 FindSoftware CSV: a reason for every machine not checked and only for them' (@($find | Where-Object { [bool]$_.$cReason -ne ($_.$cResult -ceq $swLabelsBg.SwResultNotChecked) }).Count) 0
    $reasonOf = @{}; foreach ($x in @($find | Where-Object { $_.Search -eq 'NoSuchProgram' })) { $reasonOf[$x.Computer] = $x.$cReason }
    Test-Value '2.2.1 FindSoftware CSV: the reasons' "$($reasonOf['S-OFFLINE'] -ceq $swLabelsBg.SwSkipOffline)|$($reasonOf['S-NODNS'] -ceq $swLabelsBg.SwSkipNoDns)|$($reasonOf['S-NOWINRM'] -ceq $swLabelsBg.SwSkipNoWinRm)|$($reasonOf['S-READERR'] -ceq ($swLabelsBg.SwSkipReadError + ': Requested registry access is not allowed.'))|$($reasonOf['S-PART-01'].StartsWith($swLabelsBg.SwSkipPartial + ': Registry::HKEY_USERS'))" 'True|True|True|True|True'
    $krbText = [regex]::Unescape('Kerberos 0x80090322, \u0432\u0442\u043e\u0440\u0438 \u043e\u043f\u0438\u0442 \u043d\u0435 \u0435 \u043f\u0440\u0430\u0432\u0435\u043d (\u0433\u0440\u0435\u0448\u043a\u0430\u0442\u0430 \u043d\u0435 \u0435 \u0432\u0440\u0435\u043c\u0435\u043d\u043d\u0430)')
    Test-Value '2.2.1 FindSoftware CSV: Kerberos 0x80090322, no second try, said in the reason' $reasonOf['S-KRB'] $krbText
    # The HTML: one line for the inventory, the found software, the denylist, not checked apart.
    $swHtml = [System.IO.File]::ReadAllText($swHtmlFile[0].FullName, [System.Text.Encoding]::UTF8)
    Test-Value '2.2.0 HTML: the inventory line' $swHtml.Contains('<p class="sw">' + (Get-Enc (Get-SwLabel $swLabelsBg 'SoftwareInventoryLine' @('15', '6', '8', $swInv[0].FullName))) + '</p>') $true
    Test-Value '2.2.0 HTML: no program list (could be a million rows)' "$($swHtml.Contains('7-Zip'))|$($swHtml.Contains('Google Chrome'))|$($swHtml.Contains('script&gt;alert'))|$($swHtml.Contains('<script>alert'))" 'False|False|False|False'
    # 2.2.1: found on X of Y checked, missing on Z, not checked N, and the missing machines.
    function Get-SwCounts([hashtable]$Labels, [string]$Found, [string]$Checked, [string]$Missing, [string]$Unchecked) {
        '<td class="nw">' + (Get-Enc (Get-SwLabel $Labels 'SoftwareFindCount' @($Found, $Checked))) + '<br>' + (Get-Enc (Get-SwLabel $Labels 'SoftwareMissingCount' @($Missing))) + '<br>' + (Get-Enc (Get-SwLabel $Labels 'SoftwareUncheckedCount' @($Unchecked))) + '</td>'
    }
    $findRow = '<tr><td class="nw">AnyDesk</td>' + (Get-SwCounts $swLabelsBg 3 5 2 9) + '<td>S-PART-02, S-READ-01, S-SLOW</td><td>S-READ-02, S-READ-03</td></tr>'
    $noneRow = '<tr><td class="nw">NoSuchProgram</td>' + (Get-SwCounts $swLabelsBg 0 4 4 10) + '<td class="swnone">' + (Get-Enc (Get-SwLabel $swLabelsBg 'SoftwareFindNone' @('4'))) + '</td><td>S-READ-01, S-READ-02, S-READ-03, S-SLOW</td></tr>'
    Test-Value '2.2.0 HTML: found software, per search, and clearly nowhere' "$($swHtml.Contains('<h2>' + (Get-Enc $swLabelsBg.SoftwareFindTitle) + '</h2>'))|$($swHtml.Contains($findRow))|$($swHtml.Contains('<tr><td class=' + $q + 'nw' + $q + '>IObit*</td>'))|$($swHtml.Contains($noneRow))" 'True|True|True|True'
    $skipStart = $swHtml.IndexOf('id="software-skipped"')
    $skipPart = if ($skipStart -ge 0) { $swHtml.Substring($skipStart) } else { '' }
    Test-Value '2.2.0 HTML: without WinRM is "not checked", not "not there"' "$($swHtml.Contains((Get-Enc (Get-SwLabel $swLabelsBg 'SoftwareNotCheckedNote' @('8')))))|$($skipPart.Contains('<td class=' + $q + 'nw' + $q + '>S-NOWINRM</td><td>' + (Get-Enc $swLabelsBg.SwSkipNoWinRm) + '</td>'))|$($skipPart.Contains('>S-DEAD</td><td>' + (Get-Enc (Get-SwLabel $swLabelsBg 'SwSkipDead')) + '</td>'))" 'True|True|True'
    Test-Value '2.2.0 HTML: every not checked machine with its reason' ((@('S-DEAD|SwSkipDead', 'S-FAIL|SwSkipFailed', 'S-KRB|SwSkipKerberos', 'S-NODNS|SwSkipNoDns', 'S-NOWINRM|SwSkipNoWinRm', 'S-OFFLINE|SwSkipOffline', 'S-OTHER|SwSkipOtherHost', 'S-READERR|SwSkipReadError', 'S-PART-01|SwSkipPartial', 'S-PART-02|SwSkipPartial') | Where-Object { $pair = $_.Split('|'); -not $skipPart.Contains('>' + $pair[0] + '</td><td>' + (Get-Enc (Get-SwLabel $swLabelsBg $pair[1])) + '</td>') }) -join ',') ''
    Test-Value '2.2.1 HTML: the notes about the partly read machines and the profiles' "$($swHtml.Contains((Get-Enc (Get-SwLabel $swLabelsBg 'SoftwarePartialNote' @('2')))))|$($swHtml.Contains((Get-Enc $swLabelsBg.SoftwareProfilesNote)))" 'True|True'
    $denyStart = $swHtml.IndexOf('id="software-deny"')
    $denyPart = if ($denyStart -ge 0) { $swHtml.Substring($denyStart, $swHtml.IndexOf('</section>', $denyStart) - $denyStart) } else { '' }
    Test-Value '2.2.0 HTML: denylist section' "$($denyPart.Contains((Get-Enc $swLabelsBg.SoftwareDenyTitle) + ' (5)'))|$($denyPart.Contains((Get-Enc (Get-SwLabel $swLabelsBg 'SoftwareDenyFile' @('Software-Denylist.txt', '13')))))" 'True|True'
    Test-Value '2.2.0 HTML: denylist rows' ((@([regex]::Matches($denyPart, '<tr><td class="nw">([^<]+)</td><td>[^<]*</td><td class="num">(\d+)</td><td>([^<]*)</td></tr>') | ForEach-Object { '{0}={1}:{2}' -f $_.Groups[1].Value, $_.Groups[2].Value, $_.Groups[3].Value })) -join ';') 'AnyDesk=3:S-PART-02, S-READ-01, S-SLOW;IObit=2:S-READ-01, S-READ-02;CCleaner=1:S-READ-02;Driver Booster=1:S-READ-02;TeamViewer=1:S-READ-01'
    Test-Value '2.2.0 HTML: the software after the workstations, before all machines' (($swHtml.IndexOf('<p class="sw">') -gt 0) -and ($swHtml.IndexOf('<p class="sw">') -lt $swHtml.IndexOf('id="all"'))) $true
    Test-Value '2.2.0 HTML: only the own filter script of the report' ([regex]::Matches($swHtml, '<script').Count) 1
    $swActionText = [System.IO.File]::ReadAllText($swActionHtml[0].FullName, [System.Text.Encoding]::UTF8)
    Test-Value '2.2.0 Action HTML without software' "$($swActionText.Contains('software-'))|$($swActionText.Contains('<p class=' + $q + 'sw' + $q + '>'))" 'False|False'
    Test-Value '2.2.0 status CSV: all 14 machines still checked' @(Import-Csv -LiteralPath $swStatusCsv[0].FullName).Count 14
    $swLogText = Get-Content -LiteralPath $swLog[0].FullName -Raw -Encoding UTF8
    Test-Value '2.2.0 log: the total time of the reading' ($swLogText -match 'Software: the reading took \d+\.\d sec in total on the machines \(in the same remote session\), average \d+\.\d\d sec, longest \d+\.\d sec on S-') $true
    Test-Value '2.2.0 log: read and not checked by reason' ($swLogText -match 'Software: read on 6 machines \(2 of them only in part\); not checked 8 \(Dead 1, NoDns 1, Offline 1, NoWinRm 1, Failed 1, OtherHost 1, ReadError 1, Kerberos 1\)\.') $true
    Test-Value '2.2.0 log: not found said' ($swLogText -match "FindSoftware 'NoSuchProgram': found on 0 of 4 machines read, missing on 4, not checked 10\.") $true
    Test-Value '2.2.1 log: found on X of Y machines read' ($swLogText -match "FindSoftware 'AnyDesk': found on 3 of 5 machines read, missing on 2, not checked 9\. Found on: S-PART-02, S-READ-01, S-SLOW") $true
}

# 2. -FindSoftware with -SoftwareOnly, en: only the software, the report says so on top.
Start-Sleep -Seconds 1
$beforeSw = @(Get-ChildItem -LiteralPath $reports -Filter '*_MOCK_*' | ForEach-Object { $_.FullName })
$logsBeforeSw = @(Get-ChildItem -LiteralPath $logs -Filter '*.log' | ForEach-Object { $_.FullName })
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -MockData $swMock -ConfigPath $enConfig -FindSoftware AnyDesk -SoftwareOnly | Out-Null
Test-Value '2.2.0 SoftwareOnly: exit code' $LASTEXITCODE 0
$newSw = Get-NewMockFiles $beforeSw
$onlyHtml = @($newSw | Where-Object { $_.Name -like 'ADComputerHealth_MOCK_*.html' })
$onlyFind = @($newSw | Where-Object { $_.Name -like 'FindSoftware_MOCK_*.csv' })
$swLog = Get-NewLogs $logsBeforeSw
Test-Value '2.2.0 SoftwareOnly: only the HTML and the FindSoftware CSV' "$($newSw.Count)|$($onlyHtml.Count)|$($onlyFind.Count)|$($swLog.Count)" '2|1|1|1'
if (($onlyHtml.Count -eq 1) -and ($onlyFind.Count -eq 1) -and ($swLog.Count -eq 1)) {
    $onlyText = [System.IO.File]::ReadAllText($onlyHtml[0].FullName, [System.Text.Encoding]::UTF8)
    $notice = '<p class="notice">' + (Get-Enc $swLabelsEn.SoftwareOnlyNotice) + '</p>'
    Test-Value '2.2.0 SoftwareOnly: the notice at the top, in English' "$($onlyText.StartsWith('<!DOCTYPE html><html lang=' + $q + 'en' + $q + '>'))|$($onlyText.Contains($notice))|$($onlyText.IndexOf($notice) -lt $onlyText.IndexOf('<section'))|$($onlyText.IndexOf('</p>') -lt $onlyText.IndexOf($notice))" 'True|True|True|True'
    Test-Value '2.2.0 SoftwareOnly: no statuses, no inventory line, denylist and not checked there' "$($onlyText.Contains('id=' + $q + 'all' + $q))|$($onlyText.Contains('>DNS_MISMATCH<'))|$($onlyText.Contains('<p class=' + $q + 'sw' + $q + '>'))|$($onlyText.Contains('id=' + $q + 'software-deny' + $q))|$($onlyText.Contains('id=' + $q + 'software-skipped' + $q))" 'False|False|False|True|True'
    Test-Value '2.2.0 SoftwareOnly: found in English' $onlyText.Contains((Get-SwCounts $swLabelsEn 3 5 2 9) + '<td>S-PART-02, S-READ-01, S-SLOW</td><td>S-READ-02, S-READ-03</td>') $true
    Test-Value '2.2.0 SoftwareOnly: no Cyrillic in the English report' ([regex]::Matches($onlyText, '[\u0400-\u04FF]+').Count) 0
    $onlyRows = @(Import-Csv -LiteralPath $onlyFind[0].FullName -Encoding UTF8)
    Test-Value '2.2.1 SoftwareOnly: FindSoftware CSV in English, the three groups' ((@('Found', 'Missing', 'Not checked') | ForEach-Object { $k = $_; '{0}={1}' -f $k, (@($onlyRows | Where-Object { $_.Result -ceq $k } | ForEach-Object { $_.Computer }) -join ',') }) -join ';') 'Found=S-PART-02,S-READ-01,S-SLOW;Missing=S-READ-02,S-READ-03;Not checked=S-DEAD,S-FAIL,S-KRB,S-NODNS,S-NOWINRM,S-OFFLINE,S-OTHER,S-PART-01,S-READERR'
    Test-Value '2.2.1 SoftwareOnly: no Cyrillic in the English CSV' ([regex]::Matches([System.IO.File]::ReadAllText($onlyFind[0].FullName, [System.Text.Encoding]::UTF8), '[\u0400-\u04FF]').Count) 0
    $onlyLog = Get-Content -LiteralPath $swLog[0].FullName -Raw -Encoding UTF8
    Test-Value '2.2.0 SoftwareOnly: log' "$($onlyLog -match 'Software only: no status report, no Action, Cleanup or Verify file and no mail\.')|$($onlyLog -match 'Finished in \d\d:\d\d:\d\d, 14 computers \(software only\)\.')|$($onlyLog -match 'nltest|Secure channel DC')" 'True|True|False'
}

# 3. -SoftwareOnly alone stops, in both languages, before any report.
$beforeSw = @(Get-ChildItem -LiteralPath $reports -Filter '*_MOCK_*' | ForEach-Object { $_.FullName })
$stopText = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -MockData $swMock -ConfigPath $bgConfig -SoftwareOnly 2>&1 | Out-String)
Test-Value '2.2.0 -SoftwareOnly alone: exit code 1' $LASTEXITCODE 1
$onlyBg = [regex]::Unescape('-SoftwareOnly \u0440\u0430\u0431\u043e\u0442\u0438 \u0441\u0430\u043c\u043e \u0437\u0430\u0435\u0434\u043d\u043e \u0441 -Inventory \u0438\u043b\u0438 -FindSoftware')
Test-Value '2.2.0 -SoftwareOnly alone: the message in BG and EN' "$($stopText.Contains($onlyBg))|$($stopText.Contains('-SoftwareOnly works only together with -Inventory or -FindSoftware'))" 'True|True'
Test-Value '2.2.0 -SoftwareOnly alone: no report' (Get-NewMockFiles $beforeSw).Count 0

# 4. Through the starter a name comes without quotes; quotes in it stop the run with a hint.
$stopText = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -MockData $swMock -ConfigPath $bgConfig -FindSoftware "'AnyDesk'" 2>&1 | Out-String)
Test-Value '2.2.0 -FindSoftware with quotes: exit code 1' $LASTEXITCODE 1
Test-Value '2.2.0 -FindSoftware with quotes: the hint' $stopText.Contains('must not start or end with a quote (through Start-ADComputerHealth.cmd give one name without quotes)') $true
Test-Value '2.2.0 -FindSoftware with quotes: no report' (Get-NewMockFiles $beforeSw).Count 0

# --- A bad mock file must stop the run, and no report may appear -------------------
$badFile = Join-Path $here 'bad-mock.tmp.json'
Set-Content -LiteralPath $badFile -Value '{ "computers": [ { "Name": "bad name!" } ] }' -Encoding ASCII
try {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -MockData $badFile -ConfigPath $bgConfig | Out-Null
    Test-Value 'bad mock file stops the run' $LASTEXITCODE 1
} finally {
    Remove-CheckedItem -Path $badFile -AllowedRoots @($here) -Force
    Remove-TempConfigs
}

Write-Host "PASS=$($script:Passed) FAIL=$($script:Failed)"
if ($script:Failed -gt 0) { exit 1 }
exit 0
