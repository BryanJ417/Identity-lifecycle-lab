#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.3.0' }
<#
    Pester 5 tests for the IdentityLab module. Test names carry the test-case IDs referenced in docs/runbooks.
    Run: ./tests/Invoke-LabTests.ps1   (or: Invoke-Pester ./tests)
#>

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:Repo 'src/IdentityLab/IdentityLab.psd1') -Force

    $script:Config = Import-LabConfig -Path (Join-Path $script:Repo 'config/lab.config.psd1')
    $script:Roles = @(Import-RoleMatrix -Path (Join-Path $script:Repo 'config/role-matrix.csv'))
    $script:AllGroups = @((Get-Content (Join-Path $script:Repo 'data/mock-directory.seed.json') -Raw | ConvertFrom-Json).Groups)
    $script:AsOf = [datetime]'2026-11-09'
    $script:UsersOU = $script:Config.UsersOU

    function New-TestRecord {
        param([hashtable] $Override = @{})
        $r = [ordered]@{
            EmployeeID = 'E2001'; FirstName = 'Ana'; LastName = 'Diaz'; Department = 'Finance'; Title = 'Accountant'
            ManagerEmployeeID = ''; Status = 'Active'; StartDate = [datetime]'2025-01-06'; EndDate = $null; SourceLine = 2
        }
        foreach ($k in $Override.Keys) { $r[$k] = $Override[$k] }
        [pscustomobject]$r
    }

    function New-TestUser {
        param([hashtable] $Override = @{})
        $u = [ordered]@{
            SamAccountName = 'ana.diaz'; UserPrincipalName = 'ana.diaz@lab.local'; EmployeeID = 'E2001'
            GivenName = 'Ana'; Surname = 'Diaz'; DisplayName = 'Ana Diaz'; Department = 'Finance'; Title = 'Accountant'
            Manager = ''; Enabled = $true; LastLogonDate = [datetime]'2026-11-05'; WhenCreated = [datetime]'2025-01-06'
            MemberOf = [string[]]@('RG-AllStaff', 'RG-Finance-ERP-User', 'RG-Finance-Share')
            OU = "OU=Finance,$($script:UsersOU)"; Description = ''
        }
        foreach ($k in $Override.Keys) { $u[$k] = $Override[$k] }
        $u.MemberOf = [string[]]@($u.MemberOf)
        [pscustomobject]$u
    }

    function New-TestDirectory {
        param([object[]] $Users = @(), [string] $Name = 'dir')
        $path = Join-Path $TestDrive "$Name-$([guid]::NewGuid().ToString('N')).json"
        $data = [ordered]@{
            Groups = $script:AllGroups
            Users  = @(foreach ($u in $Users) {
                    $h = [ordered]@{}
                    foreach ($p in $u.PSObject.Properties) {
                        $v = $p.Value
                        if ($v -is [datetime]) { $v = $v.ToString('yyyy-MM-ddTHH:mm:ss') }
                        $h[$p.Name] = $v
                    }
                    $h.MemberOf = @($u.MemberOf)
                    $h
                })
        }
        $data | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8
        New-LabDirectoryProvider -Type Mock -MockDirectoryPath $path -Now $script:AsOf
    }

    function Get-Plan {
        param([object[]] $Records, [object[]] $Users = @(), [datetime] $AsOf = $script:AsOf)
        @(Get-JMLPlan -HRRecords $Records -DirectoryUsers $Users -RoleMatrix $script:Roles -Config $script:Config -AsOfDate $AsOf)
    }

    function Get-Findings {
        param([object[]] $Users, [object[]] $Records = @(), [datetime] $AsOf = $script:AsOf)
        @(Get-AccessReviewFindings -DirectoryUsers $Users -HRRecords $Records -RoleMatrix $script:Roles -Config $script:Config -AsOfDate $AsOf)
    }

    function Write-HRFile {
        param([string] $Content)
        $p = Join-Path $TestDrive "hr-$([guid]::NewGuid().ToString('N')).csv"
        Set-Content -LiteralPath $p -Value $Content -Encoding UTF8
        $p
    }
}

Describe 'HR source validation' {
    BeforeAll {
        $script:Header = 'EmployeeID,FirstName,LastName,Department,Title,ManagerEmployeeID,Status,StartDate,EndDate'
    }

    It 'TC-HR-01 accepts valid rows and normalizes status case' {
        $r = Import-HRSource -Path (Write-HRFile "$Header`nE1,Ana,Diaz,Finance,Accountant,,active,2025-01-06,")
        $r.Records.Count | Should -Be 1
        $r.Rejected.Count | Should -Be 0
        $r.Records[0].Status | Should -Be 'Active'
        $r.Records[0].StartDate | Should -Be ([datetime]'2025-01-06')
    }

    It 'TC-HR-02 rejects a row with a missing required field' {
        $r = Import-HRSource -Path (Write-HRFile "$Header`nE1,Ana,,Finance,Accountant,,Active,2025-01-06,")
        $r.Records.Count | Should -Be 0
        $r.Rejected[0].Errors | Should -Match 'Missing LastName'
        $r.Rejected[0].Line | Should -Be 2
    }

    It 'TC-HR-03 rejects an unknown status' {
        $r = Import-HRSource -Path (Write-HRFile "$Header`nE1,Ana,Diaz,Finance,Accountant,,Retired,2025-01-06,")
        $r.Rejected[0].Errors | Should -Match "Invalid Status 'Retired'"
    }

    It 'TC-HR-04 rejects a termination without an EndDate' {
        $r = Import-HRSource -Path (Write-HRFile "$Header`nE1,Ana,Diaz,Finance,Accountant,,Terminated,2025-01-06,")
        $r.Rejected[0].Errors | Should -Match 'require an EndDate'
    }

    It 'TC-HR-05 rejects every row that shares an EmployeeID' {
        $r = Import-HRSource -Path (Write-HRFile "$Header`nE1,Ana,Diaz,Finance,Accountant,,Active,2025-01-06,`nE1,Bo,Kim,HR,HR Generalist,,Active,2025-01-06,`nE2,Cy,Ng,HR,HR Generalist,,Active,2025-01-06,")
        $r.Records.EmployeeID | Should -Be @('E2')
        @($r.Rejected).Count | Should -Be 2
        $r.Rejected[0].Errors | Should -Match 'Duplicate EmployeeID'
    }

    It 'TC-HR-06 rejects an unparseable date' {
        $r = Import-HRSource -Path (Write-HRFile "$Header`nE1,Ana,Diaz,Finance,Accountant,,Active,next monday,")
        $r.Rejected[0].Errors | Should -Match 'StartDate'
    }

    It 'TC-HR-07 refuses a file that is missing a required column' {
        { Import-HRSource -Path (Write-HRFile "EmployeeID,FirstName,LastName`nE1,Ana,Diaz") } | Should -Throw '*missing required column*'
    }
}

Describe 'Account naming' {
    It 'TC-ON-04 builds first.last in lowercase ASCII' {
        # Built from code points so the file stays ASCII (Windows PowerShell 5.1 reads BOM-less scripts as ANSI).
        $e = [char]0x00E9; $u = [char]0x00FA; $n = [char]0x00F1
        New-AccountName -FirstName "Jos$e" -LastName "O'Brien-N$($u)$($n)ez" | Should -Be 'jose.obriennunez'
    }

    It 'TC-ON-04 adds a numeric suffix on collision' {
        $taken = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        [void]$taken.Add('chris.wong'); [void]$taken.Add('Chris.Wong2')
        New-AccountName -FirstName 'Chris' -LastName 'Wong' -Taken $taken | Should -Be 'chris.wong3'
    }

    It 'TC-ON-04 keeps names within the 20-character sAMAccountName limit, suffix included' {
        $taken = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $first = New-AccountName -FirstName 'Maximiliano' -LastName 'Fernandez-Castillo' -Taken $taken
        $first.Length | Should -BeLessOrEqual 20
        [void]$taken.Add($first)
        $second = New-AccountName -FirstName 'Maximiliano' -LastName 'Fernandez-Castillo' -Taken $taken
        $second.Length | Should -BeLessOrEqual 20
        $second | Should -Match '2$'
        $second | Should -Not -Be $first
    }
}

Describe 'Lifecycle state and role entitlements' {
    It 'maps HR records to lifecycle states' -TestCases @(
        @{ O = @{ Status = 'Active' }; Expected = 'Active' }
        @{ O = @{ Status = 'Active'; StartDate = [datetime]'2026-11-16' }; Expected = 'PreHire' }
        @{ O = @{ Status = 'Leave' }; Expected = 'Leave' }
        @{ O = @{ Status = 'Terminated'; EndDate = [datetime]'2026-11-09' }; Expected = 'Terminated' }
        @{ O = @{ Status = 'Terminated'; EndDate = [datetime]'2026-11-20' }; Expected = 'Active' }
    ) {
        Get-LifecycleState -Record (New-TestRecord $O) -AsOfDate $script:AsOf | Should -Be $Expected
    }

    It 'grants baseline + department + title groups' {
        $e = Get-RoleEntitlements -Department 'Finance' -Title 'Finance Manager' -RoleMatrix $script:Roles -Config $script:Config
        $e.Groups | Should -Be @('RG-AllStaff', 'RG-Finance-ERP-Approver', 'RG-Finance-Reports', 'RG-Finance-Share')
        $e.TitleMatched | Should -BeTrue
    }

    It 'falls back to baseline + department groups for an unknown title' {
        $e = Get-RoleEntitlements -Department 'Finance' -Title 'Intern' -RoleMatrix $script:Roles -Config $script:Config
        $e.Groups | Should -Be @('RG-AllStaff', 'RG-Finance-Share')
        $e.TitleMatched | Should -BeFalse
    }
}

Describe 'Joiner (onboarding)' {
    It 'TC-ON-01 creates an enabled account in the department OU with HR attributes' {
        $plan = Get-Plan -Records @(New-TestRecord)
        $plan[0].Event | Should -Be 'Joiner'
        $create = $plan[0].Steps | Where-Object Type -eq 'CreateUser'
        $create.Spec.SamAccountName | Should -Be 'ana.diaz'
        $create.Spec.UserPrincipalName | Should -Be 'ana.diaz@lab.local'
        $create.Spec.EmployeeID | Should -Be 'E2001'
        $create.Spec.OU | Should -Be "OU=Finance,$($script:UsersOU)"
        $create.Spec.Enabled | Should -BeTrue
    }

    It 'TC-ON-02 grants exactly the role groups' {
        $plan = Get-Plan -Records @(New-TestRecord)
        @($plan[0].Steps | Where-Object Type -eq 'AddToGroup' | ForEach-Object Group | Sort-Object) |
            Should -Be @('RG-AllStaff', 'RG-Finance-ERP-User', 'RG-Finance-Share')
    }

    It 'TC-ON-03 stages a pre-hire as a disabled account with access ready for day one' {
        $plan = Get-Plan -Records @(New-TestRecord @{ StartDate = [datetime]'2026-11-16' })
        $plan[0].LifecycleState | Should -Be 'PreHire'
        ($plan[0].Steps | Where-Object Type -eq 'CreateUser').Spec.Enabled | Should -BeFalse
        @($plan[0].Steps | Where-Object Type -eq 'AddToGroup').Count | Should -Be 3
    }

    It 'TC-ON-03 enables the pre-hire account once the start date arrives' {
        $user = New-TestUser @{ Enabled = $false; LastLogonDate = $null }
        $plan = Get-Plan -Records @(New-TestRecord @{ StartDate = [datetime]'2026-11-09' }) -Users @($user)
        $plan[0].Event | Should -Be 'Resume'
        $plan[0].Steps[-1].Type | Should -Be 'EnableUser'
    }

    It 'TC-ON-05 links the manager, even when the manager joins in the same run' {
        $mgr = New-TestRecord @{ EmployeeID = 'E3000'; FirstName = 'Mae'; LastName = 'Ito'; Title = 'Finance Manager' }
        $rep = New-TestRecord @{ ManagerEmployeeID = 'E3000' }
        $plan = Get-Plan -Records @($mgr, $rep)
        $step = ($plan | Where-Object EmployeeID -eq 'E2001').Steps | Where-Object Type -eq 'SetManager'
        $step.ManagerSamAccountName | Should -Be 'mae.ito'

        $dir = New-TestDirectory
        $results = Invoke-JMLPlan -Plan $plan -Provider $dir
        @($results | Where-Object Result -ne 'Success').Count | Should -Be 0
        ($dir.GetUsers() | Where-Object SamAccountName -eq 'ana.diaz').Manager | Should -Be 'mae.ito'
    }

    It 'TC-ON-06 warns when the title has no role-matrix entry' {
        $plan = Get-Plan -Records @(New-TestRecord @{ Title = 'Intern' })
        $plan[0].Warnings -join ' ' | Should -Match 'No role-matrix entry'
    }
}

Describe 'Mover' {
    It 'TC-MV-01 title change swaps managed role groups and keeps unmanaged groups' {
        $user = New-TestUser @{ MemberOf = @('RG-AllStaff', 'RG-Finance-ERP-User', 'RG-Finance-Share', 'Finance-Payroll-Legacy') }
        $plan = Get-Plan -Records @(New-TestRecord @{ Title = 'Finance Manager' }) -Users @($user)
        $plan[0].Event | Should -Be 'Mover'
        @($plan[0].Steps | Where-Object Type -eq 'RemoveFromGroup').Group | Should -Be @('RG-Finance-ERP-User')
        @($plan[0].Steps | Where-Object Type -eq 'AddToGroup' | ForEach-Object Group | Sort-Object) | Should -Be @('RG-Finance-ERP-Approver', 'RG-Finance-Reports')
        $plan[0].Steps.Group | Should -Not -Contain 'Finance-Payroll-Legacy'
        ($plan[0].Steps | Where-Object Type -eq 'SetAttributes').Attributes.Title | Should -Be 'Finance Manager'
    }

    It 'TC-MV-02 department change moves the account to the new OU and removes all old department access' {
        $plan = Get-Plan -Records @(New-TestRecord @{ Department = 'Sales'; Title = 'Account Executive' }) -Users @(New-TestUser)
        $plan[0].Event | Should -Be 'Mover'
        ($plan[0].Steps | Where-Object Type -eq 'MoveUser').TargetOU | Should -Be "OU=Sales,$($script:UsersOU)"
        @($plan[0].Steps | Where-Object Type -eq 'RemoveFromGroup' | ForEach-Object Group | Sort-Object) | Should -Be @('RG-Finance-ERP-User', 'RG-Finance-Share')
        @($plan[0].Steps | Where-Object Type -eq 'AddToGroup' | ForEach-Object Group | Sort-Object) | Should -Be @('RG-Sales-CRM-User', 'RG-Sales-Pipeline', 'RG-Sales-Share')
    }

    It 'TC-MV-03 removes old access before granting new access' {
        $plan = Get-Plan -Records @(New-TestRecord @{ Department = 'Sales'; Title = 'Account Executive' }) -Users @(New-TestUser)
        $types = @($plan[0].Steps.Type)
        $types.IndexOf('RemoveFromGroup') | Should -BeLessThan $types.IndexOf('AddToGroup')
    }
}

Describe 'Leaver, leave of absence and rehire (deprovisioning)' {
    It 'TC-OFF-01 terminated: disable first, strip all groups except protected, move to Disabled OU, stamp description' {
        $user = New-TestUser @{ MemberOf = @('RG-AllStaff', 'RG-Finance-Share', 'Finance-Payroll-Legacy', 'Domain Users') }
        $plan = Get-Plan -Records @(New-TestRecord @{ Status = 'Terminated'; EndDate = [datetime]'2026-11-06' }) -Users @($user)
        $plan[0].Event | Should -Be 'Leaver'
        $plan[0].Steps[0].Type | Should -Be 'DisableUser'
        @($plan[0].Steps | Where-Object Type -eq 'RemoveFromGroup' | ForEach-Object Group | Sort-Object) | Should -Be @('Finance-Payroll-Legacy', 'RG-AllStaff', 'RG-Finance-Share')
        ($plan[0].Steps | Where-Object Type -eq 'MoveUser').TargetOU | Should -Be $script:Config.DisabledOU
        ($plan[0].Steps | Where-Object Type -eq 'SetAttributes').Attributes.Description | Should -Be 'Terminated 2026-11-06 - deprovisioned by JML'
        $plan[0].Steps.Type | Should -Not -Contain 'SetManager'
    }

    It 'TC-OFF-02 a future-dated termination makes no change yet and warns' {
        $plan = Get-Plan -Records @(New-TestRecord @{ Status = 'Terminated'; EndDate = [datetime]'2026-11-20' }) -Users @(New-TestUser)
        $plan[0].Event | Should -Be 'NoChange'
        $plan[0].Warnings -join ' ' | Should -Match 'Termination scheduled for 2026-11-20'
    }

    It 'TC-OFF-03 a person missing from the HR file is never deprovisioned by JML' {
        $other = New-TestUser @{ SamAccountName = 'bo.kim'; EmployeeID = 'E9000' }
        $plan = Get-Plan -Records @(New-TestRecord) -Users @((New-TestUser), $other)
        $plan.SamAccountName | Should -Not -Contain 'bo.kim'
        @($plan | Where-Object Event -eq 'Leaver').Count | Should -Be 0
    }

    It 'TC-OFF-04 leave of absence disables the account and keeps role access' {
        $plan = Get-Plan -Records @(New-TestRecord @{ Status = 'Leave' }) -Users @(New-TestUser)
        $plan[0].Event | Should -Be 'Suspend'
        $plan[0].Steps.Type | Should -Be @('DisableUser')
    }

    It 'TC-OFF-05 return from leave re-enables the account' {
        $plan = Get-Plan -Records @(New-TestRecord) -Users @(New-TestUser @{ Enabled = $false })
        $plan[0].Event | Should -Be 'Resume'
        $plan[0].Steps.Type | Should -Be @('EnableUser')
    }

    It 'TC-OFF-06 rehire restores the account from the Disabled OU' {
        $user = New-TestUser @{ Enabled = $false; MemberOf = @(); OU = $script:Config.DisabledOU; Description = 'Terminated 2026-01-01 - deprovisioned by JML' }
        $plan = Get-Plan -Records @(New-TestRecord) -Users @($user)
        $plan[0].Event | Should -Be 'Rehire'
        ($plan[0].Steps | Where-Object Type -eq 'MoveUser').TargetOU | Should -Be "OU=Finance,$($script:UsersOU)"
        ($plan[0].Steps | Where-Object Type -eq 'SetAttributes').Attributes.Description | Should -Be ''
        @($plan[0].Steps | Where-Object Type -eq 'AddToGroup').Count | Should -Be 3
        $plan[0].Steps[-1].Type | Should -Be 'EnableUser'
    }

    It 'TC-OFF-07 safety stop blocks a run with more leavers than MaxLeaversPerRun unless -Force' {
        $records = 1..11 | ForEach-Object { New-TestRecord @{ EmployeeID = "E5$_"; FirstName = "U$_"; Status = 'Terminated'; EndDate = [datetime]'2026-11-01' } }
        $users = 1..11 | ForEach-Object { New-TestUser @{ EmployeeID = "E5$_"; SamAccountName = "u$_.diaz" } }
        $plan = Get-Plan -Records $records -Users $users
        $dir = New-TestDirectory -Users $users
        { Invoke-JMLPlan -Plan $plan -Provider $dir -Config $script:Config } | Should -Throw '*Safety stop*'
        @($dir.GetUsers() | Where-Object Enabled).Count | Should -Be 11
        $r = Invoke-JMLPlan -Plan $plan -Provider $dir -Config $script:Config -Force
        @($dir.GetUsers() | Where-Object Enabled).Count | Should -Be 0
        @($r | Where-Object Result -ne 'Success').Count | Should -Be 0
    }

    It 'skips a terminated person who never had an account' {
        $plan = Get-Plan -Records @(New-TestRecord @{ Status = 'Terminated'; EndDate = [datetime]'2026-11-01' })
        $plan[0].Event | Should -Be 'Skip'
        $plan[0].Steps.Count | Should -Be 0
    }

    It 'refuses to act when two accounts share one EmployeeID' {
        $plan = Get-Plan -Records @(New-TestRecord) -Users @((New-TestUser), (New-TestUser @{ SamAccountName = 'adiaz' }))
        $plan[0].Event | Should -Be 'Error'
        $plan[0].Steps.Count | Should -Be 0
        $plan[0].Warnings -join ' ' | Should -Match 'Correlation conflict'
    }
}

Describe 'Execution, idempotency and audit log' {
    It 'TC-EX-01 applies a plan and a second run finds nothing to change' {
        $records = @(
            New-TestRecord
            New-TestRecord @{ EmployeeID = 'E2002'; FirstName = 'Bo'; LastName = 'Kim'; Department = 'IT'; Title = 'Service Desk Analyst'; ManagerEmployeeID = 'E2001' }
            New-TestRecord @{ EmployeeID = 'E2003'; FirstName = 'Cy'; LastName = 'Ng'; Status = 'Terminated'; EndDate = [datetime]'2026-11-01' }
        )
        $cy = New-TestUser @{ SamAccountName = 'cy.ng'; EmployeeID = 'E2003'; GivenName = 'Cy'; Surname = 'Ng'; DisplayName = 'Cy Ng' }
        $dir = New-TestDirectory -Users @($cy)
        $first = Get-Plan -Records $records -Users $dir.GetUsers()
        $r = Invoke-JMLPlan -Plan $first -Provider $dir -Config $script:Config
        @($r | Where-Object Result -ne 'Success').Count | Should -Be 0

        $reloaded = New-LabDirectoryProvider -Type Mock -MockDirectoryPath $dir.Path
        $second = Get-Plan -Records $records -Users $reloaded.GetUsers()
        @($second | Where-Object Event -ne 'NoChange').Count | Should -Be 0
        ($reloaded.GetUsers() | Where-Object SamAccountName -eq 'cy.ng').Enabled | Should -BeFalse
    }

    It 'TC-EX-02 -WhatIf changes nothing and writes no audit log' {
        $dir = New-TestDirectory
        $log = Join-Path $TestDrive 'whatif-audit.csv'
        $plan = Get-Plan -Records @(New-TestRecord)
        $r = Invoke-JMLPlan -Plan $plan -Provider $dir -AuditLogPath $log -WhatIf
        @($r | Where-Object Result -ne 'WhatIf').Count | Should -Be 0
        @($dir.GetUsers()).Count | Should -Be 0
        Test-Path $log | Should -BeFalse
    }

    It 'TC-EX-03 writes one audit row per executed step' {
        $dir = New-TestDirectory
        $log = Join-Path $TestDrive 'audit.csv'
        $plan = Get-Plan -Records @(New-TestRecord)
        [void](Invoke-JMLPlan -Plan $plan -Provider $dir -AuditLogPath $log -RunId 'test-run')
        $rows = @(Import-Csv $log)
        $rows.Count | Should -Be $plan[0].Steps.Count
        $rows[0].RunId | Should -Be 'test-run'
        $rows[0].Step | Should -Be 'CreateUser'
        $rows.Result | Should -Not -Contain 'Failed'
    }

    It 'TC-EX-04 logs a failed step and continues with the rest of the run' {
        $dir = New-TestDirectory
        $plan = Get-Plan -Records @((New-TestRecord), (New-TestRecord @{ EmployeeID = 'E2002'; FirstName = 'Bo'; LastName = 'Kim' }))
        # Simulate a group that was deleted from the directory.
        [void]$dir.Groups.Remove('RG-Finance-ERP-User')
        $r = @(Invoke-JMLPlan -Plan $plan -Provider $dir)
        @($r | Where-Object Result -eq 'Failed').Count | Should -Be 2
        ($r | Where-Object Result -eq 'Failed')[0].Message | Should -Match 'does not exist'
        @($dir.GetUsers()).Count | Should -Be 2
    }

    It 'TC-EX-04 skips the remaining steps for an account that could not be created' {
        $dir = New-TestDirectory -Users @(New-TestUser @{ EmployeeID = 'E7777' })   # ana.diaz exists, different person
        $plan = Get-Plan -Records @(New-TestRecord)                                   # plan built without that knowledge
        $r = @(Invoke-JMLPlan -Plan $plan -Provider $dir)
        $r[0].Result | Should -Be 'Failed'
        @($r | Select-Object -Skip 1 | Where-Object Result -ne 'Skipped').Count | Should -Be 0
    }

    It 'exports temporary passwords only when a path is given' {
        $dir = New-TestDirectory
        $cred = Join-Path $TestDrive 'creds.csv'
        $log = Join-Path $TestDrive 'audit2.csv'
        [void](Invoke-JMLPlan -Plan (Get-Plan -Records @(New-TestRecord)) -Provider $dir -AuditLogPath $log -CredentialExportPath $cred)
        $c = @(Import-Csv $cred)
        $c[0].SamAccountName | Should -Be 'ana.diaz'
        $c[0].TemporaryPassword.Length | Should -Be 16
        (Get-Content $log -Raw) | Should -Not -Match ([regex]::Escape($c[0].TemporaryPassword))
    }
}

Describe 'Access review' {
    It 'TC-AR-01 flags an enabled account with no EmployeeID as orphaned' {
        $f = Get-Findings -Users @(New-TestUser @{ SamAccountName = 'temp.user'; EmployeeID = ''; MemberOf = @() })
        $f.Category | Should -Be @('Orphaned')
        $f[0].Severity | Should -Be 'Medium'
        $f[0].RecommendedAction | Should -Be 'DisableAccount'
    }

    It 'TC-AR-02 flags an EmployeeID that is not in HR as orphaned' {
        $f = Get-Findings -Users @(New-TestUser @{ EmployeeID = 'E0999'; MemberOf = @() }) -Records @(New-TestRecord)
        $f[0].Category | Should -Be 'Orphaned'
        $f[0].Reason | Should -Match 'E0999 does not exist'
    }

    It 'TC-AR-03 flags a terminated identity whose account is still enabled as High' {
        $f = Get-Findings -Users @(New-TestUser) -Records @(New-TestRecord @{ Status = 'Terminated'; EndDate = [datetime]'2026-11-01' })
        ($f | Where-Object Category -eq 'Orphaned').Severity | Should -Be 'High'
    }

    It 'TC-AR-04 flags no logon past the stale threshold' {
        $f = Get-Findings -Users @(New-TestUser @{ LastLogonDate = [datetime]'2026-07-01' }) -Records @(New-TestRecord)
        $f.Category | Should -Be @('Stale')
        $f[0].Reason | Should -Match 'No logon in 131 days'
    }

    It 'TC-AR-05 flags never-logged-on accounts only after the grace period' {
        $old = New-TestUser @{ LastLogonDate = $null; WhenCreated = [datetime]'2026-10-01' }
        $new = New-TestUser @{ SamAccountName = 'new.hire'; EmployeeID = 'E2002'; LastLogonDate = $null; WhenCreated = [datetime]'2026-11-02' }
        $f = Get-Findings -Users @($old, $new) -Records @((New-TestRecord), (New-TestRecord @{ EmployeeID = 'E2002' }))
        $f.SamAccountName | Should -Be @('ana.diaz')
        $f[0].Reason | Should -Match 'Never logged on'
    }

    It 'TC-AR-06 flags a group outside the role entitlements as Medium' {
        $u = New-TestUser @{ MemberOf = @('RG-AllStaff', 'RG-Finance-ERP-User', 'RG-Finance-Share', 'Finance-Payroll-Legacy') }
        $f = Get-Findings -Users @($u) -Records @(New-TestRecord)
        $f.Item | Should -Be @('Finance-Payroll-Legacy')
        $f[0].Severity | Should -Be 'Medium'
        $f[0].RecommendedAction | Should -Be 'RemoveGroup'
    }

    It 'TC-AR-07 flags a privileged group not granted by the role as High' {
        $u = New-TestUser @{ MemberOf = @('RG-AllStaff', 'RG-Finance-ERP-User', 'RG-Finance-Share', 'Domain Admins') }
        $f = Get-Findings -Users @($u) -Records @(New-TestRecord)
        $f.Item | Should -Be @('Domain Admins')
        $f[0].Severity | Should -Be 'High'
    }

    It 'TC-AR-07 does not flag a privileged group that the role grants' {
        $u = New-TestUser @{ Department = 'IT'; Title = 'Systems Administrator'; MemberOf = @('RG-AllStaff', 'RG-IT-Share', 'RG-IT-Ticketing', 'RG-IT-ServerAdmins') }
        $f = Get-Findings -Users @($u) -Records @(New-TestRecord @{ Department = 'IT'; Title = 'Systems Administrator' })
        $f.Count | Should -Be 0
    }

    It 'TC-AR-08 treats a privileged service account as Investigate, not orphaned' {
        $svc = New-TestUser @{ SamAccountName = 'svc-backup'; EmployeeID = ''; MemberOf = @('Backup Operators') }
        $f = Get-Findings -Users @($svc)
        $f.Category | Should -Be @('OverPrivileged')
        $f[0].RecommendedAction | Should -Be 'Investigate'
    }

    It 'TC-AR-09 flags residual group access on a disabled account, except during leave' {
        $gone = New-TestUser @{ Enabled = $false; MemberOf = @('RG-AllStaff') }
        $onLeave = New-TestUser @{ SamAccountName = 'bo.kim'; EmployeeID = 'E2002'; Enabled = $false }
        $f = Get-Findings -Users @($gone, $onLeave) -Records @((New-TestRecord @{ Status = 'Terminated'; EndDate = [datetime]'2026-11-01' }), (New-TestRecord @{ EmployeeID = 'E2002'; Status = 'Leave' }))
        $f.SamAccountName | Should -Be @('ana.diaz')
        $f[0].Severity | Should -Be 'Low'
        $f[0].Reason | Should -Match 'residual access'
    }

    It 'TC-AR-10 ignores excluded built-in accounts and passes a compliant account' {
        $admin = New-TestUser @{ SamAccountName = 'Administrator'; EmployeeID = ''; MemberOf = @('Domain Admins') }
        $f = Get-Findings -Users @($admin, (New-TestUser)) -Records @(New-TestRecord)
        $f.Count | Should -Be 0
    }

    It 'TC-AR-11 writes the certification worksheet and an HTML report with encoded content' {
        $u = New-TestUser @{ SamAccountName = '<script>x'; EmployeeID = ''; MemberOf = @() }
        $f = Get-Findings -Users @($u)
        $out = Export-AccessReviewReport -Findings $f -AccountsReviewed 1 -OutputDirectory (Join-Path $TestDrive 'review') -AsOfDate $script:AsOf
        $rows = @(Import-Csv $out.WorksheetPath)
        $rows[0].PSObject.Properties.Name | Should -Contain 'Decision'
        $rows[0].PSObject.Properties.Name | Should -Contain 'Reviewer'
        $rows[0].Reviewer | Should -Be 'IAM-Team'
        $html = Get-Content $out.ReportPath -Raw
        $html | Should -Match '&lt;script&gt;x'
        $html | Should -Not -Match '<script>x'
    }
}

Describe 'Access review remediation' {
    BeforeAll {
        function New-Worksheet {
            param([object[]] $Rows)
            $p = Join-Path $TestDrive "ws-$([guid]::NewGuid().ToString('N')).csv"
            $Rows | Export-Csv -LiteralPath $p -NoTypeInformation
            $p
        }
        function New-Row {
            param([string] $Sam, [string] $Item, [string] $Decision, [string] $By = 'reviewer')
            [pscustomobject]@{ FindingId = 'F0001'; SamAccountName = $Sam; Category = 'OverPrivileged'; Item = $Item; Decision = $Decision; DecisionComment = ''; DecidedBy = $By }
        }
    }

    It 'TC-AR-12 Revoke removes the group; Approve leaves it; blank stays pending' {
        $u = New-TestUser @{ MemberOf = @('RG-AllStaff', 'Domain Admins', 'Finance-Payroll-Legacy') }
        $dir = New-TestDirectory -Users @($u)
        $ws = New-Worksheet @((New-Row 'ana.diaz' 'Domain Admins' 'Revoke'), (New-Row 'ana.diaz' 'Finance-Payroll-Legacy' 'Approve'), (New-Row 'ana.diaz' 'RG-AllStaff' ''))
        $r = @(Invoke-AccessReviewRemediation -WorksheetPath $ws -Provider $dir)
        $r.Result | Should -Be @('Remediated', 'ExceptionApproved', 'Pending')
        $after = New-LabDirectoryProvider -Type Mock -MockDirectoryPath $dir.Path
        ($after.GetUsers()[0].MemberOf | Sort-Object) | Should -Be @('Finance-Payroll-Legacy', 'RG-AllStaff')
    }

    It 'TC-AR-13 Revoke on an account finding disables it, once' {
        $dir = New-TestDirectory -Users @(New-TestUser)
        $ws = New-Worksheet @((New-Row 'ana.diaz' 'Account' 'Revoke'), (New-Row 'ana.diaz' 'Account' 'revoke'))
        $r = @(Invoke-AccessReviewRemediation -WorksheetPath $ws -Provider $dir)
        $r.Result | Should -Be @('Remediated', 'AlreadyRemediated')
        $dir.GetUsers()[0].Enabled | Should -BeFalse
    }

    It 'TC-AR-14 rejects an invalid decision and flags unattributed decisions' {
        $dir = New-TestDirectory -Users @(New-TestUser @{ MemberOf = @('Domain Admins') })
        $ws = New-Worksheet @((New-Row 'ana.diaz' 'Domain Admins' 'Maybe'), (New-Row 'ana.diaz' 'Domain Admins' 'Revoke' ''))
        $r = @(Invoke-AccessReviewRemediation -WorksheetPath $ws -Provider $dir)
        $r[0].Result | Should -Be 'Invalid'
        $r[1].Result | Should -Be 'Remediated'
        $r[1].Message | Should -Match 'DecidedBy is empty'
    }

    It 'TC-AR-15 -WhatIf makes no changes' {
        $dir = New-TestDirectory -Users @(New-TestUser @{ MemberOf = @('Domain Admins') })
        $ws = New-Worksheet @(New-Row 'ana.diaz' 'Domain Admins' 'Revoke')
        $r = @(Invoke-AccessReviewRemediation -WorksheetPath $ws -Provider $dir -WhatIf)
        $r[0].Result | Should -Be 'WhatIf'
        $dir.GetUsers()[0].MemberOf | Should -Be @('Domain Admins')
    }
}

Describe 'Active Directory provider (AD cmdlets mocked)' {
    BeforeAll {
        # Stand-ins so the tests run without RSAT; Pester mocks replace them inside the module.
        function global:Get-ADUser { [CmdletBinding()] param($Identity, $Filter, $SearchBase, $Properties, $Server) }
        function global:New-ADUser { [CmdletBinding()] param($Name, $SamAccountName, $UserPrincipalName, $GivenName, $Surname, $DisplayName,
                $EmployeeID, $Department, $Title, $Path, $AccountPassword, $Enabled, $ChangePasswordAtLogon, $Server) }
        function global:Set-ADUser { [CmdletBinding()] param($Identity, $Manager, $Clear, $Description, $Title, $Department, $GivenName, $Surname, $DisplayName, $Server) }
        function global:Remove-ADGroupMember { [CmdletBinding(SupportsShouldProcess)] param($Identity, $Members, $Server) }
        function global:Disable-ADAccount { [CmdletBinding()] param($Identity, $Server) }
        $script:AD = InModuleScope IdentityLab { [ADDirectoryProvider]::new('DC=lab,DC=local', '') }
    }
    AfterAll {
        Remove-Item Function:\Get-ADUser, Function:\New-ADUser, Function:\Set-ADUser, Function:\Remove-ADGroupMember, Function:\Disable-ADAccount -ErrorAction SilentlyContinue
    }

    It 'TC-AD-01 normalizes AD users: parent OU, group names and manager account name' {
        Mock -ModuleName IdentityLab Get-ADUser {
            @(
                [pscustomobject]@{ SamAccountName = 'mae.ito'; DistinguishedName = 'CN=Mae Ito,OU=Finance,OU=LabUsers,DC=lab,DC=local'; EmployeeID = 'E1'
                    Department = 'Finance'; Title = 'Finance Manager'; Manager = $null; Enabled = $true; LastLogonDate = [datetime]'2026-11-01'; whenCreated = [datetime]'2025-01-01'
                    MemberOf = @('CN=RG-AllStaff,OU=Groups,OU=LabUsers,DC=lab,DC=local'); Description = ''; DisplayName = 'Mae Ito'; GivenName = 'Mae'; Surname = 'Ito'; UserPrincipalName = 'mae.ito@lab.local' }
                [pscustomobject]@{ SamAccountName = 'ana.diaz'; DistinguishedName = 'CN=Diaz\, Ana,OU=Finance,OU=LabUsers,DC=lab,DC=local'; EmployeeID = 'E2'
                    Department = 'Finance'; Title = 'Accountant'; Manager = 'CN=Mae Ito,OU=Finance,OU=LabUsers,DC=lab,DC=local'; Enabled = $false; LastLogonDate = $null; whenCreated = [datetime]'2025-02-01'
                    MemberOf = @('CN=RG-Finance-Share,OU=Groups,OU=LabUsers,DC=lab,DC=local', 'CN=Domain Admins,CN=Users,DC=lab,DC=local'); Description = 'x'; DisplayName = 'Ana Diaz'; GivenName = 'Ana'; Surname = 'Diaz'; UserPrincipalName = 'ana.diaz@lab.local' }
            )
        }
        $users = @($script:AD.GetUsers())
        $ana = $users | Where-Object SamAccountName -eq 'ana.diaz'
        $ana.OU | Should -Be 'OU=Finance,OU=LabUsers,DC=lab,DC=local'
        $ana.MemberOf | Should -Be @('RG-Finance-Share', 'Domain Admins')
        $ana.Manager | Should -Be 'mae.ito'
        $ana.Enabled | Should -BeFalse
        Should -Invoke -ModuleName IdentityLab Get-ADUser -Times 1 -Exactly -ParameterFilter { $SearchBase -eq 'DC=lab,DC=local' -and $Filter -eq '*' }
    }

    It 'TC-AD-02 creates users with a temporary password that must be changed at first logon' {
        Mock -ModuleName IdentityLab New-ADUser { }
        $pw = $script:AD.NewUser(@{ SamAccountName = 'chris.wong2'; UserPrincipalName = 'chris.wong2@lab.local'; GivenName = 'Chris'; Surname = 'Wong'
                DisplayName = 'Chris Wong'; EmployeeID = 'E3'; Department = 'Engineering'; Title = 'Software Engineer'; OU = 'OU=Engineering,OU=LabUsers,DC=lab,DC=local'; Enabled = $true })
        $pw.Length | Should -Be 16
        Should -Invoke -ModuleName IdentityLab New-ADUser -Times 1 -Exactly -ParameterFilter {
            $ChangePasswordAtLogon -eq $true -and $Name -eq 'Chris Wong (chris.wong2)' -and $Path -eq 'OU=Engineering,OU=LabUsers,DC=lab,DC=local' -and
            $AccountPassword -is [securestring] -and $EmployeeID -eq 'E3'
        }
    }

    It 'TC-AD-03 removes group members without prompting and disables accounts' {
        Mock -ModuleName IdentityLab Remove-ADGroupMember { }
        Mock -ModuleName IdentityLab Disable-ADAccount { }
        $script:AD.RemoveFromGroup('ana.diaz', 'Domain Admins')
        $script:AD.SetEnabled('ana.diaz', $false)
        Should -Invoke -ModuleName IdentityLab Remove-ADGroupMember -Times 1 -Exactly -ParameterFilter { $Identity -eq 'Domain Admins' -and $Members -eq 'ana.diaz' }
        Should -Invoke -ModuleName IdentityLab Disable-ADAccount -Times 1 -Exactly -ParameterFilter { $Identity -eq 'ana.diaz' }
    }

    It 'TC-AD-04 clears empty attribute values instead of writing empty strings' {
        Mock -ModuleName IdentityLab Set-ADUser { }
        $script:AD.SetAttributes('ana.diaz', @{ Description = ''; Title = 'Accountant' })
        Should -Invoke -ModuleName IdentityLab Set-ADUser -Times 1 -Exactly -ParameterFilter { $null -eq $Description -and $Title -eq 'Accountant' }
    }
}
