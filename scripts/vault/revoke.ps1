#requires -Version 7.4

Set-StrictMode -Version Latest

function Disconnect-Vault {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [psobject]$Session,

        [ValidateRange(5, 120)]
        [int]$TimeoutSec = 30
    )

    $headers = $null

    try {
        if ($null -eq $Session -or
                -not $Session.PSObject.Properties['Token'] -or
                [string]::IsNullOrWhiteSpace([string]$Session.Token)) {
            return
        }

        $parsedUri = $null

        if (
        -not [Uri]::TryCreate(
                [string]$Session.Address,
                [UriKind]::Absolute,
                [ref]$parsedUri
        ) -or
                $parsedUri.Scheme -notin @('http', 'https') -or
                -not $parsedUri.Host -or
                $parsedUri.UserInfo -or
                $parsedUri.Query -or
                $parsedUri.Fragment -or
                $parsedUri.AbsolutePath -ne '/'
        ) {
            throw 'Invalid Vault session address.'
        }

        $namespace = ([string]$Session.Namespace).Trim('/')

        if ($namespace -cnotmatch '^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$') {
            throw 'Invalid Vault session namespace.'
        }

        $address = $parsedUri.GetLeftPart([UriPartial]::Authority).TrimEnd('/')

        $headers = @{
            'X-Vault-Token'     = [string]$Session.Token
            'X-Vault-Namespace' = $namespace
        }

        Invoke-RestMethod `
            -Method Post `
            -Uri "$address/v1/auth/token/revoke-self" `
            -Headers $headers `
            -TimeoutSec $TimeoutSec `
            -MaximumRedirection 0 `
            -ErrorAction Stop |
                Out-Null

        Write-Verbose 'Vault session token revoked.'
    }
    catch {
        $status = $null
        if ($_.Exception.PSObject.Properties['Response'] -and
                $null -ne $_.Exception.Response) {
            $status = [int]$_.Exception.Response.StatusCode
        }

        if ($null -ne $status) {
            Write-Warning "Unable to confirm Vault token revocation (HTTP $status). The configured token TTL remains the fallback."
        }
        else {
            Write-Warning 'Unable to confirm Vault token revocation. Check the session address and connectivity. The configured token TTL remains the fallback.'
        }
    }
    finally {
        if ($null -ne $headers) {
            $headers.Clear()
        }

        if ($null -ne $Session -and $Session.PSObject.Properties['Token']) {
            $Session.Token = $null
        }

        foreach ($name in @(
            'VAULT_APPROLE_ROLE_ID',
            'VAULT_APPROLE_SECRET_ID'
        )) {
            [Environment]::SetEnvironmentVariable($name, $null, 'Process')
        }
    }
}
