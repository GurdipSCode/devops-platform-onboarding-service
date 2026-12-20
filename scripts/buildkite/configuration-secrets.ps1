#requires -Version 7.4

Set-StrictMode -Version Latest

# Shared lookup, managed-policy validation and guarded creation helpers.
# Also load them when invoked by the standalone rotation script.
. "$PSScriptRoot/secrets.ps1"

function Publish-BuildkiteConfigurationSecret {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        $Session,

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
        [string]$PipelineSlug = 'platform-environment-config',

        [switch]$Rotate
    )

    $ErrorActionPreference = 'Stop'

    if ($ClusterId -eq [guid]::Empty -or $QueueId -eq [guid]::Empty) {
        throw 'Cluster and queue identifiers must not be empty GUIDs.'
    }

    $n = Get-ServiceNaming -Provider $Provider -Environment $Environment
    $roleIdKey = [string]$n.ConfigRoleIdKey
    $secretIdKey = [string]$n.ConfigSecretIdKey
    $base = "organizations/$Organisation"
    $path = "$base/clusters/$ClusterId/secrets"
    $policy = "- pipeline_slug: `"$PipelineSlug`"`n  build_branch: `"main`"`n  cluster_queue_id: `"$QueueId`""
    $rolePath = 'auth/approle/role/configuration-sync'

    $token = $null
    $roleId = $null
    $roleIdResponse = $null
    $issued = $null
    $login = $null
    $loginSession = $null
    $publicationAttempted = $false
    $publicationCompleted = $false
    $rotationId = [guid]::Empty
    $stage = 'Retrieve configuration-sync Buildkite management token'

    try {
        $token = Get-BuildkiteManagementToken -Session $Session

        $stage = 'Validate configuration-sync pipeline and queue'
        $pipeline = Invoke-BuildkiteApi -Method GET -Path "$base/pipelines/$PipelineSlug" -Token $token
        if ([string]$pipeline.cluster_id -ne [string]$ClusterId) {
            throw 'Configuration pipeline cluster mismatch.'
        }
        $queue = Invoke-BuildkiteApi -Method GET -Path "$base/clusters/$ClusterId/queues/$QueueId" -Token $token
        if ([string]$queue.id -ne [string]$QueueId) {
            throw 'Queue mismatch.'
        }

        $stage = 'Discover existing configuration-sync secrets'
        $existingRoleId = Get-BuildkiteClusterSecret -Organisation $Organisation `
            -ClusterId $ClusterId -SecretKey $roleIdKey -Token $token
        $existingSecretId = Get-BuildkiteClusterSecret -Organisation $Organisation `
            -ClusterId $ClusterId -SecretKey $secretIdKey -Token $token

        if ($existingSecretId -and -not $existingRoleId) {
            throw "Incomplete credential pair: $secretIdKey exists without $roleIdKey. Review manually."
        }

        # Validate the policy semantically (quoting, whitespace and claim
        # order are irrelevant). Do not migrate configuration-sync policies.
        foreach ($existing in @($existingRoleId, $existingSecretId)) {
            if ($null -eq $existing) {
                continue
            }

            $stage = "Validate configuration-sync access policy ($($existing.key))"
            $state = Get-BuildkiteSecretPolicyState -Secret $existing `
                -ExpectedPolicy $policy -LegacyPipelineSlug $PipelineSlug

            if ($state -cne 'Compliant') {
                throw 'Existing configuration-sync policy requires manual review.'
            }

            Write-Host "Buildkite configuration-sync policy compliant: $($existing.key)"
        }

        if ($Rotate -and (-not $existingRoleId -or -not $existingSecretId)) {
            throw 'Rotation requires both existing secrets.'
        }

        if (-not $Rotate -and $existingRoleId -and $existingSecretId) {
            Write-Host "Reusing Buildkite configuration-sync Role ID: $roleIdKey"
            Write-Host "Reusing Buildkite configuration-sync SecretID: $secretIdKey"
            return
        }

        $action = if ($Rotate) {
            'Rotate configuration-sync SecretID'
        }
        else {
            'Publish missing configuration-sync credentials'
        }

        if (-not $PSCmdlet.ShouldProcess($n.Namespace, $action)) {
            return
        }

        # Explicit rotation preserves Role ID and the existing policy.
        if ($Rotate) {
            $stage = 'Verify existing configuration-sync SecretID'
            if (-not [guid]::TryParse([string]$existingSecretId.id, [ref]$rotationId) -or
                $rotationId -eq [guid]::Empty) {
                throw 'Buildkite returned an invalid secret ID.'
            }
        }

        $stage = 'Read and validate configuration-sync Vault AppRole'
        $role = Invoke-VaultApi -Session $Session -Namespace $n.Namespace -Method GET -Path $rolePath
        if (-not $role.data.bind_secret_id -or
            [int]$role.data.secret_id_num_uses -ne 0 -or
            [int]$role.data.secret_id_ttl -le 0) {
            throw 'Expected an AppRole requiring reusable, expiring SecretIDs.'
        }

        $roleIdResponse = Invoke-VaultApi -Session $Session -Namespace $n.Namespace -Method GET `
            -Path "$rolePath/role-id"
        $roleId = [string]$roleIdResponse.data.role_id
        if ([string]::IsNullOrWhiteSpace($roleId)) {
            throw 'Vault returned an empty configuration-sync Role ID.'
        }

        $stage = 'Generate configuration-sync Vault SecretID'
        $issued = (Invoke-VaultApi -Session $Session -Namespace $n.Namespace -Method POST `
            -Path "$rolePath/secret-id" -Body @{}).data

        if ([string]::IsNullOrWhiteSpace([string]$issued.secret_id) -or
            [string]::IsNullOrWhiteSpace([string]$issued.secret_id_accessor)) {
            throw 'Vault returned incomplete configuration-sync SecretID credentials.'
        }

        $stage = 'Verify configuration-sync Vault AppRole login'
        $loginUri = "$($Session.Address.TrimEnd('/'))/v1/auth/approle/login"
        $login = Invoke-PlatformApi -Method POST -Uri $loginUri `
            -Headers @{ 'X-Vault-Namespace' = $n.Namespace } `
            -Body @{ role_id = $roleId; secret_id = $issued.secret_id }

        if (-not $login.auth.client_token) {
            throw 'Configuration-sync AppRole login failed.'
        }

        $loginSession = @{
            Address = $Session.Address
            Namespace = $n.Namespace
            Token = $login.auth.client_token
        }

        Invoke-VaultApi -Session $loginSession -Namespace $n.Namespace -Method POST `
            -Path 'auth/token/revoke-self' | Out-Null

        if (-not $existingRoleId) {
            $stage = "Publish configuration-sync Role ID ($roleIdKey)"
            New-BuildkiteClusterSecret -Organisation $Organisation -ClusterId $ClusterId `
                -SecretKey $roleIdKey -SecretValue $roleId `
                -Description 'Configuration sync Role ID' -AccessPolicy $policy `
                -Token $token -Confirm:$false | Out-Null
        }
        else {
            Write-Host "Retaining existing configuration-sync Role ID: $roleIdKey"
            Write-Warning 'The stored Role ID value cannot be verified through the Buildkite API.'
        }

        $stage = "Publish configuration-sync SecretID ($secretIdKey)"
        if ($Rotate) {
            # Re-read immediately before changing the value.
            $latest = Invoke-BuildkiteApi -Method GET -Path "$path/$rotationId" -Token $token
            if ($null -eq $latest -or
                [string]$latest.id -ne [string]$rotationId -or
                $latest.key -cne $existingSecretId.key) {
                throw 'Existing SecretID identity changed during rotation.'
            }
            $state = Get-BuildkiteSecretPolicyState -Secret $latest `
                -ExpectedPolicy $policy -LegacyPipelineSlug $PipelineSlug
            if ($state -cne 'Compliant') {
                throw 'Existing SecretID policy changed during rotation.'
            }

            $publicationAttempted = $true
            Invoke-BuildkiteApi -Method PUT -Path "$path/$rotationId/value" `
                -Token $token -Body @{ value = $issued.secret_id } | Out-Null
            Write-Host "Rotated configuration-sync SecretID: $secretIdKey"
        }
        else {
            $publicationAttempted = $true
            New-BuildkiteClusterSecret -Organisation $Organisation -ClusterId $ClusterId `
                -SecretKey $secretIdKey -SecretValue ([string]$issued.secret_id) `
                -Description 'Configuration sync SecretID' -AccessPolicy $policy `
                -Token $token -Confirm:$false | Out-Null
        }

        $publicationCompleted = $true
        Write-Host 'Buildkite configuration-sync credential publication completed.'
    }
    catch {
        $status = 'Unknown'

        if ($_.Exception -is [Microsoft.PowerShell.Commands.HttpResponseException]) {
            $status = [string][int]$_.Exception.Response.StatusCode
        }
        elseif ($_.Exception.Message -match '\(HTTP (\d{3})\)') {
            $status = $Matches[1]
        }

        Write-Warning "Configuration-sync credential publication failed at stage: $stage (HTTP $status)."

        if ($publicationAttempted -and -not $publicationCompleted) {
            Write-Warning 'Publication outcome is uncertain. The issued SecretID was not revoked; inspect the existing pair before retrying.'
        }

        # Preserve specific messages from our own validation checks only.
        $message = $_.Exception.Message
        if ($message -match '^(Configuration pipeline cluster mismatch\.|Queue mismatch\.|Incomplete credential pair: [a-z0-9_]+ exists without [a-z0-9_]+\. Review manually\.|Rotation requires both existing secrets\.|Existing configuration-sync policy requires manual review\.|Unsupported existing Buildkite access policy\.|Existing Buildkite access policy .*\.)$') {
            Write-Warning $message
        }

        throw "Buildkite configuration-sync credential provisioning failed at stage: $stage (HTTP $status)."
    }
    finally {
        # Revoke the issued SecretID only when it could not have been
        # written to Buildkite. A failed response does not prove no write.
        if ($null -ne $issued -and -not $publicationAttempted) {
            $accessor = $issued.PSObject.Properties['secret_id_accessor']

            if ($null -ne $accessor -and
                -not [string]::IsNullOrWhiteSpace([string]$accessor.Value)) {
                try {
                    Invoke-VaultApi -Session $Session -Namespace $n.Namespace -Method POST `
                        -Path "$rolePath/secret-id-accessor/destroy" `
                        -Body @{ secret_id_accessor = $accessor.Value } | Out-Null
                    Write-Warning 'Unused configuration-sync Vault SecretID revoked.'
                }
                catch {
                    Write-Warning 'Unable to revoke unused SecretID; its TTL remains the fallback.'
                }
            }
        }

        if ($null -ne $loginSession) {
            $loginSession.Clear()
        }

        $issued = $null
        $login = $null
        $loginSession = $null
        $roleId = $null
        $roleIdResponse = $null
        $token = $null
    }
}
