#requires -Version 7.2

Set-StrictMode -Version Latest

function Invoke-JsonRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Uri,

        [Parameter(Mandatory)]
        [string]$Method,

        [Parameter(Mandatory)]
        [hashtable]$Headers,

        $Body = $null,

        [switch]$Allow404
    )

    $arguments = @{
        Uri                = $Uri
        Method             = $Method
        Headers            = $Headers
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

        throw "API request failed: $Method $Uri"
    }
}

function Get-LynxVaultSecret {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Session,

        [Parameter(Mandatory)]
        [string]$Namespace,

        [Parameter(Mandatory)]
        [string]$Path,

        [switch]$Allow404
    )

    Invoke-JsonRequest `
        -Method GET `
        -Uri "$($Session.Address)/v1/kv/data/$Path" `
        -Headers @{
        'X-Vault-Token'     = $Session.Token
        'X-Vault-Namespace' = $Namespace
    } `
        -Allow404:$Allow404
}

function Get-LynxResource {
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

    $offset = 0
    $limit = 100
    $previousPage = $null

    while ($true) {

        $response = Invoke-JsonRequest `
            -Method GET `
            -Uri "$ApiUrl/${Path}?limit=$limit&offset=$offset" `
            -Headers $Headers

        $collection = $response.PSObject.Properties[$Property]

        if (-not $collection) {
            throw "Lynx response has no $Property collection."
        }

        $batch = @(
            foreach ($entry in $collection.Value) {
                $entry
            }
        )

        if ($batch.Count -eq 0) {
            break
        }

        $signature = ConvertTo-Json `
            -InputObject $batch `
            -Depth 20 `
            -Compress

        if ($signature -ceq $previousPage) {
            throw "Lynx returned a repeated page for $Path."
        }

        $previousPage = $signature

        foreach ($entry in $batch) {
            $entry
        }

        $offset += $batch.Count

        $totalCount = $null

        $metadata = $response.PSObject.Properties['metadata']

        if ($metadata -and $metadata.Value) {

            $total = $metadata.Value.PSObject.Properties['totalCount']

            if ($total -and $null -ne $total.Value) {
                $totalCount = [int]$total.Value
            }
        }

        if ($null -ne $totalCount) {
            if ($offset -ge $totalCount) {
                break
            }
        }
        elseif ($batch.Count -lt $limit) {
            break
        }
    }
}

function New-LynxBackendPassword {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        'PSUseShouldProcessForStateChangingFunctions', '',
        Justification = 'Only generates a value in memory; no system state is changed.'
    )]
    param()

    $bytes = [byte[]]::new(36)

    try {
        [Security.Cryptography.RandomNumberGenerator]::Fill(
            $bytes
        )

        return [Convert]::ToBase64String($bytes)
    }
    finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
    }
}

function Assert-LynxSecretField {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [psobject]$Secret,

        [Parameter(Mandatory)]
        [string[]]$Fields,

        [Parameter(Mandatory)]
        [string]$Location
    )

    foreach ($field in $Fields) {

        $property = $Secret.data.data.PSObject.Properties[$field]

        if (
            -not $property -or
            [string]::IsNullOrWhiteSpace(
                [string]$property.Value
            )
        ) {
            throw "Missing field $field in $Location."
        }
    }
}

function Initialize-LynxBackend {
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
        [ValidateNotNullOrEmpty()]
        [string]$TeamName,

        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*$')]
        [string]$TeamSlug,

        [string]$ParentNamespace = 'DevOps/opentofu-services',

        [string]$SourceNamespace = 'DevOps',

        [ValidatePattern('^[a-zA-Z0-9_-]+$')]
        [string]$LynxKeyField = 'key'
    )

    $ErrorActionPreference = 'Stop'

    $ParentNamespace = $ParentNamespace.Trim('/')
    $SourceNamespace = $SourceNamespace.Trim('/')

    $namespace = "$ParentNamespace/$Provider/$Environment"

    $authNamespace = $Session.Namespace.Trim('/')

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

    # Load the retained lock/unlock helper.

    . "$PSScriptRoot/lynx-lock.ps1"

    $lynxHeaders = @{}
    $password = $null
    $backendData = $null
    $stored = $null
    $source = $null

    try {

        # Retrieve central Lynx configuration.

        $config = Get-LynxVaultSecret `
            -Session $Session `
            -Namespace $SourceNamespace `
            -Path 'platform/lynx/config'

        Assert-LynxSecretField `
            -Secret $config `
            -Fields @('api_url', 'backend_url') `
            -Location "$SourceNamespace/kv/platform/lynx/config"

        $apiUrl = (
            [string]$config.data.data.api_url
        ).TrimEnd('/')

        $backendUrl = (
            [string]$config.data.data.backend_url
        ).TrimEnd('/')

        foreach ($url in @($apiUrl, $backendUrl)) {

            $parsedUri = $null

            if (
                -not [Uri]::TryCreate(
                    $url,
                    [UriKind]::Absolute,
                    [ref]$parsedUri
                ) -or
                $parsedUri.Scheme -ne 'https' -or
                -not $parsedUri.Host -or
                $parsedUri.UserInfo -or
                $parsedUri.Query -or
                $parsedUri.Fragment
            ) {
                throw 'Lynx configuration requires valid HTTPS URLs.'
            }
        }

        # Retrieve the Lynx management API key.

        $source = Get-LynxVaultSecret `
            -Session $Session `
            -Namespace $SourceNamespace `
            -Path 'platform/lynx/api-key'

        Assert-LynxSecretField `
            -Secret $source `
            -Fields @($LynxKeyField) `
            -Location "$SourceNamespace/kv/platform/lynx/api-key"

        $lynxHeaders = @{
            'x-api-key' = [string](
                $source.data.data.PSObject.Properties[
                $LynxKeyField
                ].Value
            )
        }

        # Discover the Lynx team.

        $teams = @(
            Get-LynxResource `
                -ApiUrl $apiUrl `
                -Headers $lynxHeaders `
                -Path 'team' `
                -Property 'teams' |
                Where-Object slug -CEQ $TeamSlug
        )

        if ($teams.Count -gt 1) {
            throw "Duplicate Lynx team: $TeamSlug"
        }

        $team = $null

        if ($teams.Count -eq 1) {
            $team = $teams[0]
        }

        # Discover the Lynx project.

        $projects = @(
            Get-LynxResource `
                -ApiUrl $apiUrl `
                -Headers $lynxHeaders `
                -Path 'project' `
                -Property 'projects' |
                Where-Object slug -CEQ $Provider
        )

        if ($projects.Count -gt 1) {
            throw "Duplicate Lynx project: $Provider"
        }

        $project = $null
        $existingEnvironment = @()

        if ($projects.Count -eq 1) {

            $project = $projects[0]

            if (
                -not $team -or
                [string]$project.team.id -cne [string]$team.id
            ) {
                throw "Lynx project $Provider belongs to another team."
            }

            $existingEnvironment = @(
                Get-LynxResource `
                    -ApiUrl $apiUrl `
                    -Headers $lynxHeaders `
                    -Path "project/$($project.id)/environment" `
                    -Property 'environments' |
                    Where-Object slug -CEQ $Environment
            )

            if ($existingEnvironment.Count -gt 1) {
                throw "Duplicate Lynx environment: $Provider/$Environment"
            }
        }

        # Determine the expected backend endpoints.

        $backendBase = (
            "$backendUrl/client/" +
            "$TeamSlug/$Provider/$Environment"
        )

        $vaultHeaders = @{
            'X-Vault-Token'     = $Session.Token
            'X-Vault-Namespace' = $namespace
        }

        $vaultBase = "$($Session.Address)/v1"

        # Inspect existing backend credentials.

        $stored = Get-LynxVaultSecret `
            -Session $Session `
            -Namespace $namespace `
            -Path 'backend' `
            -Allow404

        if ($existingEnvironment.Count -gt 0 -and -not $stored) {
            throw (
                'Lynx environment already exists but its Vault ' +
                'credentials are missing. Recover credentials first.'
            )
        }

        if ($stored) {

            Assert-LynxSecretField `
                -Secret $stored `
                -Fields @(
                'username'
                'password'
                'address'
                'lock_address'
                'unlock_address'
                'project_slug'
                'team_slug'
            ) `
                -Location "$namespace/kv/backend"

            $data = $stored.data.data

            $expected = @{
                project_slug   = $Provider
                team_slug      = $TeamSlug
                address        = "$backendBase/state"
                lock_address   = "$backendBase/lock"
                unlock_address = "$backendBase/unlock"
            }

            foreach ($key in $expected.Keys) {
                if ($data.$key -cne $expected[$key]) {
                    throw "Backend identity or endpoint mismatch: $key"
                }
            }

            $environmentProperty = $data.PSObject.Properties['environment']

            if (
                $environmentProperty -and
                $environmentProperty.Value -cne $Environment
            ) {
                throw 'Stored backend environment does not match.'
            }

            foreach ($key in @('lock_method', 'unlock_method')) {

                $property = $data.PSObject.Properties[$key]

                if ($property -and $property.Value -cne 'POST') {
                    throw "Unexpected backend locking method: $key"
                }
            }
        }
        else {

            # Detect previously deleted backend credentials.

            $metadata = Invoke-JsonRequest `
                -Method GET `
                -Uri "$vaultBase/kv/metadata/backend" `
                -Headers $vaultHeaders `
                -Allow404

            if ($metadata) {
                throw (
                    'Deleted backend credentials exist in Vault. ' +
                    'Recover them before continuing.'
                )
            }
        }

        # No persistent writes occur before approval.

        if (-not $PSCmdlet.ShouldProcess(
                "$TeamSlug/$Provider/$Environment",
                'Reconcile Lynx backend and Vault credentials'
            )) {
            return
        }

        # Create the Lynx team if required.

        if (-not $team) {

            $team = Invoke-JsonRequest `
                -Method POST `
                -Uri "$apiUrl/team" `
                -Headers $lynxHeaders `
                -Body @{
                name        = $TeamName
                slug        = $TeamSlug
                description = "OpenTofu state owner: $TeamName"
                members     = @()
            }

            Write-Host "Created Lynx team: $TeamSlug"
        }

        # Create the Lynx project if required.

        if (-not $project) {

            $project = Invoke-JsonRequest `
                -Method POST `
                -Uri "$apiUrl/project" `
                -Headers $lynxHeaders `
                -Body @{
                name        = $Provider
                slug        = $Provider
                description = "OpenTofu state for $Provider"
                team_id     = $team.id
            }

            Write-Host "Created Lynx project: $Provider"
        }

        # Reuse existing credentials where available.

        if ($stored) {

            $username = [string]$stored.data.data.username
            $password = [string]$stored.data.data.password

            # Reconcile missing legacy metadata using CAS.

            $backendData = @{}

            foreach ($property in $stored.data.data.PSObject.Properties) {
                $backendData[$property.Name] = $property.Value
            }

            $changed = $false

            $additionalFields = @{
                lock_method   = 'POST'
                unlock_method = 'POST'
                environment   = $Environment
            }

            foreach ($key in $additionalFields.Keys) {

                if (-not $backendData.ContainsKey($key)) {
                    $backendData[$key] = $additionalFields[$key]
                    $changed = $true
                }
            }

            if ($changed) {

                Invoke-JsonRequest `
                    -Method POST `
                    -Uri "$vaultBase/kv/data/backend" `
                    -Headers $vaultHeaders `
                    -Body @{
                    options = @{
                        cas = $stored.data.metadata.version
                    }
                    data    = $backendData
                } | Out-Null

                Write-Host 'Reconciled legacy backend metadata.'
            }
        }
        else {

            # Generate unique backend credentials.

            $username = "bk-$Provider-$Environment"
            $password = New-LynxBackendPassword

            $backendData = @{
                username       = $username
                password       = $password
                address        = "$backendBase/state"
                lock_address   = "$backendBase/lock"
                unlock_address = "$backendBase/unlock"
                lock_method    = 'POST'
                unlock_method  = 'POST'
                project_slug   = $Provider
                team_slug      = $TeamSlug
                environment    = $Environment
            }

            # Persist credentials before creating the Lynx
            # environment so retries can recover safely.

            Invoke-JsonRequest `
                -Method POST `
                -Uri "$vaultBase/kv/data/backend" `
                -Headers $vaultHeaders `
                -Body @{
                options = @{
                    cas = 0
                }
                data    = $backendData
            } | Out-Null

            Write-Host "Created backend credentials in $namespace."
        }

        # Create the Lynx environment if required.

        if ($existingEnvironment.Count -eq 0) {

            $environmentName = if ($Environment -eq 'dev') {
                'Development'
            }
            else {
                'Production'
            }

            Invoke-JsonRequest `
                -Method POST `
                -Uri "$apiUrl/project/$($project.id)/environment" `
                -Headers $lynxHeaders `
                -Body @{
                name     = $environmentName
                slug     = $Environment
                username = $username
                secret   = $password
            } | Out-Null

            Write-Host "Created Lynx environment: $Environment"
        }

        # Verify backend authentication and locking.

        Test-LynxBackendLock `
            -BackendBase $backendBase `
            -Username $username `
            -Password $password

        Write-Host "Lynx backend verified: $Provider/$Environment"
        Write-Host "Vault location: $namespace/kv/backend"
    }
    finally {

        $lynxHeaders.Clear()

        if ($backendData) {
            $backendData.Clear()
        }

        $password = $null
        $stored = $null
        $source = $null
        $data = $null
    }
}
