#requires -Version 7.2

Set-StrictMode -Version Latest

function Set-VaultPolicy {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$PolicyName,

        [Parameter(Mandatory)]
        [string]$PolicyPath,

        [hashtable]$TemplateVariables = @{}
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

    if (-not (Test-Path -LiteralPath $PolicyPath -PathType Leaf)) {
        throw "Policy template not found: $PolicyPath"
    }

    # Load the HCL policy template.

    $policy = Get-Content `
        -LiteralPath $PolicyPath `
        -Raw

    # Replace template placeholders.

    foreach ($key in $TemplateVariables.Keys) {

        $value = [string]$TemplateVariables[$key]

        if ($value -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]*$') {
            throw "Invalid policy template variable: $key"
        }

        $policy = $policy.Replace(
            "__${key}__",
            $value
        )
    }

    # Prevent publishing incomplete policy templates.

    if ($policy -match '__[A-Z0-9_]+__') {
        throw "Unresolved placeholder in policy: $PolicyName"
    }

    if ([string]::IsNullOrWhiteSpace($policy)) {
        throw "Policy template is empty: $PolicyPath"
    }

    $headers = @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $Namespace
    }

    $uri = "$($Session.Address)/v1/sys/policies/acl/$PolicyName"

    # Retrieve the existing policy.

    $existingPolicy = $null

    try {
        $response = Invoke-RestMethod `
            -Method GET `
            -Uri $uri `
            -Headers $headers `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop

        $existingPolicy = [string]$response.data.policy
    }
    catch {
        $response = $_.Exception.Response

        if (
            $null -eq $response -or
            [int]$response.StatusCode -ne 404
        ) {
            throw "Failed to retrieve policy $PolicyName in $Namespace."
        }
    }

    # Normalise line endings before comparison.

    $desiredPolicy = $policy.Replace("`r`n", "`n").Trim()

    if ($null -ne $existingPolicy) {

        $currentPolicy = $existingPolicy.Replace(
            "`r`n",
            "`n"
        ).Trim()

        if ($currentPolicy -ceq $desiredPolicy) {
            Write-Verbose "Policy already compliant: $PolicyName"
            return
        }
    }

    $action = if ($null -eq $existingPolicy) {
        'Create Vault ACL policy'
    }
    else {
        'Update Vault ACL policy'
    }

    $body = @{
        policy = $desiredPolicy
    } | ConvertTo-Json -Compress

    if ($PSCmdlet.ShouldProcess(
            "$Namespace/$PolicyName",
            $action
        )) {
        try {
            Invoke-RestMethod `
                -Method PUT `
                -Uri $uri `
                -Headers $headers `
                -ContentType 'application/json' `
                -Body $body `
                -TimeoutSec 30 `
                -MaximumRedirection 0 `
                -ErrorAction Stop | Out-Null

            Write-Host "Reconciled policy: $Namespace/$PolicyName"
        }
        catch {
            throw "Failed to publish policy $PolicyName in $Namespace."
        }
    }
}

function Initialize-VaultServicePolicy {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$Provider,

        [string]$PoliciesDirectory = (
            Join-Path $PSScriptRoot '../../policies'
        )
    )

    $ErrorActionPreference = 'Stop'

    $deploymentPolicy = Join-Path `
        $PoliciesDirectory `
        'deployment.hcl'

    $configurationPolicy = Join-Path `
        $PoliciesDirectory `
        'configuration-sync.hcl'

    foreach ($path in @(
            $deploymentPolicy
            $configurationPolicy
        )) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Required policy template not found: $path"
        }
    }

    # Deployment pipeline read-only policy.

    Set-VaultPolicy `
        -Session $Session `
        -Namespace $Namespace `
        -PolicyName 'opentofu-deployment' `
        -PolicyPath $deploymentPolicy `
        -TemplateVariables @{
        PROVIDER = $Provider
    } `
        -WhatIf:$WhatIfPreference

    # Environment configuration synchronisation policy.

    Set-VaultPolicy `
        -Session $Session `
        -Namespace $Namespace `
        -PolicyName 'configuration-sync' `
        -PolicyPath $configurationPolicy `
        -WhatIf:$WhatIfPreference
}
