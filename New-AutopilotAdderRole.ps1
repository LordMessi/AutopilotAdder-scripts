<#
.SYNOPSIS
    Least-privilege access for AutopilotAdder technicians, instead of the Intune Administrator role.

.DESCRIPTION
    Intune permissions can't be put in a Microsoft Entra custom role - they live in Intune's own
    role-based access control. This script sets up the Intune way, and can be run again safely:

      1. An Entra security group for the technicians (created if missing; members optional).
      2. An Intune custom role with only what AutopilotAdder uses:
           - Enrollment programs: read, create, update and sync devices, assign user
             (classic Autopilot import, group tag, existing-device check)
           - Device association, if the tenant offers it (device preparation pre-association)
           - Device configurations: read (list device preparation policies)
      3. An Intune role assignment: the group gets the role for all devices.
      4. The group is assigned to the AutopilotAdder enterprise application, so it works with
         "Assignment required = Yes". Assigning a group needs Entra ID P1; without it, the script
         says so and you assign users one by one instead.

    The Intune permission IDs are looked up in your tenant by their names in the Intune admin
    center (Tenant administration > Roles), and printed before anything is created.
    Use -WhatIf to see what would happen without changing anything.

    Needs the Microsoft.Graph.Authentication module (Install-Module Microsoft.Graph.Authentication)
    and an account that can manage Intune roles, groups and enterprise applications
    (for example Intune Administrator + Cloud Application Administrator, or Global Administrator).

.EXAMPLE
    .\New-AutopilotAdderRole.ps1 -Members tech1@contoso.com, tech2@contoso.com

.EXAMPLE
    .\New-AutopilotAdderRole.ps1 -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$GroupName = 'AutopilotAdder Technicians',
    [string]$RoleName = 'AutopilotAdder Technician',
    # User principal names to add to the group.
    [string[]]$Members = @(),
    # AutopilotAdder's application (client) ID - the published app.
    [string]$ClientId = '76aa0d5d-bd0d-4914-bd63-f16ddf00fcb7',
    # Skip assigning the group to the enterprise application.
    [switch]$SkipAppAssignment
)

$ErrorActionPreference = 'Stop'
$beta = 'https://graph.microsoft.com/beta'
$v1 = 'https://graph.microsoft.com/v1.0'

function Write-Step([string]$Text) { Write-Host "`n$Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "  [ok] $Text" -ForegroundColor Green }
function Write-Note([string]$Text) { Write-Host "  [!]  $Text" -ForegroundColor Yellow }

function Get-All([string]$Uri) {
    $items = @()
    while ($Uri) {
        $page = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject
        $items += @($page.value)
        $Uri = $page.'@odata.nextLink'
    }
    $items
}

function Quote([string]$s) { $s.Replace("'", "''") }

# --- Sign in -------------------------------------------------------------------------------------
if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
    throw 'Microsoft.Graph.Authentication is not installed. Run: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser'
}
Import-Module Microsoft.Graph.Authentication
$scopes = @('DeviceManagementRBAC.ReadWrite.All', 'Group.ReadWrite.All', 'User.Read.All',
            'Application.Read.All', 'AppRoleAssignment.ReadWrite.All')

# Sign-in: interactive browser only. No WAM (Windows account broker), no device code flow -
# device code is only used with -UseDeviceCode, which this script never passes.
$option = Get-Command Set-MgGraphOption -ErrorAction SilentlyContinue
if ($option -and $option.Parameters.ContainsKey('DisableLoginByWAM')) {
    Set-MgGraphOption -DisableLoginByWAM $true
} elseif ($IsWindows -or $PSVersionTable.PSEdition -eq 'Desktop') {
    throw 'This Microsoft.Graph.Authentication version cannot turn off WAM sign-in. Update it (Update-Module Microsoft.Graph.Authentication) or run this script from PowerShell on macOS/Linux.'
}
Connect-MgGraph -Scopes $scopes -NoWelcome -ContextScope Process
$context = Get-MgContext
Write-Host "Signed in as $($context.Account), tenant $($context.TenantId)"

# --- 1. Intune permissions, looked up by name ------------------------------------------------------
Write-Step 'Looking up Intune permissions...'
$operations = Get-All "$beta/deviceManagement/resourceOperations"
if (-not $operations) { throw 'Could not read Intune permissions (deviceManagement/resourceOperations).' }

$picked = @()
# Enrollment programs: device actions + assign user. Not delete, not profiles: technicians register
# devices, admins manage profiles.
$picked += $operations | Where-Object {
    $_.resourceName -eq 'Enrollment programs' -and
    ($_.actionName -match '^(Read|Create|Update|Sync) devices?$' -or $_.actionName -match '^Assign user')
}
# Device preparation pre-association (name differs between tenants/previews - match loosely).
$picked += $operations | Where-Object {
    ($_.resourceName -match 'association' -or $_.actionName -match 'association') -and
    $_.actionName -notmatch '^Delete'
}
# Device preparation policies are settings catalog policies: read only.
$picked += $operations | Where-Object { $_.resourceName -eq 'Device configurations' -and $_.actionName -eq 'Read' }
$picked = @($picked | Sort-Object id -Unique)

if (-not ($picked | Where-Object { $_.resourceName -eq 'Enrollment programs' })) {
    throw "No 'Enrollment programs' permissions found in this tenant. Check Tenant administration > Roles in Intune."
}
foreach ($op in $picked) { Write-Host ("  {0,-28} {1,-32} {2}" -f $op.resourceName, $op.actionName, $op.id) }
if (-not ($operations | Where-Object { $_.resourceName -match 'association' -or $_.actionName -match 'association' })) {
    Write-Note 'No device association permission exists in this tenant yet. Classic Autopilot will work;'
    Write-Note 'device preparation association may need it once Microsoft adds it - run this script again then.'
}

# --- 2. Group -------------------------------------------------------------------------------------
Write-Step "Group '$GroupName'..."
$group = @(Get-All "$v1/groups?`$filter=displayName eq '$(Quote $GroupName)'&`$select=id,displayName,securityEnabled") | Select-Object -First 1
if ($group) {
    Write-Ok "exists ($($group.id))"
} elseif ($PSCmdlet.ShouldProcess($GroupName, 'Create security group')) {
    $nick = ($GroupName -replace '[^A-Za-z0-9]', '') + (Get-Random -Maximum 9999)
    $group = Invoke-MgGraphRequest -Method POST -Uri "$v1/groups" -OutputType PSObject -Body (@{
        displayName     = $GroupName
        description     = 'Technicians who register Windows devices with Intune using AutopilotAdder.'
        mailEnabled     = $false
        mailNickname    = $nick
        securityEnabled = $true
    } | ConvertTo-Json)
    Write-Ok "created ($($group.id))"
}

foreach ($upn in $Members) {
    try {
        $user = Invoke-MgGraphRequest -Method GET -Uri "$v1/users/$([uri]::EscapeDataString($upn))?`$select=id" -OutputType PSObject
    } catch {
        Write-Note "user $upn not found - skipped"
        continue
    }
    if (-not $group) { continue }   # -WhatIf before the group exists
    $isMember = @(Get-All "$v1/groups/$($group.id)/members?`$select=id") | Where-Object { $_.id -eq $user.id }
    if ($isMember) { Write-Ok "$upn already a member"; continue }
    if ($PSCmdlet.ShouldProcess($upn, "Add to '$GroupName'")) {
        Invoke-MgGraphRequest -Method POST -Uri "$v1/groups/$($group.id)/members/`$ref" `
            -Body (@{ '@odata.id' = "$v1/directoryObjects/$($user.id)" } | ConvertTo-Json) | Out-Null
        Write-Ok "$upn added"
    }
}

# --- 3. Intune custom role ----------------------------------------------------------------------------
Write-Step "Intune role '$RoleName'..."
$permissions = @(@{ resourceActions = @(@{ allowedResourceActions = @($picked.id); notAllowedResourceActions = @() }) })
$role = @(Get-All "$beta/deviceManagement/roleDefinitions?`$filter=displayName eq '$(Quote $RoleName)'") | Select-Object -First 1
$roleBody = @{
    '@odata.type'   = '#microsoft.graph.deviceAndAppManagementRoleDefinition'
    displayName     = $RoleName
    description     = 'AutopilotAdder: register Windows devices (classic Autopilot import, device preparation association) and read device preparation policies.'
    isBuiltIn       = $false
    rolePermissions = $permissions
    roleScopeTagIds = @('0')
}
if ($role) {
    if ($PSCmdlet.ShouldProcess($RoleName, 'Update permissions of existing Intune role')) {
        Invoke-MgGraphRequest -Method PATCH -Uri "$beta/deviceManagement/roleDefinitions/$($role.id)" `
            -Body ($roleBody | ConvertTo-Json -Depth 10) | Out-Null
        Write-Ok "updated ($($role.id))"
    }
} elseif ($PSCmdlet.ShouldProcess($RoleName, 'Create Intune custom role')) {
    $role = Invoke-MgGraphRequest -Method POST -Uri "$beta/deviceManagement/roleDefinitions" -OutputType PSObject `
        -Body ($roleBody | ConvertTo-Json -Depth 10)
    Write-Ok "created ($($role.id))"
}

# --- 4. Role assignment: group -> role, all devices ---------------------------------------------------
Write-Step 'Intune role assignment...'
if ($role -and $group) {
    $assignmentName = "$RoleName - $GroupName"
    $assignments = @(Get-All "$beta/deviceManagement/roleDefinitions/$($role.id)/roleAssignments")
    $existing = $assignments | Where-Object { $_.displayName -eq $assignmentName } | Select-Object -First 1
    if ($existing) {
        Write-Ok "exists ($($existing.id))"
    } elseif ($PSCmdlet.ShouldProcess($assignmentName, 'Create Intune role assignment')) {
        $assignment = Invoke-MgGraphRequest -Method POST -Uri "$beta/deviceManagement/roleAssignments" -OutputType PSObject -Body (@{
            '@odata.type'              = '#microsoft.graph.deviceAndAppManagementRoleAssignment'
            displayName                = $assignmentName
            description                = 'AutopilotAdder technicians'
            members                    = @($group.id)
            scopeType                  = 'allDevices'
            resourceScopes             = @()
            roleScopeTagIds            = @('0')
            'roleDefinition@odata.bind' = "$beta/deviceManagement/roleDefinitions('$($role.id)')"
        } | ConvertTo-Json -Depth 10)
        Write-Ok "created ($($assignment.id))"
    }
} else {
    Write-Note 'skipped (role or group not created - -WhatIf?)'
}

# --- 5. Enterprise application assignment ----------------------------------------------------------
if (-not $SkipAppAssignment) {
    Write-Step 'AutopilotAdder enterprise application...'
    $sp = @(Get-All "$v1/servicePrincipals?`$filter=appId eq '$ClientId'&`$select=id,displayName,appRoleAssignmentRequired") | Select-Object -First 1
    if (-not $sp) {
        Write-Note 'not in this tenant yet. An administrator must sign in to AutopilotAdder once and approve it'
        Write-Note "(admin consent: https://login.microsoftonline.com/organizations/adminconsent?client_id=$ClientId), then run this again."
    } elseif ($group) {
        $assigned = @(Get-All "$v1/servicePrincipals/$($sp.id)/appRoleAssignedTo") | Where-Object { $_.principalId -eq $group.id }
        if ($assigned) {
            Write-Ok 'group already assigned'
        } elseif ($PSCmdlet.ShouldProcess($sp.displayName, "Assign group '$GroupName'")) {
            try {
                Invoke-MgGraphRequest -Method POST -Uri "$v1/servicePrincipals/$($sp.id)/appRoleAssignedTo" -Body (@{
                    principalId = $group.id
                    resourceId  = $sp.id
                    appRoleId   = '00000000-0000-0000-0000-000000000000'   # default access
                } | ConvertTo-Json) | Out-Null
                Write-Ok 'group assigned'
            } catch {
                Write-Note "could not assign the group: $($_.Exception.Message)"
                Write-Note 'Assigning groups to an application needs Entra ID P1. Assign the users instead:'
                Write-Note 'Entra admin center > Enterprise applications > AutopilotAdder > Users and groups.'
            }
        }
        if (-not $sp.appRoleAssignmentRequired) {
            Write-Note "'Assignment required' is off: everyone in the tenant can sign in to AutopilotAdder"
            Write-Note '(they still need this Intune role to register devices). Turn it on under Properties to restrict sign-in.'
        }
    }
}

Write-Host "`nDone. Technicians in '$GroupName' can now use AutopilotAdder. Role changes can take up to an hour to apply." -ForegroundColor Cyan
