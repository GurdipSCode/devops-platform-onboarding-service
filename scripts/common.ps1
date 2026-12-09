#requires -Version 7.2

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:VaultToken = $null

function Invoke-Api(
    $Method,
    $Uri,
    $Headers,
    $Body = $null,
    [switch]$Allow404
) {
    $arguments = @{
        Method      = $Method
        Uri         = $Uri
        Headers     = $Headers
        ErrorAction = 'Stop'
    }

    if ($null -ne $Body) {
        $arguments.ContentType = 'application/json'
        $arguments.Body = ConvertTo-Json $Body -Depth 20 -Compress
    }

    try {
        Invoke-RestMethod @arguments
    }
    catch {
        if (
            $Allow404 -and
            $_.Exception.Response -and
            [int]$_.Exception.Response.StatusCode -eq 404
        ) {
            return $null
        }

        throw "API request failed: $Method $Uri ($($_.Exception.Message))"
    }
}

function Start-VaultSession {

    foreach ($name in @(
        'VAULT_ADDR'
        'VAULT_AUTH_NAMESPACE'
        'VAULT_APPROLE_ROLE_ID'
        'VAULT_APPROLE_SECRET_ID'
    )) {
        if (-not [Environment]::GetEnvironmentVariable($name)) {
            throw "Missing $name"
        }
    }

    $script:VaultAddr = $env:VAULT_ADDR.TrimEnd('/')

    if (-not $script:VaultAddr.StartsWith('https://')) {
        throw 'VAULT_ADDR must use trusted HTTPS.'
    }

    $login = Invoke-Api `
        POST `
        "$script:VaultAddr/v1/auth/approle/login" `
        @{
            'X-Vault-Namespace' = $env:VAULT_AUTH_NAMESPACE
        } `
        @{
            role_id   = $env:VAULT_APPROLE_ROLE_ID
            secret_id = $env:VAULT_APPROLE_SECRET_ID
        }

    $script:VaultToken = [string]$login.auth.client_token

    if (-not $script:VaultToken) {
        throw 'Vault returned no client token.'
    }
}

function Vault(
    $Method,
    $Namespace,
    $Path,
    $Body = $null,
    [switch]$Allow404
) {
    Invoke-Api `
        $Method `
        "$script:VaultAddr/v1/$Path" `
        @{
            'X-Vault-Token'     = $script:VaultToken
            'X-Vault-Namespace' = $Namespace
        } `
        $Body `
        -Allow404:$Allow404
}

function Stop-VaultSession {

    if ($script:VaultToken) {
        try {
            Vault `
                POST `
                $env:VAULT_AUTH_NAMESPACE `
                'auth/token/revoke-self' `
                @{} | Out-Null
        }
        catch {
            Write-Warning 'Could not revoke onboarding token; its configured TTL applies.'
        }
    }

    $script:VaultToken = $null
}

function Get-ServicePlan($ParentNamespace) {

    $parent = $ParentNamespace.Trim('/')

    $response = Vault `
        GET `
        $parent `
        'sys/namespaces?list=true'

    $result = @()
    $seen = @()

    foreach ($child in $response.data.keys) {

        $childName = ([string]$child).Trim('/')

        if (
            $childName -notmatch
            '^devops-opentofu-services-([a-z0-9][a-z0-9-]*)$'
        ) {
            continue
        }

        $service = $Matches[1]

        if ($Provider -and $service -ne $Provider) {
            continue
        }

        $serviceNs = "$parent/$childName"

        $children = Vault `
            GET `
            $serviceNs `
            'sys/namespaces?list=true'

        $envNames = @(
            $children.data.keys | ForEach-Object {
                ([string]$_).Trim('/')
            }
        )

        foreach ($environment in 'dev', 'prd') {

            if ($environment -notin $envNames) {
                throw "Missing environment namespace $serviceNs/$environment"
            }

            $ns = "$serviceNs/$environment"

            # Validate KV v2 secrets engine.

            $mounts = Vault GET $ns 'sys/mounts'

            $mountData = $mounts

            if ($mounts.PSObject.Properties['data']) {
                $mountData = $mounts.data
            }

            $kv = $mountData.PSObject.Properties['kv/']

            if (
                -not $kv -or
                $kv.Value.type -ne 'kv' -or
                $kv.Value.options.version -ne '2'
            ) {
                throw "KV v2 at kv required in $ns"
            }

            # Validate AppRole authentication method.

            $auth = Vault GET $ns 'sys/auth'

            $authData = $auth

            if ($auth.PSObject.Properties['data']) {
                $authData = $auth.data
            }

            $approle = $authData.PSObject.Properties['approle/']

            if (
                -not $approle -or
                $approle.Value.type -ne 'approle'
            ) {
                throw "AppRole at approle required in $ns"
            }

            # Generate a Buildkite secret suffix.

            $suffix = (
                $service + '_' + $environment
            ).ToUpperInvariant().Replace('-', '_')

            if ($suffix -in $seen) {
                throw "Buildkite secret key collision for $suffix"
            }

            $seen += $suffix

            $result += [pscustomobject]@{
                Service      = $service
                Environment  = $environment
                Namespace    = $ns
                Suffix       = $suffix
                PipelineSlug = "devops-terraform-services-$service"
            }
        }
    }

    if (-not $result.Count) {
        throw "No matching service namespaces under $parent"
    }

    foreach ($item in $result) {
        $item
    }
}

function Get-Kv($Namespace, $Path) {

    Vault `
        GET `
        $Namespace `
        "kv/data/$Path" `
        -Allow404
}

function Write-NewKv($Namespace, $Path, $Data) {

    Vault `
        POST `
        $Namespace `
        "kv/data/$Path" `
        @{
            options = @{
                cas = 0
            }
            data = $Data
        } | Out-Null
}

function Require-KvFields($Secret, $Fields, $Location) {

    if (-not $Secret) {
        throw "Missing secret $Location"
    }

    foreach ($name in $Fields) {

        $property = $Secret.data.data.PSObject.Properties[$name]

        if (
            -not $property -or
            [string]::IsNullOrWhiteSpace([string]$property.Value)
        ) {
            throw "Missing field $name in $Location"
        }
    }
}

function New-Password {

    $bytes = [byte[]]::new(36)

    [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)

    [Convert]::ToBase64String($bytes)
}
