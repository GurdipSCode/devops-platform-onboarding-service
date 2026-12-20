#requires -Version 7.4

Set-StrictMode -Version Latest

function Get-RequiredProviderCredentialFields {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Definition
    )

    # Fail closed if a registry definition is incomplete.
    if (-not $Definition.Contains('credentials') -or
        $null -eq $Definition['credentials']) {
        throw 'Provider definition is missing its credentials array.'
    }

    $seen = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )

    foreach ($mapping in $Definition['credentials']) {
        if ($mapping -isnot [System.Collections.IDictionary] -or
            $mapping['field'] -isnot [string] -or
            $mapping['field'] -cnotmatch '^[A-Za-z][A-Za-z0-9_]*$' -or
            $mapping['required'] -isnot [bool] -or
            -not $seen.Add($mapping['field'])) {
            throw 'Invalid or duplicate provider credential mapping.'
        }

        if ($mapping['required']) {
            [string]$mapping['field']
        }
    }
}

function Get-MissingProviderCredentialFields {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$RequiredFields,

        [AllowNull()]
        [System.Collections.IDictionary]$Data
    )

    foreach ($field in $RequiredFields) {
        # Vault field names are case-sensitive. Never output the value.
        $matchingKeys = @()
        if ($null -ne $Data) {
            $matchingKeys = @($Data.Keys | Where-Object { $_ -ceq $field })
        }

        if ($matchingKeys.Count -ne 1) {
            $field
            continue
        }

        $value = $Data[$matchingKeys[0]]
        if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) {
            $field
        }
        $value = $null
    }
}

function Get-VaultProviderCredentialStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z][a-z0-9-]{0,62}$')]
        [string]$Provider,

        [Parameter(Mandatory)]
        [ValidateSet('dev', 'prd')]
        [string]$Environment,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [string[]]$RequiredFields
    )

    if ($RequiredFields.Count -eq 0) {
        return [pscustomobject]@{ Ready = $true; Missing = @() }
    }

    # Use the existing authenticated parent-namespace session.
    if (([string]$Session.Namespace).Trim('/') -cne 'DevOps' -or
        [string]::IsNullOrWhiteSpace([string]$Session.Token)) {
        throw 'A valid DevOps Vault onboarding session is required.'
    }

    $origin = $null
    if (-not [uri]::TryCreate([string]$Session.Address, [UriKind]::Absolute, [ref]$origin) -or
        $origin.Scheme -notin @('http', 'https') -or
        $origin.UserInfo -or $origin.Query -or $origin.Fragment -or
        $origin.AbsolutePath -ne '/') {
        throw 'Invalid Vault session origin.'
    }

    $namespace = "DevOps/opentofu-services/$Provider/$Environment"
    $uri = "$($origin.GetLeftPart([UriPartial]::Authority))/v1/kv/data/providers/$Provider"
    $headers = @{
        'X-Vault-Namespace' = $namespace
        'X-Vault-Token' = [string]$Session.Token
    }
    $response = $null
    $document = $null
    $data = $null

    try {
        try {
            # Keep the entire HTTP response in memory; never write it out.
            $response = Invoke-WebRequest -Uri $uri -Method Get -Headers $headers `
                -TimeoutSec 30 -MaximumRedirection 0 -SkipHttpErrorCheck `
                -ErrorAction Stop -Verbose:$false -Debug:$false
        }
        catch {
            throw 'Unable to reach Vault for provider credential validation.'
        }

        $statusCode = [int]$response.StatusCode

        if ($statusCode -eq 404) {
            return [pscustomobject]@{
                Ready = $false
                Missing = @($RequiredFields)
            }
        }

        if ($statusCode -ne 200) {
            # A forbidden or unavailable endpoint is NOT a missing secret.
            throw "Provider credential validation failed (Vault HTTP $statusCode)."
        }

        try {
            $document = ConvertFrom-Json -InputObject $response.Content `
                -AsHashtable -ErrorAction Stop
        }
        catch {
            throw 'Vault returned an invalid KV v2 response.'
        }

        if ($document -isnot [System.Collections.IDictionary] -or
            $document['data'] -isnot [System.Collections.IDictionary] -or
            $document['data']['metadata'] -isnot [System.Collections.IDictionary] -or
            -not $document['data'].Contains('data')) {
            throw 'Vault returned an unexpected KV v2 response.'
        }

        $data = $document['data']['data']
        if ($null -ne $data -and $data -isnot [System.Collections.IDictionary]) {
            throw 'Vault returned unexpected provider credential data.'
        }

        $missing = @(Get-MissingProviderCredentialFields -RequiredFields $RequiredFields -Data $data)

        return [pscustomobject]@{
            Ready = ($missing.Count -eq 0)
            Missing = $missing
        }
    }
    finally {
        $headers.Clear()
        $data = $null
        $document = $null
        $response = $null
    }
}
