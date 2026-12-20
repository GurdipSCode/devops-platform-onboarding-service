#requires -Version 7.4

[CmdletBinding()]
param(
    [string]$ConfigurationRoot = (Join-Path $PSScriptRoot '../../.runtime/environment-config'),

    [ValidatePattern('^[A-Za-z0-9_-]+$')]
    [string]$Queue = 'OpenTofu',

    [switch]$OfferManualEntry
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

. "$PSScriptRoot/pipeline-common.ps1"
. "$PSScriptRoot/../providers/registry.ps1"
. "$PSScriptRoot/../vault/auth.ps1"
. "$PSScriptRoot/../vault/revoke.ps1"
. "$PSScriptRoot/../vault/provider-readiness.ps1"

Assert-OnboardingBuild

$provider = Get-OnboardingMetadata -Key 'provider'
$environment = Get-OnboardingMetadata -Key 'environment'
$commit = (Get-OnboardingMetadata -Key 'environment-config-commit').ToLowerInvariant()

if ($provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$' -or
    $environment -cnotin @('dev', 'prd') -or
    $commit -cnotmatch '^(?:[0-9a-f]{40}|[0-9a-f]{64})$' -or
    [string]::IsNullOrWhiteSpace($env:BUILDKITE_COMMIT)) {
    throw 'Invalid onboarding context.'
}

$ConfigurationRoot = [System.IO.Path]::GetFullPath($ConfigurationRoot)

& "$PSScriptRoot/checkout-configuration.ps1" `
    -DestinationPath $ConfigurationRoot -UseRecordedCommit

$definition = Get-ProviderDefinition -ConfigurationRoot $ConfigurationRoot -Provider $provider

if ($environment -cnotin $definition.environments) {
    throw 'Selected environment is not supported by this provider.'
}

# Use the same approved input hash as invoke-onboarding.ps1.
$configurationPath = Join-Path $ConfigurationRoot "environments/$provider/$environment.json"
$definitionPath = Join-Path $ConfigurationRoot "providers/$provider.json"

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
if ((Get-OnboardingMetadata -Key 'onboarding-input-hash') -cne $hash) {
    throw 'Approved onboarding inputs changed. Run a new onboarding build.'
}

$requiredFields = @(Get-RequiredProviderCredentialFields -Definition $definition)
$namespace = "DevOps/opentofu-services/$provider/$environment"
$secretPath = "providers/$provider"

Write-Host "Provider: $provider/$environment"
Write-Host "Vault namespace: $namespace"
Write-Host "Vault secret: kv/$secretPath"

if ($requiredFields.Count -eq 0) {
    Write-Host '[OK] No required provider credential fields are configured.'
    return
}

$session = $null
$vaultAddress = $env:VAULT_ADDR
$vaultNamespace = $env:VAULT_NAMESPACE

try {
    $session = Connect-Vault

    $status = Get-VaultProviderCredentialStatus `
        -Session $session -Provider $provider -Environment $environment `
        -RequiredFields $requiredFields

    foreach ($field in $requiredFields) {
        if ($field -cin $status.Missing) {
            Write-Host "[MISSING OR INVALID] $field"
        }
        else {
            Write-Host "[OK] $field"
        }
    }
}
finally {
    if ($null -ne $session) {
        Disconnect-Vault -Session $session
    }
    $session = $null
}

if ($status.Ready) {
    Write-Host '[OK] All required provider credentials are present in Vault.'
    return
}

if (-not $OfferManualEntry) {
    throw 'Provider credentials are not ready. Complete the missing fields in Vault, then retry this step.'
}

# No credential input fields: Buildkite metadata must not hold secrets.
$uiNamespace = [uri]::EscapeDataString($namespace)
$vaultUi = "$($vaultAddress.TrimEnd('/'))/ui/vault/secrets/kv/kv/list/providers/?namespace=$uiNamespace"
$prompt = @(
    "Provider: $provider/$environment"
    "Vault namespace: $namespace"
    "Mount: kv"
    "Secret: $secretPath"
    "Missing or invalid fields: $($status.Missing -join ', ')"
    "All required fields: $($requiredFields -join ', ')"
    "Vault UI: $vaultUi"
    'Create or edit the secret in Vault. Preserve any existing fields.'
    'Never paste secret values into Buildkite. Continue only after saving them in Vault.'
) -join "`n"

$pipeline = [ordered]@{
    steps = @(
        [ordered]@{
            block = ":lock: Complete provider credentials ($provider/$environment)"
            key = 'provider-credential-input'
            depends_on = @('check-provider-credentials')
            blocked_state = 'running'
            prompt = $prompt
            submit = 'Credentials saved in Vault'
        }
        [ordered]@{
            label = ":white_check_mark: Validate provider credentials ($provider/$environment)"
            key = 'validate-provider-credentials'
            branches = 'main'
            depends_on = @('provider-credential-input')
            agents = @{ queue = $Queue }
            env = @{
                VAULT_ADDR = $vaultAddress
                VAULT_NAMESPACE = $vaultNamespace
            }
            secrets = @{
                VAULT_APPROLE_ROLE_ID = 'devops_terraform_services_onboarding_roleid'
                VAULT_APPROLE_SECRET_ID = 'devops_terraform_services_onboarding_secretid'
            }
            command = "pwsh -NoProfile -NonInteractive -File scripts/ci/check-provider-credentials.ps1 -Queue $Queue"
        }
    )
}

Publish-OnboardingPipeline -Pipeline $pipeline
