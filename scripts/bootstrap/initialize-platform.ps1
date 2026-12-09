#requires -Version 7.4

[CmdletBinding(DefaultParameterSetName = 'DryRun')]
param(
    [string]$VaultAddress = $env:VAULT_ADDR,

    [string]$VaultNamespace = 'DevOps',

    [string]$BuildkiteOrganisation = 'gurdipdevops',

    [string]$PipelineSlug = 'platform-onboarding-service',

    [Parameter(Mandatory)]
    [guid]$ClusterId,

    [Parameter(Mandatory)]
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

# ============================================================
# Import shared functions
# ============================================================

$scriptsDirectory = Split-Path -Parent $PSScriptRoot

. "$scriptsDirectory/common.ps1"
. "$scriptsDirectory/buildkite/pipeline.ps1"
. "$scriptsDirectory/buildkite/secrets.ps1"

# ============================================================
# Bootstrap configuration
# ============================================================

$repositoryRoot = Split-Path -Parent $scriptsDirectory

$policyPath = Join-Path `
    $repositoryRoot `
    'policies/onboarding.hcl'

$roleIdKey = 'devops_terraform_services_onboarding_roleid'

$secretIdKey = 'devops_terraform_services_onboarding_secretid'

$isDryRun = -not $Apply.IsPresent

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

if ($env:BUILDKITE -eq 'true') {
    throw 'Platform bootstrap must be executed outside Buildkite.'
}

if ([string]::IsNullOrWhiteSpace($VaultAddress)) {
    throw 'VAULT_ADDR must be configured.'
}

Assert-HttpsUri -Uri $VaultAddress

$vaultUri = [uri]$VaultAddress

if (
    $vaultUri.AbsolutePath -ne '/' -or
    $vaultUri.Query -or
    $vaultUri.Fragment -or
    $vaultUri.UserInfo
) {
    throw 'Vault address must be an HTTPS origin.'
}

if ($VaultNamespace -cne 'DevOps') {
    throw 'The onboarding policy is designed for the DevOps namespace.'
}

if ($Branch -cne 'main') {
    throw 'The onboarding pipeline must use the main branch.'
}

if ($ClusterId -eq [guid]::Empty) {
    throw 'Buildkite cluster ID must not be empty.'
}

if ($QueueId -eq [guid]::Empty) {
    throw 'Buildkite queue ID must not be empty.'
}

if ($TokenTtl -gt $TokenMaxTtl) {
    throw 'Token TTL must not exceed maximum token TTL.'
}

foreach ($name in @($RoleName, $PolicyName, $AuthMount)) {

    if ($name -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]*$') {
        throw 'Invalid Vault role, policy or authentication mount name.'
    }
}

if ($PipelineSlug -notmatch '^[a-z0-9][a-z0-9-]*$') {
    throw 'Invalid Buildkite pipeline slug.'
}

if ($BuildkiteOrganisation -notmatch '^[a-z0-9][a-z0-9-]*$') {
    throw 'Invalid Buildkite organisation slug.'
}

if (-not (Test-Path -LiteralPath $policyPath -PathType Leaf)) {
    throw "Onboarding ACL policy file not found: $policyPath"
}

$policyContent = Get-Content `
    -LiteralPath $policyPath `
    -Raw

# ============================================================
# Display bootstrap summary
# ============================================================

$mode = if ($isDryRun) {
    'DRY RUN'
}
else {
    'APPLY'
}

Write-Host ''
Write-Host '================================================'
Write-Host ' OpenTofu Platform Bootstrap'
Write-Host '================================================'
Write-Host " Mode:          $mode"
Write-Host " Vault address: $VaultAddress"
Write-Host " Namespace:     $VaultNamespace"
Write-Host " Policy:        $PolicyName"
Write-Host " AppRole:       $RoleName"
Write-Host " Organisation:  $BuildkiteOrganisation"
Write-Host " Pipeline:      $PipelineSlug"
Write-Host " Branch:        $Branch"
Write-Host " Cluster ID:    $ClusterId"
Write-Host " Queue ID:      $QueueId"
Write-Host '================================================'
Write-Host ''

# ============================================================
# Dry-run execution
# ============================================================

if ($isDryRun) {

    Write-Host 'The following operations would be performed:'
    Write-Host ''

    Write-Host ' - Validate administrator Vault token'
    Write-Host ' - Validate central platform secrets'
    Write-Host ' - Check existing Buildkite pipeline and secrets'
    Write-Host ' - Enable Vault AppRole authentication'
    Write-Host ' - Install onboarding ACL policy'
    Write-Host ' - Configure platform onboarding AppRole'
    Write-Host ' - Generate onboarding AppRole credentials'
    Write-Host ' - Test onboarding AppRole authentication'
    Write-Host " - Publish Buildkite secret: $roleIdKey"
    Write-Host " - Publish Buildkite secret: $secretIdKey"

    Write-Host ''
    Write-Host 'Dry run completed. No changes made.' `
        -ForegroundColor Green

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

    Write-Host '[1/9] Validating Vault administrator session'

    Invoke-VaultApi `
        -Session $vaultSession `
        -Namespace $VaultNamespace `
        -Method GET `
        -Path 'auth/token/lookup-self' |
        Out-Null

    # ========================================================
    # 2. Validate central platform secrets
    # ========================================================

    Write-Host '[2/9] Validating central platform secrets'

    $lynxConfiguration = Get-VaultKvSecret `
        -Session $vaultSession `
        -Namespace $VaultNamespace `
        -MountPath 'kv' `
        -Path 'platform/lynx/config'

    Assert-VaultKvFields `
        -Data $lynxConfiguration.Data `
        -Fields @(
            'api_url'
            'backend_url'
        )

    Assert-HttpsUri `
        -Uri $lynxConfiguration.Data.api_url

    Assert-HttpsUri `
        -Uri $lynxConfiguration.Data.backend_url

    $lynxCredential = Get-VaultKvSecret `
        -Session $vaultSession `
        -Namespace $VaultNamespace `
        -MountPath 'kv' `
        -Path 'platform/lynx/api-key'

    Assert-VaultKvFields `
        -Data $lynxCredential.Data `
        -Fields @('value')

    $lynxCredential = $null

    $buildkiteToken = Get-BuildkiteManagementToken `
        -Session $vaultSession `
        -SourceNamespace $VaultNamespace `
        -SecretPath 'platform/buildkite/api-token' `
        -SecretField 'value'

    # ========================================================
    # 3. Validate Buildkite pipeline and existing secrets
    # ========================================================

    Write-Host '[3/9] Validating Buildkite bootstrap configuration'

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

    Write-Host '[4/9] Configuring Vault AppRole authentication'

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

        Write-Host 'AppRole authentication enabled.'

    }
    elseif ($authMounts[$authMountKey].type -ne 'approle') {

        throw 'The authentication mount exists with an unexpected type.'

    }
    else {

        Write-Host 'AppRole authentication already enabled.'
    }

    # ========================================================
    # 5. Install onboarding ACL policy
    # ========================================================

    Write-Host '[5/9] Installing onboarding ACL policy'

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

        Write-Host 'Onboarding ACL policy created.'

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

        Write-Host 'Onboarding policy already matches.'
    }

    # ========================================================
    # 6. Create onboarding AppRole
    # ========================================================

    Write-Host '[6/9] Configuring onboarding AppRole'

    $rolePath = "auth/$AuthMount/role/$RoleName"

    $existingRole = Invoke-VaultApi `
        -Session $vaultSession `
        -Namespace $VaultNamespace `
        -Method GET `
        -Path $rolePath `
        -Allow404

    $roleConfiguration = @{
        bind_secret_id         = $true
        token_policies         = @($PolicyName)
        token_ttl              = $TokenTtl
        token_max_ttl          = $TokenMaxTtl
        token_explicit_max_ttl = $TokenMaxTtl
        token_num_uses         = 0
        token_type             = 'service'
        token_no_default_policy = $false
        token_period           = 0
        secret_id_ttl          = $SecretIdTtl
        secret_id_num_uses     = 0
    }

    if ($null -eq $existingRole) {

        Invoke-VaultApi `
            -Session $vaultSession `
            -Namespace $VaultNamespace `
            -Method POST `
            -Path $rolePath `
            -Body $roleConfiguration |
            Out-Null

        Write-Host 'Onboarding AppRole created.'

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

        Write-Host 'Onboarding AppRole already matches.'
    }

    # ========================================================
    # 7. Generate AppRole credentials
    # ========================================================

    Write-Host '[7/9] Generating onboarding AppRole credentials'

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

    Write-Host '[8/9] Testing onboarding AppRole authentication'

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

    Write-Host 'AppRole authentication test successful.'

    # ========================================================
    # 9. Publish Buildkite secrets
    # ========================================================

    Write-Host '[9/9] Publishing onboarding Buildkite secrets'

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

    Write-Host "Created Buildkite secret: $roleIdKey"

    New-BuildkiteClusterSecret `
        -Organisation $BuildkiteOrganisation `
        -ClusterId $ClusterId.ToString() `
        -SecretKey $secretIdKey `
        -SecretValue $secretId `
        -Description 'Vault platform onboarding SecretID' `
        -AccessPolicy $accessPolicy `
        -Token $buildkiteToken |
        Out-Null

    Write-Host "Created Buildkite secret: $secretIdKey"

    $publicationCompleted = $true

    # ========================================================
    # Completion summary
    # ========================================================

    Write-Host ''
    Write-Host '================================================'
    Write-Host ' PLATFORM BOOTSTRAP COMPLETED' `
        -ForegroundColor Green
    Write-Host '================================================'
    Write-Host " Vault namespace: $VaultNamespace"
    Write-Host " ACL policy:      $PolicyName"
    Write-Host " AppRole:         $RoleName"
    Write-Host " Role ID key:     $roleIdKey"
    Write-Host " SecretID key:    $secretIdKey"
    Write-Host " SecretID TTL:    $SecretIdTtl seconds"
    Write-Host '================================================'
    Write-Host ''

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
    $lynxCredential = $null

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
