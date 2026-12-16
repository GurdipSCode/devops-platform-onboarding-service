#requires -Version 7.4
function Assert-ProviderConfiguration {
    param(
        [System.Collections.IDictionary]$Configuration,
        [System.Collections.IDictionary]$Definition,
        [string]$Environment
    )
    Assert-ProviderDefinition -Definition $Definition
    $provider = $Definition.provider
    if ($Environment -cnotin $Definition.environments -or
        $Configuration.provider -cne $provider -or
        $Configuration.environment -cne $Environment -or
        $Configuration.vault.namespace -cne "DevOps/opentofu-services/$provider/$Environment" -or
        $Configuration.vault.mount -cne 'kv' -or
        $Configuration.vault.path -cne 'config') {
        throw 'Configuration identity mismatch.'
    }
    $variables = $Configuration.variables
    if ($variables.DEPLOY_ENV -cne $Environment -or
        $variables.TF_VAR_FILE -cne "environments/$Environment.tfvars") {
        throw 'Invalid deployment environment or variable file.'
    }
    $allowed = @('DEPLOY_ENV', 'TF_VAR_FILE') + @($Definition.configuration | ForEach-Object { $_.field })
    foreach ($field in $variables.Keys) {
        if ($field -cnotin $allowed) { throw "Unknown configuration field: $field" }
    }
    foreach ($mapping in $Definition.configuration) {
        $field = $mapping.field
        if (-not $variables.Contains($field)) {
            if ($mapping.required) { throw "Missing configuration field: $field" }
            continue
        }
        $value = $variables[$field]
        switch ($mapping.type) {
            'uri' {
                if ($value -isnot [string]) { throw "Invalid URI: $field" }
                Assert-HttpsUri -Uri $value
                $uri = [uri]$value
                if ($uri.Query -or $uri.Fragment) { throw "Invalid URI: $field" }
            }
            'string' {
                if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) {
                    throw "Invalid string: $field"
                }
            }
            'boolean' {
                if ($value -isnot [bool]) { throw "Invalid boolean: $field" }
            }
            'integer' {
                if ($value -isnot [int] -and $value -isnot [long]) { throw "Invalid integer: $field" }
            }
            default {
                throw "Unsupported configuration type: $($mapping.type)"
            }
        }
    }
}

function Initialize-VaultConfiguration {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        $Session,
        [string]$Namespace,
        [string]$Provider,
        [string]$Environment,
        [string]$ConfigurationPath,
        [System.Collections.IDictionary]$Definition,
        [string]$MountPath = 'kv'
    )
    $configuration = Get-Content -LiteralPath $ConfigurationPath -Raw | ConvertFrom-Json -AsHashtable
    Assert-ProviderConfiguration -Configuration $configuration -Definition $Definition -Environment $Environment
    if ($Provider -cne $Definition.provider -or
        $Namespace -cne $configuration.vault.namespace -or
        $MountPath -cne 'kv') {
        throw 'Vault target mismatch.'
    }
    $existing = Get-VaultKvMetadatum -Session $Session -Namespace $Namespace -Path config `
        -MountPath $MountPath -Allow404
    if ($null -ne $existing) {
        Write-Verbose 'Existing configuration retained.'
        return
    }
    if ($PSCmdlet.ShouldProcess("$Namespace/$MountPath/config", 'Create configuration')) {
        New-VaultKvSecret -Session $Session -Namespace $Namespace -Path config -MountPath $MountPath `
            -Data $configuration.variables -Confirm:$false
    }
}
