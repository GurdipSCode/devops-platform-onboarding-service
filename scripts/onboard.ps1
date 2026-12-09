#requires -Version 7.2

[CmdletBinding(DefaultParameterSetName = 'DryRun')]
param(
    [Parameter(Mandatory)]
    [ValidateSet(
        'octopus',
        'netbox',
        'netlify',
        'github',
        'vault',
        'azure',
        'mondoo',
        'archestra'
    )]
    [string]$Provider,

    [Parameter(Mandatory)]
    [ValidateSet('dev', 'prd')]
    [string]$Environment,

    [Parameter(Mandatory)]
    [string]$ConfigurationPath,

    [Parameter(Mandatory)]
    [string]$Repository,

    [Parameter(Mandatory)]
    [string]$TeamName,

    [Parameter(Mandatory)]
    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
    [string]$TeamSlug,

    [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
    [string]$BuildkiteOrganisation = 'gurdipdevops',

    [Parameter(Mandatory)]
    [guid]$ClusterId,

    [Parameter(Mandatory)]
    [guid]$QueueId,

    [Parameter(Mandatory)]
    [string]$Queue,

    [string]$ParentNamespace = 'DevOps/opentofu-services',

    [string]$SourceNamespace = 'DevOps',

    [string]$LynxKeyField = 'value',

    [string]$DefaultBranch = 'main',

    [string]$PipelineFile = '.buildkite/pipeline.yml',

    [hashtable]$ProviderCredentials = @{},

    [switch]$SkipProviderCredentials,

    [Parameter(ParameterSetName = 'Apply')]
    [switch]$Apply,

    [Parameter(ParameterSetName = 'DryRun')]
    [switch]$DryRun
)

Set-StrictMode -Version Latest

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------
# Import Vault scripts
# ---------------------------------------------------------

. "$PSScriptRoot/vault/auth.ps1"
. "$PSScriptRoot/vault/namespace.ps1"
. "$PSScriptRoot/vault/secrets-engine.ps1"
. "$PSScriptRoot/vault/policy.ps1"
. "$PSScriptRoot/vault/approle.ps1"
. "$PSScriptRoot/vault/configuration.ps1"
. "$PSScriptRoot/vault/provider-secret.ps1"
. "$PSScriptRoot/vault/revoke.ps1"

# ---------------------------------------------------------
# Import Lynx scripts
# ---------------------------------------------------------

. "$PSScriptRoot/lynx/onboard-lynx.ps1"

# ---------------------------------------------------------
# Import Buildkite scripts
# ---------------------------------------------------------

. "$PSScriptRoot/buildkite/pipeline.ps1"
. "$PSScriptRoot/buildkite/secrets.ps1"

# ---------------------------------------------------------
# Initialise onboarding context
# ---------------------------------------------------------

$ParentNamespace = $ParentNamespace.Trim('/')
$SourceNamespace = $SourceNamespace.Trim('/')

$namespace = "$ParentNamespace/$Provider/$Environment"

$pipelineSlug = "terraform-deploy-$Provider-$Environment"

$policiesDirectory = Join-Path `
    $PSScriptRoot `
    '../policies'

$vaultSession = $null
$pipeline = $null
$buildkiteSecrets = $null

$isDryRun = -not $Apply.IsPresent

$mode = if ($isDryRun) {
    'DRY RUN'
}
else {
    'APPLY'
}

# ---------------------------------------------------------
# Validate onboarding configuration
# ---------------------------------------------------------

if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
    throw "Configuration file not found: $ConfigurationPath"
}

$ConfigurationPath = (
    Resolve-Path -LiteralPath $ConfigurationPath
).Path

if (
    $Environment -eq 'prd' -and
    $DefaultBranch -cne 'main'
) {
    throw 'Production deployments must use main.'
}

# Archestra requires its provider credential schema
# to be added to provider-secret.ps1.

if (
    $Provider -eq 'archestra' -and
    -not $SkipProviderCredentials
) {
    throw (
        'Archestra provider credentials are not yet configured. ' +
        'Update provider-secret.ps1 before provisioning credentials.'
    )
}

try {

    $configuration = Get-Content `
        -LiteralPath $ConfigurationPath `
        -Raw |
        ConvertFrom-Json -AsHashtable

}
catch {
    throw 'Unable to parse onboarding configuration JSON.'
}

if ($configuration.provider -cne $Provider) {
    throw 'Configuration provider does not match the requested provider.'
}

if ($configuration.environment -cne $Environment) {
    throw 'Configuration environment does not match the requested environment.'
}

if ($configuration.vault.namespace -cne $namespace) {
    throw 'Configuration Vault namespace does not match the target namespace.'
}

# ---------------------------------------------------------
# Onboarding summary
# ---------------------------------------------------------

Write-Host ''
Write-Host '================================================='
Write-Host ' OpenTofu Platform Onboarding'
Write-Host '================================================='
Write-Host " Mode:          $mode"
Write-Host " Provider:      $Provider"
Write-Host " Environment:   $Environment"
Write-Host " Namespace:     $namespace"
Write-Host " Pipeline:      $pipelineSlug"
Write-Host " Organisation:  $BuildkiteOrganisation"
Write-Host " Queue:         $Queue"
Write-Host '================================================='
Write-Host ''

try {

    # -----------------------------------------------------
    # 1. Authenticate to Vault
    # -----------------------------------------------------

    Write-Host '[1/10] Authenticating to Vault'

    $vaultSession = Connect-Vault

    # -----------------------------------------------------
    # Dry-run execution plan
    # -----------------------------------------------------

    if ($isDryRun) {

        Write-Host ''
        Write-Host 'The following operations would be performed:'

        Write-Host " - Create namespace: $namespace"
        Write-Host ' - Enable KV v2 secrets engine'
        Write-Host ' - Configure mandatory CAS protection'
        Write-Host ' - Provision deployment and configuration ACLs'
        Write-Host ' - Enable AppRole authentication'
        Write-Host ' - Create deployment and configuration AppRoles'
        Write-Host ' - Initialise environment configuration'
        Write-Host ' - Provision Lynx state backend'

        if (-not $SkipProviderCredentials) {
            Write-Host ' - Provision provider credentials'
        }

        Write-Host " - Create Buildkite pipeline: $pipelineSlug"

        $names = Get-BuildkiteAppRoleSecretNames `
            -Provider $Provider `
            -Environment $Environment

        Write-Host " - Publish secret: $($names.RoleIdKey)"
        Write-Host " - Publish secret: $($names.SecretIdKey)"

        Write-Host ''
        Write-Host 'Dry run completed. No provisioning changes made.'

        return
    }

    # -----------------------------------------------------
    # 2. Provision Vault namespace
    # -----------------------------------------------------

    Write-Host ''
    Write-Host '[2/10] Provisioning Vault namespace'

    New-VaultNamespace `
        -Session $vaultSession `
        -Namespace $namespace

    # -----------------------------------------------------
    # 3. Enable KV v2 secrets engine
    # -----------------------------------------------------

    Write-Host ''
    Write-Host '[3/10] Provisioning Vault secrets engine'

    Initialize-VaultSecretsEngine `
        -Session $vaultSession `
        -Namespace $namespace `
        -MountPath 'kv' `
        -MaxVersions 10

    # -----------------------------------------------------
    # 4. Configure Vault ACL policies
    # -----------------------------------------------------

    Write-Host ''
    Write-Host '[4/10] Provisioning Vault ACL policies'

    Initialize-VaultServicePolicies `
        -Session $vaultSession `
        -Namespace $namespace `
        -Provider $Provider `
        -PoliciesDirectory $policiesDirectory

    # -----------------------------------------------------
    # 5. Configure Vault AppRoles
    # -----------------------------------------------------

    Write-Host ''
    Write-Host '[5/10] Provisioning Vault AppRoles'

    Initialize-VaultServiceAppRoles `
        -Session $vaultSession `
        -Namespace $namespace

    # -----------------------------------------------------
    # 6. Initialise non-sensitive environment configuration
    # -----------------------------------------------------

    Write-Host ''
    Write-Host '[6/10] Initialising environment configuration'

    Initialize-VaultConfiguration `
        -Session $vaultSession `
        -Namespace $namespace `
        -Provider $Provider `
        -Environment $Environment `
        -ConfigurationPath $ConfigurationPath `
        -MountPath 'kv'

    # -----------------------------------------------------
    # 7. Provision Lynx backend
    # -----------------------------------------------------

    Write-Host ''
    Write-Host '[7/10] Provisioning Lynx state backend'

    Initialize-LynxBackend `
        -Session $vaultSession `
        -Provider $Provider `
        -Environment $Environment `
        -TeamName $TeamName `
        -TeamSlug $TeamSlug `
        -ParentNamespace $ParentNamespace `
        -SourceNamespace $SourceNamespace `
        -LynxKeyField $LynxKeyField

    # -----------------------------------------------------
    # 8. Provision provider credentials
    # -----------------------------------------------------

    Write-Host ''
    Write-Host '[8/10] Provisioning provider credentials'

    if ($SkipProviderCredentials) {

        Write-Warning (
            'Provider credential provisioning skipped. ' +
            'Credentials must be provisioned before deployment.'
        )

    }
    else {

        Initialize-VaultProviderSecret `
            -Session $vaultSession `
            -Namespace $namespace `
            -Provider $Provider `
            -MountPath 'kv' `
            -Credentials $ProviderCredentials
    }

    # -----------------------------------------------------
    # 9. Provision Buildkite deployment pipeline
    # -----------------------------------------------------

    Write-Host ''
    Write-Host '[9/10] Provisioning Buildkite pipeline'

    $pipeline = Initialize-BuildkitePipeline `
        -Session $vaultSession `
        -Provider $Provider `
        -Environment $Environment `
        -Organisation $BuildkiteOrganisation `
        -Repository $Repository `
        -ClusterId $ClusterId `
        -Queue $Queue `
        -ParentNamespace $ParentNamespace `
        -SourceNamespace $SourceNamespace `
        -DefaultBranch $DefaultBranch `
        -PipelineFile $PipelineFile

    if ($null -eq $pipeline) {
        throw 'Buildkite pipeline provisioning returned no metadata.'
    }

    # -----------------------------------------------------
    # 10. Publish independent Buildkite AppRole secrets
    # -----------------------------------------------------

    Write-Host ''
    Write-Host '[10/10] Publishing Buildkite AppRole secrets'

    $buildkiteSecrets = Publish-BuildkiteAppRoleSecret `
        -Session $vaultSession `
        -Provider $Provider `
        -Environment $Environment `
        -Organisation $BuildkiteOrganisation `
        -ClusterId $ClusterId `
        -QueueId $QueueId `
        -PipelineSlug $pipeline.PipelineSlug `
        -ParentNamespace $ParentNamespace `
        -SourceNamespace $SourceNamespace `
        -Branch $DefaultBranch

    if ($null -eq $buildkiteSecrets) {
        throw 'Buildkite secret provisioning returned no metadata.'
    }

    # -----------------------------------------------------
    # Completion summary
    # -----------------------------------------------------

    Write-Host ''
    Write-Host '================================================='
    Write-Host ' ONBOARDING COMPLETED'
    Write-Host '================================================='
    Write-Host " Provider:       $Provider"
    Write-Host " Environment:    $Environment"
    Write-Host " Namespace:      $namespace"
    Write-Host " Pipeline:       $($pipeline.PipelineSlug)"
    Write-Host " Role ID key:    $($buildkiteSecrets.RoleIdKey)"
    Write-Host " SecretID key:   $($buildkiteSecrets.SecretIdKey)"
    Write-Host '================================================='
    Write-Host ''

    if ($SkipProviderCredentials) {
        Write-Warning 'Provider credentials still require provisioning.'
    }

    Write-Host (
        'Verify deployment authentication before enabling ' +
        'automatic deployment triggers.'
    )

}
catch {

    Write-Host ''
    Write-Warning 'Platform onboarding failed.'

    Write-Warning (
        'Previously completed provisioning operations have ' +
        'been retained. Review the failed operation before retrying.'
    )

    throw

}
finally {

    # -----------------------------------------------------
    # Revoke temporary onboarding Vault session
    # -----------------------------------------------------

    Disconnect-Vault -Session $vaultSession

    $vaultSession = $null
    $pipeline = $null
    $buildkiteSecrets = $null
}
