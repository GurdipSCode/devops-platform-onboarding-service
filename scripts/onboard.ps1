#requires -Version 7.2

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet(
        'octopus',
        'netbox',
        'netlify',
        'github',
        'vault',
        'azure'
    )]
    [string]$Provider,

    [Parameter(Mandatory)]
    [string]$TeamName,

    [Parameter(Mandatory)]
    [string]$TeamSlug,

    [string]$ParentNamespace = 'DevOps/opentofu-services',

    [string]$LynxKeyField = 'key',

    [switch]$Apply
)

$ErrorActionPreference = 'Stop'

& "$PSScriptRoot/onboard-vault.ps1" `
    -Provider $Provider `
    -ParentNamespace $ParentNamespace `
    -DryRun:(!$Apply)

if (!$Apply) {
    Write-Host 'Dry run: Lynx reconciliation deferred until namespaces exist.'
    return
}

& "$PSScriptRoot/onboard-lynx.ps1" `
    -Provider $Provider `
    -ParentNamespace $ParentNamespace `
    -TeamName $TeamName `
    -TeamSlug $TeamSlug `
    -LynxKeyField $LynxKeyField
