#requires -Version 7.4

Set-StrictMode -Version Latest

function ConvertTo-LynxMap {
    param([Parameter(Mandatory)]$InputObject)

    ConvertFrom-Json -AsHashtable -InputObject (
        ConvertTo-Json -InputObject $InputObject -Depth 30 -Compress -WarningAction Stop
    )
}

function Get-LynxResourceCollection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ApiUrl,
        [Parameter(Mandatory)][hashtable]$Headers,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Property
    )

    $limit = 100
    $offset = 0
    $previousPage = $null

    while ($true) {
        $uri = "$ApiUrl/${Path}?limit=$limit&offset=$offset"
        $response = Invoke-PlatformApi -Method GET -Uri $uri -Headers $Headers

        if ($null -eq $response) {
            throw "Empty Lynx response for $Path."
        }

        $data = ConvertTo-LynxMap -InputObject $response

        if ($data.Contains($Property)) {
            $collection = $data[$Property]
        }
        elseif ($data.Contains('resources')) {
            $collection = $data['resources']
        }
        else {
            throw "Lynx response for $Path does not include a resource collection."
        }

        if ($null -eq $collection) {
            break
        }

        $batch = @($collection)
        if ($batch.Count -eq 0) {
            break
        }

        $signature = ConvertTo-Json -InputObject $batch -Depth 30 -Compress -WarningAction Stop

        if ($signature -ceq $previousPage) {
            throw "Lynx returned a repeated page for $Path."
        }

        $previousPage = $signature

        foreach ($entry in $batch) {
            $entry
        }

        $offset += $batch.Count

        if (
            $data.Contains('metadata') -and
            $null -ne $data['metadata'] -and
            $data['metadata'].Contains('totalCount')
        ) {
            if ($offset -ge [int]$data['metadata']['totalCount']) {
                break
            }
        }
        elseif ($batch.Count -lt $limit) {
            break
        }
    }
}

function Test-OnboardingLynxLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BackendBase,
        [Parameter(Mandatory)][string]$Username,
        [Parameter(Mandatory)][string]$Password
    )

    $bytes = [Text.Encoding]::UTF8.GetBytes(('{0}:{1}' -f $Username, $Password))
    $headers = @{
        Authorization = 'Basic ' + [Convert]::ToBase64String($bytes)
    }

    [Array]::Clear($bytes, 0, $bytes.Length)

    $lockId = [guid]::NewGuid().ToString()
    $locked = $false

    $body = @{
        ID        = $lockId
        Operation = 'onboarding-lock-test'
        Info      = 'Buildkite onboarding verification'
        Who       = 'buildkite-backend-onboarding'
        Version   = '1.0'
        Created   = [DateTime]::UtcNow.ToString('o')
        Path      = "$BackendBase/state"
    }

    try {
        Invoke-PlatformApi -Method POST -Uri "$BackendBase/lock" -Headers $headers -Body $body |
            Out-Null

        $locked = $true
    }
    finally {
        if ($locked) {
            $unlockUri = "${BackendBase}/unlock?ID=$([Uri]::EscapeDataString($lockId))"

            # Only release the lock acquired by this operation.
            Invoke-PlatformApi -Method POST -Uri $unlockUri -Headers $headers -Body $body |
                Out-Null
        }

        $headers.Clear()
    }
}

function Initialize-LynxBackend {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]$Session,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z][a-z0-9-]{0,62}$')]
        [string]$Provider,

        [Parameter(Mandatory)]
        [ValidateSet('dev', 'prd')]
        [string]$Environment,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$TeamName,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$TeamSlug,

        [string]$SourceNamespace = 'DevOps',

        [ValidatePattern('^[a-zA-Z][a-zA-Z0-9_]*$')]
        [string]$LynxKeyField = 'value',

        [switch]$DryRun
    )

    $ErrorActionPreference = 'Stop'

    $naming = Get-ServiceNaming -Provider $Provider -Environment $Environment
    $namespace = $naming.Namespace

    Assert-VaultNamespace -Session $Session -Namespace $SourceNamespace
    Assert-VaultNamespace -Session $Session -Namespace $namespace

    # Read central Lynx connection details from Vault.
    $config = Get-VaultKvSecret -Session $Session -Namespace $SourceNamespace -MountPath 'kv' -Path 'platform/lynx/config'
    $apiSecret = Get-VaultKvSecret -Session $Session -Namespace $SourceNamespace -MountPath 'kv' -Path 'platform/lynx/api-key'

    if ($null -eq $config -or $null -eq $apiSecret) {
        throw 'Central Lynx configuration or API key is missing.'
    }

    Assert-VaultKvFields -Data $config.Data -Fields @('api_url', 'backend_url')
    Assert-VaultKvFields -Data $apiSecret.Data -Fields @($LynxKeyField)

    $apiUrl = ([string]$config.Data['api_url']).TrimEnd('/')
    $backendUrl = ([string]$config.Data['backend_url']).TrimEnd('/')

    foreach ($url in @($apiUrl, $backendUrl)) {
        Assert-HttpsUri -Uri $url
        $parsed = [uri]$url

        if ($parsed.UserInfo -or $parsed.Query -or $parsed.Fragment) {
            throw 'Lynx URLs cannot contain credentials, query strings or fragments.'
        }
    }

    if (-not $apiUrl.EndsWith('/api/v1', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Lynx API URL must include /api/v1.'
    }

    $headers = @{ 'x-api-key' = [string]$apiSecret.Data[$LynxKeyField] }
    $password = $null

    try {
        $backendBase = "$backendUrl/client/$TeamSlug/$Provider/$Environment"
        $expected = @{
            address        = "$backendBase/state"
            lock_address   = "$backendBase/lock"
            unlock_address = "$backendBase/unlock"
            lock_method    = 'POST'
            unlock_method  = 'POST'
            project_slug   = $Provider
            team_slug      = $TeamSlug
            environment    = $Environment
        }

        $stored = Get-VaultKvSecret -Session $Session -Namespace $namespace -MountPath 'kv' -Path 'backend' -Allow404

        if ($null -ne $stored) {
            Assert-VaultKvFields -Data $stored.Data -Fields @(
                'username', 'password', 'address', 'lock_address',
                'unlock_address', 'project_slug', 'team_slug'
            )

            foreach ($field in @('address', 'lock_address', 'unlock_address', 'project_slug', 'team_slug')) {
                if ([string]$stored.Data[$field] -cne [string]$expected[$field]) {
                    throw "Existing Vault backend identity or endpoint mismatch: $field."
                }
            }

            foreach ($field in @('environment', 'lock_method', 'unlock_method')) {
                if ($stored.Data.Contains($field) -and [string]$stored.Data[$field] -cne [string]$expected[$field]) {
                    throw "Existing Vault backend setting mismatch: $field."
                }
            }

            $username = [string]$stored.Data['username']
            $password = [string]$stored.Data['password']
        }
        else {
            $metadata = Get-VaultKvMetadata -Session $Session -Namespace $namespace -MountPath 'kv' -Path 'backend' -Allow404

            if ($null -ne $metadata) {
                throw 'Historical Vault backend credentials exist. Recover them before proceeding.'
            }
        }

        $teams = @(
            Get-LynxResourceCollection -ApiUrl $apiUrl -Headers $headers -Path 'team' -Property 'teams' |
                Where-Object { $_['slug'] -ceq $TeamSlug }
        )

        if ($teams.Count -gt 1) {
            throw "Duplicate Lynx team slug: $TeamSlug."
        }

        $team = if ($teams.Count -eq 1) { $teams[0] } else { $null }

        $projects = @(
            Get-LynxResourceCollection -ApiUrl $apiUrl -Headers $headers -Path 'project' -Property 'projects' |
                Where-Object { $_['slug'] -ceq $Provider }
        )

        if ($projects.Count -gt 1) {
            throw "Duplicate Lynx project slug: $Provider."
        }

        $project = if ($projects.Count -eq 1) { $projects[0] } else { $null }
        $environmentExists = $false

        if ($null -ne $project) {
            if ($null -eq $team) {
                throw "Existing Lynx project '$Provider' does not belong to the requested team."
            }

            $projectTeamId = if ($project.Contains('team') -and $null -ne $project['team']) {
                [string]$project['team']['id']
            }
            else {
                [string]$project['team_id']
            }

            if ([string]::IsNullOrWhiteSpace($projectTeamId) -or $projectTeamId -cne [string]$team['id']) {
                throw "Lynx project '$Provider' belongs to another team."
            }

            $projectId = [Uri]::EscapeDataString([string]$project['id'])

            $environments = @(
                Get-LynxResourceCollection -ApiUrl $apiUrl -Headers $headers -Path "project/$projectId/environment" -Property 'environments' |
                    Where-Object { $_['slug'] -ceq $Environment }
            )

            if ($environments.Count -gt 1) {
                throw "Duplicate Lynx environment: $Provider/$Environment."
            }

            $environmentExists = $environments.Count -eq 1
        }

        if ($environmentExists -and $null -eq $stored) {
            throw 'Existing Lynx backend has no Vault credentials. Recover them before provisioning.'
        }

        if ($DryRun -or -not $PSCmdlet.ShouldProcess("$TeamSlug/$Provider/$Environment", 'Reconcile Lynx backend and Vault credentials')) {
            Write-Verbose "Would reconcile Lynx backend for $namespace."
            return
        }

        if ($null -eq $team) {
            $response = Invoke-PlatformApi -Method POST -Uri "$apiUrl/team" -Headers $headers -Body @{
                name        = $TeamName
                slug        = $TeamSlug
                description = "Terraform state owner: $TeamName"
                members     = @()
            }

            $team = ConvertTo-LynxMap -InputObject $response
        }

        if ([string]::IsNullOrWhiteSpace([string]$team['id'])) {
            throw 'Lynx did not return a team ID.'
        }

        if ($null -eq $project) {
            $response = Invoke-PlatformApi -Method POST -Uri "$apiUrl/project" -Headers $headers -Body @{
                name        = $Provider
                slug        = $Provider
                description = "OpenTofu state for $Provider"
                team_id     = $team['id']
            }

            $project = ConvertTo-LynxMap -InputObject $response
        }

        if ([string]::IsNullOrWhiteSpace([string]$project['id'])) {
            throw 'Lynx did not return a project ID.'
        }

        $projectId = [Uri]::EscapeDataString([string]$project['id'])

        if ($null -eq $stored) {
            # Persist credentials first so a retry can recover them safely.
            $username = "bk-$Provider-$Environment"
            $password = New-SecurePassword

            $backendData = @{
                username = $username
                password = $password
            }

            foreach ($field in $expected.Keys) {
                $backendData[$field] = $expected[$field]
            }

            New-VaultKvSecret -Session $Session -Namespace $namespace -MountPath 'kv' -Path 'backend' -Data $backendData -Confirm:$false
        }
        else {
            # Complete older backend metadata without replacing credentials.
            $backendData = @{}
            foreach ($field in $stored.Data.Keys) {
                $backendData[$field] = $stored.Data[$field]
            }

            $changed = $false

            foreach ($field in @('environment', 'lock_method', 'unlock_method')) {
                if (-not $backendData.ContainsKey($field)) {
                    $backendData[$field] = $expected[$field]
                    $changed = $true
                }
            }

            if ($changed) {
                Set-VaultKvSecret -Session $Session -Namespace $namespace -MountPath 'kv' -Path 'backend' -Data $backendData -Cas $stored.Version -Confirm:$false
            }
        }

        if (-not $environmentExists) {
            $environmentName = if ($Environment -eq 'dev') { 'Development' } else { 'Production' }

            Invoke-PlatformApi -Method POST -Uri "$apiUrl/project/$projectId/environment" -Headers $headers -Body @{
                name     = $environmentName
                slug     = $Environment
                username = $username
                secret   = $password
            } | Out-Null
        }

        Test-OnboardingLynxLock -BackendBase $backendBase -Username $username -Password $password

        Write-Host "Lynx backend ready: $TeamSlug/$Provider/$Environment"
    }
    finally {
        $headers.Clear()
        $password = $null
        $apiSecret = $null
    }
}
