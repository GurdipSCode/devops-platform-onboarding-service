#requires -Version 7.4

Set-StrictMode -Version Latest

function Connect-Vault {
    [CmdletBinding()]
    param(
        [string]$Address = $env:VAULT_ADDR,

        [string]$Namespace = $env:VAULT_NAMESPACE,

        [string]$RoleId = $env:VAULT_APPROLE_ROLE_ID,

        [string]$SecretId = $env:VAULT_APPROLE_SECRET_ID,

        [ValidatePattern('^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$')]
        [string]$AuthMount = 'approle',

        [ValidateRange(5, 120)]
        [int]$TimeoutSec = 30
    )

    $ErrorActionPreference = 'Stop'

    # Validate the Vault origin. HTTP is permitted for development Vault.
    # HTTPS certificate verification remains enabled.
    $parsedUri = $null

    if (
    [string]::IsNullOrWhiteSpace($Address) -or
            -not [Uri]::TryCreate($Address, [UriKind]::Absolute, [ref]$parsedUri) -or
            $parsedUri.Scheme -notin @('http', 'https') -or
            -not $parsedUri.Host -or
            $parsedUri.UserInfo -or
            $parsedUri.Query -or
            $parsedUri.Fragment -or
            $parsedUri.AbsolutePath -ne '/'
    ) {
        throw 'VAULT_ADDR must be a valid HTTP or HTTPS Vault origin without credentials, a path, query or fragment.'
    }

    $Address = $parsedUri.GetLeftPart([UriPartial]::Authority).TrimEnd('/')

    if ($parsedUri.Scheme -eq 'http') {
        Write-Warning 'Vault is using unencrypted HTTP. Use only an isolated development instance.'
    }

    if ([string]::IsNullOrWhiteSpace($Namespace)) {
        throw 'VAULT_NAMESPACE is required.'
    }

    $Namespace = $Namespace.Trim('/')

    if ($Namespace -cnotmatch '^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$') {
        throw 'VAULT_NAMESPACE contains an invalid namespace path.'
    }

    if ([string]::IsNullOrWhiteSpace($RoleId)) {
        throw 'VAULT_APPROLE_ROLE_ID is missing.'
    }

    if ([string]::IsNullOrWhiteSpace($SecretId)) {
        throw 'VAULT_APPROLE_SECRET_ID is missing.'
    }

    $loginUri = "$Address/v1/auth/$AuthMount/login"

    $headers = @{
        'X-Vault-Namespace' = $Namespace
    }

    $body = @{
        role_id   = $RoleId
        secret_id = $SecretId
    }

    try {
        try {
            $response = Invoke-RestMethod -Method Post -Uri $loginUri -Headers $headers -ContentType 'application/json' -Body (ConvertTo-Json -InputObject $body -Compress) -TimeoutSec $TimeoutSec -MaximumRedirection 0 -ErrorAction Stop
        }
        catch {
            $status = $null

            if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) {
                $status = [int]$_.Exception.Response.StatusCode
            }

            if ($null -ne $status) {
                throw "Vault AppRole authentication failed (HTTP $status)."
            }

            throw 'Vault AppRole authentication failed. Check the Vault address and agent connectivity.'
        }

        if (
        $null -eq $response -or
                -not $response.PSObject.Properties['auth'] -or
                $null -eq $response.auth -or
                -not $response.auth.PSObject.Properties['client_token'] -or
                [string]::IsNullOrWhiteSpace([string]$response.auth.client_token)
        ) {
            throw 'Vault authentication response did not contain a client token.'
        }

        # Preserve the session interface used by common.ps1 and revoke.ps1.
        $session = [pscustomobject]@{
            Address       = $Address
            Namespace     = $Namespace
            Token         = [string]$response.auth.client_token
            LeaseDuration = [int]$response.auth.lease_duration
            Renewable     = [bool]$response.auth.renewable
        }

        Write-Verbose "Authenticated to Vault namespace: $Namespace"

        return $session
    }
    finally {
        # The authenticated session is used for subsequent Vault calls.
        # Do not retain or log the original AppRole credentials.
        $body.Clear()
        $RoleId = $null
        $SecretId = $null
        $response = $null

        [Environment]::SetEnvironmentVariable(
                'VAULT_APPROLE_ROLE_ID',
                $null,
                'Process'
        )

        [Environment]::SetEnvironmentVariable(
                'VAULT_APPROLE_SECRET_ID',
                $null,
                'Process'
        )
    }
}
