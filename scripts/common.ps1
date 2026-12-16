#requires -Version 7.4
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-HttpsUri {
    param([Parameter(Mandatory)][string]$Uri)
    $parsed = $null
    if (-not [uri]::TryCreate($Uri, [UriKind]::Absolute, [ref]$parsed) -or
        $parsed.Scheme -notin @('http', 'https') -or
        -not $parsed.Host -or $parsed.UserInfo) {
        throw 'A valid HTTP or HTTPS URI is required.'
    }
}

function Assert-VaultNamespace {
    param(
        [Parameter(Mandatory)]
        $Session,

        [Parameter(Mandatory)]
        [string]$Namespace
    )
    $parent = ([string]$Session.Namespace).Trim('/')
    if ($Namespace -notmatch '^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$' -or
        -not $parent -or
        ($Namespace -cne $parent -and -not $Namespace.StartsWith("$parent/", [StringComparison]::Ordinal))) {
        throw 'Namespace is outside the authorised session namespace.'
    }
}

function Invoke-PlatformApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'LIST')]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Uri,

        [hashtable]$Headers = @{},

        $Body = $null,

        [switch]$Allow404,

        [int]$TimeoutSec = 30
    )
    Assert-HttpsUri -Uri $Uri
    $argsMap = @{
        Uri                = $Uri
        Headers            = $Headers
        TimeoutSec         = $TimeoutSec
        MaximumRedirection = 0
        ErrorAction        = 'Stop'
    }
    if ($Method -eq 'LIST') {
        $argsMap.CustomMethod = 'LIST'
    }
    else {
        $argsMap.Method = $Method
    }
    if ($null -ne $Body) {
        $argsMap.ContentType = 'application/json'
        $argsMap.Body = ConvertTo-Json -InputObject $Body -Depth 30 -Compress
    }
    try {
        Invoke-RestMethod @argsMap
    }
    catch {
        $status = $null
        if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) {
            $status = [int]$_.Exception.Response.StatusCode
        }
        if ($Allow404 -and $status -eq 404) { return $null }
        throw "Platform API request failed: $Method (HTTP status: $status)."
    }
}

function Invoke-VaultApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Path,

        $Body = $null,

        [switch]$Allow404
    )
    Assert-VaultNamespace -Session $Session -Namespace $Namespace
    Assert-HttpsUri -Uri $Session.Address
    if (-not $Session.Token) { throw 'Vault session token is missing.' }
    if ($Path -match '(^|/)\.\.(/|$)' -or $Path.StartsWith('/')) { throw 'Invalid Vault API path.' }
    $headers = @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $Namespace
    }
    Invoke-PlatformApi -Method $Method -Uri "$($Session.Address.TrimEnd('/'))/v1/$Path" `
        -Headers $headers -Body $Body -Allow404:$Allow404
}

function Get-VaultKvSecret {
    param(
        $Session,
        [string]$Namespace,
        [string]$Path,
        [string]$MountPath = 'kv',
        [switch]$Allow404
    )
    $r = Invoke-VaultApi -Session $Session -Namespace $Namespace -Method GET `
        -Path "$MountPath/data/$Path" -Allow404:$Allow404
    if ($null -eq $r) { return $null }
    $data = $r.data.data | ConvertTo-Json -Depth 30 | ConvertFrom-Json -AsHashtable
    [pscustomobject]@{
        Data         = $data
        Version      = $r.data.metadata.version
        CreatedTime  = $r.data.metadata.created_time
        DeletionTime = $r.data.metadata.deletion_time
        Destroyed    = $r.data.metadata.destroyed
    }
}

function Get-VaultKvMetadatum {
    param(
        $Session,
        [string]$Namespace,
        [string]$Path,
        [string]$MountPath = 'kv',
        [switch]$Allow404
    )
    $r = Invoke-VaultApi -Session $Session -Namespace $Namespace -Method GET `
        -Path "$MountPath/metadata/$Path" -Allow404:$Allow404
    if ($null -ne $r) { $r.data }
}

function Set-VaultKvSecret {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        $Session,
        [string]$Namespace,
        [string]$Path,
        [string]$MountPath = 'kv',
        [hashtable]$Data,

        [Parameter(Mandatory)]
        [ValidateRange(0, 2147483647)]
        [int]$Cas
    )
    if ($PSCmdlet.ShouldProcess("$Namespace/$MountPath/$Path", 'Write KV secret')) {
        $body = @{
            options = @{ cas = $Cas }
            data    = $Data
        }
        Invoke-VaultApi -Session $Session -Namespace $Namespace -Method POST `
            -Path "$MountPath/data/$Path" -Body $body | Out-Null
    }
}

function New-VaultKvSecret {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        $Session,
        [string]$Namespace,
        [string]$Path,
        [string]$MountPath = 'kv',
        [hashtable]$Data
    )
    if ($PSCmdlet.ShouldProcess("$Namespace/$MountPath/$Path", 'Create KV secret')) {
        Set-VaultKvSecret -Session $Session -Namespace $Namespace -Path $Path -MountPath $MountPath `
            -Data $Data -Cas 0 -Confirm:$false
    }
}

function Assert-VaultKvField {
    param(
        [System.Collections.IDictionary]$Data,
        [string[]]$Fields
    )
    foreach ($field in $Fields) {
        if (-not $Data.Contains($field) -or [string]::IsNullOrWhiteSpace([string]$Data[$field])) {
            throw "Missing Vault field: $field"
        }
    }
}

function Get-ServiceNaming {
    param(
        [string]$Provider,
        [string]$Environment,
        [string]$ParentNamespace = 'DevOps/opentofu-services'
    )
    if ($Provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$' -or $Environment -notin @('dev', 'prd')) {
        throw 'Invalid provider or environment.'
    }
    $prefix = "devops_terraform_services_${Provider}_${Environment}".Replace('-', '_').ToLowerInvariant()
    [pscustomobject]@{
        Provider            = $Provider
        Environment         = $Environment
        Namespace           = "$ParentNamespace/$Provider/$Environment"
        MountPath           = 'kv'
        ConfigurationPath   = 'config'
        MappingsPath        = 'mappings'
        BackendPath         = 'backend'
        ProviderSecretPath  = "providers/$Provider"
        DeploymentPolicy    = 'opentofu-deployment'
        ConfigurationPolicy = 'configuration-sync'
        DeploymentRole      = 'buildkite-deployment'
        ConfigurationRole   = 'configuration-sync'
        PipelineName        = "terraform-deploy-$Provider-$Environment"
        PipelineSlug        = "terraform-deploy-$Provider-$Environment"
        RoleIdKey           = "${prefix}_roleid"
        SecretIdKey         = "${prefix}_secretid"
        ConfigRoleIdKey     = "${prefix}_config_roleid"
        ConfigSecretIdKey   = "${prefix}_config_secretid"
    }
}

function New-SecurePassword {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only generates a value in memory; no system state is changed.'
    )]
    param([ValidateRange(16, 1024)][int]$ByteLength = 48)
    $bytes = [Security.Cryptography.RandomNumberGenerator]::GetBytes($ByteLength)
    try {
        [Convert]::ToBase64String($bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
    }
    finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
    }
}

function ConvertFrom-PlatformSecureString {
    param([Parameter(Mandatory)][securestring]$SecureString)
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecureString)
    try {
        [Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr)
    }
}

function Clear-PlatformEnvironment {
    param([string[]]$Names)
    foreach ($name in $Names) {
        [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
}
