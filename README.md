# ADComputerHealth

Download the packaged release and docs: https://vindexultra.pro/apps/adcomputerhealth

A read-only health report for the computers in an Active Directory domain, written in PowerShell. It checks every enabled computer object, gives it one status, says what supports that status and what speaks against it, and writes the result as CSV and HTML. It can also list the software installed on the computers.

Nothing is changed in Active Directory or on the computers. The script only writes its own reports and logs, next to itself.

## What it does

The checks run in this order:

1. Active Directory: one paged LDAP query reads the computer objects (last logon, age of the machine password).
2. Network: DNS, ping and the WinRM port, in parallel.
3. Remote, in one WinRM session per computer: the name of the computer, the secure channel (`nltest /sc_query`), the last successful Group Policy processing and its errors, the clock offset from the domain controller, the last restart.
4. Identity: when WinRM fails, the name in the RDP certificate and the PTR record show whether another computer answers on the address.

Every status has a confidence level:

- Confirmed: two different methods support it and nothing speaks against it.
- Likely: one method supports it.
- Unverified: something speaks against it, or there is not enough data.

The reports are in English or Bulgarian. `Language = 'auto'` in `config.psd1` follows the display language of Windows. The log is always in English.

## Requirements

- Windows PowerShell 5.1 or PowerShell 7 on a domain-joined Windows computer. No external modules.
- The ActiveDirectory module (RSAT) on that computer.
- LDAP (TCP 389) to a domain controller.
- WinRM (TCP 5985) to the computers that are checked.
- UDP 123 from the computers to a domain controller, for the clock offset. If it is blocked, the report is still made without that value.
- Optional: TCP 3389, 135 and 445 to the computers, for the extra checks when WinRM does not answer.

## Required rights

- Read access to Active Directory. Any domain user has it.
- Local administrator on the computers that are checked.

Domain Admin is not needed and not recommended. The check between the domain controllers needs remote access to them. Without it the log says so and the run continues. To turn it off, set `DcCheckFromDcs = $false` in `config.psd1`.

## How to run

Windows marks downloaded files, and the execution policy may block scripts. In PowerShell, in the folder of the script:

```powershell
Get-ChildItem -Recurse -File | Unblock-File
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
.\ADComputerHealth.ps1 -ComputerName PC-001, PC-002
```

`-Scope Process` is valid only for the current window. Start with one or two computers, then one OU, then the whole domain:

```powershell
.\ADComputerHealth.ps1 -SearchBase "OU=Office1,DC=example,DC=local"
.\ADComputerHealth.ps1
```

`Start-ADComputerHealth.cmd` does the same with a double click: it unblocks the files in its folder and starts the script with an execution policy that is valid only for that run. It passes parameters on, for example `Start-ADComputerHealth.cmd -ComputerName PC-001`. For a list of names use PowerShell.

If Group Policy requires signed scripts (`Get-ExecutionPolicy -List` shows AllSigned for MachinePolicy or UserPolicy), these steps are not enough and the script has to be signed by your organization.

To see the reports without a domain, use the made-up data from the tests:

```powershell
.\ADComputerHealth.ps1 -MockData .\tests\mock-computers.json
```

## Parameters

| Parameter | Meaning |
|---|---|
| none | All enabled computers of the domain, without the domain controllers |
| `-ComputerName` | Only these computers |
| `-SearchBase` | Only this OU |
| `-Inventory` | Also lists all installed software |
| `-FindSoftware` | Also searches for programs by name |
| `-SoftwareOnly` | Only the software, without the health checks. Needs `-Inventory` or `-FindSoftware` |
| `-MockData` | Ready results from a JSON file. No network or Active Directory call is made |

All settings are in `config.psd1`, with a comment for each one. The texts of the reports are in `actions.json`.

## Installed software

The software is read from the Uninstall keys of the registry, for the whole computer and for the users who are logged on. `Win32_Product` is not used.

```powershell
.\ADComputerHealth.ps1 -Inventory
.\ADComputerHealth.ps1 -FindSoftware 'AnyDesk' -SoftwareOnly
.\ADComputerHealth.ps1 -FindSoftware 'AnyDesk', 'TeamViewer', 'IObit*'
```

- `-Inventory` writes `Software_<date>.csv` with one row per program and computer.
- `-FindSoftware` looks for a part of the program name. Case does not matter and `*` is a wildcard. It writes `FindSoftware_<date>.csv`, where every computer is in exactly one group for every name:
  - Found: the program is there.
  - Missing: the software of the computer was read in full and the program is not there.
  - Not checked: the computer was off, did not answer, or was read only in part. The Reason column says why. Such a computer is never counted as Missing.
- `-SoftwareOnly` skips the health checks, so the run is shorter.

`Software-Denylist.txt` is a sample list of software that is not allowed. With `-Inventory` or `-FindSoftware` the HTML report shows where such software was found. Edit the list to match your own policy, or delete the file to hide the section.

## Output

The reports are written to `Reports\` and the logs to `Logs\`:

| File | Content |
|---|---|
| `ADComputerHealth_<date>.csv`, `.html` | All computers |
| `Action_<date>.csv`, `.html` | Only the computers that need attention, with the reason and what to do |
| `Cleanup_<date>.csv` | Old computer objects that nothing answers for |
| `Verify_<date>.ps1` | A read-only script that checks the Likely and Unverified results once more (beta) |
| `Software_<date>.csv`, `FindSoftware_<date>.csv` | The installed software, when asked for |

Example from the made-up test data, a few rows and columns of the full CSV:

| Status | Name | Confidence | Evidence |
|---|---|---|---|
| SECURE_CHANNEL_BROKEN | PC-021 | Confirmed | nltest 0x5, last successful GPO at 22.12.2026 11:33 |
| ACCESS_ERROR | PC-008 | Confirmed | WinRM does not work on the second try either, the RDP certificate has the name of the machine |
| TIME_SKEW | PC-023 | Likely | SNTP: difference -3600.3 s; the difference is almost exactly 1 h: probably a wrong time zone or a local time set by hand |
| NO_AD_CONTACT_OFFLINE | PC-024 | Unverified | old machine password (200 days), nothing answers at the address, but logs on to the domain (last time 10 days ago) |
| DEAD | PC-026 | Confirmed | no logon to the domain for 400 days, nothing answers at the address |

A software search, `FindSoftware_<date>.csv`:

```text
"Search","Computer","Program","Version","Scope","Result","Reason"
"AnyDesk","S-SLOW","AnyDesk","7.1.0","Machine","Found",""
"AnyDesk","S-READ-02","","","","Missing",""
"AnyDesk","S-NODNS","","","","Not checked","no address in DNS"
"AnyDesk","S-KRB","","","","Not checked","Kerberos 0x80090322, no second try was made (the error is not temporary)"
```

The reports and logs contain names and addresses of your computers. The `.gitignore` in this repository leaves them out of commits.

## Statuses

From the most to the least severe:

| Status | Meaning |
|---|---|
| NO_AD_CONTACT_ONLINE | Old machine password, but the computer is on and its identity is confirmed. Probably a broken trust |
| NO_AD_CONTACT_UNVERIFIED | The same, but it is not confirmed that the address belongs to this computer |
| SECURE_CHANNEL_BROKEN | `nltest` reports a broken trust |
| ACCESS_ERROR | The computer answers, but the remote check fails |
| DNS_MISMATCH | Another computer answers on the address |
| TIME_SKEW | The clock differs from the domain controller by more than 300 seconds |
| GPO_ERROR | The last Group Policy processing failed |
| GPO_STALE | No successful Group Policy processing in the last 24 hours |
| NO_WINRM | The computer answers ping, but the WinRM port is closed |
| NO_AD_CONTACT_OFFLINE | Old machine password and the computer does not answer |
| NO_DNS | The name is not in DNS |
| OFFLINE | No ping and no WinRM port |
| DEAD | No logon to the domain for more than 180 days |
| OK | All checks passed |

A failed WinRM connection gets a second try with a longer limit. There are two exceptions: a Kerberos refusal because of the clock, which already proves the problem, and Kerberos 0x80090322, because the error is not temporary.

## Limitations

- The report shows the state at the time of the run. A computer that is off is OFFLINE, not broken.
- A program installed only in the profile of a user who is not logged on is not visible, so the computer may be shown as Missing for it.
- Without WinRM there is no Group Policy, clock, secure channel or software data for that computer.
- In a large domain a run can take 20 to 30 minutes, mostly because of the computers that answer slowly.
- `lastLogonTimestamp` is replicated with a delay of up to 14 days. The age limits take this into account.
- Before you disable or delete computer objects, check the list in `Cleanup_<date>.csv` yourself.
- The Verify script is beta. Treat its result as help for a manual check, not as a final verdict.

## Tests

The tests use made-up data and do not contact a domain or other computers.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-MockData.ps1

$box = Join-Path $env:TEMP ('adch_' + (Get-Date -Format yyyyMMdd_HHmmss))
New-Item -ItemType Directory $box | Out-Null
Copy-Item .\ADComputerHealth.ps1, .\config.psd1 $box
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Offline.ps1 -Sandbox $box
```

`Test-Offline.ps1` needs an elevated window, because a few checks read the Group Policy event log of the local computer. It also passes in PowerShell 7 (`pwsh`). `Test-MockData.ps1` runs only in Windows PowerShell 5.1.

The changes by version are in [CHANGELOG.md](CHANGELOG.md).

## License

MIT, see [LICENSE](LICENSE).

## More free tools by VindexUltra

Other free tools are listed at https://vindexultra.pro/apps
