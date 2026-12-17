#requires -Version 7.4

Set-StrictMode -Version Latest

# Resolve the templates relative to this file when dot-sourced.
$script:VaultPolicyDirectory = Join-Path $PSScriptRoot '../../policies'

function Get-VaultPolicyDocument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Response
    )

    if ($Response.PSObject.Properties['data'] -and
            $null -ne $Response.data -and
            $Response.data.PSObject.Properties['policy']) {
        return [string]$Response.data.policy
    }

    if ($Response.PSObject.Properties['policy']) {
        return [string]$Response.policy
    }

    throw 'Vault returned an unexpected ACL policy response.'
}

function Set-VaultPolicy {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [Alias('PolicyName')]
        [ValidatePattern('^[a-zA-Z0-9_-]+$')]
        [string]$Name,

        [Parameter(Mandatory)]
        [Alias('PolicyText', 'PolicyContent', 'Rules')]
        [ValidateNotNullOrEmpty()]
        [string]$Policy
    )

    $ErrorActionPreference = 'Stop'

    Assert-VaultNamespace -Session $Session -Namespace $Namespace

    if ([string]::IsNullOrWhiteSpace($Policy)) {
        throw "Policy '$Name' is empty."
    }

    $desired = ($Policy -replace "\r\n?", "`n").Trim()
    $apiPath = "sys/policies/acl/$Name"

    $current = Invoke-VaultApi `
        -Session $Session `
        -Namespace $Namespace `
        -Method GET `
        -Path $apiPath `
        -Allow404

    if ($null -ne $current) {
        $document = Get-VaultPolicyDocument -Response $current
        $existing = ($document -replace "\r\n?", "`n").Trim()

        if ($existing -ceq $desired) {
            Write-Host "[OK] Vault policy unchanged: $Namespace/$Name"
            return
        }
    }

    if (-not $PSCmdlet.ShouldProcess(
            "$Namespace/$Name",
            'Create or update Vault ACL policy'
    )) {
        return
    }

    Invoke-VaultApi `
        -Session $Session `
        -Namespace $Namespace `
        -Method POST `
        -Path $apiPath `
        -Body @{ policy = $desired } |
            Out-Null

    $verified = Invoke-VaultApi `
        -Session $Session `
        -Namespace $Namespace `
        -Method GET `
        -Path $apiPath

    if ($null -eq $verified) {
        throw "Unable to verify Vault policy: $Namespace/$Name"
    }

    $document = Get-VaultPolicyDocument -Response $verified
    if (($document -replace "\r\n?", "`n").Trim() -cne $desired) {
        throw "Vault policy verification failed: $Namespace/$Name"
    }

    Write-Host "[OK] Vault policy provisioned: $Namespace/$Name"
}

function Initialize-VaultServicePolicy {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [ValidateScript({ $_ -cmatch '^[a-z][a-z0-9-]{0,62}$' })]
        [string]$Provider,

        [string]$PolicyDirectory = $script:VaultPolicyDirectory
    )

    $ErrorActionPreference = 'Stop'

    Assert-VaultNamespace -Session $Session -Namespace $Namespace

    if ($Namespace -cnotmatch ('/' + [regex]::Escape($Provider) + '/(dev|prd)$')) {
        throw 'Target namespace must match the requested provider and environment.'
    }

    $templates = [ordered]@{
        'opentofu-deployment' = 'deployment.hcl'
        'configuration-sync'  = 'configuration-sync.hcl'
    }

    # Resolve and validate both templates before making changes.
    $documents = [ordered]@{}

    foreach ($name in $templates.Keys) {
        $path = Join-Path $PolicyDirectory $templates[$name]

        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Vault policy template not found: $path"
        }

        $document = Get-Content -LiteralPath $path -Raw -ErrorAction Stop

        if ([string]::IsNullOrWhiteSpace($document)) {
            throw "Vault policy template is empty: $path"
        }

        $document = $document.Replace('__PROVIDER__', $Provider)

        if ($document -cmatch '__[A-Z0-9_]+__') {
            throw "Unresolved placeholder in Vault policy template: $path"
        }

        if ($name -eq 'opentofu-deployment') {
            $providerPath = 'path\s+"kv/data/providers/' +
                    [regex]::Escape($Provider) + '"'

            if ($document -cnotmatch $providerPath) {
                throw "Deployment policy must include the exact provider secret path for '$Provider'."
            }
        }

        $documents[$name] = $document
    }

    foreach ($name in $documents.Keys) {
        if ($PSCmdlet.ShouldProcess(
                "$Namespace/$name",
                'Ensure service ACL policy'
        )) {
            Set-VaultPolicy `
                -Session $Session `
                -Namespace $Namespace `
                -Name $name `
                -Policy $documents[$name] `
                -Confirm:$false
        }
    }
}

# Retain the existing orchestrator interface, including the plural name.
Set-Alias -Name Initialize-VaultServicePolicies `
    -Value Initialize-VaultServicePolicy `
    -Scope Local
