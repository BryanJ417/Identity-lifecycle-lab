#Requires -Version 5.1
<#
.SYNOPSIS
    Runs an access review (certification campaign) over every directory account.

.DESCRIPTION
    Flags orphaned, stale and over-privileged accounts and writes:
      * access-review-worksheet-<date>.csv  - one row per finding; the reviewer (the account's manager, or
                                              IAM-Team) fills Decision = Approve | Revoke, DecidedBy, DecidedOn
      * access-review-report-<date>.html    - summary report for the campaign
    Apply decisions afterwards with scripts/Complete-AccessReview.ps1.

.EXAMPLE
    .\scripts\Invoke-AccessReview.ps1 -Provider AD
#>
[CmdletBinding()]
param(
    [string] $HRSourcePath,
    [string] $ConfigPath,
    [string] $RoleMatrixPath,
    [ValidateSet('AD', 'Mock')][string] $Provider = 'Mock',
    [string] $MockDirectoryPath,
    [string] $Server,
    [datetime] $AsOfDate = (Get-Date),
    [string] $OutputDirectory,
    [string] $CampaignName
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $HRSourcePath) { $HRSourcePath = Join-Path $repo 'data/hr_source.csv' }
if (-not $ConfigPath) { $ConfigPath = Join-Path $repo 'config/lab.config.psd1' }
if (-not $RoleMatrixPath) { $RoleMatrixPath = Join-Path $repo 'config/role-matrix.csv' }
if (-not $MockDirectoryPath) { $MockDirectoryPath = Join-Path $repo 'out/mock-directory.json' }
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $repo 'out/reviews' }
if (-not $CampaignName) { $CampaignName = "Access Review $($AsOfDate.ToString('yyyy-MM-dd'))" }

Import-Module (Join-Path $repo 'src/IdentityLab/IdentityLab.psd1') -Force

$config = Import-LabConfig -Path $ConfigPath
$roles = @(Import-RoleMatrix -Path $RoleMatrixPath)
$hr = Import-HRSource -Path $HRSourcePath
foreach ($r in $hr.Rejected) { Write-Warning "HR line $($r.Line) [$($r.EmployeeID)] rejected: $($r.Errors)" }

if ($Provider -eq 'Mock' -and -not (Test-Path -LiteralPath $MockDirectoryPath)) {
    throw "Mock directory '$MockDirectoryPath' not found. Run scripts/Invoke-JMLSync.ps1 -Provider Mock first."
}
$dirProvider = New-LabDirectoryProvider -Type $Provider -MockDirectoryPath $MockDirectoryPath -SearchBase $config.DomainDN -Server $Server -Now $AsOfDate
$users = @($dirProvider.GetUsers())
$reviewed = @($users | Where-Object { $config.ReviewExcludedAccounts -notcontains $_.SamAccountName }).Count

$findings = @(Get-AccessReviewFindings -DirectoryUsers $users -HRRecords $hr.Records -RoleMatrix $roles -Config $config -AsOfDate $AsOfDate)
$out = Export-AccessReviewReport -Findings $findings -AccountsReviewed $reviewed -OutputDirectory $OutputDirectory `
    -CampaignName $CampaignName -AsOfDate $AsOfDate -DirectoryName $dirProvider.Name

Write-Host "$CampaignName - $reviewed accounts reviewed, $($out.AccountsFlagged) flagged, $($findings.Count) findings"
if ($findings.Count -gt 0) {
    $findings | Format-Table FindingId, Severity, Category, SamAccountName, Item, Reviewer -AutoSize | Out-String -Width 160 | Write-Host
    $byCat = ($findings | Group-Object Category | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ', '
    Write-Host "By category: $byCat"
}
Write-Host "Worksheet: $($out.WorksheetPath)"
Write-Host "Report:    $($out.ReportPath)"
