#requires -Version 7.4

[CmdletBinding()]
param(
    [string]$ConfigurationRoot = (
Join-Path $PSScriptRoot '../../.runtime/environment-config'
),

    [ValidatePattern('^[a-zA-Z0-9_-]+$')]
    [string]$Queue = 'OpenTofu',

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/pipeline-common.ps1"
. "$PSScriptRoot/../providers/registry.ps1"

# =========================================================
# Validate execution environment
# =========================================================

if (-not $DryRun) {
    Assert-OnboardingBuild
}

# =========================================================
# Checkout central configuration repository
# =========================================================

$checkoutArguments = @{
    DestinationPath = $ConfigurationRoot
}

if (-not $DryRun) {
    $checkoutArguments.RecordCommit = $true
}

& "$PSScriptRoot/checkout-configuration.ps1" @checkoutArguments

# =========================================================
# Discover provider definitions
# =========================================================

$providers = @(
    Get-ProviderDefinitions `
        -ConfigurationRoot $ConfigurationRoot
)

if ($providers.Count -eq 0) {
    throw 'No provider definitions were found.'
}

Write-Host "Discovered $($providers.Count) providers."

# =========================================================
# Generate provider dropdown options
# =========================================================

$providerOptions = @(
foreach ($provider in $providers) {
    [ordered]@{
        label = $provider.displayName
        value = $provider.provider
    }
}
)

# =========================================================
# Generate dynamic Buildkite pipeline
# =========================================================

$pipeline = [ordered]@{
    steps = @(

    # -------------------------------------------------
    # Provider selection
    # -------------------------------------------------

        [ordered]@{
            block = ':clipboard: Select provider'

            key = 'select-provider'

            depends_on = @(
                'generate-onboarding-pipeline'
            )

            fields = @(
                [ordered]@{
                    select = 'Provider'

                    key = 'provider'

                    required = $true

                    options = $providerOptions
                }
            )
        }

    # -------------------------------------------------
    # Generate environment selection
    # -------------------------------------------------

        [ordered]@{
            label = ':pipeline: Generate environment selection'

            key = 'generate-environment-pipeline'

            branches = 'main'

            depends_on = @(
                'select-provider'
            )

            agents = @{
                queue = $Queue
            }

            command = "pwsh -NoProfile -NonInteractive -File scripts/ci/generate-environment-pipeline.ps1 -Queue $Queue"
        }
    )
}

# =========================================================
# Dry-run mode
# =========================================================

if ($DryRun) {
    $pipeline |
            ConvertTo-Json -Depth 30

    return
}

# =========================================================
# Upload generated pipeline
# =========================================================

Publish-OnboardingPipeline `
    -Pipeline $pipeline

Write-Host 'Onboarding provider selection pipeline uploaded.'