#requires -Version 7.2

Set-StrictMode -Version Latest

function Test-LynxBackendLock {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$BackendBase,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Username,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [SecureString]$Password,

        [ValidateRange(5, 120)]
        [int]$TimeoutSec = 30
    )

    $ErrorActionPreference = 'Stop'

    $BackendBase = $BackendBase.TrimEnd('/')

    # Validate the backend URL.

    $parsedUri = $null

    if (
        -not [Uri]::TryCreate(
            $BackendBase,
            [UriKind]::Absolute,
            [ref]$parsedUri
        ) -or
        $parsedUri.Scheme -ne 'https' -or
        $parsedUri.UserInfo -or
        $parsedUri.Query -or
        $parsedUri.Fragment
    ) {
        throw 'Lynx backend must use a valid HTTPS URL.'
    }

    $lockUri = "$BackendBase/lock"
    $unlockUri = "$BackendBase/unlock"

    if (-not $PSCmdlet.ShouldProcess(
            $BackendBase,
            'Verify Lynx backend locking and unlocking'
        )) {
        return
    }

    # Prepare HTTP Basic authentication.

    $credentialBytes = [Text.Encoding]::UTF8.GetBytes(
        "${Username}:${Password}"
    )

    try {
        $encodedCredential = [Convert]::ToBase64String(
            $credentialBytes
        )
    }
    finally {
        [Array]::Clear(
            $credentialBytes,
            0,
            $credentialBytes.Length
        )
    }

    $headers = @{
        Authorization = "Basic $encodedCredential"
        Accept        = 'application/json'
    }

    # Generate a unique OpenTofu-compatible lock.

    $lockId = [Guid]::NewGuid().ToString()

    $lockInfo = @{
        ID        = $lockId
        Operation = 'OperationTypePlan'
        Info      = 'Platform onboarding backend verification'
        Who       = 'platform-onboarding-service'
        Version   = '1.0.0'
        Created   = [DateTime]::UtcNow.ToString('o')
        Path      = "$BackendBase/state"
    }

    $lockBody = $lockInfo |
        ConvertTo-Json -Depth 10 -Compress

    $lockAcquired = $false

    try {

        # Acquire the backend lock.

        try {
            $response = Invoke-WebRequest `
                -Method POST `
                -Uri $lockUri `
                -Headers $headers `
                -ContentType 'application/json' `
                -Body $lockBody `
                -TimeoutSec $TimeoutSec `
                -MaximumRedirection 0 `
                -SkipHttpErrorCheck `
                -ErrorAction Stop
        }
        catch {
            throw (
                'Unable to confirm Lynx lock acquisition. ' +
                "Inspect backend lock ID $lockId before retrying."
            )
        }

        $statusCode = [int]$response.StatusCode

        switch ($statusCode) {

            200 {
                $lockAcquired = $true
            }

            401 {
                throw 'Lynx backend authentication failed.'
            }

            403 {
                throw 'Lynx backend access denied.'
            }

            409 {
                throw 'Lynx backend is already locked.'
            }

            423 {
                throw 'Lynx backend is already locked.'
            }

            default {
                throw (
                    "Unexpected Lynx lock response: HTTP $statusCode. " +
                    "Inspect backend lock ID $lockId before retrying."
                )
            }
        }

        Write-Host 'Lynx backend authentication verified.'
        Write-Host 'Lynx backend lock acquired successfully.'

    }
    finally {

        try {

            # Only release a lock acquired by this script.

            if ($lockAcquired) {

                try {
                    $response = Invoke-WebRequest `
                        -Method POST `
                        -Uri $unlockUri `
                        -Headers $headers `
                        -ContentType 'application/json' `
                        -Body $lockBody `
                        -TimeoutSec $TimeoutSec `
                        -MaximumRedirection 0 `
                        -SkipHttpErrorCheck `
                        -ErrorAction Stop

                    $statusCode = [int]$response.StatusCode

                    if ($statusCode -ne 200) {
                        throw "Unexpected unlock response: HTTP $statusCode"
                    }

                    Write-Host 'Lynx backend lock released successfully.'
                }
                catch {
                    throw (
                        'CRITICAL: Unable to confirm Lynx backend unlock. ' +
                        "Lock ID: $lockId. " +
                        'Manual investigation is required.'
                    )
                }
            }
        }
        finally {

            # Remove local authentication material.

            $headers.Clear()

            $encodedCredential = $null
            $Password = $null
            $lockBody = $null
            $response = $null
        }
    }

    Write-Host 'Lynx backend locking verification completed.'
}
