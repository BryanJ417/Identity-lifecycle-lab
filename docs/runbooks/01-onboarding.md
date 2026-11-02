# Runbook 01 — Onboarding (Joiner) and role change (Mover)

| | |
|---|---|
| **Owner** | IAM / Service Desk |
| **Trigger** | New or changed record in the HR source (`data/hr_source.csv`) |
| **Tooling** | `scripts/Invoke-JMLSync.ps1`, `config/role-matrix.csv` |
| **Related** | [02 Deprovisioning](02-deprovisioning.md) · [03 Access review](03-access-review.md) · [Test results](../test-results.md) |

## 1. Purpose and scope

Create directory accounts for new hires and keep access correct when someone changes department or title. Access is
granted **only** through role groups (`RG-*`) mapped from Department + Title in the role matrix. One-off requests for
access outside a role go through the access-request process, not this runbook.

| Event | When it happens | What the engine does |
|---|---|---|
| **Joiner** | HR record exists, no account has its EmployeeID | Creates `first.last` in `OU=<Department>`, sets HR attributes, grants role groups, links manager |
| **Pre-hire** | Joiner whose StartDate is in the future | Same as Joiner but the account is created **disabled**, so access is ready on day one |
| **Resume** | Pre-hire start date reached / return from leave | Enables the account |
| **Mover** | Department or Title differs from the account | Updates attributes, moves OU if the department changed, removes old `RG-*` groups, then adds new ones |
| **Reconcile** | Same role, but managed groups / manager drifted | Puts managed groups and manager back to what the role says |

## 2. Preconditions

- [ ] Role groups exist in AD (`lab/Initialize-LabDirectory.ps1` creates them from the role matrix).
- [ ] The person's Department/Title has a row in `config/role-matrix.csv`. If not, the plan shows a
      *"No role-matrix entry"* warning and only baseline + department access is granted — add the row first.
- [ ] HR record has: EmployeeID, FirstName, LastName, Department, Title, Status = `Active`, StartDate.
- [ ] You are running as an account with rights to create users in `OU=LabUsers` and manage `RG-*` groups.

## 3. Procedure

### Step 1 — Validate the HR file and review the plan (no changes)

```powershell
.\scripts\Invoke-JMLSync.ps1 -Provider AD -PlanOnly
```

Check the output:

- **Rejected rows** (`WARNING: HR line N ... rejected`) — fix them in the HR source. Rejected rows are never processed.
- **Joiner rows** — confirm the generated account name. Name collisions get a number (`chris.wong` → `chris.wong2`).
- **Mover rows** — confirm the department/title change is expected.
- **Warnings** — missing role-matrix entry, manager without an account, scheduled terminations.

The plan is saved as `out/logs/jml-plan-<runid>.json` for the change record.

### Step 2 — Dry run (optional, recommended for large changes)

```powershell
.\scripts\Invoke-JMLSync.ps1 -Provider AD -WhatIf
```

Prints every action as `What if: ...` without touching AD.

### Step 3 — Apply

```powershell
.\scripts\Invoke-JMLSync.ps1 -Provider AD -CredentialExportPath C:\Secure\onboarding-creds.csv
```

- Every step is written to `out/logs/jml-audit-<yyyy-MM>.csv` (who/what/result). Passwords are never logged.
- The run exits with code 1 if any step failed; failed steps are listed as warnings.
- If an account cannot be created, the rest of that person's steps are skipped; everyone else continues.

### Step 4 — Hand over credentials

New accounts get a random 16-character temporary password and **must change it at first logon**.

1. Deliver each temporary password to the hiring manager through an approved secure channel, recorded on the onboarding ticket.
2. Delete the credential export file when done.
3. If `-CredentialExportPath` was not used, the Service Desk issues the first password with a standard reset on the
   start date (`Set-ADAccountPassword -Reset`, then *User must change password at next logon*).

### Step 5 — Verify

```powershell
$sam = 'tom.reilly'
Get-ADUser $sam -Properties EmployeeID, Department, Title, Manager, Enabled, MemberOf |
    Select-Object SamAccountName, EmployeeID, Department, Title, Enabled, DistinguishedName,
        @{ n = 'Manager'; e = { ($_.Manager -split ',')[0] } },
        @{ n = 'Groups'; e = { ($_.MemberOf | ForEach-Object { ($_ -split ',')[0] -replace 'CN=' }) -join ', ' } }

# Expected groups for the role
Import-Module .\src\IdentityLab\IdentityLab.psd1
$cfg = Import-LabConfig .\config\lab.config.psd1
Get-RoleEntitlements -Department Finance -Title Accountant -RoleMatrix (Import-RoleMatrix .\config\role-matrix.csv) -Config $cfg
```

Pass criteria: account in `OU=<Department>`, EmployeeID matches HR, groups equal the role entitlements, manager set,
enabled (or disabled if pre-hire), and re-running `-PlanOnly` shows **NoChange** for that person.

## 4. Mover notes

- HR is the source of truth. **Change the HR record, not AD.** A manual change to an `RG-*` group is reverted on the
  next sync (Reconcile); a manual non-`RG-*` group is left alone but is flagged by the access review.
- Old access is removed **before** new access is added, so the person never holds both roles at once.
- A Mover into a privileged role (e.g. Systems Administrator → `RG-IT-ServerAdmins`) should have manager approval on
  the HR change ticket.

## 5. Rollback

| Situation | Action |
|---|---|
| Joiner created from a wrong HR record | Correct the HR record (Status `Terminated` with today's EndDate) and rerun — the Leaver process disables the account and removes access. Do not delete; keep the audit trail. |
| Wrong department/title applied | Correct the HR record and rerun; the engine moves the account back and swaps groups. |
| Partial failure (e.g. group missing) | Fix the cause (create the group / fix the role matrix) and rerun. The engine is idempotent: completed steps are not repeated. |

## 6. Test and validation results

### 6.1 Automated tests (Pester) — see [test-results.md](../test-results.md)

| ID | Check | Result |
|---|---|---|
| TC-HR-01…07 | HR file validation: required fields, status values, dates, duplicate EmployeeIDs, missing columns | Pass |
| TC-ON-01 | Joiner gets correct OU, UPN, EmployeeID, attributes; enabled | Pass |
| TC-ON-02 | Joiner gets exactly the role groups | Pass |
| TC-ON-03 | Pre-hire created disabled with access staged; enabled on start date | Pass |
| TC-ON-04 | Account naming: ASCII lowercase, collisions numbered, 20-character limit | Pass |
| TC-ON-05 | Manager linked, including a manager who joins in the same run | Pass |
| TC-ON-06 | Warning when Department/Title has no role-matrix entry | Pass |
| TC-MV-01 | Title change swaps managed groups, keeps unmanaged groups | Pass |
| TC-MV-02 | Department change moves OU and replaces all department access | Pass |
| TC-MV-03 | Old access removed before new access is added | Pass |
| TC-EX-01 | Second run after applying makes no changes (idempotent) | Pass |
| TC-EX-02 | `-WhatIf` changes nothing and writes no audit log | Pass |
| TC-EX-03 | One audit row per executed step | Pass |
| TC-EX-04 | Failed step is logged and the run continues | Pass |
| TC-AD-02 | AD provider creates users with a temporary password and change-at-logon | Pass |

### 6.2 Scenario validation (mock directory, `scripts/Start-LabDemo.ps1`)

| Run | Input | Expected | Observed |
|---|---|---|---|
| Week 1 (2026-11-02) | `hr_source.csv`, 16 HR records, 9 existing accounts | 7 joiners (1 pre-hire, 1 name collision), 1 reconcile | Joiner=7, Leaver=1, Reconcile=1, NoChange=7 · 47/47 steps succeeded |
| Name collision | Two people named Chris Wong | Second gets `chris.wong2` | `chris.wong`, `chris.wong2` |
| Pre-hire | Sofia Rossi, start 2026-11-16 | Created disabled with Software Engineer access | Created disabled, 4 role groups, manager set |
| Reconcile | Nadia Haddad missing `RG-Sales-CRM-Manager` | Group added | Added |
| Week 2 (2026-11-09) | `hr_source_week2.csv` | Lena (title) and Kevin (Sales → Engineering) are movers; Jordan joins | Mover=2, Joiner=1 · 25/25 steps succeeded |
| Kevin Brooks mover | Sales / Account Executive → Engineering / Software Engineer | Move OU, remove 3 Sales groups, add 3 Engineering groups, new manager | 9 steps, all succeeded ([audit log](../sample-output/jml-audit-log.csv)) |
| Idempotency | Same HR file again | No changes | NoChange=17 |

### 6.3 Lab validation (Active Directory on Proxmox) — complete after running against the DC

| # | Check | Result | Date | Evidence |
|---|---|---|---|---|
| L-ON-1 | `Initialize-LabDirectory.ps1` created OUs and RG groups | | | |
| L-ON-2 | `-PlanOnly` against AD shows the expected joiners | | | |
| L-ON-3 | Sync creates accounts; spot-check 3 accounts with the Step 5 command | | | |
| L-ON-4 | New user logs on to a domain-joined client and is forced to change password | | | |
| L-ON-5 | Mover (week 2 file): OU and groups changed in ADUC | | | |
| L-ON-6 | Re-run shows NoChange | | | |
