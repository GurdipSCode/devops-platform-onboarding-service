#requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Provider,

    [Parameter(Mandatory)]
    [ValidateSet('dev', 'prd')]
    [string]$Environment,

    [switch]$Apply
)
$ErrorActionPreference = 'Stop'
$dependencies = @(
    'common.ps1'
    'vault/auth.ps1'
    'vault/revoke.ps1'
    'buildkite/pipeline.ps1'
    'buildkite/configuration-secrets.ps1'
)
foreach ($file in $dependencies) { . (Join-Path "$PSScriptRoot/.." $file) }
if (-not $Apply) {
    Write-Output "Would rotate configuration-sync SecretID for $Provider/$Environment"
    return
}
$session = Connect-Vault
try {
    Publish-BuildkiteConfigurationSecret -Session $session -Provider $Provider -Environment $Environment `
        -Organisation gurdipdevops -ClusterId 'e121d8c9-e133-4f47-a97a-c13aa3cff90c' `
        -QueueId 'b201ebe9-f4a6-4065-b5a5-aa2e23f515ed' -Rotate -Confirm:$false
}
finally {
    Disconnect-Vault -Session $session
}
