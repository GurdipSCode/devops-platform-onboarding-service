#requires -Version 7.4
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSReviewUnusedParameter', 'DryRun',
    Justification = 'DryRun only selects the default parameter set.'
)]
[CmdletBinding(DefaultParameterSetName = 'DryRun')]
param(
    [Parameter(Mandatory)]
    [string]$Provider,

    [Parameter(Mandatory)]
    [ValidateSet('dev', 'prd')]
    [string]$Environment,

    [Parameter(Mandatory)]
    [string]$ConfigurationPath,

    [Parameter(Mandatory)]
    [string]$ConfigurationRoot,

    [Parameter(Mandatory)]
    [string]$Repository,

    [string]$TeamName = 'DevOps',

    [string]$TeamSlug = 'devops',

    [string]$BuildkiteOrganisation = 'gurdipdevops',

    [Parameter(Mandatory)]
    [guid]$ClusterId,

    [Parameter(Mandatory)]
    [guid]$QueueId,

    [string]$Queue = 'OpenTofu',

    [hashtable]$ProviderCredentials = @{},

    [switch]$SkipProviderCredentials,

    [Parameter(ParameterSetName = 'Apply', Mandatory)]
    [switch]$Apply,

    [Parameter(ParameterSetName = 'DryRun')]
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$dependencies = @(
    'common.ps1'
    'providers/registry.ps1'
    'vault/auth.ps1'
    'vault/revoke.ps1'
    'vault/namespace.ps1'
    'vault/secrets-engine.ps1'
    'vault/policy.ps1'
    'vault/approle.ps1'
    'vault/configuration.ps1'
    'vault/provider-secret.ps1'
    'vault/mappings.ps1'
    'lynx/onboard-lynx.ps1'
    'buildkite/pipeline.ps1'
    'buildkite/secrets.ps1'
    'buildkite/configuration-secrets.ps1'
)
foreach ($file in $dependencies) { . (Join-Path $PSScriptRoot $file) }
$definition = Get-ProviderDefinition -ConfigurationRoot $ConfigurationRoot -Provider $Provider
if ($Repository -cne $definition.repository -or
    $ClusterId -eq [guid]::Empty -or
    $QueueId -eq [guid]::Empty) {
    throw 'Invalid provisioning inputs.'
}
$naming = Get-ServiceNaming -Provider $Provider -Environment $Environment
$raw = Get-Content -LiteralPath $ConfigurationPath -Raw
$schemaPath = Join-Path $PSScriptRoot '../schemas/onboarding.schema.json'
if (-not (Test-Json -Json $raw -SchemaFile $schemaPath)) { throw 'Invalid environment schema.' }
$configuration = ConvertFrom-Json -InputObject $raw -AsHashtable
Assert-ProviderConfiguration -Configuration $configuration -Definition $definition -Environment $Environment
if (-not $Apply) {
    $summaryProperties = @(
        'Namespace'
        'PipelineSlug'
        'ConfigurationPath'
        'BackendPath'
        'MappingsPath'
        'ProviderSecretPath'
    )
    $naming | Select-Object -Property $summaryProperties
    return
}
$session = $null
try {
    $session = Connect-Vault
    Initialize-VaultServiceNamespaces -Session $session -Provider $Provider -Environment $Environment
    Initialize-VaultSecretsEngine -Session $session -Namespace $naming.Namespace
    Initialize-VaultServicePolicies -Session $session -Namespace $naming.Namespace -Provider $Provider
    Initialize-VaultServiceAppRoles -Session $session -Namespace $naming.Namespace
    Initialize-VaultConfiguration -Session $session -Namespace $naming.Namespace -Provider $Provider `
        -Environment $Environment -ConfigurationPath $ConfigurationPath -Definition $definition
    Initialize-VaultProviderMappings -Session $session -Namespace $naming.Namespace -Definition $definition
    Initialize-LynxBackend -Session $session -Provider $Provider -Environment $Environment `
        -TeamName $TeamName -TeamSlug $TeamSlug -LynxKeyField value
    if (-not $SkipProviderCredentials) {
        Initialize-VaultProviderSecret -Session $session -Namespace $naming.Namespace -Provider $Provider `
            -Definition $definition -Credentials $ProviderCredentials
    }
    Initialize-BuildkitePipeline -Session $session -Provider $Provider -Environment $Environment `
        -Organisation $BuildkiteOrganisation -Repository $Repository -ClusterId $ClusterId -Queue $Queue
    Publish-BuildkiteAppRoleSecret -Session $session -Provider $Provider -Environment $Environment `
        -Organisation $BuildkiteOrganisation -ClusterId $ClusterId -QueueId $QueueId `
        -PipelineSlug $naming.PipelineSlug
    Publish-BuildkiteConfigurationSecret -Session $session -Provider $Provider -Environment $Environment `
        -Organisation $BuildkiteOrganisation -ClusterId $ClusterId -QueueId $QueueId
}
finally {
    if ($null -ne $session) { Disconnect-Vault -Session $session }
    Clear-PlatformEnvironment -Names @('VAULT_APPROLE_ROLE_ID', 'VAULT_APPROLE_SECRET_ID')
}
