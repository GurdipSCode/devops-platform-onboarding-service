#requires -Version 7.2

Set-StrictMode -Version Latest

function Connect-Vault {
    [CmdletBinding()]
    param(
        [string]$Address = $env:VAULT_ADDR,

        [string]$Namespace = $env:VAULT_NAMESPACE,

        [string]$Credential = $env:VAULT_APPROLE_CREDENTIAL,

        [string]$AuthMount = 'approle'
    )

    $ErrorActionPreference = 'Stop'

    if ([string]::IsNullOrWhiteSpace($Address)) {
        throw 'VAULT_ADDR is required.'
    }

    if ([string]::IsNullOrWhiteSpace($Namespace)) {
        throw 'VAULT_NAMESPACE is required.'
    }

    if ([string]::IsNullOrWhiteSpace($Credential)) {
        throw 'VAULT_APPROLE_CREDENTIAL is required.'
    }

    $Address = $Address.TrimEnd('/')
    $Namespace = $Namespace.Trim('/')
    $AuthMount = $AuthMount.Trim('/')

    $uri = $null

    if (
        -not [Uri]::TryCreate(
            $Address,
            [UriKind]::Absolute,
            [ref]$uri
        ) -or
        $uri.Scheme -ne 'https' -or
        $uri.UserInfo
    ) {
        throw 'VAULT_ADDR must be a valid HTTPS URL.'
    }

    try {
        $appRole = ConvertFrom-Json `
            -InputObject $Credential `
            -AsHashtable `
            -ErrorAction Stop
    }
    catch {
        throw 'Vault AppRole credential contains invalid JSON.'
    }

    if (
        -not $appRole['role_id'] -or
        -not $appRole['secret_id']
    ) {
        throw 'AppRole credential requires role_id and secret_id.'
    }

    $headers = @{
        'X-Vault-Namespace' = $Namespace
    }

    $body = @{
        role_id   = $appRole['role_id']
        secret_id = $appRole['secret_id']
    } | ConvertTo-Json -Compress

    try {
        $response = Invoke-RestMethod `
            -Method POST `
            -Uri "$Address/v1/auth/$AuthMount/login" `
            -Headers $headers `
            -ContentType 'application/json' `
            -Body $body `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop

        if (-not $response.auth.client_token) {
            throw 'Vault returned no client token.'
        }

        $session = [pscustomobject]@{
            Address       = $Address
            Namespace     = $Namespace
            Token         = $response.auth.client_token
            LeaseDuration = $response.auth.lease_duration
            Renewable     = $response.auth.renewable
        }

        Write-Verbose "Authenticated to Vault namespace: $Namespace"

        return $session
    }
    catch {
        throw 'Vault AppRole authentication failed.'
    }
    finally {
        $Credential = $null
        $appRole = $null
        $body = $null

        Remove-Item `
            Env:VAULT_APPROLE_CREDENTIAL `
            -ErrorAction SilentlyContinue
    }
}
