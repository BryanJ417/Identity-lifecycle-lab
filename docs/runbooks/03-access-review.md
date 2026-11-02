# Runbook 03 — Access review (certification campaign)

| | |
|---|---|
| **Owner** | IAM (campaign owner); reviewers are each account's manager |
| **Cadence** | Quarterly for all accounts; monthly for privileged groups |
| **Tooling** | `scripts/Invoke-AccessReview.ps1`, `scripts/Complete-AccessReview.ps1` |
| **Related** | [01 Onboarding](01-onboarding.md) · [02 Deprovisioning](02-deprovisioning.md) · [Test results](../test-results.md) |

## 1. Purpose

JML keeps role access correct, but access still drifts: manual grants, accounts created outside the process, old
admin rights, people who stop logging on. The review finds those cases, sends each one to an accountable reviewer for
a decision, applies the decisions, and keeps the evidence.

## 2. What gets flagged

| Category | Rule | Severity | Recommended action |
|---|---|---|---|
| **Orphaned** | Enabled account with no EmployeeID | Medium (High if privileged) | Disable account |
| **Orphaned** | EmployeeID not in the HR source | Medium (High if privileged) | Disable account |
| **Orphaned** | HR says Terminated but the account is enabled | High | Disable account |
| **Stale** | No logon in more than `StaleAfterDays` (90) | Medium (High if privileged) | Disable account |
| **Stale** | Never logged on, created more than `NeverLoggedOnGraceDays` (14) ago | Medium (High if privileged) | Disable account |
| **Over-privileged** | Group not in the person's role entitlements | Medium | Remove group |
| **Over-privileged** | Privileged group (Domain Admins, Backup Operators, …) not granted by the role | High | Remove group |
| **Over-privileged** | Privileged group on an account with no active HR identity | High | Remove group |
| **Over-privileged** | Service account (`svc-*`) in a privileged group | Medium | Investigate |
| **Over-privileged** | Disabled account still holds groups (residual access); not applied during Leave / PreHire | Low (High if privileged) | Remove group |

Excluded from review: the built-in accounts listed in `ReviewExcludedAccounts` (Administrator, Guest, krbtgt, …).
Service accounts are not flagged as orphaned (they have no HR record by design) but are still reviewed for privilege.

> `LastLogonDate` comes from `lastLogonTimestamp`, which replicates with up to a ~14-day lag. Treat Stale findings
> close to the threshold as "confirm with the reviewer," not as proof of inactivity.

## 3. Procedure

### Step 1 — Generate the campaign

```powershell
.\scripts\Invoke-AccessReview.ps1 -Provider AD -CampaignName 'Q4 2026 Access Review'
```

Output in `out/reviews/`:

- `access-review-report-<date>.html` — summary for the campaign owner ([sample](../sample-output/access-review-report-2026-11-09.html))
- `access-review-worksheet-<date>.csv` — one row per finding, with a `Reviewer` column ([sample](../sample-output/access-review-worksheet-2026-11-09.csv))

### Step 2 — Distribute to reviewers

Filter the worksheet by `Reviewer` and send each manager their rows. Rows with `IAM-Team` (no manager, such as orphans
and service accounts) go to the IAM team. Privileged findings (`Severity = High`) also go to the security lead.

### Step 3 — Reviewers decide

For each row the reviewer fills:

| Column | Value |
|---|---|
| `Decision` | `Approve` (access is needed, keep as an exception) or `Revoke` |
| `DecisionComment` | Required for Approve: the business reason and, for service accounts, the owner |
| `DecidedBy` | Reviewer's account name |
| `DecidedOn` | yyyy-MM-dd |

Response targets: **High within 2 business days**, Medium within 10 business days. Rows still blank at the deadline
are escalated to the reviewer's manager. The campaign is not closed while any row is Pending.

### Step 4 — Dry run, then apply decisions

```powershell
.\scripts\Complete-AccessReview.ps1 -Provider AD -WorksheetPath .\out\reviews\access-review-worksheet-2026-11-09-completed.csv -WhatIf
.\scripts\Complete-AccessReview.ps1 -Provider AD -WorksheetPath .\out\reviews\access-review-worksheet-2026-11-09-completed.csv
```

| Decision | Item | Action taken |
|---|---|---|
| Revoke | a group name | Removed from that group |
| Revoke | `Account` | Account disabled |
| Approve | — | No change; recorded as `ExceptionApproved` |
| blank | — | `Pending` (warning: campaign not complete) |

Each row's outcome is written to `out/logs/access-review-remediation-<runid>.csv`. Decisions with no `DecidedBy` are
applied but flagged, because every decision must be attributable to a person.

### Step 5 — Validate with a re-review

Run Step 1 again. Every revoked item must be gone. What remains should be approved exceptions or new follow-ups
(for example, residual groups on an account that was just disabled).

### Step 6 — Archive evidence

Keep for audit: the HTML report, the original worksheet, the completed worksheet, the remediation log, and the
re-review report.

## 4. Known limitations

- Approved exceptions are flagged again in the next campaign (there is no exception register yet). Reviewers
  re-certify them each cycle.
- If HR still lists a person as Active, a revoked RG group is put back by the next JML sync. Fix the role matrix or
  the HR title instead of revoking role access in the review.

## 5. Test and validation results

### 5.1 Automated tests (Pester) — see [test-results.md](../test-results.md)

| ID | Check | Result |
|---|---|---|
| TC-AR-01 | Enabled account without EmployeeID is Orphaned | Pass |
| TC-AR-02 | EmployeeID not in HR is Orphaned | Pass |
| TC-AR-03 | Terminated in HR but enabled is High Orphaned | Pass |
| TC-AR-04 | Last logon beyond threshold is Stale (day count verified) | Pass |
| TC-AR-05 | Never-logged-on flagged only after the grace period | Pass |
| TC-AR-06 | Group outside the role is Medium Over-privileged | Pass |
| TC-AR-07 | Privileged group outside the role is High; privileged group granted by the role is not flagged | Pass |
| TC-AR-08 | Privileged service account is Investigate, not Orphaned | Pass |
| TC-AR-09 | Residual access on a disabled account flagged; not during Leave | Pass |
| TC-AR-10 | Built-in accounts excluded; compliant account has no findings | Pass |
| TC-AR-11 | Worksheet has Reviewer/Decision columns; HTML report escapes content | Pass |
| TC-AR-12 | Revoke removes group, Approve keeps it, blank stays Pending | Pass |
| TC-AR-13 | Revoke on Account disables once; duplicate row reports AlreadyRemediated | Pass |
| TC-AR-14 | Invalid decision rejected; missing DecidedBy flagged | Pass |
| TC-AR-15 | `-WhatIf` changes nothing | Pass |
| TC-AD-01 | AD provider maps DNs to OU (including escaped commas), group names and manager | Pass |

### 5.2 Scenario validation (mock directory, `scripts/Start-LabDemo.ps1`)

**Campaign as of 2026-11-09** — 20 accounts reviewed, 6 flagged, 8 findings ([report](../sample-output/access-review-report-2026-11-09.html)):

| ID | Severity | Category | Account | Item | Decision | Outcome |
|---|---|---|---|---|---|---|
| F0001 | High | Over-privileged | derek.chen | Domain Admins | Revoke (manager) | Remediated |
| F0002 | High | Orphaned | jdoe.old | Account | Revoke (IAM) | Remediated (disabled) |
| F0003 | High | Over-privileged | jdoe.old | Domain Admins | Revoke (IAM) | Remediated |
| F0004 | Medium | Stale | kevin.brooks | Account | Approve: transferred, confirmed active | ExceptionApproved |
| F0005 | Medium | Over-privileged | priya.shah | Finance-Payroll-Legacy | Revoke (manager) | Remediated |
| F0006 | Medium | Over-privileged | svc-sqlbackup | Backup Operators | Approve: backup job, owner named | ExceptionApproved |
| F0007 | Medium | Orphaned | temp.contractor | Account | Revoke (IAM) | Remediated (disabled) |
| F0008 | Medium | Stale | temp.contractor | Account | Revoke (IAM) | AlreadyRemediated |

Remediation outcome: Remediated=5, ExceptionApproved=2, AlreadyRemediated=1 ([log](../sample-output/access-review-remediation-log.csv)).

**Re-review as of 2026-11-12** — 3 findings ([report](../sample-output/access-review-report-2026-11-12.html)):

- the 2 approved exceptions (kevin.brooks, svc-sqlbackup), as expected;
- **1 new follow-up**: `jdoe.old` is now disabled but still a member of `RG-AllStaff` (Low, residual access). The
  campaign revoked the account and its admin rights but not the baseline group. This shows why Step 5 exists.

### 5.3 Lab validation (Active Directory on Proxmox) — complete after running against the DC

| # | Check | Result | Date | Evidence |
|---|---|---|---|---|
| L-AR-1 | `Initialize-LabDirectory.ps1 -SeedReviewScenarios` and `-SeedDrift` applied | | | |
| L-AR-2 | Review flags temp.contractor, jdoe.old, svc-sqlbackup, derek.chen, priya.shah | | | |
| L-AR-3 | Stale/never-logged-on findings appear with `-AsOfDate (Get-Date).AddDays(120)` | | | |
| L-AR-4 | `Complete-AccessReview.ps1 -WhatIf` lists the planned removals | | | |
| L-AR-5 | After apply: Domain Admins membership of derek.chen gone in ADUC | | | |
| L-AR-6 | Re-review shows only exceptions / follow-ups | | | |
