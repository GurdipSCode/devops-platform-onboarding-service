#requires -Version 7.4

[CmdletBinding()]
param(
    [string]$Repository = 'https://github.com/GurdipSCode/platform-buildkite-environment.git',

    [string]$Branch = 'main',

    [string]$DestinationPath = (Join-Path $PSScriptRoot '../../.runtime/environment-config'),

    [string]$Commit,

    [switch]$RecordCommit,

    [switch]$UseRecordedCommit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$approvedRepository = 'https://github.com/GurdipSCode/platform-buildkite-environment.git'

if ($Repository -cne $approvedRepository) {
    throw "Unapproved configuration repository. Expected: $approvedRepository"
}

if ($Branch -cne 'main') {
    throw 'Only the main branch of the configuration repository is approved.'
}

if ($RecordCommit -and $UseRecordedCommit) {
    throw 'RecordCommit and UseRecordedCommit cannot be used together.'
}

if ($UseRecordedCommit -and $PSBoundParameters.ContainsKey('Commit')) {
    throw 'Commit and UseRecordedCommit cannot be used together.'
}

if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
    throw 'Git is required.'
}

if ($RecordCommit -or $UseRecordedCommit) {
    if (-not (Get-Command buildkite-agent -CommandType Application -ErrorAction SilentlyContinue)) {
        throw 'The Buildkite agent CLI is required.'
    }

    . "$PSScriptRoot/pipeline-common.ps1"
    Assert-OnboardingBuild
}

if ($UseRecordedCommit) {
    $Commit = [string](Get-OnboardingMetadata -Key 'environment-config-commit')

    if ([string]::IsNullOrWhiteSpace($Commit)) {
        throw 'No configuration commit was recorded for this build.'
    }

    $Commit = $Commit.Trim()
}

if ($Commit -and $Commit -cnotmatch '^[a-f0-9]{40}$') {
    throw 'Configuration commit must be a full 40-character lowercase Git SHA.'
}

$expectedDestination = [IO.Path]::GetFullPath(
        (Join-Path $PSScriptRoot '../../.runtime/environment-config')
)

$destination = [IO.Path]::GetFullPath($DestinationPath)

$pathComparison = if ($IsWindows) {
    [StringComparison]::OrdinalIgnoreCase
} else {
    [StringComparison]::Ordinal
}

if (-not [string]::Equals($destination, $expectedDestination, $pathComparison)) {
    throw "Invalid configuration checkout path. Expected: $expectedDestination"
}

if (Test-Path -LiteralPath $destination) {
    throw "Configuration checkout already exists: $destination"
}

$runtimeDirectory = Split-Path -Parent $destination

if (-not (Test-Path -LiteralPath $runtimeDirectory -PathType Container)) {
    New-Item -ItemType Directory -Path $runtimeDirectory -Force | Out-Null
}

$oldTerminalPrompt = [Environment]::GetEnvironmentVariable('GIT_TERMINAL_PROMPT', 'Process')

try {
    $env:GIT_TERMINAL_PROMPT = '0'

    Write-Host 'Cloning central platform environment configuration...'

    & git clone --branch $Branch --single-branch --no-tags -- $Repository $destination

    if ($LASTEXITCODE -ne 0) {
        throw 'Configuration clone failed.'
    }

    if ([string]::IsNullOrWhiteSpace($Commit)) {
        $resolvedCommit = & git -C $destination rev-parse HEAD

        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to resolve the configuration commit.'
        }

        $Commit = ([string]$resolvedCommit).Trim()
    }

    if ($Commit -cnotmatch '^[a-f0-9]{40}$') {
        throw 'Invalid resolved configuration commit.'
    }

    & git -C $destination merge-base --is-ancestor $Commit "origin/$Branch"

    if ($LASTEXITCODE -ne 0) {
        throw 'Selected configuration commit is not an ancestor of origin/main.'
    }

    & git -C $destination checkout --detach $Commit

    if ($LASTEXITCODE -ne 0) {
        throw 'Configuration checkout failed.'
    }

    $actualCommit = & git -C $destination rev-parse HEAD

    if ($LASTEXITCODE -ne 0 -or ([string]$actualCommit).Trim() -cne $Commit) {
        throw 'Configuration checkout commit does not match the requested commit.'
    }

    foreach ($directory in @('providers', 'environments', 'schemas')) {
        $requiredPath = Join-Path $destination $directory

        if (-not (Test-Path -LiteralPath $requiredPath -PathType Container)) {
            throw "Configuration repository is missing directory: $directory"
        }
    }

    foreach ($schema in @('provider.schema.json', 'environment.schema.json')) {
        $schemaPath = Join-Path $destination "schemas/$schema"

        if (-not (Test-Path -LiteralPath $schemaPath -PathType Leaf)) {
            throw "Configuration repository is missing schema: $schema"
        }
    }

    if ($RecordCommit) {
        & buildkite-agent meta-data set environment-config-commit $Commit

        if ($LASTEXITCODE -ne 0) {
            throw 'Unable to record the configuration commit in Buildkite metadata.'
        }
    }

    Write-Host "Configuration checkout completed at commit: $Commit"
}
finally {
    [Environment]::SetEnvironmentVariable(
            'GIT_TERMINAL_PROMPT',
            $oldTerminalPrompt,
            'Process'
    )
}
