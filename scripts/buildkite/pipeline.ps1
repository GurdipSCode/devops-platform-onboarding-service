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

    if ($SourceNamespace -cne $authNamespace -and
            -not $SourceNamespace.StartsWith("$authNamespace/", [StringComparison]::Ordinal)) {
        throw 'Source namespace is outside the authenticated namespace.'
    }

    try {
        $headers = @{
            'X-Vault-Token'     = $Session.Token
            'X-Vault-Namespace' = $SourceNamespace
        }

        $response = Invoke-RestMethod `
            -Method GET `
            -Uri "$($Session.Address.TrimEnd('/'))/v1/kv/data/$SecretPath" `
            -Headers $headers `
            -TimeoutSec 30 `
            -MaximumRedirection 0 `
            -ErrorAction Stop

        $property = $response.data.data.PSObject.Properties[$SecretField]

        if (-not $property -or [string]::IsNullOrWhiteSpace([string]$property.Value)) {
            throw 'Buildkite management token is missing.'
        }

        return ([string]$property.Value).Trim()
    }
    catch {
        throw 'Unable to retrieve Buildkite management token from Vault.'
    }
}

function Invoke-BuildkiteApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST', 'PUT', 'PATCH', 'DELETE')]
        [string]$Method,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Token,

        $Body = $null,

        [switch]$Allow404,

        [switch]$RequireObject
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
        $arguments.Body = ConvertTo-Json -InputObject $Body -Depth 20 -Compress
    }

    try {
        if ($RequireObject) {
            $result = Invoke-RestMethod @arguments
        }
        else {
            Invoke-RestMethod @arguments
        }
    }
    catch {
        $response = $null
        if ($_.Exception.PSObject.Properties['Response']) {
            $response = $_.Exception.Response
        }

        if ($Allow404 -and $null -ne $response -and [int]$response.StatusCode -eq 404) {
            return $null
        }

        $statusCode = if ($null -ne $response) {
            [int]$response.StatusCode
        }
        else {
            'Unknown'
        }

        if ($statusCode -eq 401) {
            throw "Buildkite API authentication failed: $Method $Path (HTTP 401). Verify the management token in Vault and its API access."
        }

        if ($statusCode -eq 403) {
            throw "Buildkite API access denied: $Method $Path (HTTP 403). Verify token scopes and organisation permissions."
        }

        throw "Buildkite API request failed: $Method $Path (HTTP $statusCode)"
    }
    finally {
        $arguments.Headers.Clear()
        $arguments.Clear()
        $Token = $null
    }

    # For pipeline lookups, a successful but malformed or empty response
    # must not be confused with an explicit HTTP 404.
    if ($RequireObject) {
        if ($null -eq $result -or $result -isnot [pscustomobject]) {
            throw "Buildkite API returned an unexpected response: $Method $Path (expected a JSON object)."
        }
        return $result
    }
}

function Get-BuildkiteYamlVaultNamespace {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyString()]
        [string]$Configuration
    )

    if ([string]::IsNullOrWhiteSpace($Configuration)) {
        return
    }

    # Only inspect the top-level env mapping, not step-level variables,
    # comments, or strings embedded inside a command.
    $envFound = $false
    $inEnv = $false
    $indent = -1
    $namespaceFound = $false
    $namespaceValue = $null

    $envKeyPattern = '^(?:env|"env"|''env'')\s*:\s*(?<rest>.*)$'
    $namespaceKeyPattern = '^(?:VAULT_NAMESPACE|"VAULT_NAMESPACE"|''VAULT_NAMESPACE'')\s*:\s*(?<rest>.*)$'
    $literalPattern = '^(?:"(?<value>[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+)*)"|''(?<value>[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+)*)''|(?<value>[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+)*))(?:[ \t]+#.*)?[ \t]*$'

    foreach ($line in ($Configuration.TrimStart([char]0xFEFF) -split '\r?\n')) {
        if ($line -match '^\s*(?:#.*)?$') {
            continue
        }

        if ($line -cmatch $envKeyPattern) {
            if ($envFound) {
                throw 'Duplicate top-level env mappings in existing pipeline YAML.'
            }
            $envFound = $true
            $inEnv = $true
            $rest = $Matches['rest'].Trim()
            if ($rest -eq '{}' -or $rest -match '^\{\s*\}\s*(?:#.*)?$') {
                $inEnv = $false
            }
            elseif ($rest -and -not $rest.StartsWith('#')) {
                # Do not guess at complex YAML (flow maps, anchors, aliases).
                throw 'Existing pipeline has an unsupported top-level env format. Use a block-style env mapping for safe reconciliation.'
            }
            continue
        }

        if ($line -match '^\S') {
            $inEnv = $false
            continue
        }

        if (-not $inEnv) {
            continue
        }

        if ($line -match '^(?<spaces> +)(?<content>\S.*)$') {
            $lineIndent = $Matches['spaces'].Length
            $content = $Matches['content']
            if ($indent -eq -1) {
                $indent = $lineIndent
            }

            if ($lineIndent -lt $indent) {
                throw 'Unexpected indentation in existing pipeline env mapping.'
            }

            if ($lineIndent -ne $indent) {
                continue
            }

            if ($content -cmatch $namespaceKeyPattern) {
                if ($namespaceFound) {
                    throw 'Duplicate VAULT_NAMESPACE entries in existing pipeline YAML.'
                }
                $namespaceFound = $true
                $raw = $Matches['rest'].Trim()
                if ($raw -cmatch $literalPattern) {
                    $namespaceValue = $Matches['value']
                }
                else {
                    throw 'VAULT_NAMESPACE in existing pipeline YAML is not a supported literal namespace.'
                }
            }
            elseif ($content -match '^<<\s*:') {
                throw 'Existing pipeline env uses YAML merge keys. Manual review is required.'
            }
        }
    }

    if ($namespaceFound) {
        return $namespaceValue
    }
}

function Assert-BuildkitePipelineNamespace {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Pipeline,
        [Parameter(Mandatory)][string]$PipelineSlug,
        [Parameter(Mandatory)][string]$ExpectedNamespace
    )

    # Buildkite exposes a pipeline-level env map as well as YAML
    # configuration. Check both when they are available.
    $apiNamespace = $null
    $yamlNamespace = $null
    $envProperty = $Pipeline.PSObject.Properties['env']

    if ($envProperty -and $null -ne $envProperty.Value) {
        $environment = $envProperty.Value
        if ($environment -is [System.Collections.IDictionary]) {
            if ($environment.Contains('VAULT_NAMESPACE')) {
                $apiNamespace = [string]$environment['VAULT_NAMESPACE']
                if ([string]::IsNullOrWhiteSpace($apiNamespace)) {
                    throw "Pipeline $PipelineSlug has an empty VAULT_NAMESPACE in its API env."
                }
            }
        }
        else {
            $namespaceProperty = $environment.PSObject.Properties['VAULT_NAMESPACE']
            if ($namespaceProperty) {
                $apiNamespace = [string]$namespaceProperty.Value
                if ([string]::IsNullOrWhiteSpace($apiNamespace)) {
                    throw "Pipeline $PipelineSlug has an empty VAULT_NAMESPACE in its API env."
                }
            }
        }
    }

    $configurationProperty = $Pipeline.PSObject.Properties['configuration']
    if ($configurationProperty) {
        $yamlNamespace = Get-BuildkiteYamlVaultNamespace -Configuration ([string]$configurationProperty.Value)
    }

    if ($apiNamespace -and $yamlNamespace -and $apiNamespace -cne $yamlNamespace) {
        throw "Pipeline $PipelineSlug has conflicting Vault namespaces in API env and YAML. Refusing further reconciliation."
    }

    $resolvedNamespace = if ($apiNamespace) { $apiNamespace } else { $yamlNamespace }

    if (-not $resolvedNamespace) {
        throw (
        "Pipeline $PipelineSlug exists, but VAULT_NAMESPACE is missing from both the API env and the top-level YAML env. " +
                "Set VAULT_NAMESPACE to the verified environment in Buildkite Settings > Steps before retrying. " +
                "Expected for this onboarding: $ExpectedNamespace. Refusing further reconciliation."
        )
    }

    if ($resolvedNamespace -cne $ExpectedNamespace) {
        throw "Pipeline $PipelineSlug targets a different Vault namespace. Expected: $ExpectedNamespace. Refusing to switch environments."
    }

    Write-Host "[OK] Vault namespace verified: $ExpectedNamespace"
}

function Assert-BuildkitePipelineIdentity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Pipeline,
        [Parameter(Mandatory)][string]$PipelineSlug,
        [Parameter(Mandatory)][guid]$ClusterId
    )

    $slugProperty = $Pipeline.PSObject.Properties['slug']
    $idProperty = $Pipeline.PSObject.Properties['id']
    $clusterProperty = $Pipeline.PSObject.Properties['cluster_id']
    $archivedProperty = $Pipeline.PSObject.Properties['archived_at']

    if (-not $slugProperty -or [string]$slugProperty.Value -cne $PipelineSlug -or
            -not $idProperty -or [string]::IsNullOrWhiteSpace([string]$idProperty.Value)) {
        throw "Buildkite did not confirm the expected pipeline identity ($PipelineSlug). Refusing to continue."
    }

    if (-not $clusterProperty -or [string]$clusterProperty.Value -ne $ClusterId.ToString()) {
        throw "Pipeline $PipelineSlug has an unexpected or unverifiable cluster. Cluster migration requires manual review."
    }

    if ($archivedProperty -and $archivedProperty.Value) {
        throw "Pipeline $PipelineSlug is archived. Review it under Archived Pipelines in Buildkite before retrying."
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
    if ($ParentNamespace -cnotmatch '^[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*$') {
        throw 'ParentNamespace must be a literal Vault namespace path.'
    }
    $namespace = "$ParentNamespace/$Provider/$Environment"
    $authNamespace = $Session.Namespace.Trim('/')

    # Validate namespace boundary.

    if ($namespace -cne $authNamespace -and
            -not $namespace.StartsWith("$authNamespace/", [StringComparison]::Ordinal)) {
        throw 'Target namespace is outside the authenticated namespace.'
    }

    # Validate repository-relative pipeline path.

    if ($PipelineFile -notmatch '^[a-zA-Z0-9_./-]+\.ya?ml$' -or
            $PipelineFile.StartsWith('/') -or
            $PipelineFile.Split('/') -contains '..') {
        throw 'PipelineFile must be a repository-relative YAML path.'
    }

    # Production deployments must use main.

    if ($Environment -eq 'prd' -and $DefaultBranch -cne 'main') {
        throw 'Production deployment pipelines must use main.'
    }

    # Generate pipeline name.

    $pipelineName = "devops-terraform-services-$Provider"
    $pipelineSlug = $pipelineName.ToLowerInvariant()

    # Generate independent Vault secret references.

    $secretPrefix = "devops_terraform_services_${Provider}_${Environment}".ToLowerInvariant().Replace('-', '_')

    $roleIdSecretKey = "${secretPrefix}_roleid"
    $secretIdSecretKey = "${secretPrefix}_secretid"

    $token = $null

    try {
        # Retrieve Buildkite management credentials from Vault.

        $token = Get-BuildkiteManagementToken -Session $Session -SourceNamespace $SourceNamespace

        # Validate Vault address.

        $vaultAddress = $Session.Address.TrimEnd('/')
        $parsedUri = $null

        if (-not [Uri]::TryCreate($vaultAddress, [UriKind]::Absolute, [ref]$parsedUri) -or
                $parsedUri.Scheme -notin @('http', 'https') -or
                -not $parsedUri.Host -or
                $parsedUri.UserInfo -or
                $parsedUri.Query -or
                $parsedUri.Fragment) {
            throw 'Vault address must be a valid HTTP or HTTPS URL.'
        }

        # Escape values for YAML single-quoted strings.

        $vaultAddressYaml = $vaultAddress.Replace("'", "''")
        $namespaceYaml = $namespace.Replace("'", "''")
        $roleIdSecretKeyYaml = $roleIdSecretKey.Replace("'", "''")
        $secretIdSecretKeyYaml = $secretIdSecretKey.Replace("'", "''")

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

    $collectionPath = "organizations/$Organisation/pipelines"
    $pipelinePath = "$collectionPath/$pipelineSlug"

    Write-Host "[INFO] Checking Buildkite pipeline: $Organisation/$pipelineSlug"

    $existing = Invoke-BuildkiteApi -Method GET -Path $pipelinePath -Token $token -Allow404 -RequireObject

    # A missing pipeline is created before existing-pipeline guards.
    # Authentication/authorization/API errors are never treated as absence.
    if ($null -eq $existing) {
        Write-Host "[INFO] Pipeline not found by API: $pipelineSlug"

        if (-not $PSCmdlet.ShouldProcess($pipelineSlug, 'Create Buildkite deployment pipeline')) {
            return
        }

        $createBody = $desired.Clone()
        $createBody['slug'] = $pipelineSlug

        $pipeline = Invoke-BuildkiteApi -Method POST -Path $collectionPath -Token $token -Body $createBody

        Assert-BuildkitePipelineIdentity -Pipeline $pipeline -PipelineSlug $pipelineSlug -ClusterId $ClusterId
        Assert-BuildkitePipelineNamespace -Pipeline $pipeline -PipelineSlug $pipelineSlug -ExpectedNamespace $namespace

        Write-Host "[OK] Created pipeline: $pipelineSlug"

        return [pscustomobject]@{
            Organisation = $Organisation
            PipelineSlug = $pipelineSlug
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

    Assert-BuildkitePipelineIdentity -Pipeline $existing -PipelineSlug $pipelineSlug -ClusterId $ClusterId
    Write-Host "[INFO] Existing pipeline found: $pipelineSlug (ID: $($existing.id))"

    # Keep the environment isolation safeguard for a provider-level slug.
    Assert-BuildkitePipelineNamespace -Pipeline $existing -PipelineSlug $pipelineSlug -ExpectedNamespace $namespace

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
            $currentValue = $currentValue.Replace("`r`n", "`n").Trim()
            $desiredValue = $desiredValue.Replace("`r`n", "`n").Trim()
        }

        if ($currentValue -cne $desiredValue) {
            $changes[$key] = $desired[$key]
        }
    }

    # Preserve the exact provider slug even if the pipeline name changes.
    if ($changes.ContainsKey('name')) {
        $changes['slug'] = $pipelineSlug
    }

    $updated = $false

    if ($changes.Count -gt 0) {
        Write-Host "[INFO] Pipeline configuration changes detected: $pipelineSlug"

        foreach ($key in ($changes.Keys | Sort-Object)) {
            Write-Host " - $key"
        }

        if ($PSCmdlet.ShouldProcess($pipelineSlug, 'Update Buildkite deployment pipeline')) {
            $null = Invoke-BuildkiteApi -Method PATCH -Path $pipelinePath -Token $token -Body $changes

            $verified = Invoke-BuildkiteApi -Method GET -Path $pipelinePath -Token $token -RequireObject
            Assert-BuildkitePipelineIdentity -Pipeline $verified -PipelineSlug $pipelineSlug -ClusterId $ClusterId
            Assert-BuildkitePipelineNamespace -Pipeline $verified -PipelineSlug $pipelineSlug -ExpectedNamespace $namespace
            if ([string]$verified.id -cne [string]$existing.id) {
                throw 'Pipeline identity changed during reconciliation. Manual review is required.'
            }

            $updated = $true
            Write-Host "[OK] Updated pipeline: $pipelineSlug"
        }
    }
    else {
        Write-Host "[OK] Pipeline already compliant: $pipelineSlug"
    }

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
