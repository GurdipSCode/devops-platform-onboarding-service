#requires -Version 7.4
function Publish-BuildkiteConfigurationSecret {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        $Session,
        [string]$Provider,
        [ValidateSet('dev', 'prd')][string]$Environment,
        [string]$Organisation,
        [guid]$ClusterId,
        [guid]$QueueId,
        [string]$PipelineSlug = 'platform-environment-config',
        [switch]$Rotate
    )
    $n = Get-ServiceNaming -Provider $Provider -Environment $Environment
    $token = Get-BuildkiteManagementToken -Session $Session
    $base = "organizations/$Organisation"
    $pipeline = Invoke-BuildkiteApi -Method GET -Path "$base/pipelines/$PipelineSlug" -Token $token
    if ([string]$pipeline.cluster_id -ne [string]$ClusterId) { throw 'Configuration pipeline cluster mismatch.' }
    $queue = Invoke-BuildkiteApi -Method GET -Path "$base/clusters/$ClusterId/queues/$QueueId" -Token $token
    if ([string]$queue.id -ne [string]$QueueId) { throw 'Queue mismatch.' }
    $policy = "- pipeline_slug: `"$PipelineSlug`"`n  build_branch: `"main`"`n  cluster_queue_id: `"$QueueId`""
    $path = "$base/clusters/$ClusterId/secrets"
    $existing = @{}
    for ($page = 1; ; $page++) {
        $batch = @(Invoke-BuildkiteApi -Method GET -Path "${path}?per_page=100&page=$page" -Token $token)
        foreach ($item in $batch) {
            if ($item.key -in @($n.ConfigRoleIdKey, $n.ConfigSecretIdKey)) {
                if ($existing.ContainsKey($item.key)) { throw 'Duplicate Buildkite secret.' }
                $existing[$item.key] = $item
                if (([string]$item.policy).Trim().Replace("`r", '') -cne $policy.Trim()) {
                    throw 'Existing secret policy differs; review manually.'
                }
            }
        }
        if ($batch.Count -lt 100) { break }
    }
    if ($existing.ContainsKey($n.ConfigSecretIdKey) -and -not $existing.ContainsKey($n.ConfigRoleIdKey)) {
        throw 'Incomplete secret pair; reconcile manually.'
    }
    if ($Rotate -and $existing.Count -ne 2) { throw 'Rotation requires both existing secrets.' }
    if (-not $Rotate -and $existing.Count -eq 2) { return }
    if (-not $PSCmdlet.ShouldProcess($n.Namespace, 'Publish configuration-sync credentials')) { return }
    $rolePath = 'auth/approle/role/configuration-sync'
    $role = Invoke-VaultApi -Session $Session -Namespace $n.Namespace -Method GET -Path $rolePath
    if ($role.data.secret_id_num_uses -ne 0 -or $role.data.secret_id_ttl -le 0) {
        throw 'Expected reusable expiring SecretIDs.'
    }
    $roleIdResponse = Invoke-VaultApi -Session $Session -Namespace $n.Namespace -Method GET `
        -Path "$rolePath/role-id"
    $roleId = $roleIdResponse.data.role_id
    $issued = $null; $login = $null; $loginSession = $null; $publicationAttempted = $false
    try {
        $issued = (Invoke-VaultApi -Session $Session -Namespace $n.Namespace -Method POST `
                -Path "$rolePath/secret-id" -Body @{}).data
        $loginUri = "$($Session.Address.TrimEnd('/'))/v1/auth/approle/login"
        $login = Invoke-PlatformApi -Method POST -Uri $loginUri -Headers @{ 'X-Vault-Namespace' = $n.Namespace } `
            -Body @{ role_id = $roleId; secret_id = $issued.secret_id }
        if (-not $login.auth.client_token) { throw 'AppRole login failed.' }
        $loginSession = @{
            Address   = $Session.Address
            Namespace = $n.Namespace
            Token     = $login.auth.client_token
        }
        Invoke-VaultApi -Session $loginSession -Namespace $n.Namespace -Method POST `
            -Path 'auth/token/revoke-self' | Out-Null
        $publicationAttempted = $true
        if (-not $existing.ContainsKey($n.ConfigRoleIdKey)) {
            $roleIdSecret = @{
                key         = $n.ConfigRoleIdKey
                value       = $roleId
                policy      = $policy
                description = 'Configuration sync Role ID'
            }
            Invoke-BuildkiteApi -Method POST -Path $path -Token $token -Body $roleIdSecret | Out-Null
        }
        if ($Rotate) {
            Invoke-BuildkiteApi -Method PUT -Path "$path/$($existing[$n.ConfigSecretIdKey].id)/value" `
                -Token $token -Body @{ value = $issued.secret_id } | Out-Null
        }
        else {
            $secretIdSecret = @{
                key         = $n.ConfigSecretIdKey
                value       = $issued.secret_id
                policy      = $policy
                description = 'Configuration sync SecretID'
            }
            Invoke-BuildkiteApi -Method POST -Path $path -Token $token -Body $secretIdSecret | Out-Null
        }
    }
    finally {
        if ($issued -and -not $publicationAttempted) {
            Invoke-VaultApi -Session $Session -Namespace $n.Namespace -Method POST `
                -Path "$rolePath/secret-id-accessor/destroy" `
                -Body @{ secret_id_accessor = $issued.secret_id_accessor } | Out-Null
        }
        $issued = $null; $login = $null; $loginSession = $null; $roleId = $null; $token = $null
    }
}
