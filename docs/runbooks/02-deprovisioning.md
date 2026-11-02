# Runbook 02 — Deprovisioning (Leaver), leave of absence and rehire

| | |
|---|---|
| **Owner** | IAM / Service Desk |
| **Trigger** | HR record changes to `Terminated` (with EndDate) or `Leave` |
| **Tooling** | `scripts/Invoke-JMLSync.ps1` |
| **Related** | [01 Onboarding](01-onboarding.md) · [03 Access review](03-access-review.md) · [Test results](../test-results.md) |

## 1. Purpose and scope

Remove access promptly and completely when someone leaves, suspend access during a leave of absence, and restore it
cleanly on return or rehire. The account is **disabled, not deleted**, so ownership, audit history and group history
are preserved.

| HR data | Lifecycle state | Account outcome |
|---|---|---|
| Status `Terminated`, EndDate ≤ today | **Terminated** | Disabled → all groups removed except `Domain Users` → moved to `OU=Disabled` → description `Terminated <date> - deprovisioned by JML` |
| Status `Terminated`, EndDate in the future | Active (scheduled) | No change; plan shows *"Termination scheduled for …"* |
| Status `Leave` | **Leave** | Disabled; role access **kept** so return is one step |
| Status back to `Active` from Leave | Active | Enabled (Resume) |
| `Active` again for an account in `OU=Disabled` | Active | Rehire: moved back to department OU, description cleared, role groups re-granted, enabled |

## 2. Built-in safety controls

- **Explicit termination only.** Someone missing from the HR file is *never* deprovisioned. A truncated or partial
  HR export therefore cannot trigger mass deprovisioning. Those accounts show up as *Orphaned* in the access review instead.
- **Leaver threshold.** If a run has more leavers than `MaxLeaversPerRun` (default 10), the sync stops before
  changing anything: `Safety stop: plan contains N leavers…`. Confirm with HR, then rerun with `-Force`.
- **Disable first.** Disabling is the first step for every leaver, so access is cut even if a later step fails.
- **Correlation conflicts stop.** If two accounts share an EmployeeID, neither is touched and the plan shows an Error.

## 3. Procedure — standard termination

1. **Confirm the HR record**: Status `Terminated`, EndDate = termination effective date.
2. **Review the plan**
   ```powershell
   .\scripts\Invoke-JMLSync.ps1 -Provider AD -PlanOnly
   ```
   Every Leaver row should match a termination you expect. Investigate any you don't recognize **before** applying.
3. **Apply**
   ```powershell
   .\scripts\Invoke-JMLSync.ps1 -Provider AD
   ```
4. **Verify**
   ```powershell
   Get-ADUser chris.wong -Properties Enabled, MemberOf, Description |
       Select-Object SamAccountName, Enabled, DistinguishedName, Description,
           @{ n = 'Groups'; e = { $_.MemberOf.Count } }
   ```
   Pass criteria: `Enabled = False`, DN in `OU=Disabled`, `Groups = 0` (Domain Users is the primary group and is not
   listed in MemberOf), description stamped. Re-running `-PlanOnly` shows **NoChange** for the person.
5. **Close the ticket** with the audit log rows for that EmployeeID (`out/logs/jml-audit-<yyyy-MM>.csv`).

## 4. Procedure — urgent / involuntary termination

When access must be cut **now** (before HR updates the feed):

1. Disable immediately and record it on the ticket:
   ```powershell
   Disable-ADAccount -Identity <sam>
   Set-ADAccountPassword -Identity <sam> -Reset -NewPassword (Read-Host -AsSecureString 'Random password')
   ```
2. Ask HR to set Status `Terminated` with today's EndDate.
3. Run the sync. JML completes the rest (groups, OU, description) and the audit log shows the leaver.

> Disabling an account does not end sessions that are already open; Kerberos tickets stay valid until they expire
> (10 hours by default). For a hostile termination, also force a logoff on the user's devices and revoke cloud
> sessions (out of scope for this lab).

## 5. Leave of absence, return and rehire

- **Leave**: HR sets Status `Leave` → sync → account disabled (event `Suspend`), groups kept.
- **Return**: HR sets Status `Active` → sync → account enabled (event `Resume`).
- **Rehire**: HR reactivates the original EmployeeID with the new Department/Title → sync → event `Rehire` (moved out
  of `OU=Disabled`, description cleared, current role groups granted, enabled). Reusing the EmployeeID keeps one
  identity per person. A new EmployeeID would create a second account and leave the old one orphaned.

## 6. Out of scope for this lab

Mailbox conversion or forwarding, home drive and OneDrive transfer, license reclamation, hardware return, and final
deletion of disabled accounts after the retention period (e.g. 90 days).

## 7. Rollback

| Situation | Action |
|---|---|
| Terminated in error | HR corrects the record to `Active` and you rerun the sync. The account is processed as a **Rehire**: role groups are restored automatically. Unmanaged groups removed at termination must be re-requested; the removed list is in the audit log. |
| Safety stop tripped | Do **not** use `-Force` until HR confirms the leavers are real. |

## 8. Test and validation results

### 8.1 Automated tests (Pester) — see [test-results.md](../test-results.md)

| ID | Check | Result |
|---|---|---|
| TC-OFF-01 | Leaver: disabled first, all groups except protected removed, moved to Disabled OU, description stamped, no manager update | Pass |
| TC-OFF-02 | Future-dated termination makes no change and warns | Pass |
| TC-OFF-03 | Person missing from the HR file is not deprovisioned | Pass |
| TC-OFF-04 | Leave of absence disables and keeps role access | Pass |
| TC-OFF-05 | Return from leave re-enables | Pass |
| TC-OFF-06 | Rehire moves out of Disabled OU, clears description, re-grants role, enables last | Pass |
| TC-OFF-07 | More than `MaxLeaversPerRun` leavers is blocked until `-Force`; nothing changes while blocked | Pass |
| — | Terminated person with no account is skipped | Pass |
| — | Two accounts sharing an EmployeeID are not touched | Pass |
| TC-AD-03 | AD provider removes members without a prompt and disables accounts | Pass |

### 8.2 Scenario validation (mock directory, `scripts/Start-LabDemo.ps1`)

| Case | Input | Expected | Observed |
|---|---|---|---|
| Olivia Grant (week 1) | Terminated 2026-10-30, account still enabled with 3 groups | Leaver | Disabled, 3 groups removed, moved to `OU=Disabled`, description set (6 steps) |
| Chris Wong (week 2) | Terminated 2026-11-06 after 4 days | Leaver | 7 steps succeeded; `chris.wong2` (different person, same name) untouched |
| Tom Reilly (week 2) | Terminated, EndDate 2026-11-20 | No change, warning | `NoChange` + *Termination scheduled for 2026-11-20* |
| Samuel Okafor (week 2) | Status Leave | Suspend, groups kept | Disabled, 3 groups kept; access review raised no residual-access finding |
| Idempotency | Week 2 file rerun | No changes | NoChange=17 |

### 8.3 Lab validation (Active Directory on Proxmox) — complete after running against the DC

| # | Check | Result | Date | Evidence |
|---|---|---|---|---|
| L-OFF-1 | Week 2 sync: `chris.wong` disabled, in `OU=Disabled`, no groups (Step 4 command) | | | |
| L-OFF-2 | Disabled user cannot log on to a domain-joined client | | | |
| L-OFF-3 | `samuel.okafor` disabled but still in his RG groups | | | |
| L-OFF-4 | Rehire test: set Olivia Grant back to Active → `Rehire` restores the account | | | |
| L-OFF-5 | Safety stop: temporarily set `MaxLeaversPerRun = 0` → sync refuses to run | | | |
