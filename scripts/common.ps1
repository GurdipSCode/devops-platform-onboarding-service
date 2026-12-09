#requires -Version 7.2

Set-StrictMode -Version Latest

# =========================================================
# Namespace validation
# =========================================================

function Assert-VaultNamespace {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace
    )

    $Namespace = $Namespace.Trim('/')

    if (
        $Namespace -notmatch
        '^[a-zA-Z0-9_-]+(/[a-zA-Z0-9_-]+)*$'
    ) {
        throw 'Invalid Vault namespace format.'
    }

    $authNamespace = $Session.Namespace.Trim('/')

    if (
        $Namespace -cne $authNamespace -and
        -not $Namespace.StartsWith(
            "$authNamespace/",
            [StringComparison]::Ordinal
        )
    ) {
        throw (
            "Namespace $Namespace is outside the " +
            'authenticated namespace.'
        )
    }
}

# =========================================================
# HTTPS URL validation
# =========================================================

function Assert-HttpsUri {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Uri
    )

    $parsedUri = $null

    if (
        -not [Uri]::TryCreate(
            $Uri,
            [UriKind]::Absolute,
            [ref]$parsedUri
        ) -or
        $parsedUri.Scheme -ne 'https' -or
        -not $parsedUri.Host -or
        $parsedUri.UserInfo -or
        $parsedUri.Fragment
    ) {
        throw 'A valid HTTPS URI is required.'
    }
}

# =========================================================
# Service naming conventions
# =========================================================

function Get-ServiceNaming {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$Provider,

        [Parameter(Mandatory)]
        [ValidateSet('dev', 'prd')]
        [string]$Environment,

        [string]$ParentNamespace = 'DevOps/opentofu-services'
    )

    $ParentNamespace = $ParentNamespace.Trim('/')

    $prefix = (
        "devops_terraform_services_${Provider}_${Environment}"
    ).ToLowerInvariant().Replace('-', '_')

    return [pscustomobject]@{
        Provider           = $Provider
        Environment        = $Environment

        Namespace          = "$ParentNamespace/$Provider/$Environment"

        MountPath          = 'kv'
        ConfigurationPath  = 'config'
        BackendPath        = 'backend'
        ProviderSecretPath = "providers/$Provider"

        DeploymentPolicy   = 'opentofu-deployment'
        ConfigurationPolicy = 'configuration-sync'

        DeploymentRole     = 'buildkite-deployment'
        ConfigurationRole  = 'configuration-sync'

        PipelineName       = "terraform-deploy-$Provider-$Environment"
        PipelineSlug       = "terraform-deploy-$Provider-$Environment"

        RoleIdKey          = "${prefix}_roleid"
        SecretIdKey        = "${prefix}_secretid"

        ConfigRoleIdKey    = "${prefix}_config_roleid"
        ConfigSecretIdKey  = "${prefix}_config_secretid"
    }
}

# =========================================================
# Generic REST API client
# =========================================================

function Invoke-PlatformApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet(
            'GET',
            'POST',
            'PUT',
            'PATCH',
            'DELETE',
            'LIST'
        )]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Uri,

        [hashtable]$Headers = @{},

        $Body = $null,

        [switch]$Allow404,

        [ValidateRange(5, 120)]
        [int]$TimeoutSec = 30
    )

    $ErrorActionPreference = 'Stop'

    Assert-HttpsUri -Uri $Uri

    $requestHeaders = @{}

    foreach ($key in $Headers.Keys) {
        $requestHeaders[$key] = $Headers[$key]
    }

    $requestHeaders['Accept'] = 'application/json'

    $arguments = @{
        Uri                = $Uri
        Method             = $Method
        Headers            = $requestHeaders
        TimeoutSec         = $TimeoutSec
        MaximumRedirection = 0
        ErrorAction        = 'Stop'
    }

    if ($Method -eq 'LIST') {
        $arguments.Remove('Method')
        $arguments.CustomMethod = 'LIST'
    }

    if ($null -ne $Body) {

        $arguments.ContentType = 'application/json'

        $arguments.Body = ConvertTo-Json `
            -InputObject $Body `
            -Depth 30 `
            -Compress
    }

    try {

        Invoke-RestMethod @arguments

    }
    catch {

        $responseProperty = $_.Exception.PSObject.Properties[
            'Response'
        ]

        $response = if ($responseProperty) {
            $responseProperty.Value
        }
        else {
            $null
        }

        $statusCode = if ($null -ne $response) {
            [int]$response.StatusCode
        }
        else {
            $null
        }

        if ($Allow404 -and $statusCode -eq 404) {
            return $null
        }

        $status = if ($null -ne $statusCode) {
            $statusCode
        }
        else {
            'Unknown'
        }

        $requestUri = [Uri]$Uri

        # Do not include query parameters, headers,
        # request bodies or response bodies in errors.

        throw (
            "API request failed: $Method " +
            "$($requestUri.Host)$($requestUri.AbsolutePath) " +
            "(HTTP $status)"
        )
    }
    finally {

        $requestHeaders.Clear()
        $arguments.Clear()
    }
}

# =========================================================
# Authenticated Vault API client
# =========================================================

function Invoke-VaultApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [ValidateSet(
            'GET',
            'POST',
            'PUT',
            'PATCH',
            'DELETE',
            'LIST'
        )]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Path,

        $Body = $null,

        [switch]$Allow404
    )

    Assert-VaultNamespace `
        -Session $Session `
        -Namespace $Namespace

    if ([string]::IsNullOrWhiteSpace($Session.Token)) {
        throw 'An authenticated Vault session is required.'
    }

    $Path = $Path.Trim('/')

    if (
        $Path -notmatch '^[a-zA-Z0-9_./-]+$' -or
        $Path.Split('/') -contains '..' -or
        $Path.Split('/') -contains '.'
    ) {
        throw 'Invalid Vault API path.'
    }

    $address = $Session.Address.TrimEnd('/')

    $headers = @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $Namespace.Trim('/')
    }

    try {

        Invoke-PlatformApi `
            -Method $Method `
            -Uri "$address/v1/$Path" `
            -Headers $headers `
            -Body $Body `
            -Allow404:$Allow404

    }
    finally {

        $headers.Clear()
    }
}

# =========================================================
# Vault KV v2: Read secret
# =========================================================

function Get-VaultKvSecret {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [string]$Path,

        [string]$MountPath = 'kv',

        [switch]$Allow404
    )

    $response = Invoke-VaultApi `
        -Session $Session `
        -Namespace $Namespace `
        -Method GET `
        -Path "$MountPath/data/$Path" `
        -Allow404:$Allow404

    if ($null -eq $response) {
        return $null
    }

    $data = @{}

    foreach ($property in $response.data.data.PSObject.Properties) {
        $data[$property.Name] = $property.Value
    }

    return [pscustomobject]@{
        Data         = $data
        Version      = [int]$response.data.metadata.version
        CreatedTime  = $response.data.metadata.created_time
        DeletionTime = $response.data.metadata.deletion_time
        Destroyed    = [bool]$response.data.metadata.destroyed
    }
}

# =========================================================
# Vault KV v2: Read metadata
# =========================================================

function Get-VaultKvMetadata {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [string]$Path,

        [string]$MountPath = 'kv',

        [switch]$Allow404
    )

    $response = Invoke-VaultApi `
        -Session $Session `
        -Namespace $Namespace `
        -Method GET `
        -Path "$MountPath/metadata/$Path" `
        -Allow404:$Allow404

    if ($null -eq $response) {
        return $null
    }

    return $response.data
}

# =========================================================
# Vault KV v2: Create or update with CAS
# =========================================================

function Set-VaultKvSecret {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [hashtable]$Data,

        [Parameter(Mandatory)]
        [ValidateRange(0, 2147483647)]
        [int]$Cas,

        [string]$MountPath = 'kv'
    )

    if ($Data.Count -eq 0) {
        throw 'Vault secret data cannot be empty.'
    }

    Assert-VaultNamespace `
        -Session $Session `
        -Namespace $Namespace

    $operation = if ($Cas -eq 0) {
        'Create new Vault KV secret'
    }
    else {
        "Update Vault KV secret at expected version $Cas"
    }

    if (-not $PSCmdlet.ShouldProcess(
        "$Namespace/$MountPath/$Path",
        $operation
    )) {
        return
    }

    $payload = @{
        options = @{
            cas = $Cas
        }

        data = $Data
    }

    try {

        $response = Invoke-VaultApi `
            -Session $Session `
            -Namespace $Namespace `
            -Method POST `
            -Path "$MountPath/data/$Path" `
            -Body $payload

        Write-Verbose (
            "Vault KV secret written: $Namespace/$MountPath/$Path"
        )

        return [pscustomobject]@{
            Namespace = $Namespace
            MountPath = $MountPath
            Path      = $Path
            Version   = [int]$response.data.version
        }

    }
    finally {

        $payload.Clear()
    }
}

# =========================================================
# Vault KV v2: Create only
# =========================================================

function New-VaultKvSecret {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [hashtable]$Data,

        [string]$MountPath = 'kv'
    )

    if ($PSCmdlet.ShouldProcess(
        "$Namespace/$MountPath/$Path",
        'Create Vault secret without overwriting'
    )) {

        Set-VaultKvSecret `
            -Session $Session `
            -Namespace $Namespace `
            -Path $Path `
            -MountPath $MountPath `
            -Data $Data `
            -Cas 0 `
            -Confirm:$false
    }
}

# =========================================================
# Validate required secret fields
# =========================================================

function Assert-VaultKvFields {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [hashtable]$Data,

        [Parameter(Mandatory)]
        [string[]]$RequiredFields
    )

    foreach ($field in $RequiredFields) {

        if (-not $Data.ContainsKey($field)) {
            throw "Required Vault secret field missing: $field"
        }

        if (
            [string]::IsNullOrWhiteSpace(
                [string]$Data[$field]
            )
        ) {
            throw "Required Vault secret field is empty: $field"
        }
    }
}

# =========================================================
# Secure random password generation
# =========================================================

function New-SecurePassword {
    [CmdletBinding()]
    param(
        [ValidateRange(32, 128)]
        [int]$ByteLength = 48
    )

    $bytes = [byte[]]::new($ByteLength)

    try {

        [System.Security.Cryptography.RandomNumberGenerator]::Fill(
            $bytes
        )

        return [Convert]::ToBase64String($bytes).
            TrimEnd('=').
            Replace('+', '-').
            Replace('/', '_')

    }
    finally {

        [Array]::Clear(
            $bytes,
            0,
            $bytes.Length
        )
    }
}

# =========================================================
# Convert SecureString for API submission
# =========================================================

function ConvertFrom-PlatformSecureString {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Security.SecureString]$SecureValue
    )

    $pointer = [IntPtr]::Zero

    try {

        $pointer = [Runtime.InteropServices.Marshal]::
            SecureStringToBSTR($SecureValue)

        return [Runtime.InteropServices.Marshal]::
            PtrToStringBSTR($pointer)

    }
    finally {

        if ($pointer -ne [IntPtr]::Zero) {

            [Runtime.InteropServices.Marshal]::
                ZeroFreeBSTR($pointer)
        }
    }
}

# =========================================================
# Environment variable cleanup
# =========================================================

function Clear-PlatformEnvironment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Names
    )

    foreach ($name in $Names) {

        if ($name -notmatch '^[a-zA-Z_][a-zA-Z0-9_]*$') {
            throw 'Invalid environment variable name.'
        }

        [Environment]::SetEnvironmentVariable(
            $name,
            $null,
            [EnvironmentVariableTarget]::Process
        )
    }
}
