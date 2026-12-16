#requires -Version 7.2

Set-StrictMode -Version Latest

function Initialize-VaultSecretsEngine {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Namespace,

        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$MountPath = 'kv',

        [ValidateRange(1, 100)]
        [int]$MaxVersions = 10,

        [string]$Description = 'OpenTofu deployment configuration and credentials'
    )

    $ErrorActionPreference = 'Stop'

    $Namespace = $Namespace.Trim('/')
    $authNamespace = $Session.Namespace.Trim('/')

    if (
        $Namespace -ne $authNamespace -and
        -not $Namespace.StartsWith(
            "$authNamespace/",
            [StringComparison]::Ordinal
        )
    ) {
        throw "Target namespace must be within $authNamespace."
    }

    $headers = @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $Namespace
    }

    $baseUri = "$($Session.Address)/v1"

    # Retrieve existing secrets engines.

    try {
        $response = Invoke-RestMethod `
            -Method GET `
            -Uri "$baseUri/sys/mounts" `
            -Headers $headers `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop
    }
    catch {
        throw "Failed to retrieve secrets engines in $Namespace."
    }

    $mounts = $response

    if ($response.PSObject.Properties['data']) {
        $mounts = $response.data
    }

    $existingMount = $mounts.PSObject.Properties["$MountPath/"]

    if ($existingMount) {

        $engine = $existingMount.Value

        if ($engine.type -ne 'kv') {
            throw "Mount $MountPath exists but is not a KV secrets engine."
        }

        if (
            -not $engine.options -or
            [string]$engine.options.version -ne '2'
        ) {
            throw "Mount $MountPath exists but is not KV v2."
        }

        Write-Verbose "KV v2 already enabled: $Namespace/$MountPath"

    }
    else {

        $body = @{
            type        = 'kv'
            description = $Description
            options     = @{
                version = '2'
            }
        } | ConvertTo-Json -Depth 10 -Compress

        if ($PSCmdlet.ShouldProcess(
                "$Namespace/$MountPath",
                'Enable KV v2 secrets engine'
            )) {
            try {
                Invoke-RestMethod `
                    -Method POST `
                    -Uri "$baseUri/sys/mounts/$MountPath" `
                    -Headers $headers `
                    -ContentType 'application/json' `
                    -Body $body `
                    -TimeoutSec 30 `
                    -MaximumRedirection 0 `
                    -ErrorAction Stop | Out-Null

                Write-Host "Enabled KV v2: $Namespace/$MountPath"
            }
            catch {
                throw "Failed to enable KV v2 in $Namespace."
            }
        }
        else {
            return
        }
    }

    # Retrieve the existing KV v2 configuration.

    try {
        $configuration = Invoke-RestMethod `
            -Method GET `
            -Uri "$baseUri/$MountPath/config" `
            -Headers $headers `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop
    }
    catch {
        throw "Failed to retrieve KV configuration in $Namespace."
    }

    $current = $configuration.data

    # Check whether configuration changes are required.

    if (
        [int]$current.max_versions -eq $MaxVersions -and
        $current.cas_required -eq $true
    ) {
        Write-Verbose "KV configuration already compliant."
        return
    }

    # Avoid reducing retention on an existing engine.

    $currentMaxVersions = [int]$current.max_versions

    if ($currentMaxVersions -eq 0) {
        $currentMaxVersions = 10
    }

    if ($MaxVersions -lt $currentMaxVersions) {
        throw 'Reducing existing KV version retention requires manual review.'
    }

    $body = @{
        max_versions = $MaxVersions
        cas_required = $true
    } | ConvertTo-Json -Compress

    if ($PSCmdlet.ShouldProcess(
            "$Namespace/$MountPath",
            'Configure KV version retention and mandatory CAS'
        )) {
        try {
            Invoke-RestMethod `
                -Method POST `
                -Uri "$baseUri/$MountPath/config" `
                -Headers $headers `
                -ContentType 'application/json' `
                -Body $body `
                -TimeoutSec 30 `
                -MaximumRedirection 0 `
                -ErrorAction Stop | Out-Null

            Write-Host "Configured KV v2: $Namespace/$MountPath"
        }
        catch {
            throw "Failed to configure KV v2 in $Namespace."
        }
    }
}
