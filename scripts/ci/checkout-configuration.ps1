#requires -Version 7.4

[CmdletBinding()]
param(
    [string]$Repository = (
        'git@github.com:GurdipSCode/platform-environment-config.git'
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

# =========================================================
# Validate execution context
# =========================================================

if ($RecordCommit -and $UseRecordedCommit) {
    throw 'RecordCommit and UseRecordedCommit cannot be combined.'
}

if (
    ($RecordCommit -or $UseRecordedCommit) -and
    $env:BUILDKITE -ne 'true'
) {
    throw 'Buildkite metadata operations require a Buildkite build.'
}

if (
    $Repository -cne
    'git@github.com:GurdipSCode/platform-environment-config.git'
) {
    throw 'Unapproved environment configuration repository.'
}

if ($Branch -cne 'main') {
    throw 'Environment configuration must use the main branch.'
}

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw 'Git is not installed.'
}

# =========================================================
# Resolve checkout directory
# =========================================================

$repositoryRoot = (
    Resolve-Path (Join-Path $PSScriptRoot '../..')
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
    throw 'Configuration checkout must be beneath .runtime.'
}

# =========================================================
# Git execution helper
# =========================================================

function Invoke-ConfigurationGit {

    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Arguments
    )

    $output = & git @Arguments

    if ($LASTEXITCODE -ne 0) {
        throw "Git operation failed with exit code $LASTEXITCODE."
    }

    return $output
}

# =========================================================
# Retrieve approved configuration commit
# =========================================================

if ($UseRecordedCommit) {

    if (-not (
        Get-Command buildkite-agent -ErrorAction SilentlyContinue
    )) {
        throw 'Buildkite agent CLI is not available.'
    }

    $recordedCommit = & buildkite-agent meta-data get `
        'environment-config-commit'

    if ($LASTEXITCODE -ne 0) {
        throw 'Unable to retrieve the recorded configuration commit.'
    }

    $Commit = ($recordedCommit -join '').Trim()
}

if (
    -not [string]::IsNullOrWhiteSpace($Commit) -and
    $Commit -notmatch '^[a-fA-F0-9]{40}$'
) {
    throw 'Invalid environment configuration commit SHA.'
}

# =========================================================
# Prepare runtime directory
# =========================================================

New-Item `
    -Path $runtimeRoot `
    -ItemType Directory `
    -Force |
    Out-Null

if (Test-Path -LiteralPath $DestinationPath) {

    throw (
        'Configuration checkout directory already exists. ' +
        'Use a clean Buildkite workspace or remove the old checkout.'
    )
}

# =========================================================
# Clone configuration repository
# =========================================================

Write-Host 'Checking out platform-environment-config.'

$originalGitPrompt = $env:GIT_TERMINAL_PROMPT

try {

    $env:GIT_TERMINAL_PROMPT = '0'

    Invoke-ConfigurationGit -Arguments @(
        'clone'
        '--branch'
        $Branch
        '--single-branch'
        '--no-tags'
        '--'
        $Repository
        $DestinationPath
    ) | Out-Null

    # =====================================================
    # Resolve or validate configuration commit
    # =====================================================

    if ([string]::IsNullOrWhiteSpace($Commit)) {

        $Commit = (
            Invoke-ConfigurationGit -Arguments @(
                '-C'
                $DestinationPath
                'rev-parse'
                'HEAD'
            )
        ).Trim()

    }
    else {

        # Ensure the approved commit belongs to main.

        & git `
            -C $DestinationPath `
            merge-base `
            --is-ancestor `
            $Commit `
            "origin/$Branch"

        if ($LASTEXITCODE -ne 0) {

            throw (
                'The recorded configuration commit is not ' +
                'an ancestor of the approved branch.'
            )
        }
    }

    # =====================================================
    # Checkout immutable configuration commit
    # =====================================================

    Invoke-ConfigurationGit -Arguments @(
        '-C'
        $DestinationPath
        'checkout'
        '--detach'
        $Commit
    ) | Out-Null

    $actualCommit = (
        Invoke-ConfigurationGit -Arguments @(
            '-C'
            $DestinationPath
            'rev-parse'
            'HEAD'
        )
    ).Trim()

    if ($actualCommit -cne $Commit) {
        throw 'Checked-out configuration commit does not match.'
    }

    # =====================================================
    # Validate repository structure
    # =====================================================

    $environmentsPath = Join-Path `
        $DestinationPath `
        'environments'

    if (-not (
        Test-Path -LiteralPath $environmentsPath -PathType Container
    )) {
        throw 'Configuration repository is missing environments/.'
    }

    # =====================================================
    # Record configuration commit in Buildkite
    # =====================================================

    if ($RecordCommit) {

        & buildkite-agent meta-data set `
            'environment-config-commit' `
            $actualCommit

        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to record the configuration commit.'
        }
    }

    # =====================================================
    # Completion
    # =====================================================

    Write-Host ''
    Write-Host 'Configuration checkout completed.'
    Write-Host "Repository: $Repository"
    Write-Host "Branch:     $Branch"
    Write-Host "Commit:     $actualCommit"
    Write-Host "Directory:  $DestinationPath"
    Write-Host ''

}
finally {

    [Environment]::SetEnvironmentVariable(
        'GIT_TERMINAL_PROMPT',
        $originalGitPrompt,
        'Process'
    )
}
