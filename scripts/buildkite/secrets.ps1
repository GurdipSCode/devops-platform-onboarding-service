#requires -Version 7.2

Set-StrictMode -Version Latest

. "$PSScriptRoot/pipeline.ps1"

function Get-BuildkiteAppRoleSecretName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$Provider,

        [Parameter(Mandatory)]
        [ValidateSet('dev', 'prd')]
        [string]$Environment
    )

    $prefix = (
    "devops_terraform_services_${Provider}_${Environment}"
    ).ToLowerInvariant().Replace('-', '_')

    return [pscustomobject]@{
        RoleIdKey   = "${prefix}_roleid"
        SecretIdKey = "${prefix}_secretid"
    }
}

function Get-BuildkiteClusterSecret {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Organisation,

        [Parameter(Mandatory)]
        [string]$ClusterId,

        [Parameter(Mandatory)]
        [string]$SecretKey,

        [Parameter(Mandatory)]
        [string]$Token
    )

    $ErrorActionPreference = 'Stop'

    $page = 1
    $pageSize = 100

    $path = (
    "organizations/$Organisation/" +
            "clusters/$ClusterId/secrets"
    )

    do {

        $secrets = @(
            Invoke-BuildkiteApi `
                -Method GET `
                -Path "${path}?page=$page&per_page=$pageSize" `
                -Token $Token
        )

        foreach ($secret in $secrets) {

            if ($secret.key -ceq $SecretKey) {
                return $secret
            }
        }

        $page++

        if ($page -gt 1000) {
            throw 'Buildkite secret pagination limit exceeded.'
        }

    } while ($secrets.Count -eq $pageSize)

    return $null
}

function Assert-BuildkiteSecretPolicy {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Secret,

        [Parameter(Mandatory)]
        [string]$ExpectedPolicy
    )

    $current = (
    [string]$Secret.policy
    ).Replace("`r`n", "`n").Trim()

    $expected = $ExpectedPolicy.Replace(
            "`r`n",
            "`n"
    ).Trim()

    if ($current -cne $expected) {
        throw (
        "Access policy drift detected for $($Secret.key). " +
                'Manual review is required.'
        )
    }
}

function New-BuildkiteClusterSecret {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string]$Organisation,

        [Parameter(Mandatory)]
        [string]$ClusterId,

        [Parameter(Mandatory)]
        [string]$SecretKey,

        [Parameter(Mandatory)]
        [string]$SecretValue,

        [Parameter(Mandatory)]
        [string]$Description,

        [Parameter(Mandatory)]
        [string]$AccessPolicy,

        [Parameter(Mandatory)]
        [string]$Token
    )

    if (-not $PSCmdlet.ShouldProcess("$Organisation/$ClusterId/$SecretKey", 'Create Buildkite cluster secret')) {
        return
    }

    $payload = @{
        key         = $SecretKey
        value       = $SecretValue
        description = $Description
        policy      = $AccessPolicy
    }

    try {

        $result = Invoke-BuildkiteApi `
            -Method POST `
            -Path (
        "organizations/$Organisation/" +
                "clusters/$ClusterId/secrets"
        ) `
            -Token $Token `
            -Body $payload

        Write-Host "Created Buildkite secret: $SecretKey"

        # Return metadata only.

        return [pscustomobject]@{
            Id  = $result.id
            Key = $SecretKey
        }
    }
    finally {
        $payload.Clear()
        $SecretValue = $null
        $result = $null
    }
}

function Publish-BuildkiteAppRoleSecret {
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

        [Parameter(Mandatory)]
        [guid]$QueueId,

        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$PipelineSlug,

        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$RoleName = 'buildkite-deployment',

        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$AuthMount = 'approle',

        [string]$ParentNamespace = 'DevOps/opentofu-services',

        [string]$SourceNamespace = 'DevOps',

        [ValidatePattern('^[a-zA-Z0-9._/-]+$')]
        [string]$Branch = 'main'
    )

    $ErrorActionPreference = 'Stop'

    $ParentNamespace = $ParentNamespace.Trim('/')
    $SourceNamespace = $SourceNamespace.Trim('/')

    $namespace = "$ParentNamespace/$Provider/$Environment"

    $authNamespace = $Session.Namespace.Trim('/')

    # Validate namespace boundaries.

    foreach ($target in @($namespace, $SourceNamespace)) {

        if (
        $target -cne $authNamespace -and
                -not $target.StartsWith(
                        "$authNamespace/",
                        [StringComparison]::Ordinal
                )
        ) {
            throw "Namespace $target is outside the authenticated namespace."
        }
    }

    if ([string]::IsNullOrWhiteSpace($PipelineSlug)) {
        $PipelineSlug = "devops-terraform-services-$Provider"
    }

    # Generate separate secret names.

    $names = Get-BuildkiteAppRoleSecretName `
        -Provider $Provider `
        -Environment $Environment

    $roleIdKey = $names.RoleIdKey
    $secretIdKey = $names.SecretIdKey

    # Restrict both secrets to the same deployment context.

    $accessPolicy = @"
- pipeline_slug: "$PipelineSlug"
  build_branch: "$Branch"
  cluster_queue_id: "$QueueId"
"@

    $accessPolicy = $accessPolicy.Trim()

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
    $secretId = $null
    $secretIdAccessor = $null
    $roleResponse = $null
    $secretResponse = $null
    $loginResponse = $null
    $testToken = $null

    $roleIdCreated = $false
    $secretIdCreated = $false
    $secretPublishAttempted = $false
    $stage = 'Retrieve Buildkite management token'

    try {

        # Retrieve Buildkite management credentials from Vault.

        $token = Get-BuildkiteManagementToken `
            -Session $Session `
            -SourceNamespace $SourceNamespace

        $stage = 'Discover existing Buildkite secrets'
        # Discover existing Buildkite secrets.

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

        $stage = 'Verify existing access policies'
        # Verify existing access policies.

        foreach ($existing in @(
            $existingRoleId
            $existingSecretId
        )) {

            if ($null -ne $existing) {

                Assert-BuildkiteSecretPolicy `
                    -Secret $existing `
                    -ExpectedPolicy $accessPolicy
            }
        }

        # Do not overwrite an existing credential pair.

        if ($existingRoleId -and $existingSecretId) {

            Write-Host "Buildkite Role ID exists: $roleIdKey"
            Write-Host "Buildkite SecretID exists: $secretIdKey"

            return [pscustomobject]@{
                Organisation = $Organisation
                ClusterId    = $ClusterId
                Namespace    = $namespace
                RoleName     = $RoleName
                RoleIdKey    = $roleIdKey
                SecretIdKey  = $secretIdKey
                Created      = $false
            }
        }

        # A SecretID without its corresponding Role ID
        # requires manual reconciliation.

        if ($existingSecretId -and -not $existingRoleId) {
            throw (
            "SecretID exists without its Role ID: $secretIdKey. " +
                    'Manual credential reconciliation is required.'
            )
        }

        $stage = 'Read and validate Vault AppRole configuration'
        # Verify the Vault AppRole configuration.

        $roleResponse = Invoke-RestMethod `
            -Method GET `
            -Uri $roleUri `
            -Headers $vaultHeaders `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop

        if (-not $roleResponse.data.bind_secret_id) {
            throw 'Vault AppRole must require a SecretID.'
        }

        if ([int]$roleResponse.data.secret_id_ttl -le 0) {
            throw 'Vault AppRole SecretID must have a finite TTL.'
        }

        if ([int]$roleResponse.data.secret_id_num_uses -ne 0) {
            throw 'Deployment AppRole must support reusable SecretIDs.'
        }

        # Dry runs must not generate credentials.

        if (-not $PSCmdlet.ShouldProcess(
                "$Organisation/$ClusterId/$PipelineSlug",
                'Publish separate Vault AppRole secrets'
        )) {
            return
        }

        $stage = 'Retrieve Vault Role ID'
        # Retrieve the current Role ID.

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

        $stage = 'Generate Vault SecretID'
        # Generate a new SecretID.

        $secretResponse = Invoke-RestMethod `
            -Method POST `
            -Uri "$roleUri/secret-id" `
            -Headers $vaultHeaders `
            -ContentType 'application/json' `
            -Body (@{
            metadata = (
            @{
                organisation = $Organisation
                pipeline     = $PipelineSlug
                provider     = $Provider
                environment  = $Environment
                managed_by   = 'platform-onboarding-service'
            } | ConvertTo-Json -Compress
            )
        } | ConvertTo-Json -Compress) `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop

        $secretIdAccessor = [string](
        $secretResponse.data.secret_id_accessor
        )

        $secretId = [string](
        $secretResponse.data.secret_id
        )

        if (
        [string]::IsNullOrWhiteSpace($secretId) -or
                [string]::IsNullOrWhiteSpace($secretIdAccessor)
        ) {
            throw 'Vault returned incomplete SecretID credentials.'
        }

        $stage = 'Verify Vault AppRole authentication'
        # Verify authentication before publishing.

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
                secret_id = $secretId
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

            Write-Host 'Vault AppRole authentication verified.'
        }
        catch {
            throw
        }
        finally {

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
                            'Token TTL remains the fallback.'
                    )
                }

                $testToken = $null
            }
        }

        $stage = 'Publish Buildkite Role ID'
        # Publish Role ID if it does not already exist.

        if (-not $existingRoleId) {

            New-BuildkiteClusterSecret `
                -Organisation $Organisation `
                -ClusterId $ClusterId `
                -SecretKey $roleIdKey `
                -SecretValue $roleId `
                -Description "Vault Role ID for $Provider/$Environment" `
                -AccessPolicy $accessPolicy `
                -Token $token `
                -Confirm:$false | Out-Null

            $roleIdCreated = $true
        }
        else {

            Write-Warning (
            'Reusing existing Buildkite Role ID. ' +
                    'Its stored value cannot be verified through the API.'
            )
        }

        $stage = 'Publish Buildkite SecretID'
        # Publish SecretID independently.

        $secretPublishAttempted = $true

        New-BuildkiteClusterSecret `
            -Organisation $Organisation `
            -ClusterId $ClusterId `
            -SecretKey $secretIdKey `
            -SecretValue $secretId `
            -Description "Vault SecretID for $Provider/$Environment" `
            -AccessPolicy $accessPolicy `
            -Token $token `
            -Confirm:$false | Out-Null

        $secretIdCreated = $true

        Write-Host 'Buildkite AppRole secret provisioning completed.'

        return [pscustomobject]@{
            Organisation    = $Organisation
            ClusterId       = $ClusterId
            Namespace       = $namespace
            RoleName        = $RoleName
            RoleIdKey       = $roleIdKey
            SecretIdKey     = $secretIdKey
            RoleIdCreated   = $roleIdCreated
            SecretIdCreated = $secretIdCreated
            Created         = $true
        }
    }
    catch {

        $failure = $_
        $status = 'Unknown'
        if ($failure.Exception -is [Microsoft.PowerShell.Commands.HttpResponseException]) {
            $status = [int]$failure.Exception.Response.StatusCode
        }
        elseif ($failure.Exception.Message -match '\(HTTP (\d{3})\)') {
            $status = $Matches[1]
        }
        $safeReason = ''
        if ($failure.Exception.Message -match '^Vault AppRole (must require a SecretID|SecretID must have a finite TTL)\.$' -or
                $failure.Exception.Message -eq 'Deployment AppRole must support reusable SecretIDs.') {
            $safeReason = $failure.Exception.Message
        }
        Write-Warning "Credential publication failed at stage: $stage (HTTP $status)."
        if ($safeReason) { Write-Warning $safeReason }
        Write-Warning "Exception type: $($failure.Exception.GetType().FullName); line: $($failure.InvocationInfo.ScriptLineNumber)"

        # Revoke an unused SecretID only when publication
        # has definitely not been attempted.

        if (
        -not $secretIdCreated -and
                -not $secretPublishAttempted -and
                -not [string]::IsNullOrWhiteSpace(
                        $secretIdAccessor
                )
        ) {
            try {

                Invoke-RestMethod `
                    -Method POST `
                    -Uri "$roleUri/secret-id-accessor/destroy" `
                    -Headers $vaultHeaders `
                    -ContentType 'application/json' `
                    -Body (@{
                    secret_id_accessor = $secretIdAccessor
                } | ConvertTo-Json -Compress) `
                    -TimeoutSec 30 `
                    -MaximumRedirection 0 `
                    -ErrorAction Stop | Out-Null

                Write-Warning 'Unused Vault SecretID revoked.'
            }
            catch {

                Write-Warning (
                'Unable to revoke unused SecretID. ' +
                        'SecretID TTL remains the fallback.'
                )
            }
        }
        elseif (
        $secretPublishAttempted -and
                -not $secretIdCreated
        ) {

            Write-Warning (
            'Buildkite SecretID publication outcome is uncertain. ' +
                    'Inspect the existing secret before retrying.'
            )
        }

        if ($roleIdCreated -and -not $secretIdCreated) {

            Write-Warning (
            'Role ID was published but SecretID provisioning ' +
                    'did not complete. The Role ID has been retained.'
            )
        }

        throw "Buildkite AppRole secret provisioning failed at stage: $stage (HTTP $status)."
    }
    finally {

        $vaultHeaders.Clear()

        $token = $null
        $roleId = $null
        $secretId = $null
        $secretIdAccessor = $null
        $roleResponse = $null
        $secretResponse = $null
        $loginResponse = $null
        $testToken = $null
    }
}
