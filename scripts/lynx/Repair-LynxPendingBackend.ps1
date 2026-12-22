#requires -Version 7.4

<#
.SYNOPSIS
    Replaces a rejected Lynx backend password only for an unprovisioned environment.

.DESCRIPTION
    Run locally from the onboarding service repository, not Buildkite.
    Dry-run by default. -Apply writes only the existing backend password field,
    preserving every other field with Vault KV v2 check-and-set (CAS).
    Refuses to repair an existing Lynx environment or an ambiguous project.
    Stop concurrent onboarding/deployment jobs for this service before running.

    The 24-character mixed-class password is a compatibility candidate, not an
    asserted or verified Lynx password policy. No existing Lynx resource is changed.

.EXAMPLE
    .\scripts\lynx\Repair-LynxPendingBackend.ps1 -Provider kosli -Environment prd -VaultAddress 'http://vaultdev.gssira.com:8200'

.EXAMPLE
    .\scripts\lynx\Repair-LynxPendingBackend.ps1 -Provider kosli -Environment prd -VaultAddress 'http://vaultdev.gssira.com:8200' -Apply
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z][a-z0-9-]{0,62}$')]
    [string]$Provider,

    [Parameter(Mandatory)]
    [ValidateSet('dev', 'prd')]
    [string]$Environment,

    [string]$VaultAddress = $env:VAULT_ADDR,

    [ValidatePattern('^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$')]
    [string]$SourceNamespace = 'DevOps',

    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
    [string]$TeamSlug = 'devops',

    [ValidatePattern('^[a-zA-Z][a-zA-Z0-9_]*$')]
    [string]$LynxKeyField = 'value',

    [switch]$Apply
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($env:BUILDKITE -eq 'true') {
    throw 'Run this maintenance script locally, not inside Buildkite.'
}

$commonPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'common.ps1'
$lynxPath = Join-Path $PSScriptRoot 'onboard-lynx.ps1'

foreach ($dependency in @($commonPath, $lynxPath)) {
    if (-not (Test-Path -LiteralPath $dependency -PathType Leaf)) {
        throw "Missing dependency: $dependency"
    }

    . $dependency
}

function New-PendingLynxPassword {
    [CmdletBinding()]
    param()

    $alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789!@#&*'

    do {
        $candidate = -join (
            1..24 | ForEach-Object {
                $alphabet[
                    [System.Security.Cryptography.RandomNumberGenerator]::GetInt32(
                        $alphabet.Length
                    )
                ]
            }
        )
    }
    until (
        $candidate -cmatch '[A-Z]' -and
        $candidate -cmatch '[a-z]' -and
        $candidate -match '[0-9]' -and
        $candidate -match '[!@#&*]'
    )

    return $candidate
}

function Assert-PendingLynxEnvironment {
    param(
        [string]$ApiUrl,
        [hashtable]$Headers,
        [string]$ProjectId,
        [string]$EnvironmentSlug
    )

    $matches = @(
        Get-LynxResourceCollection -ApiUrl $ApiUrl -Headers $Headers `
            -Path "project/$ProjectId/environment" -Property 'environments' |
            Where-Object { $_['slug'] -ceq $EnvironmentSlug }
    )

    if ($matches.Count -ne 0) {
        throw 'The Lynx environment already exists. Refusing to replace its backend password.'
    }
}

if ([string]::IsNullOrWhiteSpace($VaultAddress)) {
    throw 'Supply -VaultAddress or set VAULT_ADDR.'
}

Assert-HttpsUri -Uri $VaultAddress

$vaultUri = [uri]$VaultAddress

if (
    $vaultUri.UserInfo -or $vaultUri.Query -or $vaultUri.Fragment -or
    $vaultUri.AbsolutePath -ne '/'
) {
    throw 'Vault address must be an HTTP or HTTPS origin without credentials, path or query.'
}

if ($vaultUri.Scheme -eq 'http') {
    Write-Warning 'Vault uses unencrypted HTTP. Run only over a trusted isolated network.'
}

$token = $env:VAULT_TOKEN
$session = $null
$headers = @{}
$config = $null
$apiSecret = $null
$stored = $null
$updated = $null
$replacement = $null
$password = $null

try {
    if ([string]::IsNullOrWhiteSpace($token)) {
        $token = Read-Host 'Vault token (scoped maintenance access)' -MaskInput
    }

    if ([string]::IsNullOrWhiteSpace($token)) {
        throw 'A Vault token is required.'
    }

    $session = @{
        Address   = $VaultAddress.TrimEnd('/')
        Namespace = $SourceNamespace
        Token     = $token
    }

    $naming = Get-ServiceNaming -Provider $Provider -Environment $Environment `
        -ParentNamespace "$SourceNamespace/opentofu-services"

    $namespace = [string]$naming.Namespace

    Assert-VaultNamespace -Session $session -Namespace $namespace

    Write-Host "Provider:    $Provider"
    Write-Host "Environment: $Environment"
    Write-Host "Namespace:   $namespace"
    Write-Host "Mode:        $(if ($Apply) { 'APPLY' } else { 'DRY RUN' })"

    $config = Get-VaultKvSecret -Session $session -Namespace $SourceNamespace `
        -MountPath 'kv' -Path 'platform/lynx/config'

    $apiSecret = Get-VaultKvSecret -Session $session -Namespace $SourceNamespace `
        -MountPath 'kv' -Path 'platform/lynx/api-key'

    if ($null -eq $config -or $null -eq $apiSecret) {
        throw 'Central Lynx configuration or API key is missing.'
    }

    Assert-VaultKvFields -Data $config.Data -Fields @('api_url', 'backend_url')
    Assert-VaultKvFields -Data $apiSecret.Data -Fields @($LynxKeyField)

    $apiUrl = ([string]$config.Data['api_url']).TrimEnd('/')
    $backendUrl = ([string]$config.Data['backend_url']).TrimEnd('/')

    foreach ($url in @($apiUrl, $backendUrl)) {
        Assert-HttpsUri -Uri $url
        $parsed = [uri]$url

        if ($parsed.UserInfo -or $parsed.Query -or $parsed.Fragment) {
            throw 'Lynx URLs must not include credentials, queries or fragments.'
        }

        if ($parsed.Scheme -eq 'http') {
            Write-Warning 'Lynx uses unencrypted HTTP. Run only over a trusted isolated network.'
        }
    }

    if (-not $apiUrl.EndsWith('/api/v1', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Lynx API URL must end with /api/v1.'
    }

    $headers['x-api-key'] = [string]$apiSecret.Data[$LynxKeyField]

    $teams = @(
        Get-LynxResourceCollection -ApiUrl $apiUrl -Headers $headers `
            -Path 'team' -Property 'teams' |
            Where-Object { $_['slug'] -ceq $TeamSlug }
    )

    if ($teams.Count -ne 1) {
        throw 'Cannot identify exactly one Lynx team.'
    }

    $team = $teams[0]

    if ([string]::IsNullOrWhiteSpace([string]$team['id'])) {
        throw 'Lynx team ID is missing.'
    }

    $projects = @(
        Get-LynxResourceCollection -ApiUrl $apiUrl -Headers $headers `
            -Path 'project' -Property 'projects' |
            Where-Object { $_['slug'] -ceq $Provider }
    )

    if ($projects.Count -ne 1) {
        throw 'Cannot identify exactly one existing Lynx project.'
    }

    $project = $projects[0]

    $projectTeamId = if ($project.Contains('team') -and $null -ne $project['team']) {
        [string]$project['team']['id']
    }
    else {
        [string]$project['team_id']
    }

    if ($projectTeamId -cne [string]$team['id']) {
        throw 'Lynx project belongs to a different team.'
    }

    if ([string]::IsNullOrWhiteSpace([string]$project['id'])) {
        throw 'Lynx project ID is missing.'
    }

    $projectId = [uri]::EscapeDataString([string]$project['id'])

    Assert-PendingLynxEnvironment -ApiUrl $apiUrl -Headers $headers `
        -ProjectId $projectId -EnvironmentSlug $Environment

    Write-Host '[OK] Confirmed the target Lynx environment does not exist.'

    $stored = Get-VaultKvSecret -Session $session -Namespace $namespace `
        -MountPath 'kv' -Path 'backend'

    if ($null -eq $stored) {
        throw 'No existing backend secret to repair. Use normal onboarding.'
    }

    Assert-VaultKvFields -Data $stored.Data -Fields @(
        'username', 'password', 'address', 'lock_address', 'unlock_address',
        'project_slug', 'team_slug'
    )

    $backendBase = "$backendUrl/client/$TeamSlug/$Provider/$Environment"

    $expected = @{
        address        = "$backendBase/state"
        lock_address   = "$backendBase/lock"
        unlock_address = "$backendBase/unlock"
        project_slug   = $Provider
        team_slug      = $TeamSlug
    }

    foreach ($field in $expected.Keys) {
        if ([string]$stored.Data[$field] -cne [string]$expected[$field]) {
            throw "Existing backend identity does not match: $field"
        }
    }

    $optionalExpected = @{
        environment   = $Environment
        lock_method   = 'POST'
        unlock_method = 'POST'
    }

    foreach ($field in $optionalExpected.Keys) {
        if (
            $stored.Data.Contains($field) -and
            [string]$stored.Data[$field] -cne [string]$optionalExpected[$field]
        ) {
            throw "Existing backend setting does not match: $field"
        }
    }

    $version = [int]$stored.Version
    if ($version -lt 1) {
        throw 'Cannot resolve the current Vault backend version.'
    }

    Write-Host "[OK] Existing backend identity verified (Vault version $version)."

    if (-not $Apply) {
        Write-Host '[DRY RUN] Would replace only the backend password.'
        Write-Host '[DRY RUN] No Vault or Lynx resources were modified.'
        return
    }

    if (-not $PSCmdlet.ShouldProcess(
        "$namespace/kv/backend",
        'Replace pending Lynx backend password'
    )) {
        return
    }

    $password = New-PendingLynxPassword
    $replacement = @{}

    foreach ($field in $stored.Data.Keys) {
        $replacement[$field] = $stored.Data[$field]
    }

    $replacement['password'] = $password

    # Check immediately before writing. CAS prevents concurrent Vault writes,
    # but cannot make the Lynx existence check atomic with the Vault write.
    Assert-PendingLynxEnvironment -ApiUrl $apiUrl -Headers $headers `
        -ProjectId $projectId -EnvironmentSlug $Environment

    Set-VaultKvSecret -Session $session -Namespace $namespace `
        -MountPath 'kv' -Path 'backend' -Data $replacement -Cas $version `
        -Confirm:$false

    $updated = Get-VaultKvSecret -Session $session -Namespace $namespace `
        -MountPath 'kv' -Path 'backend'

    if ($null -eq $updated -or [int]$updated.Version -ne ($version + 1)) {
        throw 'Unable to confirm the expected new backend version. Review before retrying.'
    }

    Assert-VaultKvFields -Data $updated.Data -Fields @('username', 'password')

    if (
        [string]$updated.Data['username'] -cne [string]$stored.Data['username'] -or
        [string]$updated.Data['password'] -cne $password
    ) {
        throw 'Backend credential read-back verification failed. Review before retrying.'
    }

    Write-Host "[OK] Backend password replaced (Vault version $($updated.Version))."
    Write-Host '[OK] No Lynx environments or state were modified.'
    Write-Host 'Next: rerun the normal onboarding pipeline with the same provider/environment.'
}
finally {
    $headers.Clear()

    if ($null -ne $session) {
        $session.Clear()
    }

    if ($null -ne $replacement) {
        $replacement.Clear()
    }

    $token = $null
    $password = $null
    $stored = $null
    $updated = $null
    $apiSecret = $null
    $config = $null
}
