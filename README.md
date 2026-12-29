# Identity Lifecycle & Access Governance Lab

PowerShell automation for the identity lifecycle in Active Directory: **joiner / mover / leaver provisioning**
driven by an HR source, **role-based access** from a role matrix, and an **access review** that flags orphaned, stale
and over-privileged accounts and applies reviewer decisions, with an audit trail for every change.

It is a small, readable model of what IGA platforms such as SailPoint Identity Security Cloud do at enterprise
scale, built so each step can be inspected.

> All people, employee IDs, accounts and the `lab.local` domain in this repo are fictional.

![tests](https://github.com/BryanJ417/identity-lifecycle-lab/actions/workflows/tests.yml/badge.svg)

## What it does

```mermaid
flowchart LR
    HR[(HR source<br/>hr_source.csv)] -->|validate| PLAN
    RM[(Role matrix<br/>Dept + Title → groups)] --> PLAN
    AD[(Active Directory)] -->|read accounts,<br/>correlate on EmployeeID| PLAN
    PLAN[JML plan<br/>Joiner · Mover · Leaver<br/>Suspend · Resume · Rehire] -->|-PlanOnly / -WhatIf| REVIEW1{Review}
    REVIEW1 -->|apply| AD
    PLAN --> LOG[(Audit log CSV)]
    AD --> AR[Access review<br/>Orphaned · Stale · Over-privileged]
    HR --> AR
    RM --> AR
    AR --> WS[Worksheet CSV + HTML report]
    WS -->|manager decisions<br/>Approve / Revoke| REM[Remediation]
    REM --> AD
    REM --> LOG
```

| Capability | How |
|---|---|
| Authoritative source | HR CSV validated row by row; bad rows are rejected with a reason and never processed |
| Correlation | Accounts are matched to people on `EmployeeID`; duplicates stop processing for that person |
| Lifecycle states | `PreHire`, `Active`, `Leave`, `Terminated` derived from HR status and dates |
| Joiner | `first.last` account (collision-safe, 20-char limit), department OU, HR attributes, role groups, manager link, temporary password that must be changed at logon |
| Mover | Attribute update, OU move, old role groups removed **before** new ones are added |
| Leaver | Disable first → strip groups → move to `OU=Disabled` → stamp description |
| Leave / return / rehire | Suspend keeps access; Resume re-enables; Rehire restores from the Disabled OU |
| Access review | Orphaned, Stale and Over-privileged rules, routed to the account's manager, CSV worksheet + HTML report |
| Remediation | Applies Approve / Revoke decisions, records exceptions and pending items |
| Audit | Every executed step and every review decision written to CSV with a run ID |

## Safety controls

- **Plan before change**: `-PlanOnly` prints and saves the plan; `-WhatIf` shows every action without making it.
- **Explicit termination only**: someone missing from the HR file is never deprovisioned, so a truncated export
  cannot cause mass deprovisioning. Missing people show up as orphaned in the review instead.
- **Leaver threshold**: the run stops if it would deprovision more than `MaxLeaversPerRun` people, unless `-Force`.
- **Managed vs unmanaged groups**: JML only adds and removes `RG-*` groups. Anything else is left for a human
  decision in the access review.
- **Idempotent**: running the same HR file twice makes no changes the second time.
- **No secrets in logs**: temporary passwords go only to an explicitly requested export file.

## Quick start (no domain needed)

Runs the whole scenario against a JSON stand-in for Active Directory: two weeks of HR changes, an access review,
reviewer decisions, and a re-review.

```powershell
git clone https://github.com/BryanJ417/identity-lifecycle-lab.git
cd identity-lifecycle-lab
./scripts/Start-LabDemo.ps1
```

Output lands in `out/demo/`. A committed copy is in [`docs/sample-output/`](docs/sample-output/), including the
[access review report](docs/sample-output/access-review-report-2026-11-09.html) and the
[JML audit log](docs/sample-output/jml-audit-log.csv).

**Scenario results**

| Stage | Result |
|---|---|
| Week 1 sync (2026-11-02) | 7 joiners (incl. a pre-hire and a `chris.wong2` name collision), 1 leaver, 1 reconcile: 47/47 steps succeeded |
| Week 2 sync (2026-11-09) | 2 movers, 1 leave of absence, 1 leaver, 1 joiner, 1 termination scheduled for later: 25/25 steps succeeded |
| Re-run of week 2 | 17 × NoChange (idempotent) |
| Access review | 20 accounts, 8 findings: 2 orphaned, 2 stale, 4 over-privileged (3 High) |
| Decisions applied | 5 remediated, 2 approved exceptions, 1 already remediated |
| Re-review | 3 findings: the 2 exceptions + 1 residual group the first campaign missed |

## Running against Active Directory

See [docs/lab-setup.md](docs/lab-setup.md) for the Proxmox domain controller build. In short:

```powershell
.\lab\Initialize-LabDirectory.ps1 -SeedReviewScenarios          # OUs, role groups, review test accounts
.\scripts\Invoke-JMLSync.ps1 -Provider AD -PlanOnly              # review the plan
.\scripts\Invoke-JMLSync.ps1 -Provider AD                        # apply
.\scripts\Invoke-AccessReview.ps1 -Provider AD                   # campaign: worksheet + HTML report
.\scripts\Complete-AccessReview.ps1 -Provider AD -WorksheetPath <completed.csv> -WhatIf
```

## Runbooks

| Runbook | Covers |
|---|---|
| [01 Onboarding](docs/runbooks/01-onboarding.md) | Joiner, pre-hire, mover, credential handoff, verification, rollback |
| [02 Deprovisioning](docs/runbooks/02-deprovisioning.md) | Leaver, urgent termination, leave of absence, rehire, safety stop |
| [03 Access review](docs/runbooks/03-access-review.md) | Campaign generation, reviewer decisions, remediation, re-review, evidence |

Each runbook ends with its test and validation results: automated test IDs, scenario evidence, and a lab
validation checklist for the AD run.

## Tests

61 Pester tests cover HR validation, naming, lifecycle states, every JML event, the safety stop, `-WhatIf`,
audit logging, failure handling, every review rule, remediation, and the AD provider (with AD cmdlets mocked).

The results in this repo come from the mock directory and mocked AD cmdlets. A run against a real domain controller is
not recorded yet; the lab validation tables in the runbooks are still blank.

```powershell
Install-Module Pester -MinimumVersion 5.3 -Scope CurrentUser   # once
./tests/Invoke-LabTests.ps1                                     # writes docs/test-results.md
```

Latest results: [docs/test-results.md](docs/test-results.md). CI runs the suite on Windows PowerShell 5.1,
PowerShell 7 on Windows, and PowerShell 7 on Linux.

## How this maps to IGA concepts (SailPoint ISC)

| This lab | IGA / SailPoint ISC equivalent |
|---|---|
| `hr_source.csv` + `Import-HRSource` | Authoritative source + aggregation |
| EmployeeID matching | Identity correlation |
| `Get-LifecycleState` | Lifecycle states (prehire, active, leave, terminated) |
| `role-matrix.csv` | Roles / access profiles assigned by identity attributes |
| `ADDirectoryProvider` | Source connector (Active Directory) |
| `Get-JMLPlan` → `Invoke-JMLPlan` | Identity refresh → provisioning |
| Orphaned / uncorrelated accounts | Uncorrelated accounts report |
| Access review worksheet + remediation | Certification campaign with manager reviewers and revocation |
| Audit CSV | Account activity / audit events |

## Repository layout

```
config/          lab.config.psd1 (OUs, thresholds, privileged groups), role-matrix.csv
data/            HR source (week 1, week 2), mock directory seed, demo review decisions
lab/             Initialize-LabDirectory.ps1 - builds OUs, groups and test scenarios in AD
scripts/         Invoke-JMLSync, Invoke-AccessReview, Complete-AccessReview, Start-LabDemo
src/IdentityLab/ the module: providers, JML engine, access review
tests/           Pester suite and runner
docs/            runbooks, lab setup, test results, sample output
```

## Roadmap

- OpenLDAP provider, so the same HR source drives a second (Linux) directory
- Exception register, so approved findings are not re-flagged until they expire
- Entra ID provider via Microsoft Graph
- Create ITSM tickets for review findings instead of a CSV worksheet

## License

MIT
