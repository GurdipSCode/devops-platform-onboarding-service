#requires -Version 7.4
[CmdletBinding()]
param(
    [string]$Repository = 'https://github.com/GurdipSCode/platform-environment-config.git',

    [string]$Branch = 'main',

    [string]$DestinationPath = (Join-Path $PSScriptRoot '../../.runtime/environment-config'),

    [string]$Commit,

    [switch]$RecordCommit,

    [switch]$UseRecordedCommit
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/pipeline-common.ps1"
if ($Repository -cne 'git@github.com:GurdipSCode/platform-environment-config.git' -or $Branch -cne 'main') {
    throw 'Unapproved configuration repository.'
}
if ($RecordCommit -and $UseRecordedCommit) { throw 'Conflicting commit options.' }
if ($RecordCommit -or $UseRecordedCommit) { Assert-OnboardingBuild }
if ($UseRecordedCommit) { $Commit = Get-OnboardingMetadatum -Key environment-config-commit }
if ($Commit -and $Commit -cnotmatch '^[a-f0-9]{40}$') { throw 'Invalid commit.' }
$expected = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../../.runtime/environment-config'))
$destination = [IO.Path]::GetFullPath($DestinationPath)
if ($destination -ne $expected -or (Test-Path -LiteralPath $destination)) {
    throw 'Invalid or existing configuration checkout.'
}
$old = $env:GIT_TERMINAL_PROMPT
try {
    $env:GIT_TERMINAL_PROMPT = '0'
    & git clone --branch main --single-branch --no-tags -- $Repository $destination
    if ($LASTEXITCODE -ne 0) { throw 'Configuration clone failed.' }
    if (-not $Commit) {
        $Commit = (& git -C $destination rev-parse HEAD).Trim()
        if ($LASTEXITCODE -ne 0) { throw 'Cannot resolve configuration commit.' }
    }
    & git -C $destination merge-base --is-ancestor $Commit origin/main
    if ($LASTEXITCODE -ne 0) { throw 'Commit is not on configuration main.' }
    & git -C $destination checkout --detach $Commit
    if ($LASTEXITCODE -ne 0) { throw 'Configuration checkout failed.' }
    if ($RecordCommit) {
        & buildkite-agent meta-data set environment-config-commit $Commit
        if ($LASTEXITCODE -ne 0) { throw 'Cannot record commit.' }
    }
}
finally {
    $env:GIT_TERMINAL_PROMPT = $old
}
