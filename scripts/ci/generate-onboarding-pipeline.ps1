#requires -Version 7.4

[CmdletBinding()]
param(
    [string]$ConfigurationRoot = (
        Join-Path $PSScriptRoot '../../.runtime/environment-config'
    ),

    [string]$Queue = 'OpenTofu',

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/pipeline-common.ps1"
. "$PSScriptRoot/../provider/registry.ps1"

if (-not $DryRun) {
    Assert-OnboardingBuild
}

if (Test-Path -LiteralPath $ConfigurationRoot) {
    throw "Configuration checkout already exists: $ConfigurationRoot"
}

$checkoutParameters = @{
    DestinationPath = $ConfigurationRoot
}

if (-not $DryRun) {
    $checkoutParameters.RecordCommit = $true
}

& "$PSScriptRoot/checkout-configuration.ps1" @checkoutParameters

$providers = @(
    Get-ProviderDefinitionList -ConfigurationRoot $ConfigurationRoot
)

$options = @(
    foreach ($provider in $providers) {
        @{
            label = $provider.displayName
            value = $provider.provider
        }
    }
)

$pipeline = @{
    steps = @(
        @{
            block      = 'Select provider'
            key        = 'select-provider'
            depends_on = 'generate-onboarding-pipeline'

            fields     = @(
                @{
                    select   = 'Provider'
                    key      = 'provider'
                    required = $true
                    options  = $options
                }
            )
        }

        @{
            label      = ':pipeline: Generate environment selection'
            key        = 'generate-environment-pipeline'
            depends_on = 'select-provider'

            agents     = @{
                queue = $Queue
            }

            command    = 'pwsh -NoProfile -NonInteractive -File scripts/ci/generate-environment-pipeline.ps1'
        }
    )
}

if ($DryRun) {
    ConvertTo-Json -InputObject $pipeline -Depth 30
}
else {
    Publish-OnboardingPipeline -Pipeline $pipeline
}