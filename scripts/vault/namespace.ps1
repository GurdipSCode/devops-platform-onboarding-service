#requires -Version 7.2

Set-StrictMode -Version Latest

function New-VaultNamespace {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Namespace
    )

    $ErrorActionPreference = 'Stop'

    $Namespace = $Namespace.Trim('/')
    $segments = $Namespace.Split('/')

    foreach ($segment in $segments) {
        if ($segment -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]*$') {
            throw "Invalid namespace segment: $segment"
        }
    }

    $authNamespace = $Session.Namespace.Trim('/')

    if ($Namespace -eq $authNamespace) {
        return
    }

    if (-not $Namespace.StartsWith(
            "$authNamespace/",
            [StringComparison]::Ordinal
        )) {
        throw "Target namespace must be beneath $authNamespace."
    }

    $relativePath = $Namespace.Substring(
        $authNamespace.Length + 1
    )

    $relativeSegments = $relativePath.Split('/')
    $parentNamespace = $authNamespace

    foreach ($segment in $relativeSegments) {

        $targetNamespace = "$parentNamespace/$segment"

        $headers = @{
            'X-Vault-Token'     = $Session.Token
            'X-Vault-Namespace' = $parentNamespace
        }

        $uri = "$($Session.Address)/v1/sys/namespaces/$segment"

        $exists = $false

        try {
            Invoke-RestMethod `
                -Method GET `
                -Uri $uri `
                -Headers $headers `
                -TimeoutSec 30 `
                -MaximumRedirection 0 `
                -ErrorAction Stop | Out-Null

            $exists = $true
        }
        catch {
            $response = $_.Exception.Response

            if (
                $null -eq $response -or
                [int]$response.StatusCode -ne 404
            ) {
                throw "Failed to inspect namespace: $targetNamespace"
            }
        }

        if ($exists) {
            Write-Verbose "Namespace already exists: $targetNamespace"

            $parentNamespace = $targetNamespace
            continue
        }

        if ($PSCmdlet.ShouldProcess(
                $targetNamespace,
                'Create Vault namespace'
            )) {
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

                Write-Host "Created namespace: $targetNamespace"
            }
            catch {
                throw "Failed to create namespace: $targetNamespace"
            }
        }
        else {
            # Descendants cannot be inspected until their
            # parent namespace has been created.

            Write-Verbose "Remaining namespace path: $Namespace"
            return
        }

        $parentNamespace = $targetNamespace
    }
}

function Initialize-VaultServiceNamespace {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$Provider,

        [ValidateSet('dev', 'prd')]
        [string[]]$Environment = @('dev', 'prd'),

        [string]$ParentNamespace = 'DevOps/opentofu-services'
    )

    $ErrorActionPreference = 'Stop'

    $ParentNamespace = $ParentNamespace.Trim('/')
    $providerNamespace = "$ParentNamespace/$Provider"

    foreach ($envName in $Environment) {

        $targetNamespace = "$providerNamespace/$envName"

        New-VaultNamespace `
            -Session $Session `
            -Namespace $targetNamespace `
            -WhatIf:$WhatIfPreference
    }
}
