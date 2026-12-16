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

try {
    Write-Host 'Starting provider selection pipeline generator.'

    . "$PSScriptRoot/pipeline-common.ps1"
    . "$PSScriptRoot/../providers/registry.ps1"

    if (-not $DryRun) {
        Assert-OnboardingBuild
    }

    # The provider has not been selected yet. Record the configuration
    # commit here, then discover the available provider definitions.
    $checkoutArguments = @{
        DestinationPath = $ConfigurationRoot
    }

    if (-not $DryRun) {
        $checkoutArguments.RecordCommit = $true
    }

    & "$PSScriptRoot/checkout-configuration.ps1" @checkoutArguments

    $providers = @(
        Get-ProviderDefinitions -ConfigurationRoot $ConfigurationRoot
    )

    if ($providers.Count -eq 0) {
        throw 'No provider definitions were found.'
    }

    Write-Host "Discovered $($providers.Count) providers."

    $providerOptions = @(
    foreach ($definition in $providers) {
        [ordered]@{
            label = $definition.displayName
            value = $definition.provider
        }
    }
    )

    $pipeline = [ordered]@{
        steps = @(
            [ordered]@{
                block = ':clipboard: Select provider'
                key = 'select-provider'
                depends_on = @('generate-onboarding-pipeline')
                fields = @(
                    [ordered]@{
                        select = 'Provider'
                        key = 'provider'
                        required = $true
                        options = $providerOptions
                    }
                )
            }

            [ordered]@{
                label = ':pipeline: Generate environment selection'
                key = 'generate-environment-pipeline'
                branches = 'main'
                depends_on = @('select-provider')
                agents = @{
                    queue = $Queue
                }
                command = "pwsh -NoProfile -NonInteractive -File scripts/ci/generate-environment-pipeline.ps1 -Queue $Queue"
            }
        )
    }

    if ($DryRun) {
        ConvertTo-Json -InputObject $pipeline -Depth 30
        return
    }

    Publish-OnboardingPipeline -Pipeline $pipeline

    Write-Host 'Onboarding provider selection pipeline uploaded.'
}
catch {
    Write-Host 'Provider selection pipeline generation failed.'
    Write-Host $_.ScriptStackTrace
    throw
}
