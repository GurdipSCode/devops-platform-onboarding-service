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
    $pageSize = 100
    $path = "organizations/$Organisation/clusters/$ClusterId/secrets"
    $matchingSecret = $null
    $seenKeys = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )

    # Do not treat a short page as proof that the requested key is absent.
    # Some endpoints may return fewer records than the requested page size.
    for ($page = 1; $page -le 1000; $page++) {
        $response = Invoke-BuildkiteApi `
            -Method GET `
            -Path "${path}?page=$page&per_page=$pageSize" `
            -Token $Token

        # Invoke-RestMethod can return a JSON array as a single pipeline object.
        # Normalize both the direct array and an array wrapped by the API helper.
        $secrets = @(
            foreach ($entry in $response) {
                foreach ($secret in $entry) {
                    if ($null -eq $secret) {
                        continue
                    }

                    $keyProperty = $secret.PSObject.Properties['key']
                    if ($null -eq $keyProperty -or
                        $keyProperty.Value -isnot [string] -or
                        [string]::IsNullOrWhiteSpace($keyProperty.Value)) {
                        throw 'Unexpected Buildkite secret list response. Refusing to create secrets.'
                    }

                    $secret
                }
            }
        )

        if ($secrets.Count -eq 0) {
            return $matchingSecret
        }

        foreach ($secret in $secrets) {
            # Repeated metadata indicates ambiguous results or a pagination
            # problem. Fail closed rather than risk a duplicate creation.
            if (-not $seenKeys.Add([string]$secret.key)) {
                throw 'Duplicate Buildkite secret metadata or repeated page. Refusing to create secrets.'
            }

            if ([string]::Equals(
                    [string]$secret.key,
                    $SecretKey,
                    [System.StringComparison]::OrdinalIgnoreCase
                )) {
                $matchingSecret = $secret
            }
        }
    }

    throw 'Buildkite secret pagination limit exceeded. Refusing to create secrets.'
}

function ConvertFrom-BuildkiteManagedSecretPolicy {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Policy
    )

    # Deliberately accept only our single-rule, three-scalar policy. Unknown
    # YAML structures must not be interpreted as safe to overwrite.
    $claims = @{}
    $indent = 0

    foreach ($rawLine in ($Policy -split '\r?\n')) {
        $line = $rawLine.TrimEnd()

        if ([string]::IsNullOrWhiteSpace($line) -or
                $line.TrimStart().StartsWith('#')) {
            continue
        }

        if ($claims.Count -eq 0) {
            if ($line -cnotmatch '^-(?<gap> +)(?<claim>pipeline_slug|build_branch|cluster_queue_id): +(?<scalar>.+)$') {
                return $null
            }
            $indent = 1 + $Matches['gap'].Length
        }
        else {
            if ($line -cnotmatch '^(?<gap> +)(?<claim>pipeline_slug|build_branch|cluster_queue_id): +(?<scalar>.+)$') {
                return $null
            }
            if ($Matches['gap'].Length -ne $indent) {
                return $null
            }
        }

        $claim = $Matches['claim']
        $scalar = $Matches['scalar'].Trim()

        if ($claims.ContainsKey($claim)) {
            return $null
        }

        # Accept quoted or plain simple values, without YAML escapes,
        # wildcards, tags, anchors, arrays, aliases or additional rules.
        if ($scalar -cnotmatch '^(?<quote>["'']?)(?<value>[a-zA-Z0-9._/-]+)\k<quote>$') {
            return $null
        }

        $value = $Matches['value']
        $quote = $Matches['quote']

        if ($quote -eq '' -and
                ($value -match '^(null|true|false|yes|no|on|off|y|n|\.nan|[+-]?\.inf)$' -or
                        $value -match '^[+-]?[0-9]+(\.[0-9]+)?$')) {
            return $null
        }

        $claims[$claim] = $value
    }

    if ($claims.Count -ne 3) {
        return $null
    }

    return $claims
}

function Get-BuildkiteSecretPolicyState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Secret,

        [Parameter(Mandatory)]
        [string]$ExpectedPolicy,

        [Parameter(Mandatory)]
        [string]$LegacyPipelineSlug
    )

    $policyProperty = $Secret.PSObject.Properties['policy']
    $current = if ($policyProperty) {
        ConvertFrom-BuildkiteManagedSecretPolicy -Policy ([string]$policyProperty.Value)
    }

    $expected = ConvertFrom-BuildkiteManagedSecretPolicy -Policy $ExpectedPolicy

    if ($null -eq $expected) {
        throw 'Generated Buildkite access policy is invalid.'
    }

    if ($null -eq $current) {
        Write-Warning "Unrecognised access policy structure for $($Secret.key). Manual review required."
        throw 'Unsupported existing Buildkite access policy.'
    }

    if ($current.build_branch -cne $expected.build_branch -or
            $current.cluster_queue_id -cne $expected.cluster_queue_id) {
        Write-Warning "Branch or queue policy drift for $($Secret.key). Manual review required."
        throw 'Existing Buildkite access policy has an unexpected branch or queue.'
    }

    if ($current.pipeline_slug -ceq $expected.pipeline_slug) {
        return 'Compliant'
    }

    if ($current.pipeline_slug -ceq $LegacyPipelineSlug) {
        return 'Migrate'
    }

    Write-Warning "Unexpected pipeline access policy for $($Secret.key). Manual review required."
    throw 'Existing Buildkite access policy references an unexpected pipeline.'
}

function Set-BuildkiteClusterSecretPolicy {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string]$Organisation,

        [Parameter(Mandatory)]
        [guid]$ClusterId,

        [Parameter(Mandatory)]
        [psobject]$Secret,

        [Parameter(Mandatory)]
        [string]$AccessPolicy,

        [Parameter(Mandatory)]
        [string]$LegacyPipelineSlug,

        [Parameter(Mandatory)]
        [string]$Token
    )

    $ErrorActionPreference = 'Stop'

    $secretId = [guid]::Empty
    if (-not [guid]::TryParse([string]$Secret.id, [ref]$secretId) -or
            $secretId -eq [guid]::Empty) {
        throw 'Buildkite returned an invalid secret identifier.'
    }

    if (-not $PSCmdlet.ShouldProcess(
            "$Organisation/$ClusterId/$($Secret.key)",
            'Update Buildkite secret access policy only'
    )) {
        return $false
    }

    $path = "organizations/$Organisation/clusters/$ClusterId/secrets/$secretId"

    # Recheck the secret immediately before writing, so unexpected policy
    # changes since discovery cause a failure rather than an overwrite.
    $latest = Invoke-BuildkiteApi -Method GET -Path $path -Token $Token

    if ($null -eq $latest -or
            [string]$latest.id -ne $secretId.ToString() -or
            $latest.key -cne $Secret.key) {
        throw 'Buildkite secret identity changed during policy reconciliation.'
    }

    $state = Get-BuildkiteSecretPolicyState `
        -Secret $latest `
        -ExpectedPolicy $AccessPolicy `
        -LegacyPipelineSlug $LegacyPipelineSlug

    if ($state -eq 'Compliant') {
        Write-Host "Buildkite secret access policy already compliant: $($Secret.key)"
        return $false
    }

    # The PUT endpoint updates metadata; the separate /value endpoint
    # would rotate the credential and must never be called here.
    Invoke-BuildkiteApi `
        -Method PUT `
        -Path $path `
        -Token $Token `
        -Body @{ policy = $AccessPolicy } | Out-Null

    $verified = Invoke-BuildkiteApi -Method GET -Path $path -Token $Token

    if ($null -eq $verified -or
            [string]$verified.id -ne $secretId.ToString() -or
            $verified.key -cne $Secret.key) {
        throw 'Unable to verify Buildkite secret identity after policy update.'
    }

    $verifiedState = Get-BuildkiteSecretPolicyState `
        -Secret $verified `
        -ExpectedPolicy $AccessPolicy `
        -LegacyPipelineSlug $LegacyPipelineSlug

    if ($verifiedState -cne 'Compliant') {
        throw 'Buildkite secret access policy update could not be verified.'
    }

    Write-Host "Updated Buildkite secret access policy: $($Secret.key)"
    return $true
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

    $ErrorActionPreference = 'Stop'

    # Validate only against documented API constraints. Never print values.
    if ($SecretKey -cnotmatch '^[A-Za-z][A-Za-z0-9_]{0,254}$' -or
        $SecretKey -match '^(buildkite|bk)') {
        throw 'Invalid Buildkite secret key.'
    }

    if ([string]::IsNullOrWhiteSpace($SecretValue) -or
        [System.Text.Encoding]::UTF8.GetByteCount($SecretValue) -ge 8192) {
        throw "Secret value is blank or exceeds the REST API limit: $SecretKey"
    }

    if ($null -eq (ConvertFrom-BuildkiteManagedSecretPolicy -Policy $AccessPolicy)) {
        throw "Invalid managed access policy for secret: $SecretKey"
    }

    if (-not $PSCmdlet.ShouldProcess(
            "$Organisation/$ClusterId/$SecretKey",
            'Create Buildkite cluster secret'
        )) {
        return
    }

    # Recheck immediately before POST: discovery and creation are not atomic.
    # If another build created it, do NOT overwrite or assume its value.
    $existing = Get-BuildkiteClusterSecret -Organisation $Organisation `
        -ClusterId $ClusterId -SecretKey $SecretKey -Token $Token
    if ($null -ne $existing) {
        Write-Warning "Buildkite secret already exists: $SecretKey. Rerun onboarding to verify the existing pair."
        throw "Refusing duplicate Buildkite secret creation: $SecretKey"
    }

    $payload = @{
        key         = $SecretKey
        value       = $SecretValue
        description = $Description
        policy      = $AccessPolicy
    }
    $result = $null

    try {
        Write-Host "Creating Buildkite secret: $SecretKey"

        $result = Invoke-BuildkiteApi `
            -Method POST `
            -Path "organizations/$Organisation/clusters/$ClusterId/secrets" `
            -Token $Token `
            -Body $payload

        $id = [guid]::Empty
        if ($null -eq $result -or
            -not [guid]::TryParse([string]$result.id, [ref]$id) -or
            $id -eq [guid]::Empty -or
            -not [string]::Equals([string]$result.key, $SecretKey,
                [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Buildkite creation response could not be verified: $SecretKey"
        }

        Write-Host "Created Buildkite secret: $SecretKey"
        # The API does not return the stored value.
        return [pscustomobject]@{ Id = $id; Key = $SecretKey }
    }
    catch {
        $failure = $_
        $status = 'Unknown'
        if ($failure.Exception -is [Microsoft.PowerShell.Commands.HttpResponseException]) {
            $status = [string][int]$failure.Exception.Response.StatusCode
        }
        elseif ($failure.Exception.Message -match '\(HTTP (\d{3})\)') {
            $status = $Matches[1]
        }

        if ($status -eq '422') {
            Write-Warning "Buildkite rejected creation of secret: $SecretKey (HTTP 422)."

            # A second lookup distinguishes a visible conflicting key from
            # a different API validation failure. Never assume the posted
            # SecretID was stored and never rotate a conflicting secret.
            try {
                $conflict = Get-BuildkiteClusterSecret -Organisation $Organisation `
                    -ClusterId $ClusterId -SecretKey $SecretKey -Token $Token
                if ($null -ne $conflict) {
                    Write-Warning "The key already exists in this cluster: $SecretKey. Verify the existing pair before retrying."
                }
                else {
                    Write-Warning "No matching key is visible. Check the Buildkite access policy and API validation response."
                }
            }
            catch {
                Write-Warning 'Unable to perform a read-only conflict check. Inspect the cluster secrets.'
            }
        }

        # Suppress request/response bodies: a service could echo secret data.
        throw "Buildkite secret creation failed: $SecretKey (HTTP $status)."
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

    $expectedPipelineSlug = "devops-terraform-services-$Provider".ToLowerInvariant()
    $legacyPipelineSlug = "terraform-deploy-$Provider-$Environment".ToLowerInvariant()

    if ([string]::IsNullOrWhiteSpace($PipelineSlug)) {
        $PipelineSlug = $expectedPipelineSlug
    }
    elseif ($PipelineSlug -cne $expectedPipelineSlug) {
        throw "Expected deployment pipeline slug: $expectedPipelineSlug. Check the onboarding pipeline configuration."
    }

    if ($Environment -eq 'prd' -and $Branch -cne 'main') {
        throw 'Production deployment secrets must be restricted to main.'
    }

    if ($ClusterId -eq [guid]::Empty -or $QueueId -eq [guid]::Empty) {
        throw 'Cluster and queue identifiers must not be empty GUIDs.'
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
    $policiesUpdated = 0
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

        # A SecretID without a Role ID remains a manual reconciliation.
        if ($existingSecretId -and -not $existingRoleId) {
            $stage = 'Validate existing credential pair'
            Write-Warning "SecretID exists without its Role ID: $secretIdKey."
            throw 'Manual credential reconciliation is required.'
        }

        # Preflight both policies before modifying either secret.
        $stage = 'Validate existing access policies'
        $pendingPolicyUpdates = @()

        foreach ($existing in @($existingRoleId, $existingSecretId)) {
            if ($null -eq $existing) {
                continue
            }

            $stage = "Validate access policy for $($existing.key)"
            $state = Get-BuildkiteSecretPolicyState `
                -Secret $existing `
                -ExpectedPolicy $accessPolicy `
                -LegacyPipelineSlug $legacyPipelineSlug

            if ($state -ceq 'Compliant') {
                Write-Host "Buildkite secret access policy already compliant: $($existing.key)"
            }
            else {
                $pendingPolicyUpdates += $existing
            }
        }

        foreach ($existing in $pendingPolicyUpdates) {
            $stage = "Reconcile access policy for $($existing.key)"

            if (-not $PSCmdlet.ShouldProcess(
                    "$Organisation/$ClusterId/$($existing.key)",
                    "Migrate access policy to $PipelineSlug"
            )) {
                return
            }

            $updated = Set-BuildkiteClusterSecretPolicy `
                -Organisation $Organisation `
                -ClusterId $ClusterId `
                -Secret $existing `
                -AccessPolicy $accessPolicy `
                -LegacyPipelineSlug $legacyPipelineSlug `
                -Token $token `
                -Confirm:$false

            if ($updated) {
                $policiesUpdated++
            }
        }

        # Do not overwrite an existing credential pair. Policy changes
        # do not imply a credential rotation.
        if ($existingRoleId -and $existingSecretId) {
            Write-Host "Buildkite Role ID exists: $roleIdKey"
            Write-Host "Buildkite SecretID exists: $secretIdKey"
            Write-Host "Buildkite AppRole credential values retained."

            return [pscustomobject]@{
                Organisation    = $Organisation
                ClusterId       = $ClusterId
                Namespace       = $namespace
                RoleName        = $RoleName
                RoleIdKey       = $roleIdKey
                SecretIdKey     = $secretIdKey
                PoliciesUpdated = $policiesUpdated
                Created         = $false
            }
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

        $stage = "Publish Buildkite Role ID ($roleIdKey)"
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

        $stage = "Publish Buildkite SecretID ($secretIdKey)"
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
            PoliciesUpdated = $policiesUpdated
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

        if ($policiesUpdated -gt 0) {
            Write-Warning "$policiesUpdated access policy update(s) completed before the failure. Rerun onboarding to reconcile the remaining policy."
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
