#requires -Version 7.2

Set-StrictMode -Version Latest

function Connect-Vault {
    [CmdletBinding()]
    param(
        [string]$Address = $env:VAULT_ADDR,

        [string]$Namespace = $env:VAULT_NAMESPACE,

        [string]$RoleId = $env:VAULT_APPROLE_ROLE_ID,

        [string]$SecretId = $env:VAULT_APPROLE_SECRET_ID,

        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$AuthMount = 'approle',

        [ValidateRange(5, 120)]
        [int]$TimeoutSec = 30
    )

    $ErrorActionPreference = 'Stop'

    $headers = @{}
    $body = $null
    $response = $null

    try {

        # Validate required authentication configuration.

        $required = @{
            VAULT_ADDR               = $Address
            VAULT_NAMESPACE          = $Namespace
            VAULT_APPROLE_ROLE_ID    = $RoleId
            VAULT_APPROLE_SECRET_ID  = $SecretId
        }

        foreach ($key in $required.Keys) {

            if (
                [string]::IsNullOrWhiteSpace(
                    $required[$key]
                )
            ) {
                throw "Required Vault configuration missing: $key"
            }
        }

        $required.Clear()

        # Normalise Vault address and namespace.

        $Address = $Address.Trim().TrimEnd('/')
        $Namespace = $Namespace.Trim().Trim('/')

        # Validate the Vault address.

        $parsedUri = $null

        if (
            -not [Uri]::TryCreate(
                $Address,
                [UriKind]::Absolute,
                [ref]$parsedUri
            ) -or
            $parsedUri.Scheme -ne 'https' -or
            -not $parsedUri.Host -or
            $parsedUri.UserInfo -or
            $parsedUri.Query -or
            $parsedUri.Fragment -or
            $parsedUri.AbsolutePath -ne '/'
        ) {
            throw 'VAULT_ADDR must be a valid HTTPS Vault address.'
        }

        # Validate namespace format.

        if (
            $Namespace -notmatch
            '^[a-zA-Z0-9_-]+(/[a-zA-Z0-9_-]+)*$'
        ) {
            throw 'VAULT_NAMESPACE contains invalid characters.'
        }

        # Prepare Vault AppRole authentication.

        $headers = @{
            'X-Vault-Namespace' = $Namespace
            Accept              = 'application/json'
        }

        $body = @{
            role_id   = $RoleId
            secret_id = $SecretId
        } | ConvertTo-Json -Compress

        $loginUri = "$Address/v1/auth/$AuthMount/login"

        Write-Verbose "Authenticating to Vault namespace: $Namespace"

        # Authenticate using the separate Role ID and SecretID.

        try {

            $response = Invoke-RestMethod `
                -Method POST `
                -Uri $loginUri `
                -Headers $headers `
                -ContentType 'application/json' `
                -Body $body `
                -TimeoutSec $TimeoutSec `
                -MaximumRedirection 0 `
                -ErrorAction Stop

        }
        catch {

            $httpResponse = $_.Exception.Response

            $statusCode = if ($null -ne $httpResponse) {
                [int]$httpResponse.StatusCode
            }
            else {
                'Unknown'
            }

            throw (
                "Vault AppRole authentication failed. " +
                "Namespace: $Namespace. HTTP: $statusCode."
            )
        }

        # Validate authentication response.

        if (
            $null -eq $response -or
            -not $response.PSObject.Properties['auth'] -or
            $null -eq $response.auth
        ) {
            throw 'Vault returned an invalid authentication response.'
        }

        if (
            -not $response.auth.PSObject.Properties['client_token'] -or
            [string]::IsNullOrWhiteSpace(
                [string]$response.auth.client_token
            )
        ) {
            throw 'Vault authentication returned no client token.'
        }

        # Construct the authenticated session.

        $session = [pscustomobject]@{
            Address       = $Address
            Namespace     = $Namespace
            Token         = [string]$response.auth.client_token
            LeaseDuration = [int]$response.auth.lease_duration
            Renewable     = [bool]$response.auth.renewable
        }

        Write-Host "Authenticated to Vault namespace: $Namespace"

        Write-Verbose (
            "Vault token lease duration: " +
            "$($session.LeaseDuration) seconds."
        )

        # Return the session without printing its token.

        return $session
    }
    finally {

        # Remove bootstrap credentials from the process
        # environment after authentication.

        Remove-Item `
            Env:VAULT_APPROLE_ROLE_ID `
            -ErrorAction SilentlyContinue

        Remove-Item `
            Env:VAULT_APPROLE_SECRET_ID `
            -ErrorAction SilentlyContinue

        # Remove legacy combined credentials if present.

        Remove-Item `
            Env:VAULT_APPROLE_CREDENTIAL `
            -ErrorAction SilentlyContinue

        # Clear local authentication material.

        if (Get-Variable required -ErrorAction SilentlyContinue) {
            $required.Clear()
        }

        $headers.Clear()

        $RoleId = $null
        $SecretId = $null
        $body = $null
        $response = $null
    }
}
