#requires -Version 7.4

function Initialize-VaultProviderMapping {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Definition,

        [string]$MountPath = 'kv'
    )

    Assert-VaultNamespace `
        -Session $Session `
        -Namespace $Namespace

    Assert-ProviderDefinition -Definition $Definition

    $provider = [string]$Definition.provider
    $escapedProvider = [regex]::Escape($provider)

    if ($Namespace -cnotmatch "^DevOps/opentofu-services/$escapedProvider/(dev|prd)$") {
        throw "Namespace does not match provider: $provider"
    }

    if ($MountPath -cne 'kv') {
        throw "Unsupported secrets engine: $MountPath"
    }

    $path = "$MountPath/data/mappings"

    $desired = [ordered]@{
        schema_version = 1
        provider       = $provider

        configuration  = @(
            foreach ($mapping in $Definition.configuration) {
                [ordered]@{
                    field               = $mapping.field
                    environmentVariable = $mapping.environmentVariable
                    type                = $mapping.type
                    required            = $mapping.required
                }
            }
        )

        credentials    = @(
            foreach ($mapping in $Definition.credentials) {
                [ordered]@{
                    field               = $mapping.field
                    environmentVariable = $mapping.environmentVariable
                    required            = $mapping.required
                }
            }
        )
    }

    $existing = Invoke-VaultApi `
        -Session $Session `
        -Namespace $Namespace `
        -Method GET `
        -Path $path `
        -Allow404

    $cas = 0

    if ($null -ne $existing) {

        $cas = [int]$existing.data.metadata.version

        $current = $existing.data.data

        $normalized = [ordered]@{
            schema_version = $current.schema_version
            provider       = $current.provider

            configuration  = @(
                foreach ($mapping in $current.configuration) {
                    [ordered]@{
                        field               = $mapping.field
                        environmentVariable = $mapping.environmentVariable
                        type                = $mapping.type
                        required            = $mapping.required
                    }
                }
            )

            credentials    = @(
                foreach ($mapping in $current.credentials) {
                    [ordered]@{
                        field               = $mapping.field
                        environmentVariable = $mapping.environmentVariable
                        required            = $mapping.required
                    }
                }
            )
        }

        $currentJson = ConvertTo-Json `
            -InputObject $normalized `
            -Depth 20 `
            -Compress

        $desiredJson = ConvertTo-Json `
            -InputObject $desired `
            -Depth 20 `
            -Compress

        if ($currentJson -ceq $desiredJson) {
            Write-Verbose "Provider mappings already configured: $Namespace"
            return
        }
    }

    $body = @{
        options = @{
            cas = $cas
        }

        data    = $desired
    }

    if ($PSCmdlet.ShouldProcess(
            "$Namespace/$MountPath/mappings",
            'Write provider mappings'
        )) {
        $null = Invoke-VaultApi `
            -Session $Session `
            -Namespace $Namespace `
            -Method POST `
            -Path $path `
            -Body $body
    }
}