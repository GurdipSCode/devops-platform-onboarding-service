#requires -Version 7.4
function Initialize-VaultProviderSecret {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        $Session,
        [string]$Namespace,
        [string]$Provider,
        [System.Collections.IDictionary]$Definition,
        [hashtable]$Credentials = @{},
        [string]$MountPath = 'kv'
    )
    Assert-ProviderDefinition -Definition $Definition
    if ($Provider -cne $Definition.provider -or
        $Namespace -cnotmatch "^DevOps/opentofu-services/$([regex]::Escape($Provider))/(dev|prd)$" -or
        $MountPath -cne 'kv') {
        throw 'Provider secret target mismatch.'
    }
    $path = "providers/$Provider"
    $existing = Get-VaultKvMetadatum -Session $Session -Namespace $Namespace -Path $path `
        -MountPath $MountPath -Allow404
    if ($null -ne $existing) { return }
    if (-not $PSCmdlet.ShouldProcess("$Namespace/$MountPath/$path", 'Create provider credentials')) { return }
    $data = @{}
    try {
        foreach ($mapping in $Definition.credentials) {
            $field = $mapping.field
            $secret = $Credentials[$field]
            if ($null -eq $secret -and $mapping.required) {
                if ($env:BUILDKITE -eq 'true') { throw "Missing credential: $field" }
                $secret = Read-Host -Prompt "Enter $field" -AsSecureString
            }
            if ($null -eq $secret) { continue }
            if ($secret -isnot [securestring] -or $secret.Length -eq 0) { throw "Invalid credential: $field" }
            $data[$field] = ConvertFrom-PlatformSecureString -SecureString $secret
        }
        if ($data.Count -gt 0) {
            New-VaultKvSecret -Session $Session -Namespace $Namespace -Path $path -MountPath $MountPath `
                -Data $data -Confirm:$false
        }
    }
    finally {
        $data.Clear()
    }
}
