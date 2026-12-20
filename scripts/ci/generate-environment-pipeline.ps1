#requires -Version 7.4

[CmdletBinding()]
param(
    [string]$ConfigurationRoot = (Join-Path $PSScriptRoot '../../.runtime/environment-config'),

    [ValidatePattern('^[A-Za-z0-9_-]+$')]
    [string]$Queue = 'OpenTofu'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/pipeline-common.ps1"
. "$PSScriptRoot/../providers/registry.ps1"

Assert-OnboardingBuild

# Retrieve the provider selected by the earlier Buildkite input step.
$provider = Get-OnboardingMetadata -Key 'provider'

if ($provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$') {
    throw 'Invalid provider selected for onboarding.'
}

# Use the same configuration commit recorded by the provider generator.
& "$PSScriptRoot/checkout-configuration.ps1" -DestinationPath $ConfigurationRoot -UseRecordedCommit

$environments = @(
    Get-ProviderEnvironments -ConfigurationRoot $ConfigurationRoot -Provider $provider
)

if ($environments.Count -eq 0) {
    throw "No environments are configured for provider: $provider"
}

$environmentOptions = @(
    foreach ($environment in $environments) {
        $label = switch -CaseSensitive ($environment) {
            'dev' { 'Development' }
            'prd' { 'Production' }
            default { throw "Unsupported environment: $environment" }
        }

        [ordered]@{
            label = $label
            value = $environment
        }
    }
)

# Encode PowerShell so the Windows Buildkite agent does not interpret
# PowerShell syntax as CMD/batch syntax.
# Use repository-relative paths because plan and apply may run on
# different agents.
$dryRunScript = @'
$ErrorActionPreference = 'Stop'

& './scripts/ci/checkout-configuration.ps1' -DestinationPath '.runtime/environment-config' -UseRecordedCommit

& './scripts/ci/invoke-onboarding.ps1' -ConfigurationRoot '.runtime/environment-config' -DryRun
'@

$applyScript = @'
$ErrorActionPreference = 'Stop'

& './scripts/ci/checkout-configuration.ps1' -DestinationPath '.runtime/environment-config' -UseRecordedCommit

& './scripts/ci/invoke-onboarding.ps1' -ConfigurationRoot '.runtime/environment-config' -Apply
'@

$dryRunEncoded = [Convert]::ToBase64String(
    [System.Text.Encoding]::Unicode.GetBytes($dryRunScript)
)

$applyEncoded = [Convert]::ToBase64String(
    [System.Text.Encoding]::Unicode.GetBytes($applyScript)
)

$vaultEnvironment = [ordered]@{
    VAULT_ADDR      = 'http://vaultdev.gssira.com:8200'
    VAULT_NAMESPACE = 'DevOps'
}

$vaultSecrets = [ordered]@{
    VAULT_APPROLE_ROLE_ID   = 'devops_terraform_services_onboarding_roleid'
    VAULT_APPROLE_SECRET_ID = 'devops_terraform_services_onboarding_secretid'
}

$pipeline = [ordered]@{
    steps = @(
        [ordered]@{
            block = ":clipboard: Select environment for $provider"
            key = 'select-environment'
            depends_on = @('generate-environment-pipeline')
            fields = @(
                [ordered]@{
                    select = 'Environment'
                    key = 'environment'
                    required = $true
                    options = $environmentOptions
                }
            )
        }

        [ordered]@{
            label = ":terraform: Onboarding dry run ($provider)"
            key = 'onboarding-plan'
            branches = 'main'
            depends_on = @('select-environment')
            agents = @{
                queue = $Queue
            }
            env = $vaultEnvironment
            secrets = $vaultSecrets
            command = "pwsh -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand $dryRunEncoded"
        }

        [ordered]@{
            block = ':lock: Approve service onboarding'
            key = 'approve-onboarding'
            depends_on = @('onboarding-plan')
            prompt = 'Review the onboarding dry run before provisioning infrastructure.'
        }

        [ordered]@{
            label = ":rocket: Apply service onboarding ($provider)"
            key = 'onboarding-apply'
            branches = 'main'
            depends_on = @('approve-onboarding')
            agents = @{
                queue = $Queue
            }
            concurrency = 1
            concurrency_group = 'platform-onboarding-service'
            env = $vaultEnvironment
            secrets = $vaultSecrets
            command = "pwsh -NoProfile -NonInteractive -OutputFormat Text -EncodedCommand $applyEncoded"
        }

        [ordered]@{
            label = ":key: Check provider credentials ($provider)"
            key = 'check-provider-credentials'
            branches = 'main'
            depends_on = @('onboarding-apply')
            agents = @{
                queue = $Queue
            }
            env = $vaultEnvironment
            secrets = $vaultSecrets
            command = "pwsh -NoProfile -NonInteractive -File scripts/ci/check-provider-credentials.ps1 -OfferManualEntry -Queue $Queue"
        }
    )
}

Publish-OnboardingPipeline -Pipeline $pipeline
