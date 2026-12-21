#requires -Version 7.4

Set-StrictMode -Version Latest

function ConvertTo-LynxMap {
    param(
        [Parameter(Mandatory)]
        $InputObject
    )

    ConvertFrom-Json -AsHashtable -InputObject (
    ConvertTo-Json `
            -InputObject $InputObject `
            -Depth 30 `
            -Compress `
            -WarningAction Stop
    )
}

function Get-LynxResourceCollection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ApiUrl,

        [Parameter(Mandatory)]
        [hashtable]$Headers,

        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Property
    )

    $limit = 100
    $offset = 0
    $previousPage = $null

    while ($true) {
        $uri = "$ApiUrl/${Path}?limit=$limit&offset=$offset"

        $response = Invoke-PlatformApi `
            -Method GET `
            -Uri $uri `
            -Headers $Headers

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
            throw "Lynx response does not contain collection: $Property"
        }

        if ($null -eq $collection) {
            break
        }

        $batch = @($collection)

        if ($batch.Count -eq 0) {
            break
        }

        $signature = ConvertTo-Json `
            -InputObject $batch `
            -Depth 30 `
            -Compress `
            -WarningAction Stop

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

function Get-LynxValidationHint {
    param(
        $Response
    )

    if ($null -eq $Response) {
        return 'No validation details returned.'
    }

    $message = ''

    try {
        $data = if ($Response -is [string]) {
            ConvertFrom-Json `
                -InputObject $Response `
                -AsHashtable `
                -ErrorAction Stop
        }
        else {
            ConvertTo-LynxMap -InputObject $Response
        }

        if (
        $data -is [System.Collections.IDictionary] -and
                $data.Contains('errorMessage')
        ) {
            $message = [string]$data['errorMessage']
        }
    }
    catch {
        return 'Unable to interpret Lynx validation details.'
    }

    if ([string]::IsNullOrWhiteSpace($message)) {
        return 'No recognised validation details returned.'
    }

    # Only return predefined descriptions.
    # Never return raw API errors that may contain secrets.

    $category = switch -Regex ($message) {
        'already exists|already taken|duplicate|unique constraint' {
            'Possible duplicate resource or credential identifier.'
            break
        }

        'too long|too short|length|characters' {
            'Possible field length or character validation failure.'
            break
        }

        'required|missing|cannot be blank' {
            'A required field may be missing or empty.'
            break
        }

        'invalid|format|validation' {
            'Possible request field validation failure.'
            break
        }

        default {
            'Unclassified Lynx validation failure.'
        }
    }

    $fields = @(
    foreach ($field in @('username', 'slug', 'name', 'secret')) {
        if ($message -match ("\b" + $field + "\b")) {
            $field
        }
    }
    )

    if ($fields.Count -gt 0) {
        return "$category Fields mentioned: $($fields -join ', ')."
    }

    return $category
}

function New-LynxEnvironment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ApiUrl,

        [Parameter(Mandatory)]
        [hashtable]$Headers,

        [Parameter(Mandatory)]
        [string]$ProjectId,

        [Parameter(Mandatory)]
        [string]$EnvironmentName,

        [Parameter(Mandatory)]
        [string]$EnvironmentSlug,

        [Parameter(Mandatory)]
        [string]$Username,

        [Parameter(Mandatory)]
        [string]$Password
    )

    $uri = "$ApiUrl/project/$ProjectId/environment"

    Assert-HttpsUri -Uri $uri

    $payload = @{
        name     = $EnvironmentName
        slug     = $EnvironmentSlug
        username = $Username
        secret   = $Password
    }

    $response = $null
    $status = $null

    try {
        Write-Host '[INFO] Creating Lynx environment'
        Write-Host "       Endpoint: $uri"
        Write-Host "       Environment: $EnvironmentSlug"
        Write-Host "       Username length: $($Username.Length)"
        Write-Host "       Password length: $($Password.Length)"

        $requestBody = ConvertTo-Json `
            -InputObject $payload `
            -Depth 10 `
            -Compress `
            -WarningAction Stop

        try {
            $response = Invoke-RestMethod `
                -Uri $uri `
                -Method POST `
                -Headers $Headers `
                -ContentType 'application/json' `
                -Body $requestBody `
                -TimeoutSec 30 `
                -MaximumRedirection 0 `
                -SkipHttpErrorCheck `
                -StatusCodeVariable status `
                -ErrorAction Stop `
                -Verbose:$false `
                -Debug:$false
        }
        catch {
            throw 'Lynx environment request failed before a usable response was received.'
        }

        if (
        $null -eq $status -or
                [int]$status -lt 200 -or
                [int]$status -ge 300
        ) {
            $hint = Get-LynxValidationHint -Response $response

            throw (
            "Lynx environment creation failed.`n" +
                    "Endpoint: $uri`n" +
                    "HTTP status: $status`n" +
                    "Validation: $hint"
            )
        }

        Write-Host "[OK] Lynx environment creation accepted (HTTP $status)"
    }
    finally {
        $payload.Clear()
        $requestBody = $null
        $response = $null
        $Password = $null
    }
}

function Test-OnboardingLynxLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$BackendBase,

        [Parameter(Mandatory)]
        [string]$Username,

        [Parameter(Mandatory)]
        [string]$Password
    )

    $bytes = [Text.Encoding]::UTF8.GetBytes(
            ('{0}:{1}' -f $Username, $Password)
    )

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
        Write-Host '[INFO] Verifying Lynx state locking'

        Invoke-PlatformApi `
            -Method POST `
            -Uri "$BackendBase/lock" `
            -Headers $headers `
            -Body $body |
                Out-Null

        $locked = $true

        Write-Host '[OK] State lock acquired'
    }
    finally {
        try {
            if ($locked) {
                $encodedId = [Uri]::EscapeDataString($lockId)

                $unlockUri = "${BackendBase}/unlock?ID=$encodedId"

                Invoke-PlatformApi `
                    -Method POST `
                    -Uri $unlockUri `
                    -Headers $headers `
                    -Body $body |
                        Out-Null

                Write-Host '[OK] State lock released'
            }
        }
        finally {
            $headers.Clear()
            $Password = $null
        }
    }
}

function Initialize-LynxBackend {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        $Session,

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

    $naming = Get-ServiceNaming `
        -Provider $Provider `
        -Environment $Environment

    $namespace = $naming.Namespace

    $headers = @{}
    $password = $null
    $apiSecret = $null
    $stored = $null
    $backendData = $null

    Write-Host ''
    Write-Host '========================================'
    Write-Host ' Lynx backend provisioning'
    Write-Host '========================================'
    Write-Host " Provider:    $Provider"
    Write-Host " Environment: $Environment"
    Write-Host " Team:        $TeamSlug"
    Write-Host " Namespace:   $namespace"
    Write-Host '========================================'

    try {
        Assert-VaultNamespace `
            -Session $Session `
            -Namespace $SourceNamespace

        Assert-VaultNamespace `
            -Session $Session `
            -Namespace $namespace

        # ---------------------------------------------
        # Central Lynx configuration
        # ---------------------------------------------

        $config = Get-VaultKvSecret `
            -Session $Session `
            -Namespace $SourceNamespace `
            -MountPath 'kv' `
            -Path 'platform/lynx/config'

        $apiSecret = Get-VaultKvSecret `
            -Session $Session `
            -Namespace $SourceNamespace `
            -MountPath 'kv' `
            -Path 'platform/lynx/api-key'

        if ($null -eq $config -or $null -eq $apiSecret) {
            throw 'Central Lynx configuration or API key is missing.'
        }

        Assert-VaultKvFields `
            -Data $config.Data `
            -Fields @('api_url', 'backend_url')

        Assert-VaultKvFields `
            -Data $apiSecret.Data `
            -Fields @($LynxKeyField)

        $apiUrl = ([string]$config.Data['api_url']).TrimEnd('/')
        $backendUrl = ([string]$config.Data['backend_url']).TrimEnd('/')

        foreach ($url in @($apiUrl, $backendUrl)) {
            Assert-HttpsUri -Uri $url

            $parsed = [uri]$url

            if ($parsed.UserInfo -or $parsed.Query -or $parsed.Fragment) {
                throw 'Lynx URLs cannot contain credentials, queries or fragments.'
            }
        }

        if (
        -not $apiUrl.EndsWith(
                '/api/v1',
                [StringComparison]::OrdinalIgnoreCase
        )
        ) {
            throw 'Lynx API URL must include /api/v1.'
        }

        $headers = @{
            'x-api-key' = [string]$apiSecret.Data[$LynxKeyField]
        }

        Write-Host '[OK] Central Lynx configuration loaded'

        # ---------------------------------------------
        # Expected backend configuration
        # ---------------------------------------------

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

        $stored = Get-VaultKvSecret `
            -Session $Session `
            -Namespace $namespace `
            -MountPath 'kv' `
            -Path 'backend' `
            -Allow404

        if ($null -ne $stored) {
            Assert-VaultKvFields `
                -Data $stored.Data `
                -Fields @(
                'username'
                'password'
                'address'
                'lock_address'
                'unlock_address'
                'project_slug'
                'team_slug'
            )

            foreach ($field in @(
                'address'
                'lock_address'
                'unlock_address'
                'project_slug'
                'team_slug'
            )) {
                if (
                [string]$stored.Data[$field] -cne
                        [string]$expected[$field]
                ) {
                    throw "Existing Vault backend mismatch: $field"
                }
            }

            foreach ($field in @(
                'environment'
                'lock_method'
                'unlock_method'
            )) {
                if (
                $stored.Data.Contains($field) -and
                        [string]$stored.Data[$field] -cne
                                [string]$expected[$field]
                ) {
                    throw "Existing Vault backend setting mismatch: $field"
                }
            }

            $username = [string]$stored.Data['username']
            $password = [string]$stored.Data['password']

            Write-Host '[OK] Existing Vault backend credentials found'
            Write-Host "     Secret version: $($stored.Version)"
        }
        else {
            $metadata = Get-VaultKvMetadata `
                -Session $Session `
                -Namespace $namespace `
                -MountPath 'kv' `
                -Path 'backend' `
                -Allow404

            if ($null -ne $metadata) {
                throw 'Historical Vault backend credentials exist. Recover them before proceeding.'
            }

            Write-Host '[INFO] Backend credentials do not exist yet'
        }

        # ---------------------------------------------
        # Discover Lynx team
        # ---------------------------------------------

        $teams = @(
        Get-LynxResourceCollection `
                -ApiUrl $apiUrl `
                -Headers $headers `
                -Path 'team' `
                -Property 'teams' |
                Where-Object {
                    $_['slug'] -ceq $TeamSlug
                }
        )

        if ($teams.Count -gt 1) {
            throw "Duplicate Lynx team slug: $TeamSlug"
        }

        $team = if ($teams.Count -eq 1) {
            $teams[0]
        }
        else {
            $null
        }

        # ---------------------------------------------
        # Discover Lynx project
        # ---------------------------------------------

        $projects = @(
        Get-LynxResourceCollection `
                -ApiUrl $apiUrl `
                -Headers $headers `
                -Path 'project' `
                -Property 'projects' |
                Where-Object {
                    $_['slug'] -ceq $Provider
                }
        )

        if ($projects.Count -gt 1) {
            throw "Duplicate Lynx project slug: $Provider"
        }

        $project = if ($projects.Count -eq 1) {
            $projects[0]
        }
        else {
            $null
        }

        $environmentExists = $false

        if ($null -ne $project) {
            if ($null -eq $team) {
                throw 'Existing Lynx project has no matching team.'
            }

            $projectTeamId = if (
            $project.Contains('team') -and
                    $null -ne $project['team']
            ) {
                [string]$project['team']['id']
            }
            else {
                [string]$project['team_id']
            }

            if (
            [string]::IsNullOrWhiteSpace($projectTeamId) -or
                    $projectTeamId -cne [string]$team['id']
            ) {
                throw 'Existing Lynx project belongs to another team.'
            }

            $projectId = [Uri]::EscapeDataString(
                    [string]$project['id']
            )

            $environments = @(
            Get-LynxResourceCollection `
                    -ApiUrl $apiUrl `
                    -Headers $headers `
                    -Path "project/$projectId/environment" `
                    -Property 'environments' |
                    Where-Object {
                        $_['slug'] -ceq $Environment
                    }
            )

            if ($environments.Count -gt 1) {
                throw "Duplicate Lynx environment: $Provider/$Environment"
            }

            $environmentExists = $environments.Count -eq 1
        }

        if ($environmentExists -and $null -eq $stored) {
            throw 'Existing Lynx environment has no Vault credentials. Recover them before provisioning.'
        }

        # ---------------------------------------------
        # Dry-run
        # ---------------------------------------------

        if ($DryRun) {
            Write-Host '[DRY RUN] No changes will be made'
            Write-Host " Team exists:        $($null -ne $team)"
            Write-Host " Project exists:     $($null -ne $project)"
            Write-Host " Environment exists: $environmentExists"
            Write-Host " Backend exists:     $($null -ne $stored)"
            Write-Host " State address:      $($expected.address)"

            return
        }

        if (
        -not $PSCmdlet.ShouldProcess(
                "$TeamSlug/$Provider/$Environment",
                'Reconcile Lynx backend and Vault credentials'
        )
        ) {
            return
        }

        # ---------------------------------------------
        # Create missing team
        # ---------------------------------------------

        if ($null -eq $team) {
            Write-Host "[INFO] Creating Lynx team: $TeamSlug"

            $response = Invoke-PlatformApi `
                -Method POST `
                -Uri "$apiUrl/team" `
                -Headers $headers `
                -Body @{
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

        Write-Host "[OK] Lynx team ready: $TeamSlug"

        # ---------------------------------------------
        # Create missing project
        # ---------------------------------------------

        if ($null -eq $project) {
            Write-Host "[INFO] Creating Lynx project: $Provider"

            $response = Invoke-PlatformApi `
                -Method POST `
                -Uri "$apiUrl/project" `
                -Headers $headers `
                -Body @{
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

        $projectId = [Uri]::EscapeDataString(
                [string]$project['id']
        )

        Write-Host "[OK] Lynx project ready: $Provider"
        Write-Host "     Project ID: $projectId"

        # ---------------------------------------------
        # Create or reuse Vault backend credentials
        # ---------------------------------------------

        if ($null -eq $stored) {
            Write-Host '[INFO] Creating Vault backend credentials'

            $username = "bk-$Provider-$Environment"
            $password = New-SecurePassword

            $backendData = @{
                username = $username
                password = $password
            }

            foreach ($field in $expected.Keys) {
                $backendData[$field] = $expected[$field]
            }

            New-VaultKvSecret `
                -Session $Session `
                -Namespace $namespace `
                -MountPath 'kv' `
                -Path 'backend' `
                -Data $backendData `
                -Confirm:$false
        }
        else {
            Write-Host '[INFO] Reusing existing backend credentials'

            $backendData = @{}

            foreach ($field in $stored.Data.Keys) {
                $backendData[$field] = $stored.Data[$field]
            }

            $changed = $false

            foreach ($field in @(
                'environment'
                'lock_method'
                'unlock_method'
            )) {
                if (-not $backendData.ContainsKey($field)) {
                    $backendData[$field] = $expected[$field]
                    $changed = $true
                }
            }

            if ($changed) {
                Set-VaultKvSecret `
                    -Session $Session `
                    -Namespace $namespace `
                    -MountPath 'kv' `
                    -Path 'backend' `
                    -Data $backendData `
                    -Cas $stored.Version `
                    -Confirm:$false
            }
        }

        # Read back the persisted credentials before calling Lynx.

        $stored = Get-VaultKvSecret `
            -Session $Session `
            -Namespace $namespace `
            -MountPath 'kv' `
            -Path 'backend'

        Assert-VaultKvFields `
            -Data $stored.Data `
            -Fields @('username', 'password', 'address')

        if (
        [string]$stored.Data['username'] -cne $username -or
                [string]$stored.Data['password'] -cne $password
        ) {
            throw 'Vault backend credentials changed during provisioning.'
        }

        Write-Host '[OK] Vault backend credentials verified'

        # ---------------------------------------------
        # Create missing Lynx environment
        # ---------------------------------------------

        if (-not $environmentExists) {
            $environmentName = if ($Environment -eq 'dev') {
                'Development'
            }
            else {
                'Production'
            }

            New-LynxEnvironment `
                -ApiUrl $apiUrl `
                -Headers $headers `
                -ProjectId $projectId `
                -EnvironmentName $environmentName `
                -EnvironmentSlug $Environment `
                -Username $username `
                -Password $password
        }
        else {
            Write-Host "[OK] Existing Lynx environment: $Environment"
        }

        # ---------------------------------------------
        # Verify environment exists
        # ---------------------------------------------

        $verifiedEnvironments = @(
        Get-LynxResourceCollection `
                -ApiUrl $apiUrl `
                -Headers $headers `
                -Path "project/$projectId/environment" `
                -Property 'environments' |
                Where-Object {
                    $_['slug'] -ceq $Environment
                }
        )

        if ($verifiedEnvironments.Count -ne 1) {
            throw 'Unable to verify the Lynx environment after provisioning.'
        }

        Write-Host "[OK] Lynx environment verified: $Provider/$Environment"

        # ---------------------------------------------
        # Verify backend authentication and locking
        # ---------------------------------------------

        Test-OnboardingLynxLock `
            -BackendBase $backendBase `
            -Username $username `
            -Password $password

        Write-Host ''
        Write-Host '========================================'
        Write-Host ' Lynx backend successfully provisioned'
        Write-Host '========================================'
        Write-Host " Team:        $TeamSlug"
        Write-Host " Project:     $Provider"
        Write-Host " Environment: $Environment"
        Write-Host " State URL:   $($expected.address)"
        Write-Host '========================================'
    }
    finally {
        $headers.Clear()

        if ($null -ne $backendData) {
            $backendData.Clear()
        }

        $password = $null
        $apiSecret = $null
        $stored = $null
    }
}