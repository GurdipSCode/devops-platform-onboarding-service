#requires -Version 7.4
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSReviewUnusedParameter', 'DryRun',
    Justification = 'DryRun only selects the default parameter set.'
)]
[CmdletBinding(DefaultParameterSetName = 'DryRun')]
param(
    [string]$ConfigurationRoot = (Join-Path $PSScriptRoot '../../.runtime/environment-config'),

    [Parameter(ParameterSetName = 'Apply', Mandatory)]
    [switch]$Apply,

    [Parameter(ParameterSetName = 'DryRun')]
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/pipeline-common.ps1"
. "$PSScriptRoot/../providers/registry.ps1"
Assert-OnboardingBuild
$provider = Get-OnboardingMetadatum -Key provider
$environment = Get-OnboardingMetadatum -Key environment
$definition = Get-ProviderDefinition -ConfigurationRoot $ConfigurationRoot -Provider $provider
if ($environment -cnotin $definition.environments) { throw 'Invalid environment.' }
$commit = Get-OnboardingMetadatum -Key environment-config-commit
$actual = (& git -C $ConfigurationRoot rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0 -or $actual -cne $commit) { throw 'Configuration commit mismatch.' }
$path = Join-Path $ConfigurationRoot "environments/$provider/$environment.json"
$arguments = @{
    Provider                = $provider
    Environment             = $environment
    ConfigurationPath       = $path
    ConfigurationRoot       = $ConfigurationRoot
    Repository              = $definition.repository
    TeamName                = 'DevOps'
    TeamSlug                = 'devops'
    BuildkiteOrganisation   = 'gurdipdevops'
    ClusterId               = 'e121d8c9-e133-4f47-a97a-c13aa3cff90c'
    QueueId                 = 'b201ebe9-f4a6-4065-b5a5-aa2e23f515ed'
    Queue                   = 'OpenTofu'
    SkipProviderCredentials = $true
}
$definitionPath = Join-Path $ConfigurationRoot "providers/$provider.json"
$approvedInputs = [ordered]@{
    provider    = $provider
    environment = $environment
    commit      = $commit
    build       = $env:BUILDKITE_COMMIT
    config      = (Get-FileHash -LiteralPath $path).Hash
    definition  = (Get-FileHash -LiteralPath $definitionPath).Hash
}
$inputJson = ConvertTo-Json -Compress -InputObject $approvedInputs
$inputBytes = [Text.Encoding]::UTF8.GetBytes($inputJson)
$hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($inputBytes))
if ($Apply) {
    if ((Get-OnboardingMetadatum -Key onboarding-input-hash) -cne $hash) { throw 'Approved inputs changed.' }
    & "$PSScriptRoot/../onboard.ps1" @arguments -Apply
}
else {
    & "$PSScriptRoot/../onboard.ps1" @arguments -DryRun
    & buildkite-agent meta-data set onboarding-input-hash $hash
    if ($LASTEXITCODE -ne 0) { throw 'Cannot record plan hash.' }
}
