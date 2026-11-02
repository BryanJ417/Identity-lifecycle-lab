#Requires -Version 5.1
<#
.SYNOPSIS
    Joiner / Mover / Leaver sync: reads the HR source and provisions, updates and deprovisions directory accounts.

.DESCRIPTION
    1. Validates the HR CSV (bad rows are rejected and listed, never processed).
    2. Builds a plan by correlating HR records to accounts on EmployeeID.
    3. Saves the plan to the log directory, then executes it (unless -PlanOnly or -WhatIf).
    4. Writes every executed step to an audit CSV.

.EXAMPLE
    # Preview against the lab domain without changing anything
    .\scripts\Invoke-JMLSync.ps1 -Provider AD -PlanOnly

.EXAMPLE
    # Apply for real
    .\scripts\Invoke-JMLSync.ps1 -Provider AD

.EXAMPLE
    # Run against the JSON mock directory (no domain needed), as of a given date
    ./scripts/Invoke-JMLSync.ps1 -Provider Mock -AsOfDate 2026-11-02
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $HRSourcePath,
    [string] $ConfigPath,
    [string] $RoleMatrixPath,
    [ValidateSet('AD', 'Mock')][string] $Provider = 'Mock',
    [string] $MockDirectoryPath,
    [string] $Server,
    [datetime] $AsOfDate = (Get-Date),
    [string] $LogDirectory,
    [string] $CredentialExportPath,
    [switch] $PlanOnly,
    [switch] $Force
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $HRSourcePath) { $HRSourcePath = Join-Path $repo 'data/hr_source.csv' }
if (-not $ConfigPath) { $ConfigPath = Join-Path $repo 'config/lab.config.psd1' }
if (-not $RoleMatrixPath) { $RoleMatrixPath = Join-Path $repo 'config/role-matrix.csv' }
if (-not $MockDirectoryPath) { $MockDirectoryPath = Join-Path $repo 'out/mock-directory.json' }
if (-not $LogDirectory) { $LogDirectory = Join-Path $repo 'out/logs' }

Import-Module (Join-Path $repo 'src/IdentityLab/IdentityLab.psd1') -Force

$config = Import-LabConfig -Path $ConfigPath
$roles = @(Import-RoleMatrix -Path $RoleMatrixPath)
$hr = Import-HRSource -Path $HRSourcePath

Write-Host "HR source: $HRSourcePath ($($hr.Records.Count) valid, $($hr.Rejected.Count) rejected)"
foreach ($r in $hr.Rejected) { Write-Warning "HR line $($r.Line) [$($r.EmployeeID)] rejected: $($r.Errors)" }
if ($hr.Records.Count -eq 0) { throw 'HR source has no valid records; nothing will be processed.' }

if ($Provider -eq 'Mock' -and -not (Test-Path -LiteralPath $MockDirectoryPath)) {
    $dir = Split-Path -Parent $MockDirectoryPath
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    Copy-Item -LiteralPath (Join-Path $repo 'data/mock-directory.seed.json') -Destination $MockDirectoryPath
    Write-Host "Created mock directory from seed: $MockDirectoryPath"
}

$dirProvider = New-LabDirectoryProvider -Type $Provider -MockDirectoryPath $MockDirectoryPath -SearchBase $config.DomainDN -Server $Server -Now $AsOfDate
$plan = @(Get-JMLPlan -HRRecords $hr.Records -DirectoryUsers $dirProvider.GetUsers() -RoleMatrix $roles -Config $config -AsOfDate $AsOfDate)

$runId = (Get-Date).ToString('yyyyMMdd-HHmmss-fff')
if (-not (Test-Path -LiteralPath $LogDirectory)) { [void](New-Item -ItemType Directory -Path $LogDirectory -Force) }
$planPath = Join-Path $LogDirectory "jml-plan-$runId.json"
$plan | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $planPath -Encoding UTF8 -WhatIf:$false

Write-Host ''
Write-Host "JML plan as of $($AsOfDate.ToString('yyyy-MM-dd')) against $($dirProvider.Name)"
$plan | Format-Table EmployeeID, SamAccountName, Event, LifecycleState, @{ n = 'Steps'; e = { $_.Steps.Count } } -AutoSize | Out-String -Width 160 | Write-Host
foreach ($item in $plan) {
    foreach ($w in $item.Warnings) { Write-Warning "$($item.EmployeeID) $($item.SamAccountName): $w" }
}
$summary = ($plan | Group-Object Event | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ', '
Write-Host "Summary: $summary"
Write-Host "Plan saved: $planPath"

if ($PlanOnly) { return }

$auditPath = Join-Path $LogDirectory "jml-audit-$($AsOfDate.ToString('yyyy-MM')).csv"
$results = @(Invoke-JMLPlan -Plan $plan -Provider $dirProvider -Config $config -AuditLogPath $auditPath `
        -CredentialExportPath $CredentialExportPath -RunId $runId -Force:$Force -WhatIf:$WhatIfPreference)

Write-Host ''
$counts = ($results | Group-Object Result | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ', '
if (-not $counts) { $counts = 'no changes needed' }
Write-Host "Execution: $counts"
$failed = @($results | Where-Object Result -eq 'Failed')
foreach ($f in $failed) { Write-Warning "FAILED $($f.SamAccountName) $($f.Step): $($f.Message)" }
if (-not $WhatIfPreference) { Write-Host "Audit log: $auditPath" }
if ($failed.Count -gt 0) { exit 1 }
