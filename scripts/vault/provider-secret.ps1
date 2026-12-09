#requires -Version 7.2

Set-StrictMode -Version Latest

function Initialize-VaultProviderSecret {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$Provider,

        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$MountPath = 'kv',

        [hashtable]$Credentials = @{}
    )

    $ErrorActionPreference = 'Stop'

    $Namespace = $Namespace.Trim('/')
    $authNamespace = $Session.Namespace.Trim('/')

    # Validate namespace boundary.

    if (
        $Namespace -cne $authNamespace -and
        -not $Namespace.StartsWith(
            "$authNamespace/",
            [StringComparison]::Ordinal
        )
    ) {
        throw "Target namespace must be within $authNamespace."
    }

    # Define required credentials for each provider.

    $providerFields = @{
        octopus = @(
            'api_key'
        )

        netbox = @(
            'api_token'
        )

        netlify = @(
            'api_token'
        )

        github = @(
            'token'
        )

        vault = @(
            'token'
        )

        azure = @(
            'client_id'
            'client_secret'
            'tenant_id'
            'subscription_id'
        )

        mondoo = @(
            'credentials'
        )
    }

    if (-not $providerFields.ContainsKey($Provider)) {
        throw "Unsupported provider: $Provider"
    }

    $requiredFields = $providerFields[$Provider]

    # Configure Vault API access.

    $headers = @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $Namespace
    }

    $baseUri = "$($Session.Address)/v1"
    $secretPath = "providers/$Provider"

    $dataUri = "$baseUri/$MountPath/data/$secretPath"
    $metadataUri = "$baseUri/$MountPath/metadata/$secretPath"

    # Inspect existing secret metadata.

    $existingMetadata = $null

    try {
        $existingMetadata = Invoke-RestMethod `
            -Method GET `
            -Uri $metadataUri `
            -Headers $headers `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop
    }
    catch {
        $response = $_.Exception.Response

        if (
            $null -eq $response -or
            [int]$response.StatusCode -ne 404
        ) {
            throw "Failed to inspect provider secret in $Namespace."
        }
    }

    # Never overwrite existing provider credentials.

    if ($null -ne $existingMetadata) {

        Write-Host (
            "Provider secret metadata already exists: " +
            "$Namespace/$MountPath/$secretPath"
        )

        Write-Host 'Existing credentials will not be overwritten.'

        return
    }

    # Validate supplied credential names.

    foreach ($key in $Credentials.Keys) {

        if ($key -cnotin $requiredFields) {
            throw "Unexpected credential field: $key"
        }

        if (
            $Credentials[$key] -isnot
            [System.Security.SecureString]
        ) {
            throw "Credential $key must be supplied as a SecureString."
        }
    }

    # Dry runs must not prompt for credentials.

    if (-not $PSCmdlet.ShouldProcess(
        "$Namespace/$MountPath/$secretPath",
        'Create provider credentials'
    )) {
        Write-Verbose (
            "Required credential fields: " +
            ($requiredFields -join ', ')
        )

        return
    }

    $secureValues = @{}
    $data = @{}
    $body = $null

    try {

        # Collect missing credentials securely.

        foreach ($field in $requiredFields) {

            if ($Credentials.ContainsKey($field)) {
                $secureValues[$field] = $Credentials[$field]
            }
            else {

                if (
                    -not [string]::IsNullOrWhiteSpace(
                        $env:BUILDKITE
                    )
                ) {
                    throw (
                        "Credential $field must be supplied " +
                        'by a trusted non-interactive process.'
                    )
                }

                $secureValues[$field] = Read-Host `
                    -Prompt "Enter $Provider credential: $field" `
                    -AsSecureString
            }

            if ($secureValues[$field].Length -eq 0) {
                throw "Credential $field cannot be empty."
            }
        }

        # Convert credentials only when preparing
        # the Vault API request.

        foreach ($field in $requiredFields) {

            $data[$field] = (
                [System.Net.NetworkCredential]::new(
                    '',
                    $secureValues[$field]
                )
            ).Password
        }

        # CAS=0 prevents overwriting an existing secret.

        $body = @{
            options = @{
                cas = 0
            }
            data = $data
        } | ConvertTo-Json -Depth 10 -Compress

        try {
            Invoke-RestMethod `
                -Method POST `
                -Uri $dataUri `
                -Headers $headers `
                -ContentType 'application/json' `
                -Body $body `
                -TimeoutSec 30 `
                -MaximumRedirection 0 `
                -ErrorAction Stop | Out-Null
        }
        catch {
            throw "Failed to provision $Provider credentials in $Namespace."
        }

        Write-Host (
            "Provisioned provider credentials: " +
            "$Namespace/$MountPath/$secretPath"
        )

        Write-Host (
            "Provisioned $($requiredFields.Count) credential fields."
        )
    }
    finally {

        # Dispose of credentials collected interactively.
        # Caller-owned SecureStrings remain the caller's
        # responsibility.

        foreach ($field in $secureValues.Keys) {

            if (-not $Credentials.ContainsKey($field)) {
                $secureValues[$field].Dispose()
            }
        }

        $secureValues.Clear()
        $data.Clear()

        $body = $null
    }
}
