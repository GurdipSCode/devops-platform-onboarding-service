#requires -Version 7.2

Set-StrictMode -Version Latest

. "$PSScriptRoot/pipeline.ps1"
. "$PSScriptRoot/secrets.ps1"

function Rotate-BuildkiteAppRoleSecret {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$Provider,

        [Parameter(Mandatory)]
        [ValidateSet('dev', 'prd')]
        [string]$Environment,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$Organisation,

        [Parameter(Mandatory)]
        [guid]$ClusterId,

        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$RoleName = 'buildkite-deployment',

        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$AuthMount = 'approle',

        [string]$ParentNamespace = 'DevOps/opentofu-services',

        [string]$SourceNamespace = 'DevOps'
    )

    $ErrorActionPreference = 'Stop'

    $ParentNamespace = $ParentNamespace.Trim('/')

    $namespace = "$ParentNamespace/$Provider/$Environment"

    $authNamespace = $Session.Namespace.Trim('/')

    # Validate namespace boundary.

    if (
        $namespace -cne $authNamespace -and
        -not $namespace.StartsWith(
            "$authNamespace/",
            [StringComparison]::Ordinal
        )
    ) {
        throw 'Target namespace is outside the authenticated namespace.'
    }

    # Generate Buildkite secret names.

    $prefix = (
        "devops_terraform_services_${Provider}_${Environment}"
    ).ToLowerInvariant().Replace('-', '_')

    $roleIdKey = "${prefix}_roleid"
    $secretIdKey = "${prefix}_secretid"

    $collectionPath = (
        "organizations/$Organisation/" +
        "clusters/$ClusterId/secrets"
    )

    $vaultHeaders = @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $namespace
    }

    $roleUri = (
        "$($Session.Address)/v1/auth/" +
        "$AuthMount/role/$RoleName"
    )

    $token = $null
    $roleId = $null
    $newSecretId = $null
    $newSecretIdAccessor = $null
    $roleResponse = $null
    $secretResponse = $null
    $loginResponse = $null
    $testToken = $null
    $payload = $null

    $updateAttempted = $false
    $updated = $false

    try {

        # Retrieve Buildkite management token from Vault.

        $token = Get-BuildkiteManagementToken `
            -Session $Session `
            -SourceNamespace $SourceNamespace

        # Confirm both Buildkite secrets already exist.

        $existingRoleId = Get-BuildkiteClusterSecret `
            -Organisation $Organisation `
            -ClusterId $ClusterId `
            -SecretKey $roleIdKey `
            -Token $token

        $existingSecretId = Get-BuildkiteClusterSecret `
            -Organisation $Organisation `
            -ClusterId $ClusterId `
            -SecretKey $secretIdKey `
            -Token $token

        if (-not $existingRoleId) {
            throw "Buildkite Role ID secret not found: $roleIdKey"
        }

        if (-not $existingSecretId) {
            throw "Buildkite SecretID secret not found: $secretIdKey"
        }

        # Verify the Vault AppRole configuration.

        $roleResponse = Invoke-RestMethod `
            -Method GET `
            -Uri $roleUri `
            -Headers $vaultHeaders `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop

        if (-not $roleResponse.data.bind_secret_id) {
            throw 'AppRole does not require a SecretID.'
        }

        if ([int]$roleResponse.data.secret_id_ttl -le 0) {
            throw 'AppRole SecretID must have a finite TTL.'
        }

        if ([int]$roleResponse.data.secret_id_num_uses -ne 0) {
            throw (
                'This rotation workflow requires reusable ' +
                'SecretIDs for deployment pipelines.'
            )
        }

        if (-not $PSCmdlet.ShouldProcess(
            "$namespace/$RoleName",
            "Rotate Buildkite secret $secretIdKey"
        )) {
            return
        }

        # Retrieve the current Vault Role ID.

        $roleResponse = Invoke-RestMethod `
            -Method GET `
            -Uri "$roleUri/role-id" `
            -Headers $vaultHeaders `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop

        $roleId = [string]$roleResponse.data.role_id

        if ([string]::IsNullOrWhiteSpace($roleId)) {
            throw 'Vault returned an empty Role ID.'
        }

        # Generate a replacement SecretID.

        $secretResponse = Invoke-RestMethod `
            -Method POST `
            -Uri "$roleUri/secret-id" `
            -Headers $vaultHeaders `
            -ContentType 'application/json' `
            -Body (@{
                metadata = (
                    @{
                        provider    = $Provider
                        environment = $Environment
                        purpose     = 'buildkite-deployment'
                        managed_by  = 'platform-onboarding-service'
                        rotated_at  = [DateTime]::UtcNow.ToString('o')
                    } | ConvertTo-Json -Compress
                )
            } | ConvertTo-Json -Compress) `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop

        $newSecretIdAccessor = [string](
            $secretResponse.data.secret_id_accessor
        )

        $newSecretId = [string](
            $secretResponse.data.secret_id
        )

        if (
            [string]::IsNullOrWhiteSpace($newSecretId) -or
            [string]::IsNullOrWhiteSpace($newSecretIdAccessor)
        ) {
            throw 'Vault returned incomplete SecretID credentials.'
        }

        # Verify the new SecretID before publishing it.

        try {

            $loginResponse = Invoke-RestMethod `
                -Method POST `
                -Uri "$($Session.Address)/v1/auth/$AuthMount/login" `
                -Headers @{
                    'X-Vault-Namespace' = $namespace
                } `
                -ContentType 'application/json' `
                -Body (@{
                    role_id   = $roleId
                    secret_id = $newSecretId
                } | ConvertTo-Json -Compress) `
                -TimeoutSec 30 `
                -MaximumRedirection 0 `
                -ErrorAction Stop

            $testToken = [string](
                $loginResponse.auth.client_token
            )

            if ([string]::IsNullOrWhiteSpace($testToken)) {
                throw 'Vault authentication returned no token.'
            }

            Write-Host 'Replacement AppRole credentials verified.'
        }
        catch {
            throw 'Replacement AppRole authentication failed.'
        }
        finally {

            # Revoke the temporary verification token.

            if (-not [string]::IsNullOrWhiteSpace($testToken)) {

                try {
                    Invoke-RestMethod `
                        -Method POST `
                        -Uri "$($Session.Address)/v1/auth/token/revoke-self" `
                        -Headers @{
                            'X-Vault-Token'     = $testToken
                            'X-Vault-Namespace' = $namespace
                        } `
                        -ContentType 'application/json' `
                        -Body '{}' `
                        -TimeoutSec 30 `
                        -MaximumRedirection 0 `
                        -ErrorAction Stop | Out-Null
                }
                catch {
                    Write-Warning (
                        'Unable to revoke verification token. ' +
                        'Its configured TTL remains the fallback.'
                    )
                }

                $testToken = $null
            }
        }

        # Update only the SecretID.
        # Preserve the existing Buildkite access policy.

        $payload = @{
            value = $newSecretId
        }

        $updateAttempted = $true

        Invoke-BuildkiteApi `
            -Method PATCH `
            -Path "$collectionPath/$($existingSecretId.id)" `
            -Token $token `
            -Body $payload | Out-Null

        $updated = $true

        Write-Host "Rotated Buildkite secret: $secretIdKey"
        Write-Host "Role ID unchanged: $roleIdKey"

        Write-Host (
            'Previous SecretIDs will expire naturally.'
        )

        # Return non-sensitive rotation metadata.

        return [pscustomobject]@{
            Provider      = $Provider
            Environment   = $Environment
            Namespace     = $namespace
            RoleName      = $RoleName
            RoleIdKey     = $roleIdKey
            SecretIdKey   = $secretIdKey
            RotatedAt     = [DateTime]::UtcNow.ToString('o')
            SecretIdTtl   = $secretResponse.data.secret_id_ttl
            Rotated       = $true
        }
    }
    catch {

        # Destroy the replacement SecretID if it has
        # definitely not been published to Buildkite.

        if (
            -not $updated -and
            -not $updateAttempted -and
            -not [string]::IsNullOrWhiteSpace(
                $newSecretIdAccessor
            )
        ) {
            try {
                Invoke-RestMethod `
                    -Method POST `
                    -Uri "$roleUri/secret-id-accessor/destroy" `
                    -Headers $vaultHeaders `
                    -ContentType 'application/json' `
                    -Body (@{
                        secret_id_accessor = $newSecretIdAccessor
                    } | ConvertTo-Json -Compress) `
                    -TimeoutSec 30 `
                    -MaximumRedirection 0 `
                    -ErrorAction Stop | Out-Null

                Write-Warning 'Unused replacement SecretID revoked.'
            }
            catch {
                Write-Warning (
                    'Unable to revoke replacement SecretID. ' +
                    'Its configured TTL remains the fallback.'
                )
            }
        }
        elseif ($updateAttempted -and -not $updated) {

            Write-Warning (
                'Buildkite update outcome is uncertain. ' +
                'Replacement SecretID has not been revoked. ' +
                'Verify deployment authentication before retrying.'
            )
        }

        throw
    }
    finally {

        $vaultHeaders.Clear()

        if ($null -ne $payload) {
            $payload.Clear()
        }

        $token = $null
        $roleId = $null
        $newSecretId = $null
        $newSecretIdAccessor = $null
        $roleResponse = $null
        $secretResponse = $null
        $loginResponse = $null
        $testToken = $null
        $payload = $null
    }
}
