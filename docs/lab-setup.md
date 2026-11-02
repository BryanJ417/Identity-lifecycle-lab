# Lab setup — Active Directory on Proxmox

This is how to run IdentityLab against a real domain controller. The mock directory (`scripts/Start-LabDemo.ps1`)
needs none of this.

## 1. Domain controller VM

| Setting | Value |
|---|---|
| OS | Windows Server 2022 Evaluation (free 180-day ISO from Microsoft) |
| VM | 2 vCPU, 4 GB RAM, 60 GB disk, VirtIO network (load the VirtIO driver ISO during install) |
| Network | Static IP on the lab bridge, e.g. `10.10.10.10/24`, DNS = itself after promotion |
| Hostname | `DC01` |

Promote it (elevated PowerShell on the VM):

```powershell
Rename-Computer -NewName DC01 -Restart
Install-WindowsFeature AD-Domain-Services -IncludeManagementTools
Install-ADDSForest -DomainName 'lab.local' -DomainNetbiosName 'LAB' -InstallDns -Force   # prompts for the DSRM password, then reboots
```

If you use a different domain name, update `DomainDN`, `UpnSuffix`, `UsersOU`, `DisabledOU` and `GroupsOU` in
`config/lab.config.psd1`.

Optional, for realistic logon data: a Windows 10/11 client VM joined to `lab.local`. Logging on as a few of the lab
users populates `LastLogonDate`, which the Stale checks read.

## 2. Get the code on the DC

```powershell
git clone https://github.com/BryanJ417/identity-lifecycle-lab.git C:\identity-lifecycle-lab
cd C:\identity-lifecycle-lab
Set-ExecutionPolicy -Scope Process Bypass
```

Works in Windows PowerShell 5.1 (built in) and PowerShell 7. The AD provider needs the `ActiveDirectory` module,
which is already present on a DC (or install RSAT on a management workstation).

## 3. Build the directory structure

```powershell
.\lab\Initialize-LabDirectory.ps1 -WhatIf                 # preview
.\lab\Initialize-LabDirectory.ps1 -SeedReviewScenarios    # OUs, RG groups, and accounts for the review to catch
```

## 4. Run the scenario against AD

```powershell
# Week 1: joiners, a leaver, a pre-hire
.\scripts\Invoke-JMLSync.ps1 -Provider AD -HRSourcePath .\data\hr_source.csv -PlanOnly
.\scripts\Invoke-JMLSync.ps1 -Provider AD -HRSourcePath .\data\hr_source.csv -CredentialExportPath C:\Secure\creds.csv

# Simulate manual access drift that the review should catch
.\lab\Initialize-LabDirectory.ps1 -SeedDrift

# Week 2: movers, leave of absence, a leaver, a new joiner
.\scripts\Invoke-JMLSync.ps1 -Provider AD -HRSourcePath .\data\hr_source_week2.csv

# Access review. -AsOfDate in the future makes never-logged-on accounts show as stale in a fresh lab.
.\scripts\Invoke-AccessReview.ps1 -Provider AD -HRSourcePath .\data\hr_source_week2.csv
.\scripts\Invoke-AccessReview.ps1 -Provider AD -HRSourcePath .\data\hr_source_week2.csv -AsOfDate (Get-Date).AddDays(120)
```

In AD everyone in `hr_source.csv` is a new joiner on the first run, because the lab starts empty. In the mock,
several employees already exist. Expect different week-1 counts; week 2 behaves the same.

Fill in the **Lab validation** table at the end of each runbook as you go (screenshots of ADUC and the audit CSV make
good evidence).

## 5. Reset

```powershell
# Remove everything under OU=LabUsers (turn off accidental-deletion protection first)
Get-ADOrganizationalUnit -SearchBase 'OU=LabUsers,DC=lab,DC=local' -Filter * | Set-ADObject -ProtectedFromAccidentalDeletion $false
Remove-ADOrganizationalUnit 'OU=LabUsers,DC=lab,DC=local' -Recursive -Confirm:$false
```

This removes every lab user, group and seeded account, since they all live under `OU=LabUsers`.

Or snapshot the VM in Proxmox right after promotion and roll back.
