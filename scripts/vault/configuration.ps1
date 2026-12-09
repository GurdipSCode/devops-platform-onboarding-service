#requires -Version 7.2

Set-StrictMode -Version Latest

function Initialize-VaultConfiguration {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$Provider,

        [Parameter(Mandatory)]
        [ValidateSet('dev', 'prd')]
        [string]$Environment,

        [Parameter(Mandatory)]
        [string]$ConfigurationPath,

        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$MountPath = 'kv'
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

    # Validate the configuration file.

    if (-not (Test-Path -LiteralPath $ConfigurationPath -PathType Leaf)) {
        throw "Configuration file not found: $ConfigurationPath"
    }

    try {
        $configuration = Get-Content `
            -LiteralPath $ConfigurationPath `
            -Raw |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
    }
    catch {
        throw "Invalid configuration JSON: $ConfigurationPath"
    }

    foreach ($field in @(
        'provider'
        'environment'
        'vault'
        'variables'
    )) {
        if (-not $configuration.Contains($field)) {
            throw "Missing configuration field: $field"
        }
    }

    # Validate provider and environment.

    if ($configuration['provider'] -cne $Provider) {
        throw 'Configuration provider does not match requested provider.'
    }

    if ($configuration['environment'] -cne $Environment) {
        throw 'Configuration environment does not match requested environment.'
    }

    # Validate the Vault destination.

    $vaultConfiguration = $configuration['vault']

    if (
        $vaultConfiguration['namespace'] -cne $Namespace -or
        $vaultConfiguration['mount'] -cne $MountPath -or
        $vaultConfiguration['path'] -cne 'config'
    ) {
        throw 'Configuration Vault destination does not match onboarding target.'
    }

    $variables = $configuration['variables']

    if (
        $variables -isnot [System.Collections.IDictionary] -or
        $variables.Count -eq 0
    ) {
        throw 'Configuration must contain runtime variables.'
    }

    # Only explicitly approved non-sensitive variables
    # can be provisioned through this script.

    $allowedVariables = @(
        'DEPLOY_ENV'
        'TF_VAR_FILE'
        'OCTOPUS_URL'
        'NETBOX_URL'
        'NETLIFY_API_URL'
        'GITHUB_BASE_URL'
        'MONDOO_API_URL'
        'ARM_ENVIRONMENT'
    )

    $data = @{}

    foreach ($key in $variables.Keys) {

        if ($key -cnotin $allowedVariables) {
            throw "Runtime variable is not approved: $key"
        }

        $value = $variables[$key]

        if (
            $value -isnot [string] -or
            [string]::IsNullOrWhiteSpace($value)
        ) {
            throw "Invalid configuration value for $key"
        }

        # Validate URL-based configuration.

        if ($key -match '_URL$') {

            $parsedUri = $null

            if (
                -not [Uri]::TryCreate(
                    $value,
                    [UriKind]::Absolute,
                    [ref]$parsedUri
                ) -or
                $parsedUri.Scheme -ne 'https' -or
                $parsedUri.UserInfo -or
                $parsedUri.Query -or
                $parsedUri.Fragment
            ) {
                throw "Invalid HTTPS URL for $key"
            }
        }

        $data[$key] = $value
    }

    # Validate mandatory runtime configuration.

    foreach ($key in @(
        'DEPLOY_ENV'
        'TF_VAR_FILE'
    )) {
        if (-not $data.ContainsKey($key)) {
            throw "Missing required runtime variable: $key"
        }
    }

    if ($data['DEPLOY_ENV'] -cne $Environment) {
        throw 'DEPLOY_ENV does not match requested environment.'
    }

    # Prevent absolute paths and directory traversal.

    $varFile = $data['TF_VAR_FILE']

    if (
        $varFile -notmatch '^[a-zA-Z0-9_./-]+\.tfvars(\.json)?$' -or
        $varFile.StartsWith('/') -or
        $varFile.Split('/') -contains '..'
    ) {
        throw 'TF_VAR_FILE must be a safe repository-relative tfvars path.'
    }

    # Configure Vault API access.

    $headers = @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $Namespace
    }

    $baseUri = "$($Session.Address)/v1"
    $dataUri = "$baseUri/$MountPath/data/config"
    $metadataUri = "$baseUri/$MountPath/metadata/config"

    # Check whether configuration already exists.
    # Metadata also detects previously deleted secret versions.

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
            throw "Failed to inspect configuration in $Namespace."
        }
    }

    if ($null -ne $existingMetadata) {

        Write-Host "Configuration already exists in $Namespace."

        Write-Host (
            'Existing configuration will not be overwritten. ' +
            'Use platform-environment-config to reconcile changes.'
        )

        return
    }

    # CAS=0 ensures the secret can only be created
    # when it does not already exist.

    $body = @{
        options = @{
            cas = 0
        }
        data = $data
    } | ConvertTo-Json -Depth 10 -Compress

    if ($PSCmdlet.ShouldProcess(
        "$Namespace/$MountPath/config",
        'Initialise runtime configuration'
    )) {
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

            Write-Host "Initialised configuration in $Namespace."
            Write-Host "Provisioned $($data.Count) runtime variables."
        }
        catch {
            throw "Failed to initialise configuration in $Namespace."
        }
    }
}
