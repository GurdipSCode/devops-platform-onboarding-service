#requires -Version 7.2

[CmdletBinding(DefaultParameterSetName = 'DryRun')]
param(
    [Parameter(ParameterSetName = 'DryRun')]
    [switch]$DryRun,

    [Parameter(ParameterSetName = 'Apply')]
    [switch]$Apply,

    [string]$ConfigurationRoot = $env:CONFIGURATION_ROOT
)

Set-StrictMode -Version Latest

$ErrorActionPreference = 'Stop'

# =========================================================
# Validate Buildkite execution context
# =========================================================

if ($env:BUILDKITE -ne 'true') {
    throw 'This script must run within Buildkite.'
}

if ($env:BUILDKITE_BRANCH -cne 'main') {
    throw 'Onboarding is permitted only on the main branch.'
}

if (
    -not [string]::IsNullOrWhiteSpace(
        $env:BUILDKITE_PULL_REQUEST
    ) -and
    $env:BUILDKITE_PULL_REQUEST -ne 'false'
) {
    throw 'Onboarding is not permitted in pull request builds.'
}

if (-not (Get-Command buildkite-agent -ErrorAction SilentlyContinue)) {
    throw 'Buildkite agent CLI is not available.'
}

# =========================================================
# Resolve repository paths
# =========================================================

$repositoryRoot = (
    Resolve-Path (Join-Path $PSScriptRoot '../..')
).Path

$onboardingScript = Join-Path `
    $repositoryRoot `
    'scripts/onboard.ps1'

if (-not (Test-Path -LiteralPath $onboardingScript -PathType Leaf)) {
    throw 'Onboarding orchestrator could not be located.'
}

if ([string]::IsNullOrWhiteSpace($ConfigurationRoot)) {
    $ConfigurationRoot = $repositoryRoot
}

if (-not (Test-Path -LiteralPath $ConfigurationRoot -PathType Container)) {
    throw 'Environment configuration directory does not exist.'
}

$ConfigurationRoot = (
    Resolve-Path -LiteralPath $ConfigurationRoot
).Path

# =========================================================
# Buildkite metadata helper
# =========================================================

function Get-BuildkiteMetadata {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Key
    )

    $result = & buildkite-agent meta-data get $Key

    if ($LASTEXITCODE -ne 0) {
        throw "Unable to retrieve Buildkite metadata: $Key"
    }

    $value = ($result -join "`n").Trim()

    if ([string]::IsNullOrWhiteSpace($value)) {
        throw "Required Buildkite metadata is empty: $Key"
    }

    if ($value -match '[\r\n]') {
        throw "Unexpected multiline metadata value: $Key"
    }

    return $value
}

# =========================================================
# Retrieve onboarding parameters
# =========================================================

Write-Host 'Retrieving Buildkite onboarding parameters.'

$provider = Get-BuildkiteMetadata -Key 'provider'

$environment = Get-BuildkiteMetadata -Key 'environment'

$repository = Get-BuildkiteMetadata -Key 'repository'

$configurationPath = Get-BuildkiteMetadata `
    -Key 'configuration-path'

$teamName = Get-BuildkiteMetadata -Key 'team-name'

$teamSlug = Get-BuildkiteMetadata -Key 'team-slug'

$organisation = Get-BuildkiteMetadata `
    -Key 'buildkite-organisation'

$clusterIdValue = Get-BuildkiteMetadata -Key 'cluster-id'

$queueIdValue = Get-BuildkiteMetadata -Key 'queue-id'

$queue = Get-BuildkiteMetadata -Key 'queue'

# =========================================================
# Validate provider and environment
# =========================================================

$supportedProviders = @(
    'octopus'
    'netbox'
    'netlify'
    'github'
    'vault'
    'azure'
    'mondoo'
)

if ($provider -cnotin $supportedProviders) {
    throw "Unsupported provider: $provider"
}

if ($environment -cnotin @('dev', 'prd')) {
    throw "Unsupported environment: $environment"
}

# =========================================================
# Validate repository URL
# =========================================================

if (
    $repository -notmatch
    '^git@github\.com:[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+\.git$'
) {
    throw 'Repository must be a valid GitHub SSH repository URL.'
}

# Restrict onboarding to the expected deployment repository.

$expectedRepository = (
    "git@github.com:GurdipSCode/" +
    "terraform-deploy-$provider.git"
)

if ($repository -ine $expectedRepository) {
    throw 'Repository does not match the expected deployment repository.'
}

# =========================================================
# Validate Lynx configuration
# =========================================================

if ($teamName -notmatch '^[a-zA-Z0-9 _-]{1,100}$') {
    throw 'Invalid Lynx team name.'
}

if ($teamSlug -notmatch '^[a-z0-9][a-z0-9-]*$') {
    throw 'Invalid Lynx team slug.'
}

# =========================================================
# Validate Buildkite configuration
# =========================================================

if ($organisation -cne 'gurdipdevops') {
    throw 'Unexpected Buildkite organisation.'
}

if ($queue -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]*$') {
    throw 'Invalid Buildkite queue name.'
}

$clusterId = [guid]::Empty
$queueId = [guid]::Empty

if (
    -not [guid]::TryParse(
        $clusterIdValue,
        [ref]$clusterId
    ) -or
    $clusterId -eq [guid]::Empty
) {
    throw 'Invalid Buildkite cluster ID.'
}

if (
    -not [guid]::TryParse(
        $queueIdValue,
        [ref]$queueId
    ) -or
    $queueId -eq [guid]::Empty
) {
    throw 'Invalid Buildkite queue ID.'
}

# =========================================================
# Validate configuration file path
# =========================================================

if ([IO.Path]::IsPathRooted($configurationPath)) {
    throw 'Configuration path must be relative.'
}

$configurationPath = $configurationPath.Replace('\', '/')

$expectedConfigurationPath = (
    "environments/$provider/$environment.json"
)

if ($configurationPath -cne $expectedConfigurationPath) {
    throw 'Configuration path does not match the selected service.'
}

$resolvedConfigurationPath = Join-Path `
    $ConfigurationRoot `
    $configurationPath

if (
    -not (Test-Path `
        -LiteralPath $resolvedConfigurationPath `
        -PathType Leaf)
) {
    throw "Environment configuration file not found: $configurationPath"
}

$resolvedConfigurationPath = (
    Resolve-Path -LiteralPath $resolvedConfigurationPath
).Path

# Prevent configuration paths from escaping the
# configured repository directory.

$relativePath = [IO.Path]::GetRelativePath(
    $ConfigurationRoot,
    $resolvedConfigurationPath
)

if (
    [IO.Path]::IsPathRooted($relativePath) -or
    $relativePath -eq '..' -or
    $relativePath -match '^\.\.[\\/]'
) {
    throw 'Configuration path is outside the configuration root.'
}

# =========================================================
# Validate configuration contents
# =========================================================

try {

    $configuration = Get-Content `
        -LiteralPath $resolvedConfigurationPath `
        -Raw |
        ConvertFrom-Json -AsHashtable

}
catch {
    throw 'Unable to parse environment configuration JSON.'
}

$expectedNamespace = (
    "DevOps/opentofu-services/$provider/$environment"
)

if ($configuration.provider -cne $provider) {
    throw 'Configuration provider mismatch.'
}

if ($configuration.environment -cne $environment) {
    throw 'Configuration environment mismatch.'
}

if ($configuration.vault.namespace -cne $expectedNamespace) {
    throw 'Configuration Vault namespace mismatch.'
}

# =========================================================
# Validate Vault bootstrap configuration
# =========================================================

$requiredVariables = @(
    'VAULT_ADDR'
    'VAULT_NAMESPACE'
    'VAULT_APPROLE_ROLE_ID'
    'VAULT_APPROLE_SECRET_ID'
)

foreach ($name in $requiredVariables) {

    $value = [Environment]::GetEnvironmentVariable(
        $name,
        [EnvironmentVariableTarget]::Process
    )

    if ([string]::IsNullOrWhiteSpace($value)) {
        throw "Required Vault bootstrap variable missing: $name"
    }

    $value = $null
}

if ($env:VAULT_NAMESPACE.Trim('/') -cne 'DevOps') {
    throw 'Onboarding must authenticate to the DevOps namespace.'
}

# =========================================================
# Build onboarding arguments
# =========================================================

$arguments = @{
    Provider              = $provider
    Environment           = $environment
    ConfigurationPath     = $resolvedConfigurationPath
    Repository            = $repository
    TeamName              = $teamName
    TeamSlug              = $teamSlug
    BuildkiteOrganisation = $organisation
    ClusterId             = $clusterId
    QueueId               = $queueId
    Queue                 = $queue

    ParentNamespace       = 'DevOps/opentofu-services'
    SourceNamespace       = 'DevOps'
    LynxKeyField          = 'value'
    DefaultBranch         = 'main'
    PipelineFile          = '.buildkite/pipeline.yml'

    SkipProviderCredentials = $true
}

# =========================================================
# Select execution mode
# =========================================================

if ($Apply.IsPresent) {
    $arguments.Apply = $true
    $mode = 'APPLY'
}
else {
    $arguments.DryRun = $true
    $mode = 'DRY RUN'
}

# =========================================================
# Bind approval to onboarding inputs
# =========================================================

$configurationHash = (
    Get-FileHash `
        -LiteralPath $resolvedConfigurationPath `
        -Algorithm SHA256
).Hash

$approvalContext = [ordered]@{
    provider           = $provider
    environment        = $environment
    repository         = $repository
    configuration_path = $configurationPath
    configuration_hash = $configurationHash
    team_name          = $teamName
    team_slug          = $teamSlug
    organisation       = $organisation
    cluster_id         = $clusterId.ToString()
    queue_id           = $queueId.ToString()
    queue              = $queue
    commit             = $env:BUILDKITE_COMMIT
}

$approvalJson = $approvalContext |
    ConvertTo-Json -Compress

$approvalBytes = [Text.Encoding]::UTF8.GetBytes(
    $approvalJson
)

$approvalHash = [Convert]::ToHexString(
    [Security.Cryptography.SHA256]::HashData(
        $approvalBytes
    )
)

if ($Apply.IsPresent) {

    $approvedHash = Get-BuildkiteMetadata `
        -Key 'onboarding-input-hash'

    if ($approvedHash -cne $approvalHash) {
        throw (
            'Onboarding inputs have changed since the dry run. ' +
            'A new dry run and approval are required.'
        )
    }
}

# =========================================================
# Execute onboarding
# =========================================================

Write-Host ''
Write-Host '=============================================='
Write-Host ' Buildkite Platform Onboarding'
Write-Host '=============================================='
Write-Host " Mode:        $mode"
Write-Host " Provider:    $provider"
Write-Host " Environment: $environment"
Write-Host " Repository:  $repository"
Write-Host " Namespace:   $expectedNamespace"
Write-Host " Queue:       $queue"
Write-Host '=============================================='
Write-Host ''

try {

    & $onboardingScript @arguments

    # Record the validated inputs only after a
    # successful dry run.

    if (-not $Apply.IsPresent) {

        & buildkite-agent meta-data set `
            'onboarding-input-hash' `
            $approvalHash

        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to record onboarding input hash.'
        }
    }

    Write-Host ''
    Write-Host "Onboarding $mode completed successfully."

    if ($Apply.IsPresent) {

        Write-Warning (
            'Provider credentials must be provisioned ' +
            'separately in Vault before deployment.'
        )
    }

}
catch {

    Write-Warning "Onboarding $mode failed."

    throw

}
finally {

    # Ensure bootstrap credentials are removed even
    # if the onboarding orchestrator fails.

    foreach ($name in @(
        'VAULT_APPROLE_ROLE_ID'
        'VAULT_APPROLE_SECRET_ID'
        'VAULT_APPROLE_CREDENTIAL'
    )) {

        Remove-Item `
            -Path "Env:$name" `
            -ErrorAction SilentlyContinue
    }

    $arguments.Clear()
}
