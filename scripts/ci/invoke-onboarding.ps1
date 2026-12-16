#requires -Version 7.4

[CmdletBinding(DefaultParameterSetName = 'DryRun')]
param(
    [string]$ConfigurationRoot = (
Join-Path $PSScriptRoot '../../.runtime/environment-config'
),

    [Parameter(ParameterSetName = 'Apply', Mandatory)]
    [switch]$Apply,

    [Parameter(ParameterSetName = 'DryRun')]
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

# =========================================================
# Load shared functions
# =========================================================

. "$PSScriptRoot/pipeline-common.ps1"
. "$PSScriptRoot/../providers/registry.ps1"

Assert-OnboardingBuild

# =========================================================
# Retrieve onboarding selections
# =========================================================

$provider = Get-OnboardingMetadata -Key 'provider'
$environment = Get-OnboardingMetadata -Key 'environment'
$commit = Get-OnboardingMetadata -Key 'environment-config-commit'

Write-Host "Provider: $provider"
Write-Host "Environment: $environment"
Write-Host "Configuration commit: $commit"

# =========================================================
# Validate inputs
# =========================================================

if ($provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$') {
    throw 'Invalid provider.'
}

if ($environment -cnotin @('dev', 'prd')) {
    throw 'Invalid environment.'
}

$commitPattern = '^(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{64})$'

if ($commit -cnotmatch $commitPattern) {
    throw 'Invalid configuration commit.'
}

$commit = $commit.ToLowerInvariant()

$ConfigurationRoot = [IO.Path]::GetFullPath(
        $ConfigurationRoot
)

if (-not (Test-Path -LiteralPath $ConfigurationRoot -PathType Container)) {
    throw 'Configuration checkout directory not found.'
}

# =========================================================
# Verify configuration commit
# =========================================================

$gitName = if ($IsWindows) { 'git.exe' } else { 'git' }

$gitCommand = Get-Command $gitName -CommandType Application |
        Select-Object -First 1

$gitOutput = @(
    & $gitCommand.Source -C $ConfigurationRoot --no-pager rev-parse --verify 'HEAD^{commit}'
)

if ($LASTEXITCODE -ne 0) {
    throw 'Unable to verify configuration commit.'
}

$actualCommits = @(
$gitOutput |
        ForEach-Object { ([string]$_).Trim() } |
        Where-Object { $_ -cmatch $commitPattern } |
        ForEach-Object { $_.ToLowerInvariant() } |
        Select-Object -Unique
)

if ($actualCommits.Count -ne 1 -or $actualCommits[0] -cne $commit) {
    throw 'Configuration commit mismatch.'
}

# =========================================================
# Load provider definition
# =========================================================

$definition = Get-ProviderDefinition `
    -ConfigurationRoot $ConfigurationRoot `
    -Provider $provider

if ($environment -cnotin $definition.environments) {
    throw "Environment '$environment' is not supported by '$provider'."
}

# =========================================================
# Resolve configuration files
# =========================================================

$configurationPath = Join-Path `
    $ConfigurationRoot `
    "environments/$provider/$environment.json"

$definitionPath = Join-Path `
    $ConfigurationRoot `
    "providers/$provider.json"

foreach ($path in @($configurationPath, $definitionPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Required configuration file not found: $path"
    }
}

# =========================================================
# Onboarding arguments
# =========================================================

$arguments = @{
    Provider                = $provider
    Environment             = $environment
    ConfigurationPath       = $configurationPath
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

# =========================================================
# Generate onboarding input hash
# =========================================================

if ([string]::IsNullOrWhiteSpace($env:BUILDKITE_COMMIT)) {
    throw 'BUILDKITE_COMMIT is required.'
}

$inputJson = ConvertTo-Json -Compress -InputObject ([ordered]@{
    provider    = $provider
    environment = $environment
    commit      = $commit
    build       = $env:BUILDKITE_COMMIT
    config      = (Get-FileHash -LiteralPath $configurationPath -Algorithm SHA256).Hash
    definition  = (Get-FileHash -LiteralPath $definitionPath -Algorithm SHA256).Hash
})

$hash = [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData(
                [Text.Encoding]::UTF8.GetBytes($inputJson)
        )
)

$onboardingScript = Join-Path $PSScriptRoot '../onboard.ps1'

if (-not (Test-Path -LiteralPath $onboardingScript -PathType Leaf)) {
    throw 'onboard.ps1 was not found.'
}

# =========================================================
# Apply
# =========================================================

if ($Apply) {

    $approvedHash = Get-OnboardingMetadata `
        -Key 'onboarding-input-hash'

    if ($approvedHash -cne $hash) {
        throw 'Approved onboarding inputs have changed.'
    }

    Write-Host "Applying onboarding for $provider/$environment"

    & $onboardingScript @arguments -Apply

    if (-not $?) {
        throw 'Onboarding apply failed.'
    }

    Write-Host 'Onboarding apply completed.'
}
else {

    # =====================================================
    # Dry run
    # =====================================================

    Write-Host "Running onboarding dry run for $provider/$environment"

    & $onboardingScript @arguments -DryRun

    if (-not $?) {
        throw 'Onboarding dry run failed.'
    }

    & buildkite-agent meta-data set onboarding-input-hash $hash

    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to record onboarding input hash.'
    }

    Write-Host 'Onboarding dry run completed.'
}