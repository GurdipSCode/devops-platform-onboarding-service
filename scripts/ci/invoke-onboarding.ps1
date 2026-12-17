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

. "$PSScriptRoot/pipeline-common.ps1"
. "$PSScriptRoot/../providers/registry.ps1"

Assert-OnboardingBuild

# Read the selected provider, environment and pinned configuration commit.
$provider = Get-OnboardingMetadata -Key 'provider'
$environment = Get-OnboardingMetadata -Key 'environment'
$commit = Get-OnboardingMetadata -Key 'environment-config-commit'

Write-Host "Provider: $provider"
Write-Host "Environment: $environment"
Write-Host "Configuration commit: $commit"

if ($provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$') {
    throw 'Invalid provider selected for onboarding.'
}

if ($environment -cnotin @('dev', 'prd')) {
    throw 'Invalid environment selected for onboarding.'
}

$commitPattern = '^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$'

if ($commit -cnotmatch $commitPattern) {
    throw 'Invalid recorded configuration commit.'
}

$commit = $commit.ToLowerInvariant()

$ConfigurationRoot = [System.IO.Path]::GetFullPath($ConfigurationRoot)

if (-not (Test-Path -LiteralPath $ConfigurationRoot -PathType Container)) {
    throw 'Configuration checkout is missing.'
}

# Verify that this step uses the exact commit selected by the generator.
$gitName = if ($IsWindows) { 'git.exe' } else { 'git' }
$gitCommand = Get-Command $gitName -CommandType Application |
        Select-Object -First 1

$gitOutput = @(
    & $gitCommand.Source -C $ConfigurationRoot --no-pager rev-parse --verify 'HEAD^{commit}'
)
$gitExitCode = $LASTEXITCODE

if ($gitExitCode -ne 0) {
    throw "Unable to verify the configuration checkout (Git exit code $gitExitCode)."
}

$actualCommits = @(
$gitOutput |
        ForEach-Object { ([string]$_).Trim() } |
        Where-Object { $_ -cmatch $commitPattern } |
        ForEach-Object { $_.ToLowerInvariant() } |
        Select-Object -Unique
)

if ($actualCommits.Count -ne 1 -or $actualCommits[0] -cne $commit) {
    throw 'Configuration checkout commit does not match the recorded commit.'
}

# Resolve the selected provider from the validated provider registry.
$definition = Get-ProviderDefinition -ConfigurationRoot $ConfigurationRoot -Provider $provider

if ($environment -cnotin $definition.environments) {
    throw 'Selected environment is not supported by this provider.'
}

$configurationPath = Join-Path $ConfigurationRoot "environments/$provider/$environment.json"
$definitionPath = Join-Path $ConfigurationRoot "providers/$provider.json"

foreach ($requiredPath in @($configurationPath, $definitionPath)) {
    if (-not (Test-Path -LiteralPath $requiredPath -PathType Leaf)) {
        throw "Required onboarding file is missing: $requiredPath"
    }
}

# Pass the known provisioning arguments to the existing onboarding service.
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

# Bind the dry run and apply to the same provider, environment, build
# revision and configuration files.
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
        [System.Security.Cryptography.SHA256]::HashData(
                [System.Text.Encoding]::UTF8.GetBytes($inputJson)
        )
)

$onboardingScript = Join-Path $PSScriptRoot '../onboard.ps1'

if (-not (Test-Path -LiteralPath $onboardingScript -PathType Leaf)) {
    throw 'The onboarding service script is missing.'
}

# Display and publish only non-sensitive identifiers from the validated plan.
function Show-OnboardingSummary {
    [CmdletBinding()]
    param(
        [string]$Provider,
        [string]$Environment,
        [string]$Commit,
        [string]$Queue,
        [object[]]$PlanOutput
    )

    $summary = [ordered]@{
        'Provider'             = $provider
        'Environment'          = $environment.ToUpperInvariant()
        'Agent queue'          = $Queue
        'Configuration commit' = $commit
    }

    $plan = $PlanOutput |
            Where-Object {
                $null -ne $_ -and $_.PSObject.Properties['Namespace'] -and
                        $_.PSObject.Properties['PipelineSlug']
            } |
            Select-Object -Last 1

    if ($null -ne $plan) {
        $fieldMap = [ordered]@{
            'Namespace'          = 'Vault namespace'
            'PipelineSlug'       = 'Deployment pipeline'
            'ConfigurationPath'  = 'Configuration secret path'
            'BackendPath'        = 'Backend secret path'
            'MappingsPath'       = 'Mappings secret path'
            'ProviderSecretPath' = 'Provider credentials path'
        }

        foreach ($property in $fieldMap.Keys) {
            $entry = $plan.PSObject.Properties[$property]

            if ($null -ne $entry) {
                $value = [string]$entry.Value

                # Only expected identifiers and paths are included in logs.
                if ($value -cmatch '^[a-zA-Z0-9._/-]+$') {
                    $summary[$fieldMap[$property]] = $value
                }
            }
        }
    }
    else {
        Write-Warning 'Dry run did not return the expected naming summary.'
    }

    Write-Host ''
    Write-Host '============================================================'
    Write-Host '              ONBOARDING DRY-RUN SUMMARY'
    Write-Host '============================================================'

    foreach ($label in $summary.Keys) {
        Write-Host ('{0,-26} : {1}' -f $label, $summary[$label])
    }

    Write-Host '------------------------------------------------------------'
    Write-Host 'Status: PASSED - awaiting manual approval'
    Write-Host 'No infrastructure changes made during the dry run.'
    Write-Host 'Live provisioning APIs have not been exercised.'
    Write-Host '============================================================'

    # Build-level annotation for the approval reviewer. Never include secrets.
    $markdown = @(
        '### Onboarding dry run passed'
        ''
        '| Setting | Value |'
        '| --- | --- |'
    foreach ($label in $summary.Keys) {
        '| {0} | {1} |' -f $label, $summary[$label]
    }
        ''
        '**Awaiting manual approval.** No infrastructure changes were made.'
        ''
        'The dry run validated inputs; it did not exercise live provisioning APIs.'
    ) -join [Environment]::NewLine

    try {
        $markdown | & buildkite-agent annotate --style success --context onboarding-dry-run --scope build

        if ($LASTEXITCODE -ne 0) {
            Write-Warning 'Unable to publish onboarding annotation. The console summary is available.'
        }
    }
    catch {
        Write-Warning 'Unable to publish onboarding annotation. The console summary is available.'
    }

    Write-Host 'Onboarding dry run completed.'
}

if ($Apply) {
    # Refuse to apply if any approved input changed after the dry run.
    $approvedHash = Get-OnboardingMetadata -Key 'onboarding-input-hash'

    if ($approvedHash -cne $hash) {
        throw 'Approved onboarding inputs changed. Run a new dry run.'
    }

    Write-Host "Applying onboarding for $provider/$environment"

    & $onboardingScript @arguments -Apply

    if (-not $?) {
        throw 'Onboarding apply failed.'
    }

    Write-Host 'Onboarding apply completed.'
}
else {
    Write-Host "Running onboarding dry run for $provider/$environment"

    $planOutput = @(& $onboardingScript @arguments -DryRun)

    if (-not $?) {
        throw 'Onboarding dry run failed.'
    }

    # Only record the input hash once the dry run succeeds.
    & buildkite-agent meta-data set onboarding-input-hash $hash

    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to record the onboarding input hash.'
    }
    Show-OnboardingSummary -Provider $provider -Environment $environment -Commit $commit -Queue $arguments.Queue -PlanOutput $planOutput
}
