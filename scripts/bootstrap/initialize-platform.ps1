#requires -Version 7.4

[CmdletBinding(DefaultParameterSetName = 'DryRun')]
param(
    [string]$VaultAddress = "http://vaultdev.gssira.com:8200",

    [string]$VaultNamespace = 'DevOps',

    [string]$LynxApiUrl = 'https://lynx.gssira.com/api/v1',

    [string]$LynxBackendUrl = 'https://lynx.gssira.com',

    [string]$BuildkiteOrganisation = 'gurdipdevops',

    [string]$PipelineSlug = 'devops-platform-onboarding-service',

    [guid]$ClusterId,

    [guid]$QueueId,

    [string]$Branch = 'main',

    [string]$PolicyName = 'platform-onboarding',

    [string]$RoleName = 'platform-onboarding',

    [string]$AuthMount = 'approle',

    [ValidateRange(60, 86400)]
    [int]$TokenTtl = 1800,

    [ValidateRange(60, 86400)]
    [int]$TokenMaxTtl = 3600,

    [ValidateRange(3600, 2592000)]
    [int]$SecretIdTtl = 604800,

    [Parameter(ParameterSetName = 'Apply', Mandatory)]
    [switch]$Apply,

    [Parameter(ParameterSetName = 'DryRun')]
    [switch]$DryRun
)

Set-StrictMode -Version Latest

$ErrorActionPreference = 'Stop'
$InformationPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'
Write-Verbose '[DEBUG] Bootstrap started'

# ============================================================
# Import shared functions
# ============================================================

$scriptsDirectory = Split-Path -Parent $PSScriptRoot

Write-Verbose '[DEBUG] Importing common.ps1'
. "$scriptsDirectory/common.ps1" 6>$null | Out-Null
Write-Verbose '[DEBUG] Importing pipeline.ps1'
. "$scriptsDirectory/buildkite/pipeline.ps1" 6>$null | Out-Null
Write-Verbose '[DEBUG] Importing secrets.ps1'
. "$scriptsDirectory/buildkite/secrets.ps1" 6>$null | Out-Null
$ErrorActionPreference = 'Stop'
$InformationPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'
Write-Verbose '[DEBUG] All imports completed'

# ============================================================
# Bootstrap configuration
# ============================================================

$repositoryRoot = Split-Path -Parent $scriptsDirectory

$policyPath = Join-Path `
    $repositoryRoot `
    'policies/onboarding.hcl'

$roleIdKey = 'devops_terraform_services_onboarding_roleid'

$secretIdKey = 'devops_terraform_services_onboarding_secretid'

# DryRun and Apply are mutually exclusive parameter sets; DryRun is the default.
$isDryRun = $DryRun.IsPresent -or -not $Apply.IsPresent

$vaultSession = $null
$buildkiteToken = $null
$roleId = $null
$secretId = $null
$secretIdAccessor = $null
$testSessionToken = $null
$generatedSecret = $null
$loginResponse = $null
$testSession = $null

$publicationAttempted = $false
$publicationCompleted = $false

# ============================================================
# Validate prerequisites
# ============================================================

Write-Verbose '[DEBUG] Validating execution environment'
if ($env:BUILDKITE -eq 'true') {
    throw 'Platform bootstrap must be executed outside Buildkite.'
}

Write-Verbose '[DEBUG] Validating Vault address presence'
if ([string]::IsNullOrWhiteSpace($VaultAddress)) {
    throw 'VAULT_ADDR must be configured.'
}

$vaultUri = $null

Write-Verbose '[DEBUG] Validating Vault URL'
if (
    -not [uri]::TryCreate($VaultAddress, [UriKind]::Absolute, [ref]$vaultUri) -or
    $vaultUri.Scheme -notin @('http', 'https') -or
    [string]::IsNullOrWhiteSpace($vaultUri.Host)
) {
    throw 'Vault address must be a valid HTTP or HTTPS URL.'
}

Write-Verbose '[DEBUG] Validating Vault origin'
if (
    $vaultUri.AbsolutePath -ne '/' -or
    $vaultUri.Query -or
    $vaultUri.Fragment -or
    $vaultUri.UserInfo
) {
    throw 'Vault address must be an HTTP or HTTPS origin.'
}

Write-Verbose '[DEBUG] Validating Vault namespace'
if ($VaultNamespace -cne 'DevOps') {
    throw 'The onboarding policy is designed for the DevOps namespace.'
}

Write-Verbose '[DEBUG] Validating branch'
if ($Branch -cne 'main') {
    throw 'The onboarding pipeline must use the main branch.'
}

Write-Verbose '[DEBUG] Validating cluster ID'
if ([guid]::Empty.Equals($ClusterId)) {
    throw 'Buildkite cluster ID must not be empty.'
}

Write-Verbose '[DEBUG] Validating queue ID'
if ([guid]::Empty.Equals($QueueId)) {
    throw 'Buildkite queue ID must not be empty.'
}

Write-Verbose '[DEBUG] Validating token TTL'
if ($TokenTtl -gt $TokenMaxTtl) {
    throw 'Token TTL must not exceed maximum token TTL.'
}

foreach ($name in @($RoleName, $PolicyName, $AuthMount)) {

    if ($name -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]*$') {
        throw 'Invalid Vault role, policy or authentication mount name.'
    }
}

Write-Verbose '[DEBUG] Validating pipeline slug'
if ($PipelineSlug -notmatch '^[a-z0-9][a-z0-9-]*$') {
    throw 'Invalid Buildkite pipeline slug.'
}

Write-Verbose '[DEBUG] Validating organisation slug'
if ($BuildkiteOrganisation -notmatch '^[a-z0-9][a-z0-9-]*$') {
    throw 'Invalid Buildkite organisation slug.'
}

Write-Verbose '[DEBUG] Validating policy file'
if (-not (Test-Path -LiteralPath $policyPath -PathType Leaf)) {
    throw "Onboarding ACL policy file not found: $policyPath"
}

$policyContent = Get-Content `
    -LiteralPath $policyPath `
    -Raw

# ============================================================
# Display bootstrap summary
# ============================================================

Write-Verbose '[DEBUG] Prerequisite validation completed'

$mode = if ($isDryRun) {
    'DRY RUN'
}
else {
    'APPLY'
}

Write-Verbose ''
Write-Verbose '================================================'
Write-Verbose ' OpenTofu Platform Bootstrap'
Write-Verbose '================================================'
Write-Verbose " Mode:          $mode"
Write-Verbose " Vault address: $VaultAddress"
Write-Verbose " Namespace:     $VaultNamespace"
Write-Verbose " Policy:        $PolicyName"
Write-Verbose " AppRole:       $RoleName"
Write-Verbose " Organisation:  $BuildkiteOrganisation"
Write-Verbose " Pipeline:      $PipelineSlug"
Write-Verbose " Branch:        $Branch"
Write-Verbose " Cluster ID:    $ClusterId"
Write-Verbose " Queue ID:      $QueueId"
Write-Verbose '================================================'
Write-Verbose ''

# ============================================================
# Dry-run execution
# ============================================================

if ($isDryRun) {

    Write-Verbose 'The following operations would be performed:'
    Write-Verbose ''

    Write-Verbose ' - Validate administrator Vault token'
    Write-Verbose ' - Create KV v2 mount and missing central platform secrets'
    Write-Verbose ' - Check existing Buildkite pipeline and secrets'
    Write-Verbose ' - Enable Vault AppRole authentication'
    Write-Verbose ' - Install onboarding ACL policy'
    Write-Verbose ' - Configure platform onboarding AppRole'
    Write-Verbose ' - Generate onboarding AppRole credentials'
    Write-Verbose ' - Test onboarding AppRole authentication'
    Write-Verbose " - Publish Buildkite secret: $roleIdKey"
    Write-Verbose " - Publish Buildkite secret: $secretIdKey"

    Write-Verbose ''
    Write-Verbose 'Dry run completed. No changes made.'

    return
}

# ============================================================
# Validate administrator authentication
# ============================================================

if ([string]::IsNullOrWhiteSpace($env:VAULT_TOKEN)) {

    throw (
        'An authorised administrator VAULT_TOKEN must be ' +
        'available in the process environment.'
    )
}

$vaultSession = [PSCustomObject]@{
    Address   = $VaultAddress.TrimEnd('/')
    Namespace = $VaultNamespace
    Token     = $env:VAULT_TOKEN
}

try {

    # ========================================================
    # 1. Validate administrator token
    # ========================================================

    Write-Verbose '[1/9] Validating Vault administrator session'

    Invoke-VaultApi `
        -Session $vaultSession `
        -Namespace $VaultNamespace `
        -Method GET `
        -Path 'auth/token/lookup-self' |
        Out-Null

    # ========================================================
    # 2. Validate central platform secrets
    # ========================================================

    Write-Verbose '[2/9] Initialising central platform secrets'

    $mounts = Invoke-VaultApi -Session $vaultSession `
        -Namespace $VaultNamespace -Method GET -Path 'sys/mounts'
    $mountMap = $mounts.data | ConvertTo-Json -Depth 30 | ConvertFrom-Json -AsHashtable
    if (-not $mountMap.Contains('kv/')) {
        Invoke-VaultApi -Session $vaultSession -Namespace $VaultNamespace `
            -Method POST -Path 'sys/mounts/kv' -Body @{
            type = 'kv'; options = @{ version = '2' }
            description = 'Platform secrets'
        } | Out-Null
        Write-Verbose 'Created KV v2 mount: kv/'
    }
    elseif ($mountMap['kv/'].type -ne 'kv' -or [string]$mountMap['kv/'].options.version -ne '2') {
        throw 'Existing kv/ mount is not KV v2. Refusing to modify it.'
    }

    $lynxConfiguration = Get-VaultKvSecret -Session $vaultSession `
        -Namespace $VaultNamespace -MountPath 'kv' -Path 'platform/lynx/config' -Allow404
    if ($null -eq $lynxConfiguration) {
        $lynxMetadata = Get-VaultKvMetadatum -Session $vaultSession -Namespace $VaultNamespace `
            -Path 'platform/lynx/config' -Allow404
        if ($null -ne $lynxMetadata) {
            throw 'Lynx configuration has existing metadata but no readable current version. Restore it manually.'
        }
        Assert-HttpsUri -Uri $LynxApiUrl
        Assert-HttpsUri -Uri $LynxBackendUrl
        New-VaultKvSecret -Session $vaultSession -Namespace $VaultNamespace `
            -Path 'platform/lynx/config' -Data @{
            api_url     = $LynxApiUrl.TrimEnd('/')
            backend_url = $LynxBackendUrl.TrimEnd('/')
        } -Confirm:$false | Out-Null
        Write-Verbose 'Created platform/lynx/config'
        $lynxConfiguration = Get-VaultKvSecret -Session $vaultSession `
            -Namespace $VaultNamespace -Path 'platform/lynx/config'
    }
    Assert-VaultKvField -Data $lynxConfiguration.Data -Fields @('api_url', 'backend_url')
    Assert-HttpsUri -Uri $lynxConfiguration.Data.api_url
    Assert-HttpsUri -Uri $lynxConfiguration.Data.backend_url

    foreach ($entry in @(
            @{ Path = 'platform/lynx/api-key'; EnvironmentVariable = 'LYNX_API_KEY' }
            @{ Path = 'platform/buildkite/api-token'; EnvironmentVariable = 'BUILDKITE_API_TOKEN' }
        )) {
        $existing = Get-VaultKvSecret -Session $vaultSession -Namespace $VaultNamespace `
            -Path $entry.Path -Allow404
        $needsCreate = $null -eq $existing
        if ($needsCreate) {
            $entryMetadata = Get-VaultKvMetadatum -Session $vaultSession -Namespace $VaultNamespace `
                -Path $entry.Path -Allow404
            if ($null -ne $entryMetadata) {
                throw (
                    "Secret $($entry.Path) has existing metadata but no readable current version. " +
                    'Restore it manually.'
                )
            }
        }

        if ($needsCreate -or -not $existing.Data.Contains('value') -or
            [string]::IsNullOrWhiteSpace([string]$existing.Data['value'])) {
            $plainValue = $null
            $updatedData = @{}
            try {
                if (-not $needsCreate) {
                    Write-Verbose "Repairing missing or empty value in $($entry.Path)"
                    foreach ($field in $existing.Data.Keys) {
                        $updatedData[$field] = $existing.Data[$field]
                    }
                }
                $plainValue = [Environment]::GetEnvironmentVariable($entry.EnvironmentVariable, 'Process')
                if ([string]::IsNullOrWhiteSpace($plainValue)) {
                    throw (
                        "Missing environment variable $($entry.EnvironmentVariable), " +
                        "required to create or repair $($entry.Path)."
                    )
                }
                $updatedData['value'] = $plainValue
                $cas = if ($needsCreate) { 0 } else { [int]$existing.Version }
                if (-not $needsCreate -and $cas -lt 1) {
                    throw 'Existing secret version is invalid. Refusing to update.'
                }
                Set-VaultKvSecret -Session $vaultSession -Namespace $VaultNamespace `
                    -Path $entry.Path -Data $updatedData -Cas $cas -Confirm:$false | Out-Null
                if ($needsCreate) {
                    Write-Verbose "Created $($entry.Path)"
                }
                else {
                    Write-Verbose "Repaired $($entry.Path)"
                }
            }
            finally {
                $plainValue = $null
                $updatedData.Clear()
            }
            $existing = Get-VaultKvSecret -Session $vaultSession -Namespace $VaultNamespace -Path $entry.Path
        }
        else {
            Write-Verbose "Reusing $($entry.Path)"
        }
        Assert-VaultKvField -Data $existing.Data -Fields @('value')
        $existing = $null
    }

    $buildkiteToken = Get-BuildkiteManagementToken `
        -Session $vaultSession -SourceNamespace $VaultNamespace `
        -SecretPath 'platform/buildkite/api-token' -SecretField 'value'

    # ========================================================
    # 3. Validate Buildkite pipeline and existing secrets
    # ========================================================

    Write-Verbose '[3/9] Validating Buildkite bootstrap configuration'

    $pipeline = Invoke-BuildkiteApi `
        -Method GET `
        -Path (
        "organizations/$BuildkiteOrganisation/" +
        "pipelines/$PipelineSlug"
    ) `
        -Token $buildkiteToken

    if ($null -eq $pipeline) {
        throw 'The Buildkite onboarding pipeline does not exist.'
    }

    if ([string]$pipeline.cluster_id -ne $ClusterId.ToString()) {
        throw 'The onboarding pipeline belongs to a different cluster.'
    }

    $existingRoleId = Get-BuildkiteClusterSecret `
        -Organisation $BuildkiteOrganisation `
        -ClusterId $ClusterId.ToString() `
        -SecretKey $roleIdKey `
        -Token $buildkiteToken

    $existingSecretId = Get-BuildkiteClusterSecret `
        -Organisation $BuildkiteOrganisation `
        -ClusterId $ClusterId.ToString() `
        -SecretKey $secretIdKey `
        -Token $buildkiteToken

    if (
        $null -ne $existingRoleId -or
        $null -ne $existingSecretId
    ) {

        throw (
            'One or more onboarding Buildkite secrets already exist. ' +
            'Bootstrap will not overwrite existing credentials. ' +
            'Review the existing secrets before proceeding.'
        )
    }

    # ========================================================
    # 4. Enable AppRole authentication
    # ========================================================

    Write-Verbose '[4/9] Configuring Vault AppRole authentication'

    $authResponse = Invoke-VaultApi `
        -Session $vaultSession `
        -Namespace $VaultNamespace `
        -Method GET `
        -Path 'sys/auth'

    $authMountKey = "$AuthMount/"

    $authMounts = $authResponse.data

    if ($authMounts -isnot [System.Collections.IDictionary]) {

        $authMounts = $authMounts |
            ConvertTo-Json -Depth 20 |
            ConvertFrom-Json -AsHashtable
    }

    if (-not $authMounts.Contains($authMountKey)) {

        Invoke-VaultApi `
            -Session $vaultSession `
            -Namespace $VaultNamespace `
            -Method POST `
            -Path "sys/auth/$AuthMount" `
            -Body @{
            type        = 'approle'
            description = 'Platform onboarding authentication'
        } |
            Out-Null

        Write-Verbose 'AppRole authentication enabled.'

    }
    elseif ($authMounts[$authMountKey].type -ne 'approle') {

        throw 'The authentication mount exists with an unexpected type.'

    }
    else {

        Write-Verbose 'AppRole authentication already enabled.'
    }

    # ========================================================
    # 5. Install onboarding ACL policy
    # ========================================================

    Write-Verbose '[5/9] Installing onboarding ACL policy'

    $existingPolicy = Invoke-VaultApi `
        -Session $vaultSession `
        -Namespace $VaultNamespace `
        -Method GET `
        -Path "sys/policies/acl/$PolicyName" `
        -Allow404

    if ($null -eq $existingPolicy) {

        Invoke-VaultApi `
            -Session $vaultSession `
            -Namespace $VaultNamespace `
            -Method PUT `
            -Path "sys/policies/acl/$PolicyName" `
            -Body @{
            policy = $policyContent
        } |
            Out-Null

        Write-Verbose 'Onboarding ACL policy created.'

    }
    else {

        $currentPolicy = (
            [string]$existingPolicy.data.policy
        ).Replace("`r`n", "`n").Trim()

        $desiredPolicy = (
            $policyContent
        ).Replace("`r`n", "`n").Trim()

        if ($currentPolicy -cne $desiredPolicy) {

            throw (
                'An existing onboarding policy differs from the ' +
                'repository policy. Review and reconcile it manually.'
            )
        }

        Write-Verbose 'Onboarding policy already matches.'
    }

    # ========================================================
    # 6. Create onboarding AppRole
    # ========================================================

    Write-Verbose '[6/9] Configuring onboarding AppRole'

    $rolePath = "auth/$AuthMount/role/$RoleName"

    $existingRole = Invoke-VaultApi `
        -Session $vaultSession `
        -Namespace $VaultNamespace `
        -Method GET `
        -Path $rolePath `
        -Allow404

    $roleConfiguration = @{
        bind_secret_id          = $true
        token_policies          = @($PolicyName)
        token_ttl               = $TokenTtl
        token_max_ttl           = $TokenMaxTtl
        token_explicit_max_ttl  = $TokenMaxTtl
        token_num_uses          = 0
        token_type              = 'service'
        token_no_default_policy = $false
        token_period            = 0
        secret_id_ttl           = $SecretIdTtl
        secret_id_num_uses      = 0
    }

    if ($null -eq $existingRole) {

        Invoke-VaultApi `
            -Session $vaultSession `
            -Namespace $VaultNamespace `
            -Method POST `
            -Path $rolePath `
            -Body $roleConfiguration |
            Out-Null

        Write-Verbose 'Onboarding AppRole created.'

    }
    else {

        $currentRole = $existingRole.data

        $currentPolicies = @(
            $currentRole.token_policies |
                Where-Object { $_ -ne 'default' } |
                Sort-Object
        )

        if (
            -not $currentRole.bind_secret_id -or
            [int]$currentRole.token_ttl -ne $TokenTtl -or
            [int]$currentRole.token_max_ttl -ne $TokenMaxTtl -or
            [int]$currentRole.token_explicit_max_ttl -ne $TokenMaxTtl -or
            [int]$currentRole.secret_id_ttl -ne $SecretIdTtl -or
            [int]$currentRole.secret_id_num_uses -ne 0 -or
            [int]$currentRole.token_num_uses -ne 0 -or
            [int]$currentRole.token_period -ne 0 -or
            $currentRole.token_type -ne 'service' -or
            $currentRole.token_no_default_policy -or
            ($currentPolicies -join ',') -cne $PolicyName
        ) {

            throw (
                'An existing onboarding AppRole differs from the ' +
                'expected configuration. Review it before continuing.'
            )
        }

        Write-Verbose 'Onboarding AppRole already matches.'
    }

    # ========================================================
    # 7. Generate AppRole credentials
    # ========================================================

    Write-Verbose '[7/9] Generating onboarding AppRole credentials'

    $roleIdResponse = Invoke-VaultApi `
        -Session $vaultSession `
        -Namespace $VaultNamespace `
        -Method GET `
        -Path "$rolePath/role-id"

    $roleId = [string]$roleIdResponse.data.role_id

    if ([string]::IsNullOrWhiteSpace($roleId)) {
        throw 'Vault returned an empty Role ID.'
    }

    $generatedSecret = Invoke-VaultApi `
        -Session $vaultSession `
        -Namespace $VaultNamespace `
        -Method POST `
        -Path "$rolePath/secret-id" `
        -Body @{
        metadata = (
            @{
                purpose  = 'platform-onboarding'
                pipeline = $PipelineSlug
            } |
                ConvertTo-Json -Compress
        )
    }

    $secretId = [string]$generatedSecret.data.secret_id

    $secretIdAccessor = (
        [string]$generatedSecret.data.secret_id_accessor
    )

    if ([string]::IsNullOrWhiteSpace($secretId)) {
        throw 'Vault returned an empty SecretID.'
    }

    if ([string]::IsNullOrWhiteSpace($secretIdAccessor)) {
        throw 'Vault returned an empty SecretID accessor.'
    }

    # ========================================================
    # 8. Test onboarding AppRole authentication
    # ========================================================

    Write-Verbose '[8/9] Testing onboarding AppRole authentication'

    $loginBody = @{
        role_id   = $roleId
        secret_id = $secretId
    } |
        ConvertTo-Json -Compress

    try {

        $loginResponse = Invoke-RestMethod `
            -Uri (
            "$($vaultSession.Address)/v1/auth/$AuthMount/login"
        ) `
            -Method POST `
            -Headers @{
            'X-Vault-Namespace' = $VaultNamespace
        } `
            -ContentType 'application/json' `
            -Body $loginBody `
            -MaximumRedirection 0 `
            -TimeoutSec 30 `
            -ErrorAction Stop

    }
    catch {

        throw 'Onboarding AppRole authentication test failed.'

    }
    finally {

        $loginBody = $null
    }

    $testSessionToken = (
        [string]$loginResponse.auth.client_token
    )

    if ([string]::IsNullOrWhiteSpace($testSessionToken)) {
        throw 'Onboarding AppRole returned no authentication token.'
    }

    $testSession = [PSCustomObject]@{
        Address   = $vaultSession.Address
        Namespace = $VaultNamespace
        Token     = $testSessionToken
    }

    Invoke-VaultApi `
        -Session $testSession `
        -Namespace $VaultNamespace `
        -Method POST `
        -Path 'auth/token/revoke-self' |
        Out-Null

    $testSession.Token = $null
    $testSessionToken = $null
    $loginResponse = $null

    Write-Verbose 'AppRole authentication test successful.'

    # ========================================================
    # 9. Publish Buildkite secrets
    # ========================================================

    Write-Verbose '[9/9] Publishing onboarding Buildkite secrets'

    $accessPolicy = @"
- pipeline_slug: "$PipelineSlug"
  build_branch: "$Branch"
  cluster_queue_id: "$QueueId"
"@

    $publicationAttempted = $true

    New-BuildkiteClusterSecret `
        -Organisation $BuildkiteOrganisation `
        -ClusterId $ClusterId.ToString() `
        -SecretKey $roleIdKey `
        -SecretValue $roleId `
        -Description 'Vault platform onboarding Role ID' `
        -AccessPolicy $accessPolicy `
        -Token $buildkiteToken |
        Out-Null

    Write-Verbose "Created Buildkite secret: $roleIdKey"

    New-BuildkiteClusterSecret `
        -Organisation $BuildkiteOrganisation `
        -ClusterId $ClusterId.ToString() `
        -SecretKey $secretIdKey `
        -SecretValue $secretId `
        -Description 'Vault platform onboarding SecretID' `
        -AccessPolicy $accessPolicy `
        -Token $buildkiteToken |
        Out-Null

    Write-Verbose "Created Buildkite secret: $secretIdKey"

    $publicationCompleted = $true

    # ========================================================
    # Completion summary
    # ========================================================

    Write-Verbose ''
    Write-Verbose '================================================'
    Write-Verbose ' PLATFORM BOOTSTRAP COMPLETED'
    Write-Verbose '================================================'
    Write-Verbose " Vault namespace: $VaultNamespace"
    Write-Verbose " ACL policy:      $PolicyName"
    Write-Verbose " AppRole:         $RoleName"
    Write-Verbose " Role ID key:     $roleIdKey"
    Write-Verbose " SecretID key:    $secretIdKey"
    Write-Verbose " SecretID TTL:    $SecretIdTtl seconds"
    Write-Verbose '================================================'
    Write-Verbose ''

}
catch {

    Write-Warning 'Platform bootstrap failed.'

    if ($publicationAttempted -and -not $publicationCompleted) {

        Write-Warning (
            'Buildkite secret publication may be incomplete. ' +
            'Inspect both secret names before retrying.'
        )
    }

    throw

}
finally {

    # ========================================================
    # Revoke remaining temporary test token
    # ========================================================

    if (-not [string]::IsNullOrWhiteSpace($testSessionToken)) {

        try {

            $cleanupSession = [PSCustomObject]@{
                Address   = $vaultSession.Address
                Namespace = $VaultNamespace
                Token     = $testSessionToken
            }

            Invoke-VaultApi `
                -Session $cleanupSession `
                -Namespace $VaultNamespace `
                -Method POST `
                -Path 'auth/token/revoke-self' |
                Out-Null

            $cleanupSession.Token = $null

        }
        catch {

            Write-Warning (
                'Unable to revoke the temporary test token. ' +
                'Vault token expiration remains in effect.'
            )
        }
    }

    # ========================================================
    # Destroy unused SecretID
    # ========================================================

    if (
        -not $publicationAttempted -and
        -not [string]::IsNullOrWhiteSpace($secretIdAccessor)
    ) {

        try {

            Invoke-VaultApi `
                -Session $vaultSession `
                -Namespace $VaultNamespace `
                -Method POST `
                -Path (
                "auth/$AuthMount/role/$RoleName/" +
                'secret-id-accessor/destroy'
            ) `
                -Body @{
                secret_id_accessor = $secretIdAccessor
            } |
                Out-Null

        }
        catch {

            Write-Warning (
                'Unable to destroy the unused SecretID. ' +
                'Manual cleanup may be required.'
            )
        }
    }

    # ========================================================
    # Clear local credential references
    # ========================================================

    $roleId = $null
    $secretId = $null
    $secretIdAccessor = $null
    $buildkiteToken = $null
    $testSessionToken = $null
    $generatedSecret = $null
    $loginResponse = $null

    if ($null -ne $testSession) {
        $testSession.Token = $null
    }

    if ($null -ne $vaultSession) {
        $vaultSession.Token = $null
    }

    $vaultSession = $null

    # The administrator VAULT_TOKEN belongs to the caller.
    # Do not revoke it automatically.
}
