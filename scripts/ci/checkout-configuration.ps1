#requires -Version 7.4

[CmdletBinding()]
param(
    [string]$Repository = (
'$Repository = https://github.com/GurdipSCode/platform-buildkite-environment.git'
),

    [string]$Branch = 'main',

    [string]$DestinationPath = (
Join-Path $PSScriptRoot '../../.runtime/environment-config'
),

    [string]$Commit,

    [switch]$RecordCommit,

    [switch]$UseRecordedCommit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Approved configuration repository.

$approvedRepository = (
'https://github.com/GurdipSCode/platform-environment-config.git'
)

if ($Repository -cne $approvedRepository) {
    throw "Unapproved configuration repository. Expected: $approvedRepository"
}

if ($Branch -cne 'main') {
    throw 'Only the main configuration branch is permitted.'
}

if ($RecordCommit -and $UseRecordedCommit) {
    throw 'RecordCommit and UseRecordedCommit cannot be used together.'
}

if ($UseRecordedCommit -and $Commit) {
    throw 'Commit and UseRecordedCommit cannot be used together.'
}

# Validate required tooling.

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Git is not installed or is not available on PATH.'
}

if ($RecordCommit -or $UseRecordedCommit) {

    if ($env:BUILDKITE -ne 'true') {
        throw 'Commit metadata requires a Buildkite build.'
    }

    if (
    -not (
    Get-Command buildkite-agent `
                -ErrorAction SilentlyContinue
    )
    ) {
        throw 'Buildkite agent CLI was not found.'
    }
}

# Retrieve the previously recorded configuration commit.

if ($UseRecordedCommit) {

    $metadata = @(
        & buildkite-agent meta-data get environment-config-commit
    )

    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to retrieve configuration commit metadata.'
    }

    if ($metadata.Count -ne 1) {
        throw 'Invalid configuration commit metadata.'
    }

    $Commit = ([string]$metadata[0]).Trim()
}

if ($Commit -and $Commit -cnotmatch '^[a-fA-F0-9]{40}$') {
    throw 'Configuration commit must be a valid Git SHA.'
}

# Resolve repository and destination paths.

$repositoryRoot = (
Resolve-Path -LiteralPath (
Join-Path $PSScriptRoot '../..'
)
).Path

$runtimeRoot = [IO.Path]::GetFullPath(
        (Join-Path $repositoryRoot '.runtime')
)

$DestinationPath = [IO.Path]::GetFullPath(
        $DestinationPath
)

$relativePath = [IO.Path]::GetRelativePath(
        $runtimeRoot,
        $DestinationPath
)

if (
$relativePath -eq '.' -or
        $relativePath -eq '..' -or
        $relativePath -match '^\.\.[\\/]' -or
        [IO.Path]::IsPathRooted($relativePath)
) {
    throw 'Configuration checkout must be inside .runtime.'
}

# Prevent accidental overwriting of an existing checkout.

if (Test-Path -LiteralPath $DestinationPath) {
    throw (
    "Configuration checkout already exists: " +
            $DestinationPath
    )
}

$parentDirectory = Split-Path `
    -Path $DestinationPath `
    -Parent

New-Item `
    -Path $parentDirectory `
    -ItemType Directory `
    -Force |
        Out-Null

# Prevent interactive Git authentication prompts in CI.

$previousGitPrompt = $env:GIT_TERMINAL_PROMPT
$env:GIT_TERMINAL_PROMPT = '0'

try {

    Write-Host "Configuration repository: $Repository"
    Write-Host "Configuration branch: $Branch"
    Write-Host "Destination: $DestinationPath"

    # Clone configuration repository using HTTPS.

    & git clone `
        --branch $Branch `
        --single-branch `
        --no-tags `
        -- `
        $Repository `
        $DestinationPath

    if ($LASTEXITCODE -ne 0) {
        throw 'Configuration clone failed.'
    }

    # Resolve the configuration commit if none was supplied.

    if (-not $Commit) {

        $Commit = (
        & git -C $DestinationPath rev-parse HEAD
        )

        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to resolve configuration commit.'
        }

        $Commit = ([string]$Commit).Trim()
    }

    if ($Commit -cnotmatch '^[a-fA-F0-9]{40}$') {
        throw 'Invalid resolved configuration commit.'
    }

    # Ensure the requested commit belongs to main.

    & git -C $DestinationPath `
        merge-base `
        --is-ancestor `
        $Commit `
        "origin/$Branch"

    if ($LASTEXITCODE -ne 0) {
        throw 'Configuration commit does not belong to main.'
    }

    # Checkout the exact configuration commit.

    & git -C $DestinationPath `
        checkout `
        --detach `
        $Commit

    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to checkout the configuration commit.'
    }

    # Verify the checked-out commit.

    $actualCommit = (
    & git -C $DestinationPath rev-parse HEAD
    )

    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to verify configuration commit.'
    }

    $actualCommit = ([string]$actualCommit).Trim()

    if ($actualCommit -ine $Commit) {
        throw 'Configuration commit verification failed.'
    }

    # Validate the expected repository structure.

    $requiredDirectories = @(
        'providers'
        'environments'
        'schemas'
    )

    foreach ($directory in $requiredDirectories) {

        $path = Join-Path $DestinationPath $directory

        if (
        -not (
        Test-Path `
                    -LiteralPath $path `
                    -PathType Container
        )
        ) {
            throw "Missing configuration directory: $directory"
        }
    }

    $requiredFiles = @(
        'schemas/provider.schema.json'
        'schemas/environment.schema.json'
    )

    foreach ($file in $requiredFiles) {

        $path = Join-Path $DestinationPath $file

        if (
        -not (
        Test-Path `
                    -LiteralPath $path `
                    -PathType Leaf
        )
        ) {
            throw "Missing configuration file: $file"
        }
    }

    # Record the commit for subsequent Buildkite stages.

    if ($RecordCommit) {

        & buildkite-agent meta-data set `
            environment-config-commit `
            $actualCommit

        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to record configuration commit.'
        }
    }

    Write-Host ''
    Write-Host 'Configuration checkout completed successfully.'
    Write-Host "Repository: $Repository"
    Write-Host "Commit: $actualCommit"
    Write-Host "Path: $DestinationPath"
}
finally {

    $env:GIT_TERMINAL_PROMPT = $previousGitPrompt
}