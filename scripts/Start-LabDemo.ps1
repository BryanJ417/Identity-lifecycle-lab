#Requires -Version 5.1
<#
.SYNOPSIS
    Runs the full lab scenario against the mock directory - no domain controller needed.

.DESCRIPTION
    Week 1 (2026-11-02): JML sync - 7 joiners (one pre-hire, one name collision), 1 leaver, 1 reconcile.
    Week 2 (2026-11-09): JML sync - movers, a leave of absence, a leaver, a new joiner, a scheduled termination.
    Review (2026-11-09):  access review campaign - orphaned, stale and over-privileged findings.
    Decisions (2026-11-12): reviewer decisions from data/demo-review-decisions.csv are applied.
    Re-review (2026-11-12): validation that revoked access is gone.

    Everything is written to out/demo. With -UpdateDocs the reports are also copied to docs/sample-output.
#>
[CmdletBinding()]
param([switch] $UpdateDocs)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$demo = Join-Path $repo 'out/demo'
if (Test-Path -LiteralPath $demo) { Remove-Item -LiteralPath $demo -Recurse -Force }
[void](New-Item -ItemType Directory -Path $demo -Force)

$dir = Join-Path $demo 'mock-directory.json'
Copy-Item -LiteralPath (Join-Path $repo 'data/mock-directory.seed.json') -Destination $dir
$logs = Join-Path $demo 'logs'
$reviews = Join-Path $demo 'reviews'
$week2 = Join-Path $repo 'data/hr_source_week2.csv'

function Show-Stage([string] $Text) { Write-Host ''; Write-Host ('=' * 78) -ForegroundColor Cyan; Write-Host $Text -ForegroundColor Cyan; Write-Host ('=' * 78) -ForegroundColor Cyan }

Show-Stage 'WEEK 1 - JML sync as of 2026-11-02 (data/hr_source.csv)'
& (Join-Path $PSScriptRoot 'Invoke-JMLSync.ps1') -Provider Mock -MockDirectoryPath $dir -AsOfDate '2026-11-02' -LogDirectory $logs `
    -HRSourcePath (Join-Path $repo 'data/hr_source.csv')

Show-Stage 'WEEK 2 - JML sync as of 2026-11-09 (data/hr_source_week2.csv)'
& (Join-Path $PSScriptRoot 'Invoke-JMLSync.ps1') -Provider Mock -MockDirectoryPath $dir -AsOfDate '2026-11-09' -LogDirectory $logs `
    -HRSourcePath $week2

Show-Stage 'IDEMPOTENCY CHECK - same HR file again; expect no changes'
& (Join-Path $PSScriptRoot 'Invoke-JMLSync.ps1') -Provider Mock -MockDirectoryPath $dir -AsOfDate '2026-11-09' -LogDirectory $logs `
    -HRSourcePath $week2 -PlanOnly

Show-Stage 'ACCESS REVIEW - campaign as of 2026-11-09'
& (Join-Path $PSScriptRoot 'Invoke-AccessReview.ps1') -Provider Mock -MockDirectoryPath $dir -AsOfDate '2026-11-09' `
    -HRSourcePath $week2 -OutputDirectory $reviews -CampaignName 'Q4 2026 Access Review'

Show-Stage 'REVIEWER DECISIONS - applying data/demo-review-decisions.csv'
$worksheet = Join-Path $reviews 'access-review-worksheet-2026-11-09.csv'
$decisions = @{}
foreach ($d in Import-Csv -LiteralPath (Join-Path $repo 'data/demo-review-decisions.csv')) {
    $decisions["$($d.SamAccountName)|$($d.Category)|$($d.Item)"] = $d
}
$completed = foreach ($row in Import-Csv -LiteralPath $worksheet) {
    $key = "$($row.SamAccountName)|$($row.Category)|$($row.Item)"
    if ($decisions.ContainsKey($key)) {
        $row.Decision = $decisions[$key].Decision
        $row.DecidedBy = $decisions[$key].DecidedBy
        $row.DecisionComment = $decisions[$key].DecisionComment
        $row.DecidedOn = '2026-11-12'
    }
    $row
}
$completedPath = Join-Path $reviews 'access-review-worksheet-2026-11-09-completed.csv'
$completed | Export-Csv -LiteralPath $completedPath -NoTypeInformation -Encoding UTF8
& (Join-Path $PSScriptRoot 'Complete-AccessReview.ps1') -Provider Mock -MockDirectoryPath $dir -WorksheetPath $completedPath -LogDirectory $logs

Show-Stage 'RE-REVIEW - validation as of 2026-11-12'
& (Join-Path $PSScriptRoot 'Invoke-AccessReview.ps1') -Provider Mock -MockDirectoryPath $dir -AsOfDate '2026-11-12' `
    -HRSourcePath $week2 -OutputDirectory $reviews -CampaignName 'Q4 2026 Access Review - post-remediation check'

if ($UpdateDocs) {
    $docs = Join-Path $repo 'docs/sample-output'
    if (Test-Path -LiteralPath $docs) { Remove-Item -LiteralPath $docs -Recurse -Force }
    [void](New-Item -ItemType Directory -Path $docs -Force)
    Copy-Item -Path (Join-Path $reviews '*') -Destination $docs
    Copy-Item -Path (Join-Path $logs 'jml-audit-*.csv') -Destination (Join-Path $docs 'jml-audit-log.csv')
    Get-ChildItem -Path $logs -Filter 'access-review-remediation-*.csv' | Select-Object -First 1 |
        Copy-Item -Destination (Join-Path $docs 'access-review-remediation-log.csv')
    Copy-Item -LiteralPath $dir -Destination (Join-Path $docs 'mock-directory-final.json')
    Write-Host "Sample output copied to $docs"
}
Write-Host ''
Write-Host "Demo output: $demo"
