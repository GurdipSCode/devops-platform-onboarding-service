#requires -Version 7.2

Set-StrictMode -Version Latest

function Get-BuildkiteManagementToken {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [string]$SourceNamespace = 'DevOps',

        [string]$SecretPath = 'platform/buildkite/api-token',

        [string]$SecretField = 'value'
    )

    $ErrorActionPreference = 'Stop'

    $SourceNamespace = $SourceNamespace.Trim('/')
    $authNamespace = $Session.Namespace.Trim('/')

    if (
        $SourceNamespace -cne $authNamespace -and
        -not $SourceNamespace.StartsWith(
            "$authNamespace/",
            [StringComparison]::Ordinal
        )
    ) {
        throw 'Source namespace is outside the authenticated namespace.'
    }

    try {
        $response = Invoke-RestMethod `
            -Method GET `
            -Uri "$($Session.Address)/v1/kv/data/$SecretPath" `
            -Headers @{
            'X-Vault-Token'     = $Session.Token
            'X-Vault-Namespace' = $SourceNamespace
        } `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop

        $property = $response.data.data.PSObject.Properties[
        $SecretField
        ]

        if (
            -not $property -or
            [string]::IsNullOrWhiteSpace(
                [string]$property.Value
            )
        ) {
            throw 'Buildkite management token is missing.'
        }

        return [string]$property.Value
    }
    catch {
        throw 'Unable to retrieve Buildkite management token from Vault.'
    }
}

function Invoke-BuildkiteApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PATCH', 'DELETE')]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Token,

        $Body = $null,

        [switch]$Allow404
    )

    $ErrorActionPreference = 'Stop'

    $arguments = @{
        Method             = $Method
        Uri                = "https://api.buildkite.com/v2/$Path"
        Headers            = @{
            Authorization = "Bearer $Token"
            Accept        = 'application/json'
        }
        TimeoutSec         = 30
        MaximumRedirection = 0
        ErrorAction        = 'Stop'
    }

    if ($null -ne $Body) {

        $arguments.ContentType = 'application/json'

        $arguments.Body = ConvertTo-Json `
            -InputObject $Body `
            -Depth 20 `
            -Compress
    }

    try {
        Invoke-RestMethod @arguments
    }
    catch {

        $response = $_.Exception.Response

        if (
            $Allow404 -and
            $null -ne $response -and
            [int]$response.StatusCode -eq 404
        ) {
            return $null
        }

        $statusCode = if ($null -ne $response) {
            [int]$response.StatusCode
        }
        else {
            'Unknown'
        }

        throw (
            "Buildkite API request failed: " +
            "$Method $Path (HTTP $statusCode)"
        )
    }
    finally {
        $arguments.Headers.Clear()
        $arguments.Clear()
        $Token = $null
    }
}

function Initialize-BuildkitePipeline {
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
        [ValidateNotNullOrEmpty()]
        [string]$Repository,

        [Parameter(Mandatory)]
        [guid]$ClusterId,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-zA-Z0-9][a-zA-Z0-9_-]*$')]
        [string]$Queue,

        [string]$ParentNamespace = 'DevOps/opentofu-services',

        [string]$SourceNamespace = 'DevOps',

        [ValidatePattern('^[a-zA-Z0-9._/-]+$')]
        [string]$DefaultBranch = 'main',

        [string]$PipelineFile = '.buildkite/pipeline.yml'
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

    # Validate repository-relative pipeline path.

    if (
        $PipelineFile -notmatch '^[a-zA-Z0-9_./-]+\.ya?ml$' -or
        $PipelineFile.StartsWith('/') -or
        $PipelineFile.Split('/') -contains '..'
    ) {
        throw 'PipelineFile must be a repository-relative YAML path.'
    }

    # Production deployments must use main.

    if (
        $Environment -eq 'prd' -and
        $DefaultBranch -cne 'main'
    ) {
        throw 'Production deployment pipelines must use main.'
    }

    # Generate pipeline name.

    $pipelineName = "terraform-deploy-$Provider-$Environment"
    $pipelineSlug = $pipelineName

    # Generate independent Vault secret references.

    $secretPrefix = (
        "devops_terraform_services_${Provider}_${Environment}"
    ).ToLowerInvariant().Replace('-', '_')

    $roleIdSecretKey = "${secretPrefix}_roleid"
    $secretIdSecretKey = "${secretPrefix}_secretid"

    $token = $null

    try {

        # Retrieve Buildkite management credentials from Vault.

        $token = Get-BuildkiteManagementToken `
            -Session $Session `
            -SourceNamespace $SourceNamespace

        # Validate Vault address.

        $vaultAddress = $Session.Address.TrimEnd('/')

        $parsedUri = $null

        if (
            -not [Uri]::TryCreate(
                $vaultAddress,
                [UriKind]::Absolute,
                [ref]$parsedUri
            ) -or
            $parsedUri.Scheme -ne 'https' -or
            $parsedUri.UserInfo -or
            $parsedUri.Query -or
            $parsedUri.Fragment
        ) {
            throw 'Vault address must be a valid HTTPS URL.'
        }

        # Escape values for YAML single-quoted strings.

        $vaultAddressYaml = $vaultAddress.Replace("'", "''")
        $namespaceYaml = $namespace.Replace("'", "''")

        $roleIdSecretKeyYaml = $roleIdSecretKey.Replace(
            "'",
            "''"
        )

        $secretIdSecretKeyYaml = $secretIdSecretKey.Replace(
            "'",
            "''"
        )

        # Only Vault authentication configuration
        # is persisted as pipeline environment variables.

        $configuration = @"
env:
  VAULT_ADDR: '$vaultAddressYaml'
  VAULT_NAMESPACE: '$namespaceYaml'
  VAULT_ROLE_ID_SECRET_KEY: '$roleIdSecretKeyYaml'
  VAULT_SECRET_ID_SECRET_KEY: '$secretIdSecretKeyYaml'

steps:
  - label: ":pipeline: Upload deployment pipeline"
    key: "upload-pipeline"
    command: "buildkite-agent pipeline upload $PipelineFile"
    agents:
      queue: "$Queue"
"@

        # Define desired pipeline configuration.

        $desired = @{
            name                 = $pipelineName
            repository           = $Repository
            description          = "OpenTofu deployment for $Provider ($Environment)"
            default_branch       = $DefaultBranch
            branch_configuration = $DefaultBranch
            cluster_id           = $ClusterId.ToString()
            configuration        = $configuration
        }

        $collectionPath = (
            "organizations/$Organisation/pipelines"
        )

        $pipelinePath = "$collectionPath/$pipelineSlug"

        # Discover existing pipeline.

        $existing = Invoke-BuildkiteApi `
            -Method GET `
            -Path $pipelinePath `
            -Token $token `
            -Allow404

        # Create pipeline if it does not exist.

        if ($null -eq $existing) {

            if (-not $PSCmdlet.ShouldProcess(
                    $pipelineSlug,
                    'Create Buildkite deployment pipeline'
                )) {
                return
            }

            $pipeline = Invoke-BuildkiteApi `
                -Method POST `
                -Path $collectionPath `
                -Token $token `
                -Body $desired

            Write-Host "Created pipeline: $pipelineSlug"

            return [pscustomobject]@{
                Organisation = $Organisation
                PipelineSlug = $pipeline.slug
                PipelineId   = $pipeline.id
                ClusterId    = $ClusterId.ToString()
                Queue        = $Queue
                Namespace    = $namespace
                RoleIdKey    = $roleIdSecretKey
                SecretIdKey  = $secretIdSecretKey
                Created      = $true
                Updated      = $false
            }
        }

        # Validate existing cluster association.

        $clusterProperty = $existing.PSObject.Properties[
        'cluster_id'
        ]

        if (-not $clusterProperty) {
            throw (
                'Unable to verify existing pipeline cluster. ' +
                'Manual review is required.'
            )
        }

        if (
            [string]$clusterProperty.Value -ne
            $ClusterId.ToString()
        ) {
            throw (
                "Pipeline $pipelineSlug belongs to another cluster. " +
                'Cluster migration requires manual review.'
            )
        }

        # Compare existing and desired configuration.

        $changes = @{}

        foreach ($key in $desired.Keys) {

            if ($key -eq 'cluster_id') {
                continue
            }

            $property = $existing.PSObject.Properties[$key]

            if (-not $property) {
                $changes[$key] = $desired[$key]
                continue
            }

            $currentValue = [string]$property.Value
            $desiredValue = [string]$desired[$key]

            if ($key -eq 'configuration') {

                $currentValue = $currentValue.Replace(
                    "`r`n",
                    "`n"
                ).Trim()

                $desiredValue = $desiredValue.Replace(
                    "`r`n",
                    "`n"
                ).Trim()
            }

            if ($currentValue -cne $desiredValue) {
                $changes[$key] = $desired[$key]
            }
        }

        $updated = $false

        # Reconcile pipeline configuration.

        if ($changes.Count -gt 0) {

            Write-Host (
                "Pipeline configuration changes detected: " +
                "$pipelineSlug"
            )

            foreach ($key in ($changes.Keys | Sort-Object)) {
                Write-Host " - $key"
            }

            if ($PSCmdlet.ShouldProcess(
                    $pipelineSlug,
                    'Update Buildkite deployment pipeline'
                )) {

                Invoke-BuildkiteApi `
                    -Method PATCH `
                    -Path $pipelinePath `
                    -Token $token `
                    -Body $changes | Out-Null

                $updated = $true

                Write-Host "Updated pipeline: $pipelineSlug"
            }
        }
        else {
            Write-Host "Pipeline already compliant: $pipelineSlug"
        }

        # Return non-sensitive metadata.

        return [pscustomobject]@{
            Organisation = $Organisation
            PipelineSlug = $pipelineSlug
            PipelineId   = $existing.id
            ClusterId    = $ClusterId.ToString()
            Queue        = $Queue
            Namespace    = $namespace
            RoleIdKey    = $roleIdSecretKey
            SecretIdKey  = $secretIdSecretKey
            Created      = $false
            Updated      = $updated
        }
    }
    finally {
        $token = $null
    }
}
