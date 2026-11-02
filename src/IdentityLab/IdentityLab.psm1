#Requires -Version 5.1
<#
    IdentityLab - Identity lifecycle (Joiner/Mover/Leaver) and access review engine.

    Design notes
    ------------
    * The HR CSV is the authoritative source. Accounts are correlated to HR identities by EmployeeID.
    * Each HR record is mapped to a lifecycle state (PreHire, Active, Leave, Terminated), the same idea
      as lifecycle states in IGA platforms such as SailPoint Identity Security Cloud.
    * Access is role-based: Department + Title map to groups in config/role-matrix.csv.
      Groups with the managed prefix (default "RG-") are owned by this engine. Anything else is left
      alone by JML and surfaced by the access review instead.
    * Work is split into Plan -> Execute so every change can be reviewed (-PlanOnly / -WhatIf) before it
      is applied, and every executed step is written to an audit log.
    * Directory access goes through a provider: ADDirectoryProvider (real Active Directory) or
      MockDirectoryProvider (JSON file) for testing and demos.
#>

Set-StrictMode -Version 3.0

#region Directory providers ------------------------------------------------------------------------

class LabDirectoryProvider {
    [string] $Name

    [object[]] GetUsers() { throw 'GetUsers is not implemented.' }
    [string] NewUser([hashtable] $Spec) { throw 'NewUser is not implemented.' }
    [void] SetAttributes([string] $Sam, [hashtable] $Attributes) { throw 'SetAttributes is not implemented.' }
    [void] SetEnabled([string] $Sam, [bool] $Enabled) { throw 'SetEnabled is not implemented.' }
    [void] MoveUser([string] $Sam, [string] $TargetOU) { throw 'MoveUser is not implemented.' }
    [void] AddToGroup([string] $Sam, [string] $Group) { throw 'AddToGroup is not implemented.' }
    [void] RemoveFromGroup([string] $Sam, [string] $Group) { throw 'RemoveFromGroup is not implemented.' }
    [void] SetManager([string] $Sam, [string] $ManagerSam) { throw 'SetManager is not implemented.' }
    [void] Save() { }

    # Random temporary password: 16 chars, at least one upper, lower, digit and symbol.
    static [string] NewPassword([int] $Length) {
        $sets = @('ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnpqrstuvwxyz', '23456789', '!@#%^&*-_=+?')
        $all = -join $sets
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        $chars = [System.Collections.Generic.List[char]]::new()
        foreach ($set in $sets) { $chars.Add($set[[LabDirectoryProvider]::RandomIndex($rng, $set.Length)]) }
        while ($chars.Count -lt $Length) { $chars.Add($all[[LabDirectoryProvider]::RandomIndex($rng, $all.Length)]) }
        for ($i = $chars.Count - 1; $i -gt 0; $i--) {
            $j = [LabDirectoryProvider]::RandomIndex($rng, $i + 1)
            $tmp = $chars[$i]; $chars[$i] = $chars[$j]; $chars[$j] = $tmp
        }
        return -join $chars
    }

    hidden static [int] RandomIndex([System.Security.Cryptography.RandomNumberGenerator] $Rng, [int] $Max) {
        $bytes = [byte[]]::new(4)
        $Rng.GetBytes($bytes)
        return [int]([BitConverter]::ToUInt32($bytes, 0) % [uint32]$Max)
    }

    static [object] GetValue([object] $Object, [string] $Property) {
        if ($null -eq $Object) { return $null }
        $p = $Object.PSObject.Properties[$Property]
        if ($null -eq $p) { return $null }
        return $p.Value
    }

    static [object] ToDate([object] $Value) {
        if ($null -eq $Value) { return $null }
        if ($Value -is [datetime]) { return $Value }
        $s = [string]$Value
        if ([string]::IsNullOrWhiteSpace($s)) { return $null }
        return [datetime]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind)
    }

    # Normalized user shape shared by every provider.
    static [pscustomobject] NewUserRecord([hashtable] $v) {
        $memberOf = @()
        if ($v.ContainsKey('MemberOf') -and $null -ne $v.MemberOf) { $memberOf = @($v.MemberOf | ForEach-Object { [string]$_ }) }
        return [pscustomobject]@{
            SamAccountName    = [string]$v.SamAccountName
            UserPrincipalName = [string]$v.UserPrincipalName
            EmployeeID        = [string]$v.EmployeeID
            GivenName         = [string]$v.GivenName
            Surname           = [string]$v.Surname
            DisplayName       = [string]$v.DisplayName
            Department        = [string]$v.Department
            Title             = [string]$v.Title
            Manager           = [string]$v.Manager
            Enabled           = [bool]$v.Enabled
            LastLogonDate     = [LabDirectoryProvider]::ToDate($v.LastLogonDate)
            WhenCreated       = [LabDirectoryProvider]::ToDate($v.WhenCreated)
            MemberOf          = [string[]]$memberOf
            OU                = [string]$v.OU
            Description       = [string]$v.Description
        }
    }
}

class MockDirectoryProvider : LabDirectoryProvider {
    [string] $Path
    [datetime] $Now = (Get-Date)
    [System.Collections.Generic.List[string]] $Groups
    [System.Collections.Generic.List[object]] $Users

    MockDirectoryProvider([string] $Path) {
        $this.Name = 'Mock'
        $this.Path = $Path
        $raw = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        $this.Groups = [System.Collections.Generic.List[string]]::new()
        foreach ($g in @([LabDirectoryProvider]::GetValue($raw, 'Groups'))) { if ($g) { $this.Groups.Add([string]$g) } }
        $this.Users = [System.Collections.Generic.List[object]]::new()
        foreach ($u in @([LabDirectoryProvider]::GetValue($raw, 'Users'))) {
            if ($null -eq $u) { continue }
            $h = @{}
            foreach ($name in 'SamAccountName', 'UserPrincipalName', 'EmployeeID', 'GivenName', 'Surname', 'DisplayName',
                'Department', 'Title', 'Manager', 'Enabled', 'LastLogonDate', 'WhenCreated', 'MemberOf', 'OU', 'Description') {
                $h[$name] = [LabDirectoryProvider]::GetValue($u, $name)
            }
            $this.Users.Add([LabDirectoryProvider]::NewUserRecord($h))
        }
    }

    hidden [pscustomobject] Find([string] $Sam) {
        foreach ($u in $this.Users) { if ($u.SamAccountName -eq $Sam) { return $u } }
        throw "User '$Sam' was not found in the mock directory."
    }

    [object[]] GetUsers() {
        $copies = foreach ($u in $this.Users) {
            $c = $u.PSObject.Copy()
            $c.MemberOf = [string[]]@($u.MemberOf)
            $c
        }
        return @($copies)
    }

    [string] NewUser([hashtable] $Spec) {
        foreach ($u in $this.Users) {
            if ($u.SamAccountName -eq $Spec.SamAccountName) { throw "An account named '$($Spec.SamAccountName)' already exists." }
        }
        $h = @{} + $Spec
        $h.WhenCreated = $this.Now
        $h.LastLogonDate = $null
        $h.MemberOf = @()
        $h.Manager = ''
        $h.Description = ''
        $this.Users.Add([LabDirectoryProvider]::NewUserRecord($h))
        return [LabDirectoryProvider]::NewPassword(16)
    }

    [void] SetAttributes([string] $Sam, [hashtable] $Attributes) {
        $u = $this.Find($Sam)
        foreach ($k in $Attributes.Keys) {
            if ($null -eq $u.PSObject.Properties[$k]) { throw "Unknown attribute '$k'." }
            $u.$k = [string]$Attributes[$k]
        }
    }

    [void] SetEnabled([string] $Sam, [bool] $Enabled) { $this.Find($Sam).Enabled = $Enabled }

    [void] MoveUser([string] $Sam, [string] $TargetOU) { $this.Find($Sam).OU = $TargetOU }

    [void] AddToGroup([string] $Sam, [string] $Group) {
        if (-not $this.Groups.Contains($Group)) { throw "Group '$Group' does not exist." }
        $u = $this.Find($Sam)
        if ($u.MemberOf -notcontains $Group) { $u.MemberOf = [string[]](@($u.MemberOf) + $Group) }
    }

    [void] RemoveFromGroup([string] $Sam, [string] $Group) {
        $u = $this.Find($Sam)
        $u.MemberOf = [string[]]@($u.MemberOf | Where-Object { $_ -ne $Group })
    }

    [void] SetManager([string] $Sam, [string] $ManagerSam) {
        $u = $this.Find($Sam)
        if ($ManagerSam) { [void]$this.Find($ManagerSam) }
        $u.Manager = $ManagerSam
    }

    [void] Save() {
        $out = [ordered]@{
            Groups = @($this.Groups)
            Users  = @(foreach ($u in $this.Users) {
                    [ordered]@{
                        SamAccountName    = $u.SamAccountName
                        UserPrincipalName = $u.UserPrincipalName
                        EmployeeID        = $u.EmployeeID
                        GivenName         = $u.GivenName
                        Surname           = $u.Surname
                        DisplayName       = $u.DisplayName
                        Department        = $u.Department
                        Title             = $u.Title
                        Manager           = $u.Manager
                        Enabled           = $u.Enabled
                        LastLogonDate     = $(if ($u.LastLogonDate) { $u.LastLogonDate.ToString('yyyy-MM-ddTHH:mm:ss') } else { $null })
                        WhenCreated       = $(if ($u.WhenCreated) { $u.WhenCreated.ToString('yyyy-MM-ddTHH:mm:ss') } else { $null })
                        MemberOf          = @($u.MemberOf)
                        OU                = $u.OU
                        Description       = $u.Description
                    }
                })
        }
        $out | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $this.Path -Encoding UTF8
    }
}

class ADDirectoryProvider : LabDirectoryProvider {
    [string] $SearchBase
    [string] $Server

    ADDirectoryProvider([string] $SearchBase, [string] $Server) {
        $this.Name = 'ActiveDirectory'
        $this.SearchBase = $SearchBase
        $this.Server = $Server
    }

    hidden [hashtable] Common() {
        $p = @{ ErrorAction = 'Stop' }
        if ($this.Server) { $p.Server = $this.Server }
        return $p
    }

    # "CN=Smith\, John,OU=Sales,DC=lab,DC=local" -> "Smith, John"
    static [string] CnFromDn([string] $Dn) {
        $first = [regex]::Split($Dn, '(?<!\\),')[0]
        return ($first -replace '^(CN|OU)=', '') -replace '\\(.)', '$1'
    }

    static [string] ParentFromDn([string] $Dn) {
        # Split on the first unescaped comma only. (Static [regex]::Split has no count argument.)
        $parts = [regex]::new('(?<!\\),').Split($Dn, 2)
        if ($parts.Count -gt 1) { return $parts[1] }
        return ''
    }

    [object[]] GetUsers() {
        $c = $this.Common()
        $props = 'EmployeeID', 'Department', 'Title', 'Manager', 'LastLogonDate', 'whenCreated', 'MemberOf',
        'Description', 'DisplayName', 'GivenName', 'Surname', 'Enabled', 'UserPrincipalName'
        $raw = @(Get-ADUser -Filter * -SearchBase $this.SearchBase -Properties $props @c)

        $dnToSam = @{}
        foreach ($u in $raw) { $dnToSam[[string]$u.DistinguishedName] = [string]$u.SamAccountName }

        $result = foreach ($u in $raw) {
            $mgrDn = [string][LabDirectoryProvider]::GetValue($u, 'Manager')
            $mgr = ''
            if ($mgrDn) {
                if ($dnToSam.ContainsKey($mgrDn)) { $mgr = $dnToSam[$mgrDn] }
                else { $mgr = [string](Get-ADUser -Identity $mgrDn @c).SamAccountName }
            }
            $groups = @(foreach ($g in @([LabDirectoryProvider]::GetValue($u, 'MemberOf'))) {
                    if ($g) { [ADDirectoryProvider]::CnFromDn([string]$g) }
                })
            [LabDirectoryProvider]::NewUserRecord(@{
                    SamAccountName    = [LabDirectoryProvider]::GetValue($u, 'SamAccountName')
                    UserPrincipalName = [LabDirectoryProvider]::GetValue($u, 'UserPrincipalName')
                    EmployeeID        = [LabDirectoryProvider]::GetValue($u, 'EmployeeID')
                    GivenName         = [LabDirectoryProvider]::GetValue($u, 'GivenName')
                    Surname           = [LabDirectoryProvider]::GetValue($u, 'Surname')
                    DisplayName       = [LabDirectoryProvider]::GetValue($u, 'DisplayName')
                    Department        = [LabDirectoryProvider]::GetValue($u, 'Department')
                    Title             = [LabDirectoryProvider]::GetValue($u, 'Title')
                    Manager           = $mgr
                    Enabled           = [LabDirectoryProvider]::GetValue($u, 'Enabled')
                    LastLogonDate     = [LabDirectoryProvider]::GetValue($u, 'LastLogonDate')
                    WhenCreated       = [LabDirectoryProvider]::GetValue($u, 'whenCreated')
                    MemberOf          = $groups
                    OU                = [ADDirectoryProvider]::ParentFromDn([string]$u.DistinguishedName)
                    Description       = [LabDirectoryProvider]::GetValue($u, 'Description')
                })
        }
        return @($result)
    }

    [string] NewUser([hashtable] $Spec) {
        $c = $this.Common()
        $password = [LabDirectoryProvider]::NewPassword(16)
        $cn = [string]$Spec.DisplayName
        # Two people with the same name in one OU would collide on CN; suffixed accounts get a unique CN.
        if ([string]$Spec.SamAccountName -match '\d$') { $cn = "$cn ($($Spec.SamAccountName))" }
        $params = @{
            Name                  = $cn
            SamAccountName        = $Spec.SamAccountName
            UserPrincipalName     = $Spec.UserPrincipalName
            GivenName             = $Spec.GivenName
            Surname               = $Spec.Surname
            DisplayName           = $Spec.DisplayName
            EmployeeID            = $Spec.EmployeeID
            Department            = $Spec.Department
            Title                 = $Spec.Title
            Path                  = $Spec.OU
            AccountPassword       = (ConvertTo-SecureString -String $password -AsPlainText -Force)
            Enabled               = [bool]$Spec.Enabled
            ChangePasswordAtLogon = $true
        }
        New-ADUser @params @c
        return $password
    }

    [void] SetAttributes([string] $Sam, [hashtable] $Attributes) {
        $c = $this.Common()
        $params = @{}
        foreach ($k in $Attributes.Keys) {
            $v = [string]$Attributes[$k]
            if ([string]::IsNullOrEmpty($v)) { $params[$k] = $null } else { $params[$k] = $v }
        }
        Set-ADUser -Identity $Sam @params @c
    }

    [void] SetEnabled([string] $Sam, [bool] $Enabled) {
        $c = $this.Common()
        if ($Enabled) { Enable-ADAccount -Identity $Sam @c } else { Disable-ADAccount -Identity $Sam @c }
    }

    [void] MoveUser([string] $Sam, [string] $TargetOU) {
        $c = $this.Common()
        $dn = (Get-ADUser -Identity $Sam @c).DistinguishedName
        Move-ADObject -Identity $dn -TargetPath $TargetOU @c
    }

    [void] AddToGroup([string] $Sam, [string] $Group) {
        $c = $this.Common()
        Add-ADGroupMember -Identity $Group -Members $Sam @c
    }

    [void] RemoveFromGroup([string] $Sam, [string] $Group) {
        $c = $this.Common()
        Remove-ADGroupMember -Identity $Group -Members $Sam -Confirm:$false @c
    }

    [void] SetManager([string] $Sam, [string] $ManagerSam) {
        $c = $this.Common()
        if ([string]::IsNullOrEmpty($ManagerSam)) {
            Set-ADUser -Identity $Sam -Clear manager @c
        }
        else {
            $m = Get-ADUser -Identity $ManagerSam @c
            Set-ADUser -Identity $Sam -Manager $m.DistinguishedName @c
        }
    }
}

#endregion

#region Helpers -----------------------------------------------------------------------------------

function Get-LabProp {
    param($Object, [string] $Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function ConvertTo-HRDate {
    param([string] $Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $formats = [string[]]@('yyyy-MM-dd', 'M/d/yyyy', 'MM/dd/yyyy')
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParseExact($Value.Trim(), $formats, [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        return $parsed
    }
    throw "Invalid date '$Value' (expected yyyy-MM-dd)."
}

function New-LabDirectoryProvider {
    <#
    .SYNOPSIS
        Creates the directory provider used by the JML engine and the access review.
    .PARAMETER Type
        AD   - real Active Directory via the RSAT ActiveDirectory module.
        Mock - a JSON file that stands in for the directory (tests and demos).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateSet('AD', 'Mock')][string] $Type,
        [string] $MockDirectoryPath,
        [string] $SearchBase,
        [string] $Server,
        [datetime] $Now = (Get-Date)
    )
    if ($Type -eq 'Mock') {
        if (-not $MockDirectoryPath) { throw 'MockDirectoryPath is required for the Mock provider.' }
        $p = [MockDirectoryProvider]::new((Resolve-Path -LiteralPath $MockDirectoryPath).ProviderPath)
        $p.Now = $Now
        return $p
    }
    if (-not $SearchBase) { throw 'SearchBase (the domain DN) is required for the AD provider.' }
    Import-Module ActiveDirectory -ErrorAction Stop
    return [ADDirectoryProvider]::new($SearchBase, $Server)
}

#endregion

#region Inputs: config, HR source, role matrix ----------------------------------------------------

function Import-LabConfig {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)

    $cfg = Import-PowerShellDataFile -LiteralPath $Path
    $defaults = @{
        ManagedGroupPrefix     = 'RG-'
        BaselineGroups         = @()
        StaleAfterDays         = 90
        NeverLoggedOnGraceDays = 14
        PrivilegedGroups       = @()
        ReviewExcludedAccounts = @()
        ServiceAccountPattern  = '^svc[-_]'
        ProtectedGroups        = @('Domain Users')
        MaxLeaversPerRun       = 10
        DefaultReviewer        = 'IAM-Team'
    }
    foreach ($k in $defaults.Keys) { if (-not $cfg.ContainsKey($k)) { $cfg[$k] = $defaults[$k] } }
    foreach ($k in 'DomainDN', 'UsersOU', 'DisabledOU', 'UpnSuffix') {
        if (-not $cfg.ContainsKey($k) -or [string]::IsNullOrWhiteSpace([string]$cfg[$k])) {
            throw "Config '$Path' is missing required setting '$k'."
        }
    }
    foreach ($k in 'BaselineGroups', 'PrivilegedGroups', 'ReviewExcludedAccounts', 'ProtectedGroups') { $cfg[$k] = @($cfg[$k]) }
    return $cfg
}

function Import-HRSource {
    <#
    .SYNOPSIS
        Loads and validates the HR CSV (the authoritative identity source).
    .OUTPUTS
        Object with .Records (valid rows) and .Rejected (rows that failed validation and will not be processed).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)

    $rows = @(Import-Csv -LiteralPath $Path)
    $required = 'EmployeeID', 'FirstName', 'LastName', 'Department', 'Title', 'Status', 'StartDate'
    if ($rows.Count -gt 0) {
        $columns = @($rows[0].PSObject.Properties.Name)
        $missing = @($required | Where-Object { $columns -notcontains $_ })
        if ($missing.Count -gt 0) { throw "HR source '$Path' is missing required column(s): $($missing -join ', ')" }
    }

    $valid = [System.Collections.Generic.List[object]]::new()
    $rejected = [System.Collections.Generic.List[object]]::new()
    $line = 1
    foreach ($row in $rows) {
        $line++
        $errors = [System.Collections.Generic.List[string]]::new()
        $get = { param($n) $v = Get-LabProp $row $n; if ($null -eq $v) { '' } else { ([string]$v).Trim() } }

        foreach ($f in $required) { if (-not (& $get $f)) { $errors.Add("Missing $f") } }

        $status = & $get 'Status'
        $validStatus = @{ active = 'Active'; leave = 'Leave'; terminated = 'Terminated' }
        if ($status -and -not $validStatus.ContainsKey($status.ToLowerInvariant())) {
            $errors.Add("Invalid Status '$status' (expected Active, Leave or Terminated)")
        }
        elseif ($status) { $status = $validStatus[$status.ToLowerInvariant()] }

        $start = $null; $end = $null
        try { $start = ConvertTo-HRDate (& $get 'StartDate') } catch { $errors.Add("StartDate: $($_.Exception.Message)") }
        try { $end = ConvertTo-HRDate (& $get 'EndDate') } catch { $errors.Add("EndDate: $($_.Exception.Message)") }
        if ($status -eq 'Terminated' -and $null -eq $end -and -not ($errors | Where-Object { $_ -like 'EndDate*' })) {
            $errors.Add('Terminated records require an EndDate')
        }

        if ($errors.Count -gt 0) {
            $rejected.Add([pscustomobject]@{ Line = $line; EmployeeID = (& $get 'EmployeeID'); Errors = ($errors -join '; ') })
            continue
        }

        $valid.Add([pscustomobject]@{
                EmployeeID        = & $get 'EmployeeID'
                FirstName         = & $get 'FirstName'
                LastName          = & $get 'LastName'
                Department        = & $get 'Department'
                Title             = & $get 'Title'
                ManagerEmployeeID = & $get 'ManagerEmployeeID'
                Status            = $status
                StartDate         = $start
                EndDate           = $end
                SourceLine        = $line
            })
    }

    # Two rows claiming the same EmployeeID is an authoritative-data conflict: process neither.
    $dupes = @($valid | Group-Object EmployeeID | Where-Object Count -gt 1)
    foreach ($d in $dupes) {
        foreach ($r in $d.Group) {
            [void]$valid.Remove($r)
            $rejected.Add([pscustomobject]@{ Line = $r.SourceLine; EmployeeID = $r.EmployeeID; Errors = "Duplicate EmployeeID $($r.EmployeeID)" })
        }
    }

    [pscustomobject]@{
        SourcePath = $Path
        Records    = @($valid)
        Rejected   = @($rejected | Sort-Object Line)
    }
}

function Import-RoleMatrix {
    <#
    .SYNOPSIS
        Loads config/role-matrix.csv: Department, Title, Groups (semicolon separated). Title "*" = whole department.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Path)
    $line = 1
    foreach ($row in @(Import-Csv -LiteralPath $Path)) {
        $line++
        $dept = [string](Get-LabProp $row 'Department')
        $title = [string](Get-LabProp $row 'Title')
        $groups = [string](Get-LabProp $row 'Groups')
        if (-not $dept -or -not $title -or -not $groups) { throw "Role matrix line ${line}: Department, Title and Groups are required." }
        [pscustomobject]@{
            Department = $dept.Trim()
            Title      = $title.Trim()
            Groups     = [string[]]@($groups -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
    }
}

#endregion

#region Identity logic ----------------------------------------------------------------------------

function Get-LifecycleState {
    <#
    .SYNOPSIS
        Maps an HR record to a lifecycle state as of a date.
    .DESCRIPTION
        Terminated - Status Terminated and EndDate (termination effective date) on or before AsOfDate
        PreHire    - StartDate after AsOfDate (account staged but disabled)
        Leave      - Status Leave (account disabled, access retained)
        Active     - everything else (including a termination scheduled in the future)
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Record, [datetime] $AsOfDate = (Get-Date))
    $asOf = $AsOfDate.Date
    if ($Record.Status -eq 'Terminated' -and $Record.EndDate -and $Record.EndDate.Date -le $asOf) { return 'Terminated' }
    if ($Record.StartDate -and $Record.StartDate.Date -gt $asOf) { return 'PreHire' }
    if ($Record.Status -eq 'Leave') { return 'Leave' }
    return 'Active'
}

function Get-RoleEntitlements {
    <#
    .SYNOPSIS
        Returns the groups a Department/Title is entitled to: baseline + department-wide + title-specific.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Department,
        [Parameter(Mandatory)][string] $Title,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $RoleMatrix,
        [Parameter(Mandatory)][hashtable] $Config
    )
    $groups = [System.Collections.Generic.List[string]]::new()
    foreach ($g in $Config.BaselineGroups) { $groups.Add([string]$g) }
    $titleMatched = $false
    foreach ($row in $RoleMatrix) {
        if ($row.Department -ne $Department) { continue }
        if ($row.Title -eq '*') { foreach ($g in $row.Groups) { $groups.Add($g) } }
        elseif ($row.Title -eq $Title) { $titleMatched = $true; foreach ($g in $row.Groups) { $groups.Add($g) } }
    }
    [pscustomobject]@{
        Groups       = [string[]]@($groups | Sort-Object -Unique)
        TitleMatched = $titleMatched
    }
}

function New-AccountName {
    <#
    .SYNOPSIS
        Builds a unique sAMAccountName as first.last (ASCII, lowercase, max 20 chars), adding 2, 3, ... on collision.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $FirstName,
        [Parameter(Mandatory)][string] $LastName,
        [AllowNull()][System.Collections.Generic.HashSet[string]] $Taken
    )
    $normalize = {
        param([string] $s)
        $d = $s.Normalize([System.Text.NormalizationForm]::FormD)
        $sb = [System.Text.StringBuilder]::new()
        foreach ($ch in $d.ToCharArray()) {
            if ([System.Globalization.CharUnicodeInfo]::GetUnicodeCategory($ch) -ne [System.Globalization.UnicodeCategory]::NonSpacingMark) {
                [void]$sb.Append($ch)
            }
        }
        ($sb.ToString().ToLowerInvariant() -replace '[^a-z]', '')
    }
    $f = & $normalize $FirstName
    $l = & $normalize $LastName
    if (-not $f -or -not $l) { throw "Cannot build an account name from '$FirstName' '$LastName'." }

    $max = 20
    $base = "$f.$l"
    $candidate = $base.Substring(0, [Math]::Min($base.Length, $max)).TrimEnd('.')
    $n = 2
    while ($null -ne $Taken -and $Taken.Contains($candidate)) {
        $suffix = [string]$n
        $room = $max - $suffix.Length
        $candidate = $base.Substring(0, [Math]::Min($base.Length, $room)).TrimEnd('.') + $suffix
        $n++
    }
    return $candidate
}

function New-JMLStep {
    param(
        [Parameter(Mandatory)][ValidateSet('CreateUser', 'SetAttributes', 'EnableUser', 'DisableUser', 'MoveUser',
            'AddToGroup', 'RemoveFromGroup', 'SetManager')][string] $Type,
        [Parameter(Mandatory)][string] $SamAccountName,
        [string] $Group,
        [string] $TargetOU,
        [hashtable] $Attributes,
        [string] $ManagerSamAccountName,
        [hashtable] $Spec,
        [Parameter(Mandatory)][string] $Description
    )
    [pscustomobject]@{
        Type                  = $Type
        SamAccountName        = $SamAccountName
        Group                 = $Group
        TargetOU              = $TargetOU
        Attributes            = $Attributes
        ManagerSamAccountName = $ManagerSamAccountName
        Spec                  = $Spec
        Description           = $Description
    }
}

function Get-JMLPlan {
    <#
    .SYNOPSIS
        Compares the HR source with the directory and returns the Joiner/Mover/Leaver plan. Makes no changes.
    .DESCRIPTION
        Each plan item has an Event (Joiner, Mover, Leaver, Rehire, Suspend, Resume, Reconcile, NoChange, Skip, Error),
        the target lifecycle state, ordered Steps, and Warnings.

        Safety rules:
        * Only an explicit Terminated status deprovisions. A person missing from the HR file is never terminated
          (a truncated export must not cause mass deprovisioning); their account surfaces as orphaned in the access review.
        * Only groups with the managed prefix are added/removed for active identities. Other groups are untouched
          here and reported by the access review.
        * Leavers lose all groups except ProtectedGroups.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $HRRecords,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $DirectoryUsers,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $RoleMatrix,
        [Parameter(Mandatory)][hashtable] $Config,
        [datetime] $AsOfDate = (Get-Date)
    )

    $byEmployee = @{}
    $taken = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($u in $DirectoryUsers) {
        [void]$taken.Add($u.SamAccountName)
        if ($u.EmployeeID) {
            if (-not $byEmployee.ContainsKey($u.EmployeeID)) { $byEmployee[$u.EmployeeID] = [System.Collections.Generic.List[object]]::new() }
            $byEmployee[$u.EmployeeID].Add($u)
        }
    }

    $samByEmployee = @{}
    $stateByEmployee = @{}
    $work = [System.Collections.Generic.List[object]]::new()   # (item, record, existing user)
    $prefix = [string]$Config.ManagedGroupPrefix

    foreach ($rec in @($HRRecords | Sort-Object EmployeeID)) {
        $state = Get-LifecycleState -Record $rec -AsOfDate $AsOfDate
        $stateByEmployee[$rec.EmployeeID] = $state
        $ent = Get-RoleEntitlements -Department $rec.Department -Title $rec.Title -RoleMatrix $RoleMatrix -Config $Config
        $displayName = "$($rec.FirstName) $($rec.LastName)"
        $deptOU = "OU=$($rec.Department),$($Config.UsersOU)"

        $item = [pscustomobject]@{
            EmployeeID     = $rec.EmployeeID
            SamAccountName = ''
            DisplayName    = $displayName
            Department     = $rec.Department
            Title          = $rec.Title
            LifecycleState = $state
            Event          = 'NoChange'
            Steps          = [System.Collections.Generic.List[object]]::new()
            Warnings       = [System.Collections.Generic.List[string]]::new()
        }
        if (-not $ent.TitleMatched -and $state -ne 'Terminated') {
            $item.Warnings.Add("No role-matrix entry for '$($rec.Department) / $($rec.Title)'; only baseline and department groups apply.")
        }
        if ($rec.Status -eq 'Terminated' -and $state -ne 'Terminated') {
            $item.Warnings.Add("Termination scheduled for $($rec.EndDate.ToString('yyyy-MM-dd')); no action until then.")
        }

        $existing = @()
        if ($byEmployee.ContainsKey($rec.EmployeeID)) { $existing = @($byEmployee[$rec.EmployeeID]) }

        if ($existing.Count -gt 1) {
            $item.Event = 'Error'
            $item.SamAccountName = ($existing.SamAccountName -join ', ')
            $item.Warnings.Add("Correlation conflict: $($existing.Count) accounts share EmployeeID $($rec.EmployeeID). Resolve manually.")
            $work.Add(@($item, $rec, $null)); continue
        }

        if ($existing.Count -eq 0) {
            if ($state -eq 'Terminated') {
                $item.Event = 'Skip'
                $item.Warnings.Add('Terminated in HR and no account exists; nothing to do.')
                $work.Add(@($item, $rec, $null)); continue
            }
            # ---- Joiner ----
            $sam = New-AccountName -FirstName $rec.FirstName -LastName $rec.LastName -Taken $taken
            [void]$taken.Add($sam)
            $samByEmployee[$rec.EmployeeID] = $sam
            $enabled = ($state -eq 'Active')
            $item.SamAccountName = $sam
            $item.Event = 'Joiner'
            $spec = @{
                SamAccountName    = $sam
                UserPrincipalName = "$sam@$($Config.UpnSuffix)"
                GivenName         = $rec.FirstName
                Surname           = $rec.LastName
                DisplayName       = $displayName
                EmployeeID        = $rec.EmployeeID
                Department        = $rec.Department
                Title             = $rec.Title
                OU                = $deptOU
                Enabled           = $enabled
            }
            $how = 'enabled'
            if (-not $enabled) { $how = "disabled ($state)" }
            $item.Steps.Add((New-JMLStep -Type CreateUser -SamAccountName $sam -Spec $spec -Description "Create account $sam in $deptOU, $how"))
            foreach ($g in $ent.Groups) {
                $item.Steps.Add((New-JMLStep -Type AddToGroup -SamAccountName $sam -Group $g -Description "Add $sam to $g"))
            }
            $work.Add(@($item, $rec, $null)); continue
        }

        # ---- Existing account ----
        $user = $existing[0]
        $sam = $user.SamAccountName
        $samByEmployee[$rec.EmployeeID] = $sam
        $item.SamAccountName = $sam
        $memberOf = @($user.MemberOf)

        if ($state -eq 'Terminated') {
            if ($user.Enabled) { $item.Steps.Add((New-JMLStep -Type DisableUser -SamAccountName $sam -Description "Disable $sam")) }
            foreach ($g in $memberOf) {
                if ($Config.ProtectedGroups -contains $g) { continue }
                $item.Steps.Add((New-JMLStep -Type RemoveFromGroup -SamAccountName $sam -Group $g -Description "Remove $sam from $g"))
            }
            if ($user.OU -ne $Config.DisabledOU) {
                $item.Steps.Add((New-JMLStep -Type MoveUser -SamAccountName $sam -TargetOU $Config.DisabledOU -Description "Move $sam to $($Config.DisabledOU)"))
            }
            $desc = "Terminated $($rec.EndDate.ToString('yyyy-MM-dd')) - deprovisioned by JML"
            if ($user.Description -ne $desc) {
                $item.Steps.Add((New-JMLStep -Type SetAttributes -SamAccountName $sam -Attributes @{ Description = $desc } -Description "Set description: $desc"))
            }
            if ($item.Steps.Count -gt 0) { $item.Event = 'Leaver' }
            $work.Add(@($item, $rec, $user)); continue
        }

        $wasTerminated = ($user.OU -eq $Config.DisabledOU)
        $desiredEnabled = ($state -eq 'Active')
        $steps = $item.Steps

        if (-not $desiredEnabled -and $user.Enabled) {
            $steps.Add((New-JMLStep -Type DisableUser -SamAccountName $sam -Description "Disable $sam ($state)"))
        }
        if ($user.OU -ne $deptOU) {
            $steps.Add((New-JMLStep -Type MoveUser -SamAccountName $sam -TargetOU $deptOU -Description "Move $sam to $deptOU"))
        }

        $desiredAttrs = [ordered]@{
            GivenName   = $rec.FirstName
            Surname     = $rec.LastName
            DisplayName = $displayName
            Department  = $rec.Department
            Title       = $rec.Title
        }
        $attrChanges = @{}
        foreach ($k in $desiredAttrs.Keys) {
            if ([string]$user.$k -cne [string]$desiredAttrs[$k]) { $attrChanges[$k] = $desiredAttrs[$k] }
        }
        if ($wasTerminated -and $user.Description) { $attrChanges['Description'] = '' }
        if ($attrChanges.Count -gt 0) {
            $summary = ($attrChanges.Keys | Sort-Object | ForEach-Object { "$_='$($attrChanges[$_])'" }) -join ', '
            $steps.Add((New-JMLStep -Type SetAttributes -SamAccountName $sam -Attributes $attrChanges -Description "Update $sam attributes: $summary"))
        }

        # Remove access the new role no longer grants before adding new access.
        foreach ($g in $memberOf) {
            if ($prefix -and $g -like "$prefix*" -and $ent.Groups -notcontains $g) {
                $steps.Add((New-JMLStep -Type RemoveFromGroup -SamAccountName $sam -Group $g -Description "Remove $sam from $g (not in role)"))
            }
        }
        foreach ($g in $ent.Groups) {
            if ($memberOf -notcontains $g) {
                $steps.Add((New-JMLStep -Type AddToGroup -SamAccountName $sam -Group $g -Description "Add $sam to $g"))
            }
        }
        if ($desiredEnabled -and -not $user.Enabled) {
            $steps.Add((New-JMLStep -Type EnableUser -SamAccountName $sam -Description "Enable $sam"))
        }

        $roleChanged = ([string]$user.Department -cne $rec.Department) -or ([string]$user.Title -cne $rec.Title)
        if ($wasTerminated) { $item.Event = 'Rehire' }
        elseif ($roleChanged) { $item.Event = 'Mover' }
        elseif ($state -eq 'Leave' -and $user.Enabled) { $item.Event = 'Suspend' }
        elseif ($desiredEnabled -and -not $user.Enabled) { $item.Event = 'Resume' }
        elseif ($steps.Count -gt 0) { $item.Event = 'Reconcile' }
        $work.Add(@($item, $rec, $user))
    }

    # Manager links are resolved after every account name is known (managers may be joining in the same run).
    foreach ($w in $work) {
        $item = $w[0]; $rec = $w[1]; $user = $w[2]
        if ($item.Event -in 'Skip', 'Error' -or $item.LifecycleState -eq 'Terminated') { continue }
        if (-not $rec.ManagerEmployeeID) { continue }
        if (-not $samByEmployee.ContainsKey($rec.ManagerEmployeeID)) {
            $item.Warnings.Add("Manager $($rec.ManagerEmployeeID) has no account; manager not set.")
            continue
        }
        if ($stateByEmployee[$rec.ManagerEmployeeID] -eq 'Terminated') {
            $item.Warnings.Add("Manager $($rec.ManagerEmployeeID) is terminated; HR should reassign this person.")
        }
        $mgrSam = $samByEmployee[$rec.ManagerEmployeeID]
        $current = ''
        if ($user) { $current = [string]$user.Manager }
        if ($current -ne $mgrSam) {
            $item.Steps.Add((New-JMLStep -Type SetManager -SamAccountName $item.SamAccountName -ManagerSamAccountName $mgrSam -Description "Set manager of $($item.SamAccountName) to $mgrSam"))
            if ($item.Event -eq 'NoChange') { $item.Event = 'Reconcile' }
        }
    }

    foreach ($w in $work) { $w[0] }
}

function Invoke-JMLStep {
    param([Parameter(Mandatory)] $Provider, [Parameter(Mandatory)] $Step)
    switch ($Step.Type) {
        'CreateUser' { return $Provider.NewUser($Step.Spec) }
        'SetAttributes' { $Provider.SetAttributes($Step.SamAccountName, $Step.Attributes) }
        'EnableUser' { $Provider.SetEnabled($Step.SamAccountName, $true) }
        'DisableUser' { $Provider.SetEnabled($Step.SamAccountName, $false) }
        'MoveUser' { $Provider.MoveUser($Step.SamAccountName, $Step.TargetOU) }
        'AddToGroup' { $Provider.AddToGroup($Step.SamAccountName, $Step.Group) }
        'RemoveFromGroup' { $Provider.RemoveFromGroup($Step.SamAccountName, $Step.Group) }
        'SetManager' { $Provider.SetManager($Step.SamAccountName, $Step.ManagerSamAccountName) }
        default { throw "Unknown step type '$($Step.Type)'." }
    }
    return $null
}

function Write-LabAuditLog {
    param([object[]] $Rows, [string] $Path)
    if (-not $Path -or -not $Rows -or $Rows.Count -eq 0) { return }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $Rows | Export-Csv -LiteralPath $Path -NoTypeInformation -Append -Encoding UTF8 -WhatIf:$false -Confirm:$false
}

function Invoke-JMLPlan {
    <#
    .SYNOPSIS
        Executes a plan from Get-JMLPlan against a directory provider and writes an audit log.
    .DESCRIPTION
        Supports -WhatIf. If an account cannot be created its remaining steps are skipped; any other failed step is
        logged and the run continues. A safety stop refuses to run when the plan has more leavers than
        Config.MaxLeaversPerRun unless -Force is given.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Plan,
        [Parameter(Mandatory)] $Provider,
        [hashtable] $Config,
        [string] $AuditLogPath,
        [string] $CredentialExportPath,
        [string] $RunId = ([guid]::NewGuid().ToString('N').Substring(0, 8)),
        [switch] $Force
    )

    $leavers = @($Plan | Where-Object Event -eq 'Leaver').Count
    if ($Config -and $leavers -gt [int]$Config.MaxLeaversPerRun -and -not $Force) {
        throw "Safety stop: plan contains $leavers leavers, above MaxLeaversPerRun ($($Config.MaxLeaversPerRun)). Check the HR source; rerun with -Force if this is expected."
    }

    $results = [System.Collections.Generic.List[object]]::new()
    $blocked = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $credentials = [System.Collections.Generic.List[object]]::new()
    $anyChange = $false

    foreach ($phase in 1, 2) {
        foreach ($item in $Plan) {
            foreach ($step in $item.Steps) {
                $isManagerStep = ($step.Type -eq 'SetManager')
                if (($phase -eq 1 -and $isManagerStep) -or ($phase -eq 2 -and -not $isManagerStep)) { continue }

                $result = 'Success'; $message = ''
                if ($blocked.Contains($step.SamAccountName)) {
                    $result = 'Skipped'; $message = 'Account creation failed earlier in this run.'
                }
                elseif ($PSCmdlet.ShouldProcess($step.SamAccountName, $step.Description)) {
                    try {
                        $out = Invoke-JMLStep -Provider $Provider -Step $step
                        $anyChange = $true
                        if ($step.Type -eq 'CreateUser' -and $CredentialExportPath -and $out) {
                            $credentials.Add([pscustomobject]@{ SamAccountName = $step.SamAccountName; TemporaryPassword = $out })
                        }
                    }
                    catch {
                        $result = 'Failed'; $message = $_.Exception.Message
                        if ($step.Type -eq 'CreateUser') { [void]$blocked.Add($step.SamAccountName) }
                    }
                }
                else {
                    $result = 'WhatIf'
                }
                $results.Add([pscustomobject]@{
                        Timestamp      = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
                        RunId          = $RunId
                        Event          = $item.Event
                        EmployeeID     = $item.EmployeeID
                        SamAccountName = $step.SamAccountName
                        Step           = $step.Type
                        Detail         = $step.Description
                        Result         = $result
                        Message        = $message
                    })
            }
        }
    }

    if ($anyChange) { $Provider.Save() }
    if (-not $WhatIfPreference) {
        Write-LabAuditLog -Rows @($results) -Path $AuditLogPath
        if ($credentials.Count -gt 0) {
            $credentials | Export-Csv -LiteralPath $CredentialExportPath -NoTypeInformation -Encoding UTF8 -WhatIf:$false -Confirm:$false
        }
    }
    return @($results)
}

#endregion

#region Access review -----------------------------------------------------------------------------

function Get-AccessReviewFindings {
    <#
    .SYNOPSIS
        Reviews every directory account against the HR source and role matrix.
    .DESCRIPTION
        Orphaned       - enabled account with no HR identity behind it (no EmployeeID, EmployeeID not in HR,
                         or terminated in HR but still enabled).
        Stale          - enabled account with no logon in StaleAfterDays, or never logged on NeverLoggedOnGraceDays
                         after creation.
        OverPrivileged - groups beyond the role's entitlements, privileged groups not granted by the role,
                         service accounts in privileged groups, or disabled accounts that still hold access.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $DirectoryUsers,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $HRRecords,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $RoleMatrix,
        [Parameter(Mandatory)][hashtable] $Config,
        [datetime] $AsOfDate = (Get-Date)
    )

    $hrById = @{}
    foreach ($r in $HRRecords) { $hrById[$r.EmployeeID] = $r }
    $priv = @($Config.PrivilegedGroups)
    $protected = @($Config.ProtectedGroups)
    $findings = [System.Collections.Generic.List[object]]::new()

    foreach ($u in @($DirectoryUsers | Sort-Object SamAccountName)) {
        if ($Config.ReviewExcludedAccounts -contains $u.SamAccountName) { continue }

        $isService = ($Config.ServiceAccountPattern -and $u.SamAccountName -match $Config.ServiceAccountPattern)
        $hr = $null
        if ($u.EmployeeID -and $hrById.ContainsKey($u.EmployeeID)) { $hr = $hrById[$u.EmployeeID] }
        $state = $null
        if ($hr) { $state = Get-LifecycleState -Record $hr -AsOfDate $AsOfDate }
        $groups = @($u.MemberOf | Where-Object { $protected -notcontains $_ })
        $privGroups = @($groups | Where-Object { $priv -contains $_ })
        $reviewer = [string]$Config.DefaultReviewer
        if ($u.Manager) { $reviewer = $u.Manager }

        $add = {
            param($Category, $Severity, $Item, $Reason, $Evidence, $Action)
            $findings.Add([pscustomobject]@{
                    FindingId         = ''
                    SamAccountName    = $u.SamAccountName
                    DisplayName       = $u.DisplayName
                    EmployeeID        = $u.EmployeeID
                    Department        = $u.Department
                    Title             = $u.Title
                    Enabled           = $u.Enabled
                    Reviewer          = $reviewer
                    Category          = $Category
                    Severity          = $Severity
                    Item              = $Item
                    Reason            = $Reason
                    Evidence          = $Evidence
                    RecommendedAction = $Action
                    Decision          = ''
                    DecisionComment   = ''
                    DecidedBy         = ''
                    DecidedOn         = ''
                })
        }

        # ---- Orphaned ----
        if ($u.Enabled -and -not $isService) {
            $sev = 'Medium'; if ($privGroups.Count -gt 0) { $sev = 'High' }
            if (-not $u.EmployeeID) {
                & $add 'Orphaned' $sev 'Account' 'No EmployeeID; account is not correlated to any HR identity.' 'EmployeeID is empty' 'DisableAccount'
            }
            elseif (-not $hr) {
                & $add 'Orphaned' $sev 'Account' "EmployeeID $($u.EmployeeID) does not exist in the HR source." "EmployeeID=$($u.EmployeeID)" 'DisableAccount'
            }
            elseif ($state -eq 'Terminated') {
                & $add 'Orphaned' 'High' 'Account' "Terminated in HR on $($hr.EndDate.ToString('yyyy-MM-dd')) but the account is still enabled." "HR Status=Terminated, EndDate=$($hr.EndDate.ToString('yyyy-MM-dd'))" 'DisableAccount'
            }
        }

        # ---- Stale ----
        if ($u.Enabled) {
            $sev = 'Medium'; if ($privGroups.Count -gt 0) { $sev = 'High' }
            if ($u.LastLogonDate) {
                $days = [int][Math]::Floor(($AsOfDate.Date - $u.LastLogonDate.Date).TotalDays)
                if ($days -gt [int]$Config.StaleAfterDays) {
                    & $add 'Stale' $sev 'Account' "No logon in $days days (threshold $($Config.StaleAfterDays))." "LastLogonDate=$($u.LastLogonDate.ToString('yyyy-MM-dd'))" 'DisableAccount'
                }
            }
            elseif ($u.WhenCreated) {
                $days = [int][Math]::Floor(($AsOfDate.Date - $u.WhenCreated.Date).TotalDays)
                if ($days -gt [int]$Config.NeverLoggedOnGraceDays) {
                    & $add 'Stale' $sev 'Account' "Never logged on; created $days days ago (grace $($Config.NeverLoggedOnGraceDays))." "WhenCreated=$($u.WhenCreated.ToString('yyyy-MM-dd')), LastLogonDate=never" 'DisableAccount'
                }
            }
        }

        # ---- Over-privileged ----
        if (-not $u.Enabled) {
            # Leave and PreHire keep access by design; anything else disabled should hold none.
            if ($state -notin 'Leave', 'PreHire') {
                foreach ($g in $groups) {
                    $sev = 'Low'; if ($priv -contains $g) { $sev = 'High' }
                    & $add 'OverPrivileged' $sev $g 'Disabled account still holds group membership (residual access).' "Enabled=False, member of $g" 'RemoveGroup'
                }
            }
            continue
        }
        if ($isService) {
            foreach ($g in $privGroups) {
                & $add 'OverPrivileged' 'Medium' $g 'Service account in a privileged group; confirm owner and business need.' "member of $g" 'Investigate'
            }
            continue
        }
        if (-not $hr -or $state -eq 'Terminated') {
            foreach ($g in $privGroups) {
                & $add 'OverPrivileged' 'High' $g 'Privileged group held by an account with no active HR identity.' "member of $g" 'RemoveGroup'
            }
            continue
        }
        $ent = Get-RoleEntitlements -Department $hr.Department -Title $hr.Title -RoleMatrix $RoleMatrix -Config $Config
        foreach ($g in $groups) {
            if ($ent.Groups -contains $g) { continue }
            if ($priv -contains $g) {
                & $add 'OverPrivileged' 'High' $g "Privileged group not granted by role '$($hr.Department) / $($hr.Title)'." "member of $g; role entitlements: $($ent.Groups -join ', ')" 'RemoveGroup'
            }
            else {
                & $add 'OverPrivileged' 'Medium' $g "Group not in role entitlements for '$($hr.Department) / $($hr.Title)'." "member of $g; role entitlements: $($ent.Groups -join ', ')" 'RemoveGroup'
            }
        }
    }

    $order = @{ High = 0; Medium = 1; Low = 2 }
    $i = 0
    foreach ($f in @($findings | Sort-Object @{ Expression = { $order[$_.Severity] } }, SamAccountName, Category, Item)) {
        $i++
        $f.FindingId = 'F{0:D4}' -f $i
        $f
    }
}

function ConvertTo-HtmlText { param([object] $Value) [System.Net.WebUtility]::HtmlEncode([string]$Value) }

function Export-AccessReviewReport {
    <#
    .SYNOPSIS
        Writes the certification worksheet (CSV, reviewers fill Decision) and an HTML summary report.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Findings,
        [Parameter(Mandatory)][int] $AccountsReviewed,
        [Parameter(Mandatory)][string] $OutputDirectory,
        [string] $CampaignName = 'Quarterly Access Review',
        [datetime] $AsOfDate = (Get-Date),
        [string] $DirectoryName = ''
    )
    if (-not (Test-Path -LiteralPath $OutputDirectory)) { [void](New-Item -ItemType Directory -Path $OutputDirectory -Force) }
    $stamp = $AsOfDate.ToString('yyyy-MM-dd')
    $csvPath = Join-Path $OutputDirectory "access-review-worksheet-$stamp.csv"
    $htmlPath = Join-Path $OutputDirectory "access-review-report-$stamp.html"

    $columns = 'FindingId', 'Reviewer', 'SamAccountName', 'DisplayName', 'EmployeeID', 'Department', 'Title', 'Enabled',
    'Category', 'Severity', 'Item', 'Reason', 'Evidence', 'RecommendedAction', 'Decision', 'DecisionComment', 'DecidedBy', 'DecidedOn'
    if ($Findings.Count -gt 0) {
        $Findings | Select-Object $columns | Export-Csv -LiteralPath $csvPath -NoTypeInformation -Encoding UTF8
    }
    else {
        Set-Content -LiteralPath $csvPath -Value (($columns | ForEach-Object { '"' + $_ + '"' }) -join ',') -Encoding UTF8
    }

    $flagged = @($Findings | Select-Object -ExpandProperty SamAccountName -Unique).Count
    $count = { param($p, $v) @($Findings | Where-Object { $_.$p -eq $v }).Count }
    $tiles = @(
        @('Accounts reviewed', $AccountsReviewed, ''),
        @('Accounts flagged', $flagged, ''),
        @('Orphaned', (& $count 'Category' 'Orphaned'), ''),
        @('Stale', (& $count 'Category' 'Stale'), ''),
        @('Over-privileged', (& $count 'Category' 'OverPrivileged'), ''),
        @('High severity', (& $count 'Severity' 'High'), 'high')
    )
    $tileHtml = ($tiles | ForEach-Object { "<div class=`"tile $($_[2])`"><div class=`"n`">$($_[1])</div><div class=`"l`">$($_[0])</div></div>" }) -join "`n"

    $rows = foreach ($f in $Findings) {
        $sevClass = $f.Severity.ToLowerInvariant()
        "<tr><td class=`"mono`">$(ConvertTo-HtmlText $f.FindingId)</td><td><span class=`"sev $sevClass`">$(ConvertTo-HtmlText $f.Severity)</span></td>" +
        "<td>$(ConvertTo-HtmlText $f.Category)</td><td class=`"mono`">$(ConvertTo-HtmlText $f.SamAccountName)</td>" +
        "<td class=`"mono`">$(ConvertTo-HtmlText $f.Item)</td><td>$(ConvertTo-HtmlText $f.Reason)<div class=`"ev`">$(ConvertTo-HtmlText $f.Evidence)</div></td>" +
        "<td>$(ConvertTo-HtmlText $f.RecommendedAction)</td><td class=`"mono`">$(ConvertTo-HtmlText $f.Reviewer)</td></tr>"
    }
    if (-not $rows) { $rows = '<tr><td colspan="8" class="empty">No findings. Every account matches its HR identity and role.</td></tr>' }

    $html = @"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Access Review - $stamp</title>
<style>
:root{--bg:#f7f7f5;--card:#fff;--ink:#1d1f23;--muted:#62666d;--line:#e3e3df;--high:#b42318;--high-bg:#fdecea;--med:#a15c07;--med-bg:#fff4e0;--low:#3b5b8c;--low-bg:#eaf0fa}
@media (prefers-color-scheme:dark){:root{--bg:#141517;--card:#1d1f23;--ink:#ececec;--muted:#a0a4aa;--line:#2e3136;--high:#ff8a80;--high-bg:#3a1d1b;--med:#ffc266;--med-bg:#3a2c14;--low:#9dbcf0;--low-bg:#1c2738}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.5 -apple-system,Segoe UI,Roboto,Helvetica,Arial,sans-serif}
main{max-width:1200px;margin:0 auto;padding:32px 16px}
h1{font-size:22px;margin:0 0 4px}.sub{color:var(--muted);margin:0 0 24px}
.tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin-bottom:24px}
.tile{background:var(--card);border:1px solid var(--line);border-radius:10px;padding:14px 16px}
.tile .n{font-size:26px;font-weight:650;font-variant-numeric:tabular-nums}.tile .l{color:var(--muted);font-size:12px;text-transform:uppercase;letter-spacing:.04em}
.tile.high .n{color:var(--high)}
.wrap{background:var(--card);border:1px solid var(--line);border-radius:10px;overflow-x:auto}
table{border-collapse:collapse;width:100%;min-width:900px}th,td{text-align:left;padding:10px 12px;border-bottom:1px solid var(--line);vertical-align:top}
th{font-size:12px;color:var(--muted);text-transform:uppercase;letter-spacing:.04em;font-weight:600}tr:last-child td{border-bottom:0}
.mono{font-family:ui-monospace,SFMono-Regular,Consolas,monospace;font-size:13px}.ev{color:var(--muted);font-size:12px;margin-top:2px}
.sev{display:inline-block;padding:1px 8px;border-radius:999px;font-size:12px;font-weight:600}
.sev.high{color:var(--high);background:var(--high-bg)}.sev.medium{color:var(--med);background:var(--med-bg)}.sev.low{color:var(--low);background:var(--low-bg)}
.empty{color:var(--muted);text-align:center;padding:24px}
footer{color:var(--muted);font-size:12px;margin-top:16px}
</style></head><body><main>
<h1>$(ConvertTo-HtmlText $CampaignName)</h1>
<p class="sub">As of $stamp &middot; Directory: $(ConvertTo-HtmlText $DirectoryName) &middot; Reviewers record a Decision (Approve / Revoke) for each finding in the worksheet CSV.</p>
<div class="tiles">
$tileHtml
</div>
<div class="wrap"><table>
<thead><tr><th>ID</th><th>Severity</th><th>Category</th><th>Account</th><th>Item</th><th>Reason / evidence</th><th>Recommended</th><th>Reviewer</th></tr></thead>
<tbody>
$($rows -join "`n")
</tbody></table></div>
<footer>Generated by IdentityLab Invoke-AccessReview. Worksheet: $(ConvertTo-HtmlText (Split-Path -Leaf $csvPath))</footer>
</main></body></html>
"@
    Set-Content -LiteralPath $htmlPath -Value $html -Encoding UTF8

    [pscustomobject]@{ WorksheetPath = $csvPath; ReportPath = $htmlPath; Findings = $Findings.Count; AccountsFlagged = $flagged }
}

function Invoke-AccessReviewRemediation {
    <#
    .SYNOPSIS
        Applies reviewer decisions from a completed worksheet: Revoke removes the group (or disables the account
        when Item is "Account"); Approve records an accepted exception. Blank decisions stay pending.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string] $WorksheetPath,
        [Parameter(Mandatory)] $Provider,
        [string] $AuditLogPath,
        [string] $RunId = ([guid]::NewGuid().ToString('N').Substring(0, 8))
    )
    $rows = @(Import-Csv -LiteralPath $WorksheetPath)
    $users = @{}
    foreach ($u in $Provider.GetUsers()) { $users[$u.SamAccountName] = $u }
    $results = [System.Collections.Generic.List[object]]::new()
    $anyChange = $false
    $disabled = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($r in $rows) {
        $decision = ([string]$r.Decision).Trim()
        $result = ''; $message = ''; $action = ''
        switch -Regex ($decision) {
            '^$' { $result = 'Pending'; $message = 'No decision recorded.' }
            '^(?i)approve$' { $result = 'ExceptionApproved'; $message = [string]$r.DecisionComment }
            '^(?i)revoke$' {
                $sam = [string]$r.SamAccountName
                if (-not $users.ContainsKey($sam)) { $result = 'Failed'; $message = "Account $sam not found."; break }
                $u = $users[$sam]
                if ($r.Item -eq 'Account') {
                    $action = "Disable $sam"
                    if (-not $u.Enabled -or $disabled.Contains($sam)) { $result = 'AlreadyRemediated'; break }
                    if ($PSCmdlet.ShouldProcess($sam, $action)) {
                        try { $Provider.SetEnabled($sam, $false); [void]$disabled.Add($sam); $anyChange = $true; $result = 'Remediated' }
                        catch { $result = 'Failed'; $message = $_.Exception.Message }
                    }
                    else { $result = 'WhatIf' }
                }
                else {
                    $action = "Remove $sam from $($r.Item)"
                    if (@($u.MemberOf) -notcontains $r.Item) { $result = 'AlreadyRemediated'; break }
                    if ($PSCmdlet.ShouldProcess($sam, $action)) {
                        try { $Provider.RemoveFromGroup($sam, [string]$r.Item); $anyChange = $true; $result = 'Remediated' }
                        catch { $result = 'Failed'; $message = $_.Exception.Message }
                    }
                    else { $result = 'WhatIf' }
                }
            }
            default { $result = 'Invalid'; $message = "Decision '$decision' is not Approve or Revoke." }
        }
        if (($result -in 'Remediated', 'ExceptionApproved') -and -not $r.DecidedBy) {
            $message = ($message + ' Warning: DecidedBy is empty; decisions should be attributable.').Trim()
        }
        $results.Add([pscustomobject]@{
                Timestamp      = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss')
                RunId          = $RunId
                FindingId      = $r.FindingId
                SamAccountName = $r.SamAccountName
                Category       = $r.Category
                Item           = $r.Item
                Decision       = $decision
                DecidedBy      = $r.DecidedBy
                Action         = $action
                Result         = $result
                Message        = $message
            })
    }
    if ($anyChange) { $Provider.Save() }
    if (-not $WhatIfPreference) { Write-LabAuditLog -Rows @($results) -Path $AuditLogPath }
    return @($results)
}

#endregion

Export-ModuleMember -Function @(
    'New-LabDirectoryProvider', 'Import-LabConfig', 'Import-HRSource', 'Import-RoleMatrix',
    'Get-LifecycleState', 'Get-RoleEntitlements', 'New-AccountName',
    'Get-JMLPlan', 'Invoke-JMLPlan',
    'Get-AccessReviewFindings', 'Export-AccessReviewReport', 'Invoke-AccessReviewRemediation'
)
