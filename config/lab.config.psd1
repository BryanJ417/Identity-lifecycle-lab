@{
    # ---- Directory layout ----
    DomainDN               = 'DC=lab,DC=local'
    UpnSuffix              = 'lab.local'
    UsersOU                = 'OU=LabUsers,DC=lab,DC=local'           # department OUs live under here: OU=<Department>,<UsersOU>
    DisabledOU             = 'OU=Disabled,OU=LabUsers,DC=lab,DC=local'
    GroupsOU               = 'OU=Groups,OU=LabUsers,DC=lab,DC=local' # used by lab/Initialize-LabDirectory.ps1

    # ---- Role-based access ----
    ManagedGroupPrefix     = 'RG-'            # groups JML owns; others are left alone and reported by the access review
    BaselineGroups         = @('RG-AllStaff')  # every active identity gets these
    ProtectedGroups        = @('Domain Users') # never removed (primary group)

    # ---- Safety ----
    MaxLeaversPerRun       = 10               # JML refuses to run above this without -Force

    # ---- Access review ----
    StaleAfterDays         = 90
    NeverLoggedOnGraceDays = 14
    DefaultReviewer        = 'IAM-Team'       # reviewer when an account has no manager
    ServiceAccountPattern  = '^svc[-_]'
    PrivilegedGroups       = @(
        'Domain Admins', 'Enterprise Admins', 'Schema Admins', 'Administrators',
        'Account Operators', 'Backup Operators', 'Server Operators', 'Group Policy Creator Owners',
        'RG-IT-ServerAdmins'
    )
    ReviewExcludedAccounts = @('Administrator', 'Guest', 'krbtgt', 'DefaultAccount', 'WDAGUtilityAccount')
}
