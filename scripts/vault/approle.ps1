#requires -Version 7.4

Set-StrictMode -Version Latest

function Get-VaultAppRoleAuthMount {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace
    )

    $response = Invoke-VaultApi `
        -Session $Session `
        -Namespace $Namespace `
        -Method GET `
        -Path 'sys/auth'

    if ($null -eq $response -or
            -not $response.PSObject.Properties['data'] -or
            $null -eq $response.data) {
        throw "Unexpected Vault auth mount response for $Namespace."
    }

    $mount = $response.data.PSObject.Properties['approle/']

    if ($null -ne $mount) {
        return $mount.Value
    }

    return $null
}

function Assert-VaultAppRoleConfiguration {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Response,

        [Parameter(Mandatory)]
        [string]$RoleName,

        [Parameter(Mandatory)]
        [string]$PolicyName
    )

    if (-not $Response.PSObject.Properties['data'] -or
            $null -eq $Response.data) {
        throw "Vault returned no configuration for AppRole '$RoleName'."
    }

    $data = $Response.data

    $expected = [ordered]@{
        bind_secret_id     = $true
        secret_id_num_uses = 0
        secret_id_ttl      = 604800
        token_ttl          = 900
        token_max_ttl      = 1800
        token_num_uses     = 0
        token_period       = 0
    }

    foreach ($field in $expected.Keys) {
        if (-not $data.PSObject.Properties[$field] -or
                $data.$field -ne $expected[$field]) {
            throw "AppRole '$RoleName' has unexpected '$field'. Review its configuration before changing it."
        }
    }

    $policies = @(
    $data.token_policies |
            Where-Object { $_ -cne 'default' } |
            Select-Object -Unique
    )

    if ($policies.Count -ne 1 -or $policies[0] -cne $PolicyName) {
        throw "AppRole '$RoleName' must reference policy '$PolicyName' only (apart from the default policy)."
    }

    if ($data.token_type -notin @('service', 'default-service')) {
        throw "AppRole '$RoleName' must issue revocable service tokens."
    }
}

function Initialize-VaultServiceAppRole {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace
    )

    $ErrorActionPreference = 'Stop'

    Assert-VaultNamespace -Session $Session -Namespace $Namespace

    $parent = ([string]$Session.Namespace).Trim('/')

    if ($Namespace -cnotmatch (
    '^' + [regex]::Escape($parent) +
            '/opentofu-services/[a-z][a-z0-9-]{0,62}/(dev|prd)$'
    )) {
        throw 'AppRoles must be provisioned in a service environment namespace.'
    }

    $mount = Get-VaultAppRoleAuthMount `
        -Session $Session `
        -Namespace $Namespace

    if ($null -ne $mount) {
        if ($mount.type -cne 'approle') {
            throw "Existing auth mount '$Namespace/approle' is not an AppRole mount."
        }

        Write-Host "[OK] Vault AppRole auth already enabled: $Namespace"
    }
    else {
        if (-not $PSCmdlet.ShouldProcess(
                "$Namespace/approle",
                'Enable AppRole authentication'
        )) {
            return
        }

        Invoke-VaultApi `
            -Session $Session `
            -Namespace $Namespace `
            -Method POST `
            -Path 'sys/auth/approle' `
            -Body @{ type = 'approle' } |
                Out-Null

        $mount = Get-VaultAppRoleAuthMount `
            -Session $Session `
            -Namespace $Namespace

        if ($null -eq $mount -or $mount.type -cne 'approle') {
            throw "Unable to verify AppRole auth mount: $Namespace"
        }

        Write-Host "[OK] Vault AppRole auth enabled: $Namespace"
    }

    $roles = [ordered]@{
        'buildkite-deployment' = 'opentofu-deployment'
        'configuration-sync'   = 'configuration-sync'
    }

    foreach ($roleName in $roles.Keys) {
        $policyName = $roles[$roleName]
        $path = "auth/approle/role/$roleName"
        $target = "$Namespace/$roleName"

        $existing = Invoke-VaultApi `
            -Session $Session `
            -Namespace $Namespace `
            -Method GET `
            -Path $path `
            -Allow404

        if ($null -ne $existing) {
            Assert-VaultAppRoleConfiguration `
                -Response $existing `
                -RoleName $roleName `
                -PolicyName $policyName

            Write-Host "[OK] Vault AppRole unchanged: $target"
            continue
        }

        if (-not $PSCmdlet.ShouldProcess(
                $target,
                'Create Vault service AppRole'
        )) {
            continue
        }

        $body = @{
            bind_secret_id          = $true
            secret_id_num_uses      = 0
            secret_id_ttl           = '168h'
            token_policies          = @($policyName)
            token_ttl               = '15m'
            token_max_ttl           = '30m'
            token_num_uses          = 0
            token_no_default_policy = $false
            token_type              = 'service'
        }

        Invoke-VaultApi `
            -Session $Session `
            -Namespace $Namespace `
            -Method POST `
            -Path $path `
            -Body $body |
                Out-Null

        $verified = Invoke-VaultApi `
            -Session $Session `
            -Namespace $Namespace `
            -Method GET `
            -Path $path

        if ($null -eq $verified) {
            throw "Unable to verify new AppRole: $target"
        }

        Assert-VaultAppRoleConfiguration `
            -Response $verified `
            -RoleName $roleName `
            -PolicyName $policyName

        Write-Host "[OK] Vault AppRole provisioned: $target"
    }
}

# Explicit compatibility function for the existing orchestrator.
# Do not replace this with a local-scope alias.
function Initialize-VaultServiceAppRoles {
    [CmdletBinding(SupportsShouldProcess)]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
            'PSUseSingularNouns',
            '',
            Justification = 'Compatibility with existing onboarding orchestrator.'
    )]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace
    )

    if ($PSCmdlet.ShouldProcess($Namespace, 'Ensure service AppRoles')) {
        Initialize-VaultServiceAppRole `
            -Session $Session `
            -Namespace $Namespace `
            -Confirm:$false
    }
}
