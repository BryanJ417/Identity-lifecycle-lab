#Requires -Version 5.1
<#
.SYNOPSIS
    Applies reviewer decisions from a completed access review worksheet.

.DESCRIPTION
    Decision = Revoke  -> removes the group in Item, or disables the account when Item is "Account"
    Decision = Approve -> recorded as an approved exception (no change)
    Decision blank     -> left pending; the campaign is reported as incomplete
    Every row's outcome is written to an audit CSV. Supports -WhatIf.

.EXAMPLE
    .\scripts\Complete-AccessReview.ps1 -Provider AD -WorksheetPath .\out\reviews\access-review-worksheet-2026-11-09.csv -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][string] $WorksheetPath,
    [string] $ConfigPath,
    [ValidateSet('AD', 'Mock')][string] $Provider = 'Mock',
    [string] $MockDirectoryPath,
    [string] $Server,
    [string] $LogDirectory
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $ConfigPath) { $ConfigPath = Join-Path $repo 'config/lab.config.psd1' }
if (-not $MockDirectoryPath) { $MockDirectoryPath = Join-Path $repo 'out/mock-directory.json' }
if (-not $LogDirectory) { $LogDirectory = Join-Path $repo 'out/logs' }

Import-Module (Join-Path $repo 'src/IdentityLab/IdentityLab.psd1') -Force
$config = Import-LabConfig -Path $ConfigPath
$dirProvider = New-LabDirectoryProvider -Type $Provider -MockDirectoryPath $MockDirectoryPath -SearchBase $config.DomainDN -Server $Server

$runId = (Get-Date).ToString('yyyyMMdd-HHmmss-fff')
$auditPath = Join-Path $LogDirectory "access-review-remediation-$runId.csv"
$results = @(Invoke-AccessReviewRemediation -WorksheetPath $WorksheetPath -Provider $dirProvider -AuditLogPath $auditPath -RunId $runId -WhatIf:$WhatIfPreference)

$results | Format-Table FindingId, SamAccountName, Item, Decision, Result, Message -AutoSize -Wrap | Out-String -Width 200 | Write-Host
$counts = ($results | Group-Object Result | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ', '
Write-Host "Outcome: $counts"
$pending = @($results | Where-Object Result -eq 'Pending').Count
if ($pending -gt 0) { Write-Warning "$pending finding(s) still have no decision; the campaign is not complete." }
foreach ($r in @($results | Where-Object Result -in 'Failed', 'Invalid')) { Write-Warning "$($r.FindingId) $($r.SamAccountName): $($r.Message)" }
if (-not $WhatIfPreference) { Write-Host "Audit log: $auditPath" }
