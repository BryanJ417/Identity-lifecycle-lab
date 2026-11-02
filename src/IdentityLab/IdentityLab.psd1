@{
    RootModule        = 'IdentityLab.psm1'
    ModuleVersion     = '1.0.0'
    GUID              = '6f0b8a3e-4c1d-4e57-9a2b-1d7c5e9f3a41'
    Author            = 'Bryan Jorge'
    Description       = 'Identity lifecycle (Joiner/Mover/Leaver) provisioning and access review for an Active Directory lab.'
    PowerShellVersion = '5.1'
    FunctionsToExport = @(
        'New-LabDirectoryProvider', 'Import-LabConfig', 'Import-HRSource', 'Import-RoleMatrix',
        'Get-LifecycleState', 'Get-RoleEntitlements', 'New-AccountName',
        'Get-JMLPlan', 'Invoke-JMLPlan',
        'Get-AccessReviewFindings', 'Export-AccessReviewReport', 'Invoke-AccessReviewRemediation'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
}
