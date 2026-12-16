#requires -Version 7.4

[CmdletBinding()]
param(
    [string]$ConfigurationRoot = (
        Join-Path $PSScriptRoot '../../.runtime/environment-config'
    ),

    [string]$Queue = 'OpenTofu'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/pipeline-common.ps1"
. "$PSScriptRoot/../provider/registry.ps1"

Assert-OnboardingBuild

$provider = Get-OnboardingMetadatum -Key 'provider'

if ($provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$') {
    throw "Invalid provider: $provider"
}

if (Test-Path -LiteralPath $ConfigurationRoot) {
    throw "Configuration checkout already exists: $ConfigurationRoot"
}

& "$PSScriptRoot/checkout-configuration.ps1" `
    -DestinationPath $ConfigurationRoot `
    -UseRecordedCommit

$environments = @(
    Get-ProviderEnvironmentList `
        -ConfigurationRoot $ConfigurationRoot `
        -Provider $provider
)

$options = @(
    foreach ($environment in $environments) {

        $label = switch ($environment) {
            'dev' { 'Development' }
            'prd' { 'Production' }
            default { $environment }
        }

        @{
            label = $label
            value = $environment
        }
    }
)

$vaultSecrets = @{
    VAULT_APPROLE_ROLE_ID   = 'devops_terraform_services_onboarding_roleid'
    VAULT_APPROLE_SECRET_ID = 'devops_terraform_services_onboarding_secretid'
}

$vaultEnvironment = @{
    VAULT_ADDR      = 'http://vaultdev.gssira.com:8200'
    VAULT_NAMESPACE = 'DevOps'
}

$planScript = @'
$ErrorActionPreference = 'Stop'

& ./scripts/ci/checkout-configuration.ps1 -UseRecordedCommit

& ./scripts/ci/invoke-onboarding.ps1 `
    -ConfigurationRoot '.runtime/environment-config' `
    -DryRun
'@

$applyScript = @'
$ErrorActionPreference = 'Stop'

& ./scripts/ci/checkout-configuration.ps1 -UseRecordedCommit

& ./scripts/ci/invoke-onboarding.ps1 `
    -ConfigurationRoot '.runtime/environment-config' `
    -Apply
'@

$planCommand = [Convert]::ToBase64String(
    [System.Text.Encoding]::Unicode.GetBytes($planScript)
)

$applyCommand = [Convert]::ToBase64String(
    [System.Text.Encoding]::Unicode.GetBytes($applyScript)
)

$pipeline = @{
    steps = @(
        @{
            block      = "Select environment for $provider"
            key        = 'select-environment'
            depends_on = 'generate-environment-pipeline'

            fields     = @(
                @{
                    select   = 'Environment'
                    key      = 'environment'
                    required = $true
                    options  = $options
                }
            )
        }

        @{
            label      = ":mag: Plan onboarding - $provider"
            key        = 'onboarding-plan'
            depends_on = 'select-environment'

            agents     = @{
                queue = $Queue
            }

            env        = $vaultEnvironment
            secrets    = $vaultSecrets

            command    = "pwsh -NoProfile -NonInteractive -EncodedCommand $planCommand"
        }

        @{
            block      = "Approve onboarding - $provider"
            key        = 'approve-onboarding'
            depends_on = 'onboarding-plan'
            prompt     = 'Review the onboarding plan before approving.'
        }

        @{
            label             = ":rocket: Apply onboarding - $provider"
            key               = 'onboarding-apply'
            depends_on        = 'approve-onboarding'

            agents            = @{
                queue = $Queue
            }

            env               = $vaultEnvironment
            secrets           = $vaultSecrets

            concurrency       = 1
            concurrency_group = 'platform-onboarding-service'

            command           = "pwsh -NoProfile -NonInteractive -EncodedCommand $applyCommand"
        }
    )
}

Publish-OnboardingPipeline -Pipeline $pipeline