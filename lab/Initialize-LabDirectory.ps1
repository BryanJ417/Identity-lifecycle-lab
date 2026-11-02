#Requires -Version 5.1
#Requires -Modules ActiveDirectory
<#
.SYNOPSIS
    Prepares the lab Active Directory domain for IdentityLab: OUs, role groups and (optionally) review scenarios.

.DESCRIPTION
    Idempotent: objects that already exist are left alone. Run on the domain controller or a machine with RSAT,
    as a Domain Admin. Supports -WhatIf.

      OUs     : <UsersOU>, one OU per department in the role matrix, Disabled, Groups, ServiceAccounts
      Groups  : every group in BaselineGroups and config/role-matrix.csv (Global Security, in the Groups OU)

    -SeedReviewScenarios adds accounts that the access review should catch:
      temp.contractor  enabled, no EmployeeID                  -> Orphaned
      jdoe.old         EmployeeID E0999 (not in HR), Domain Admins -> Orphaned + privileged
      svc-sqlbackup    service account in Backup Operators     -> Investigate
      Finance-Payroll-Legacy (unmanaged group)

    -SeedDrift (run after the first JML sync, once the HR accounts exist) adds manual access outside the roles:
      priya.shah -> Finance-Payroll-Legacy      derek.chen -> Domain Admins

.EXAMPLE
    .\lab\Initialize-LabDirectory.ps1 -WhatIf
    .\lab\Initialize-LabDirectory.ps1 -SeedReviewScenarios
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $ConfigPath,
    [string] $RoleMatrixPath,
    [string] $Server,
    [switch] $SeedReviewScenarios,
    [switch] $SeedDrift
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $ConfigPath) { $ConfigPath = Join-Path $repo 'config/lab.config.psd1' }
if (-not $RoleMatrixPath) { $RoleMatrixPath = Join-Path $repo 'config/role-matrix.csv' }

Import-Module ActiveDirectory
Import-Module (Join-Path $repo 'src/IdentityLab/IdentityLab.psd1') -Force
$config = Import-LabConfig -Path $ConfigPath
$roles = @(Import-RoleMatrix -Path $RoleMatrixPath)

$ad = @{}
if ($Server) { $ad.Server = $Server }

function Split-Dn([string] $Dn) {
    $parts = [regex]::new('(?<!\\),').Split($Dn, 2)
    [pscustomobject]@{ Name = ($parts[0] -replace '^(OU|CN)=', ''); Parent = $parts[1] }
}

function Confirm-OU([string] $Dn) {
    $existing = Get-ADOrganizationalUnit -Filter "DistinguishedName -eq '$Dn'" @ad
    if ($existing) { Write-Host "  exists  $Dn"; return }
    $p = Split-Dn $Dn
    if ($PSCmdlet.ShouldProcess($Dn, 'Create OU')) {
        New-ADOrganizationalUnit -Name $p.Name -Path $p.Parent -ProtectedFromAccidentalDeletion $true @ad
        Write-Host "  created $Dn" -ForegroundColor Green
    }
}

function Confirm-Group([string] $Name, [string] $Description) {
    $existing = Get-ADGroup -Filter "Name -eq '$Name'" @ad
    if ($existing) { Write-Host "  exists  $Name"; return }
    if ($PSCmdlet.ShouldProcess($Name, 'Create global security group')) {
        New-ADGroup -Name $Name -SamAccountName $Name -GroupScope Global -GroupCategory Security -Path $config.GroupsOU -Description $Description @ad
        Write-Host "  created $Name" -ForegroundColor Green
    }
}

function Confirm-SeedUser([hashtable] $Spec, [string[]] $Groups) {
    $existing = Get-ADUser -Filter "SamAccountName -eq '$($Spec.SamAccountName)'" @ad
    if (-not $existing) {
        if ($PSCmdlet.ShouldProcess($Spec.SamAccountName, 'Create seed account')) {
            $pw = ConvertTo-SecureString ([guid]::NewGuid().ToString() + 'Aa1!') -AsPlainText -Force
            $params = @{
                Name = $Spec.Name; SamAccountName = $Spec.SamAccountName; UserPrincipalName = "$($Spec.SamAccountName)@$($config.UpnSuffix)"
                Path = $Spec.Path; AccountPassword = $pw; Enabled = $true; Description = $Spec.Description
            }
            if ($Spec.EmployeeID) { $params.EmployeeID = $Spec.EmployeeID }
            New-ADUser @params @ad
            Write-Host "  created $($Spec.SamAccountName)" -ForegroundColor Green
        }
    }
    else { Write-Host "  exists  $($Spec.SamAccountName)" }
    foreach ($g in $Groups) {
        if ($PSCmdlet.ShouldProcess($Spec.SamAccountName, "Add to $g")) {
            Add-ADGroupMember -Identity $g -Members $Spec.SamAccountName @ad
        }
    }
}

Write-Host 'Organizational units'
Confirm-OU $config.UsersOU
foreach ($dept in @($roles.Department | Sort-Object -Unique)) { Confirm-OU "OU=$dept,$($config.UsersOU)" }
Confirm-OU $config.DisabledOU
Confirm-OU $config.GroupsOU
$serviceOU = "OU=ServiceAccounts,$($config.UsersOU)"
Confirm-OU $serviceOU

Write-Host 'Role groups'
$groups = @(@($config.BaselineGroups) + @($roles | ForEach-Object { $_.Groups }) | Sort-Object -Unique)
foreach ($g in $groups) { Confirm-Group $g 'Managed by IdentityLab (config/role-matrix.csv). Do not add members manually.' }

if ($SeedReviewScenarios) {
    Write-Host 'Review scenarios'
    Confirm-Group 'Finance-Payroll-Legacy' 'Legacy payroll application access (unmanaged)'
    Confirm-SeedUser @{ Name = 'Temp Contractor'; SamAccountName = 'temp.contractor'; Path = "OU=Sales,$($config.UsersOU)"; Description = 'Q2 trade show contractor' } @()
    Confirm-SeedUser @{ Name = 'John Doe'; SamAccountName = 'jdoe.old'; EmployeeID = 'E0999'; Path = "OU=IT,$($config.UsersOU)"; Description = '' } @('Domain Admins')
    Confirm-SeedUser @{ Name = 'SQL Backup Service'; SamAccountName = 'svc-sqlbackup'; Path = $serviceOU; Description = 'Nightly SQL backup job' } @('Backup Operators')
}

if ($SeedDrift) {
    Write-Host 'Manual access drift'
    foreach ($pair in @(@('priya.shah', 'Finance-Payroll-Legacy'), @('derek.chen', 'Domain Admins'))) {
        if (-not (Get-ADUser -Filter "SamAccountName -eq '$($pair[0])'" @ad)) { Write-Warning "$($pair[0]) does not exist yet; run the JML sync first."; continue }
        if ($PSCmdlet.ShouldProcess($pair[0], "Add to $($pair[1])")) {
            Add-ADGroupMember -Identity $pair[1] -Members $pair[0] @ad
            Write-Host "  $($pair[0]) -> $($pair[1])" -ForegroundColor Yellow
        }
    }
}
Write-Host 'Done.'
