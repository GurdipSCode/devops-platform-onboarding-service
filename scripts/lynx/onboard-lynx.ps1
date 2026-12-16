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