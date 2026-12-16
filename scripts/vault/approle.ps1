#requires -Version 7.2

Set-StrictMode -Version Latest

function Initialize-VaultAppRoleAuth {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$AuthMount = 'approle'
    )

    $ErrorActionPreference = 'Stop'

    $Namespace = $Namespace.Trim('/')
    $authNamespace = $Session.Namespace.Trim('/')

    if (
        $Namespace -cne $authNamespace -and
        -not $Namespace.StartsWith(
            "$authNamespace/",
            [StringComparison]::Ordinal
        )
    ) {
        throw "Target namespace must be within $authNamespace."
    }

    $headers = @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $Namespace
    }

    $baseUri = "$($Session.Address)/v1"

    # Retrieve existing authentication methods.

    try {
        $response = Invoke-RestMethod `
            -Method GET `
            -Uri "$baseUri/sys/auth" `
            -Headers $headers `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop
    }
    catch {
        throw "Failed to retrieve authentication methods in $Namespace."
    }

    $authMethods = $response

    if ($response.PSObject.Properties['data']) {
        $authMethods = $response.data
    }

    $existingMount = $authMethods.PSObject.Properties["$AuthMount/"]

    if ($existingMount) {

        if ($existingMount.Value.type -ne 'approle') {
            throw "Auth mount $AuthMount exists but is not AppRole."
        }

        Write-Verbose "AppRole already enabled in $Namespace."
        return
    }

    $body = @{
        type        = 'approle'
        description = 'OpenTofu platform automation authentication'
    } | ConvertTo-Json -Compress

    if ($PSCmdlet.ShouldProcess(
            "$Namespace/$AuthMount",
            'Enable AppRole authentication'
        )) {
        try {
            Invoke-RestMethod `
                -Method POST `
                -Uri "$baseUri/sys/auth/$AuthMount" `
                -Headers $headers `
                -ContentType 'application/json' `
                -Body $body `
                -TimeoutSec 30 `
                -MaximumRedirection 0 `
                -ErrorAction Stop | Out-Null

            Write-Host "Enabled AppRole authentication in $Namespace."
        }
        catch {
            throw "Failed to enable AppRole authentication in $Namespace."
        }
    }
}

function Set-VaultAppRole {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$RoleName,

        [Parameter(Mandatory)]
        [string[]]$Policies,

        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$AuthMount = 'approle',

        [ValidateRange(60, 86400)]
        [int]$TokenTtl = 900,

        [ValidateRange(60, 86400)]
        [int]$TokenMaxTtl = 1800,

        [ValidateRange(60, 2592000)]
        [int]$SecretIdTtl = 604800,

        [ValidateRange(0, 10000)]
        [int]$SecretIdNumUses = 0
    )

    $ErrorActionPreference = 'Stop'

    $Namespace = $Namespace.Trim('/')
    $authNamespace = $Session.Namespace.Trim('/')

    if (
        $Namespace -cne $authNamespace -and
        -not $Namespace.StartsWith(
            "$authNamespace/",
            [StringComparison]::Ordinal
        )
    ) {
        throw "Target namespace must be within $authNamespace."
    }

    if ($TokenTtl -gt $TokenMaxTtl) {
        throw 'TokenTtl cannot exceed TokenMaxTtl.'
    }

    foreach ($policy in $Policies) {
        if ($policy -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]*$') {
            throw "Invalid policy name: $policy"
        }

        if ($policy -eq 'root') {
            throw 'Root policy cannot be assigned to an automation AppRole.'
        }
    }

    $headers = @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $Namespace
    }

    $baseUri = "$($Session.Address)/v1"
    $roleUri = "$baseUri/auth/$AuthMount/role/$RoleName"

    # Verify that all requested policies exist.

    foreach ($policy in $Policies) {
        try {
            Invoke-RestMethod `
                -Method GET `
                -Uri "$baseUri/sys/policies/acl/$policy" `
                -Headers $headers `
                -TimeoutSec 30 `
                -MaximumRedirection 0 `
                -ErrorAction Stop | Out-Null
        }
        catch {
            throw "Unable to verify policy $policy in $Namespace."
        }
    }

    # Define the desired AppRole configuration.

    $desired = @{
        bind_secret_id          = $true
        token_policies          = @($Policies | Sort-Object -Unique)
        token_ttl               = $TokenTtl
        token_max_ttl           = $TokenMaxTtl
        token_explicit_max_ttl  = $TokenMaxTtl
        token_num_uses          = 0
        token_type              = 'service'
        token_no_default_policy = $false
        token_period            = 0
        secret_id_ttl           = $SecretIdTtl
        secret_id_num_uses      = $SecretIdNumUses
    }

    # Retrieve the existing AppRole.

    $existing = $null

    try {
        $response = Invoke-RestMethod `
            -Method GET `
            -Uri $roleUri `
            -Headers $headers `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop

        $existing = $response.data
    }
    catch {
        $response = $_.Exception.Response

        if (
            $null -eq $response -or
            [int]$response.StatusCode -ne 404
        ) {
            throw "Failed to retrieve AppRole $RoleName."
        }
    }

    # Compare existing configuration with desired state.

    if ($null -ne $existing) {

        $changesRequired = $false

        foreach ($key in $desired.Keys) {

            $property = $existing.PSObject.Properties[$key]

            if (-not $property) {
                $changesRequired = $true
                break
            }

            if ($key -eq 'token_policies') {

                $currentPolicies = @(
                    $property.Value |
                        Sort-Object -Unique
                )

                $desiredPolicies = @(
                    $desired[$key] |
                        Sort-Object -Unique
                )

                if (
                    ($currentPolicies -join ',') -cne
                    ($desiredPolicies -join ',')
                ) {
                    $changesRequired = $true
                    break
                }
            }
            elseif ($property.Value -ne $desired[$key]) {
                $changesRequired = $true
                break
            }
        }

        if (-not $changesRequired) {
            Write-Verbose "AppRole already compliant: $RoleName"
            return
        }
    }

    $action = if ($null -eq $existing) {
        'Create Vault AppRole'
    }
    else {
        'Update Vault AppRole'
    }

    if ($PSCmdlet.ShouldProcess(
            "$Namespace/$RoleName",
            $action
        )) {
        try {
            Invoke-RestMethod `
                -Method POST `
                -Uri $roleUri `
                -Headers $headers `
                -ContentType 'application/json' `
                -Body ($desired | ConvertTo-Json -Depth 10 -Compress) `
                -TimeoutSec 30 `
                -MaximumRedirection 0 `
                -ErrorAction Stop | Out-Null

            Write-Host "Reconciled AppRole: $Namespace/$RoleName"
        }
        catch {
            throw "Failed to configure AppRole $RoleName."
        }
    }
}

function Initialize-VaultServiceAppRole {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [string]$AuthMount = 'approle'
    )

    $ErrorActionPreference = 'Stop'

    Initialize-VaultAppRoleAuth `
        -Session $Session `
        -Namespace $Namespace `
        -AuthMount $AuthMount `
        -WhatIf:$WhatIfPreference

    if ($WhatIfPreference) {
        Write-Host 'Dry run: AppRole reconciliation deferred.'
        Write-Host 'Planned role: buildkite-deployment'
        Write-Host 'Planned role: configuration-sync'
        return
    }

    # Deployment pipeline identity.

    Set-VaultAppRole `
        -Session $Session `
        -Namespace $Namespace `
        -RoleName 'buildkite-deployment' `
        -Policies @('opentofu-deployment') `
        -AuthMount $AuthMount `
        -TokenTtl 900 `
        -TokenMaxTtl 1800 `
        -SecretIdTtl 604800 `
        -SecretIdNumUses 0

    # Environment configuration synchronisation identity.

    Set-VaultAppRole `
        -Session $Session `
        -Namespace $Namespace `
        -RoleName 'configuration-sync' `
        -Policies @('configuration-sync') `
        -AuthMount $AuthMount `
        -TokenTtl 900 `
        -TokenMaxTtl 1800 `
        -SecretIdTtl 604800 `
        -SecretIdNumUses 0
}
