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
$commitHashPattern = '^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$'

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

$gitCommandName = if ($IsWindows) { 'git.exe' } else { 'git' }
$gitCommand = Get-Command $gitCommandName -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1

if (-not $gitCommand) {
    throw 'Git is required.'
}

$gitExecutable = $gitCommand.Source

function Get-ConfigurationCommit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$RepositoryPath
    )

    # Use the resolved executable, not a shell alias or PowerShell function.
    # Capture stdout only and keep each non-empty line separate.
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $gitExecutable
    $startInfo.WorkingDirectory = $RepositoryPath
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.CreateNoWindow = $true
    foreach ($argument in @('--no-pager', 'rev-parse', '--verify', 'HEAD^{commit}')) {
        $startInfo.ArgumentList.Add($argument)
    }

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo

    try {
        if (-not $process.Start()) {
            throw 'Failed to start Git.'
        }

        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $stdout = $stdoutTask.GetAwaiter().GetResult()
        $null = $stderrTask.GetAwaiter().GetResult()

        if ($process.ExitCode -ne 0) {
            throw "Git could not resolve HEAD to a commit (exit code $($process.ExitCode))."
        }

        $lines = @(
        $stdout -split '\r?\n' |
                ForEach-Object { $_.Trim() } |
                Where-Object { $_.Length -gt 0 }
        )

        $hashes = @(
        $lines |
                Where-Object { $_ -cmatch $commitHashPattern } |
                ForEach-Object { $_.ToLowerInvariant() } |
                Select-Object -Unique
        )

        if ($hashes.Count -ne 1) {
            $lengths = @($lines | ForEach-Object { $_.Length }) -join ', '
            throw (
            "Git did not return exactly one unique full 40- or 64-character hexadecimal commit hash. " +
                    "Non-empty stdout lines: $($lines.Count); line lengths: [$lengths]."
            )
        }

        return $hashes[0]
    }
    finally {
        $process.Dispose()
    }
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

if ($Commit) {
    $Commit = $Commit.Trim()

    if ($Commit -cnotmatch $commitHashPattern) {
        throw 'Configuration commit must be a full 40- or 64-character hexadecimal Git object ID.'
    }

    $Commit = $Commit.ToLowerInvariant()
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

    & $gitExecutable clone --branch $Branch --single-branch --no-tags -- $Repository $destination

    if ($LASTEXITCODE -ne 0) {
        throw 'Configuration clone failed.'
    }

    # Resolve HEAD even for a pinned checkout to confirm the repository's
    # object ID length before passing the requested commit to Git.
    $clonedCommit = Get-ConfigurationCommit -RepositoryPath $destination

    if ([string]::IsNullOrWhiteSpace($Commit)) {
        $Commit = $clonedCommit
    }
    elseif ($Commit.Length -ne $clonedCommit.Length) {
        throw "Recorded configuration commit length does not match the cloned repository's object ID length ($($clonedCommit.Length))."
    }

    if ($Commit -cnotmatch $commitHashPattern) {
        throw 'Invalid resolved configuration commit.'
    }

    & $gitExecutable -C $destination merge-base --is-ancestor $Commit "origin/$Branch"

    if ($LASTEXITCODE -ne 0) {
        throw 'Selected configuration commit is not an ancestor of origin/main.'
    }

    & $gitExecutable -C $destination checkout --detach $Commit

    if ($LASTEXITCODE -ne 0) {
        throw 'Configuration checkout failed.'
    }

    $actualCommit = Get-ConfigurationCommit -RepositoryPath $destination

    if ($actualCommit -cne $Commit) {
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
