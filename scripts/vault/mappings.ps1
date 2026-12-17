#requires -Version 7.4

Set-StrictMode -Version Latest

function ConvertTo-VaultProviderMappingDocument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Definition
    )

    $configuration = @(
    foreach ($entry in $Definition['configuration']) {
        [ordered]@{
            field               = [string]$entry.field
            environmentVariable = [string]$entry.environmentVariable
            required            = [bool]$entry.required
            type                = [string]$entry.type
        }
    }
    )

    $credentials = @(
    foreach ($entry in $Definition['credentials']) {
        [ordered]@{
            field               = [string]$entry.field
            environmentVariable = [string]$entry.environmentVariable
            required            = [bool]$entry.required
        }
    }
    )

    return [ordered]@{
    schema_version = 1
    provider       = [string]$Definition['provider']
    configuration  = $configuration
    credentials    = $credentials
    }
}

function Initialize-VaultProviderMapping {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Definition,

        [ValidateSet('kv')]
        [string]$MountPath = 'kv'
    )

    $ErrorActionPreference = 'Stop'

    Assert-VaultNamespace -Session $Session -Namespace $Namespace
    Assert-ProviderDefinition -Definition $Definition

    $provider = [string]$Definition['provider']
    $parent = ([string]$Session.Namespace).Trim('/')

    if ($Namespace -cnotmatch (
    '^' + [regex]::Escape($parent) +
            '/opentofu-services/' + [regex]::Escape($provider) + '/(dev|prd)$'
    )) {
        throw 'Provider mapping namespace does not match the definition.'
    }

    # Store declarations only, never actual credentials or configuration values.
    $desired = ConvertTo-VaultProviderMappingDocument -Definition $Definition

    $existing = Get-VaultKvSecret `
        -Session $Session `
        -Namespace $Namespace `
        -MountPath $MountPath `
        -Path 'mappings' `
        -Allow404

    $cas = 0

    if ($null -ne $existing) {
        $current = $existing.Data

        if ($current -isnot [System.Collections.IDictionary] -or
                $current['schema_version'] -ne 1 -or
                $current['provider'] -cne $provider -or
                $current['configuration'] -isnot [array] -or
                $current['credentials'] -isnot [array]) {
            throw 'Existing Vault mapping document has an unexpected schema or provider. Review it before replacing.'
        }

        foreach ($section in @('configuration', 'credentials')) {
            foreach ($entry in $current[$section]) {
                if ($entry -isnot [System.Collections.IDictionary] -or
                        $entry['field'] -isnot [string] -or
                        $entry['environmentVariable'] -isnot [string] -or
                        $entry['required'] -isnot [bool] -or
                        ($section -eq 'configuration' -and $entry['type'] -isnot [string])) {
                    throw 'Existing Vault mapping entry has an unexpected data type.'
                }
            }
        }

        # Canonicalize field order so API serialization order does not cause updates.
        $currentDocument = ConvertTo-VaultProviderMappingDocument -Definition $current

        $currentJson = ConvertTo-Json -InputObject $currentDocument -Depth 10 -Compress
        $desiredJson = ConvertTo-Json -InputObject $desired -Depth 10 -Compress

        if ($currentJson -ceq $desiredJson) {
            Write-Host "[OK] Vault provider mappings unchanged: $Namespace"
            return
        }

        $cas = [int]$existing.Version

        if ($cas -lt 1) {
            throw 'Unable to determine the current Vault mappings version.'
        }
    }

    if ($PSCmdlet.ShouldProcess("$Namespace/$MountPath/mappings", 'Write provider mappings')) {
        Set-VaultKvSecret `
            -Session $Session `
            -Namespace $Namespace `
            -MountPath $MountPath `
            -Path 'mappings' `
            -Data ([hashtable]$desired) `
            -Cas $cas `
            -Confirm:$false

        Write-Host "[OK] Vault provider mappings provisioned: $Namespace"
    }
}

# Retain compatibility with older onboard.ps1 versions.
function Initialize-VaultProviderMappings {
    [CmdletBinding(SupportsShouldProcess)]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
            'PSUseSingularNouns', '',
            Justification = 'Compatibility with the previous orchestrator.'
    )]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Definition,

        [ValidateSet('kv')]
        [string]$MountPath = 'kv'
    )

    if ($PSCmdlet.ShouldProcess($Namespace, 'Ensure provider mappings')) {
        Initialize-VaultProviderMapping `
            -Session $Session `
            -Namespace $Namespace `
            -Definition $Definition `
            -MountPath $MountPath `
            -Confirm:$false
    }
}
