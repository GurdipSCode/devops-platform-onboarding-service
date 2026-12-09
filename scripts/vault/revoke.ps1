#requires -Version 7.2

Set-StrictMode -Version Latest

function Disconnect-Vault {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [psobject]$Session,

        [ValidateRange(5, 120)]
        [int]$TimeoutSec = 30
    )

    $ErrorActionPreference = 'Stop'

    $headers = @{}

    try {

        # Nothing to revoke if authentication failed.

        if ($null -eq $Session) {
            Write-Verbose 'No active Vault session.'
            return
        }

        # Validate the session token.

        $tokenProperty = $Session.PSObject.Properties['Token']

        if (
            -not $tokenProperty -or
            [string]::IsNullOrWhiteSpace(
                [string]$tokenProperty.Value
            )
        ) {
            Write-Verbose 'Vault session is already cleared.'
            return
        }

        # Validate the Vault address before transmitting
        # the session token.

        $address = $Session.Address.TrimEnd('/')
        $parsedUri = $null

        if (
            -not [Uri]::TryCreate(
                $address,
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
            throw 'Invalid Vault session address.'
        }

        # Prepare authenticated revocation request.

        $headers = @{
            'X-Vault-Token'     = $Session.Token
            'X-Vault-Namespace' = $Session.Namespace
            Accept              = 'application/json'
        }

        $uri = "$address/v1/auth/token/revoke-self"

        # Revoke only the current Vault session.

        Invoke-RestMethod `
            -Method POST `
            -Uri $uri `
            -Headers $headers `
            -ContentType 'application/json' `
            -Body '{}' `
            -TimeoutSec $TimeoutSec `
            -MaximumRedirection 0 `
            -ErrorAction Stop | Out-Null

        Write-Host (
            "Vault session revoked: $($Session.Namespace)"
        )
    }
    catch {

        # Do not expose authentication material or
        # mask an existing onboarding exception.

        Write-Warning (
            'Unable to confirm Vault token revocation. ' +
            'The configured token TTL remains the fallback.'
        )
    }
    finally {

        # Clear the temporary session token.

        if ($null -ne $Session) {

            if ($Session.PSObject.Properties['Token']) {
                $Session.Token = $null
            }
        }

        # Clear request authentication headers.

        $headers.Clear()

        # Remove independent AppRole credentials.

        $credentialVariables = @(
            'VAULT_APPROLE_ROLE_ID'
            'VAULT_APPROLE_SECRET_ID'
            'VAULT_APPROLE_CREDENTIAL'
        )

        foreach ($variable in $credentialVariables) {

            Remove-Item `
                -Path "Env:$variable" `
                -ErrorAction SilentlyContinue
        }

        Write-Verbose 'Local Vault authentication cleanup completed.'
    }
}
