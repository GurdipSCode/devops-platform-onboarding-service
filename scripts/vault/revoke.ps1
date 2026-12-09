#requires -Version 7.2

Set-StrictMode -Version Latest

function Disconnect-Vault {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [psobject]$Session
    )

    $ErrorActionPreference = 'Stop'

    # Nothing to revoke if authentication failed.

    if ($null -eq $Session) {
        Write-Verbose 'No active Vault session.'
        return
    }

    if ([string]::IsNullOrWhiteSpace($Session.Token)) {
        Write-Verbose 'Vault session is already cleared.'
        return
    }

    $headers = @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $Session.Namespace
    }

    $uri = "$($Session.Address)/v1/auth/token/revoke-self"

    try {
        Invoke-RestMethod `
            -Method POST `
            -Uri $uri `
            -Headers $headers `
            -ContentType 'application/json' `
            -Body '{}' `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop | Out-Null

        Write-Verbose (
            "Vault session revoked: $($Session.Namespace)"
        )
    }
    catch {
        Write-Warning (
            'Unable to confirm Vault token revocation. ' +
            'The configured token TTL remains the fallback.'
        )
    }
    finally {

        # Remove the token from the session object.

        $Session.Token = $null

        # Remove the token from request headers.

        $headers.Clear()

        # Remove any remaining bootstrap credential.

        Remove-Item `
            Env:VAULT_APPROLE_CREDENTIAL `
            -ErrorAction SilentlyContinue
    }
}
