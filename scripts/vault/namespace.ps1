#requires -Version 7.4

Set-StrictMode -Version Latest

function New-VaultNamespace {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$')]
        [string]$Namespace
    )

    Assert-VaultNamespace -Session $Session -Namespace $Namespace

    $root = ([string]$Session.Namespace).Trim('/')

    if ($Namespace -ceq $root) {
        return
    }

    $relativePath = $Namespace.Substring($root.Length + 1)
    $parent = $root

    foreach ($segment in $relativePath.Split('/')) {
        $child = "$parent/$segment"
        $apiPath = "sys/namespaces/$segment"

        $existing = Invoke-VaultApi `
            -Session $Session `
            -Namespace $parent `
            -Method GET `
            -Path $apiPath `
            -Allow404

        if ($null -ne $existing) {
            Write-Verbose "Vault namespace already exists: $child"
            $parent = $child
            continue
        }

        if (-not $PSCmdlet.ShouldProcess($child, 'Create Vault namespace')) {
            # Descendants cannot be queried until their parent exists.
            return
        }

        Invoke-VaultApi `
            -Session $Session `
            -Namespace $parent `
            -Method POST `
            -Path $apiPath `
            -Body @{} |
                Out-Null

        $created = Invoke-VaultApi `
            -Session $Session `
            -Namespace $parent `
            -Method GET `
            -Path $apiPath

        if ($null -eq $created) {
            throw "Unable to verify Vault namespace: $child"
        }

        Write-Host "[OK] Vault namespace created: $child"

        $parent = $child
    }
}

function Initialize-VaultServiceNamespace {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [ValidateScript({ $_ -cmatch '^[a-z][a-z0-9-]{0,62}$' })]
        [string]$Provider,

        [ValidateSet('dev', 'prd')]
        [string[]]$Environment = @('dev', 'prd'),

        [ValidatePattern('^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$')]
        [string]$ParentNamespace = 'DevOps/opentofu-services'
    )

    Assert-VaultNamespace -Session $Session -Namespace $ParentNamespace

    foreach ($environmentName in ($Environment | Select-Object -Unique)) {
        $target = "$ParentNamespace/$Provider/$($environmentName.ToLowerInvariant())"

        if ($PSCmdlet.ShouldProcess($target, 'Ensure Vault service namespace exists')) {
            New-VaultNamespace `
                -Session $Session `
                -Namespace $target `
                -Confirm:$false
        }
    }
}

# Preserve the function name used by the onboarding orchestrator.
# The canonical singular name also satisfies PSScriptAnalyzer.
Set-Alias -Name Initialize-VaultServiceNamespaces `
    -Value Initialize-VaultServiceNamespace `
    -Scope Local
