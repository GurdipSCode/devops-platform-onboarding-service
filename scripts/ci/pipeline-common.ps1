#requires -Version 7.4

Set-StrictMode -Version Latest

function Assert-OnboardingBuild {
    [CmdletBinding()]
    param()

    if ($env:BUILDKITE -cne 'true') {
        throw 'This operation must run inside a Buildkite build.'
    }

    if ($env:BUILDKITE_BRANCH -cne 'main') {
        throw 'Onboarding is restricted to the main branch.'
    }

    if ($env:BUILDKITE_PULL_REQUEST -cne 'false') {
        throw 'Onboarding is not permitted in pull request builds.'
    }

    if (-not (Get-Command buildkite-agent -CommandType Application -ErrorAction SilentlyContinue)) {
        throw 'The buildkite-agent CLI is required.'
    }
}

function Get-OnboardingMetadata {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Key
    )

    Assert-OnboardingBuild

    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $false

    $agent = Get-Command buildkite-agent -CommandType Application |
            Select-Object -First 1

    $output = @(& $agent.Source meta-data get $Key)
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        throw "Unable to retrieve required Buildkite metadata: $Key (exit code $exitCode)."
    }

    $value = ($output -join [Environment]::NewLine).Trim()

    if ([string]::IsNullOrWhiteSpace($value)) {
        throw "Required Buildkite metadata is empty: $Key"
    }

    return $value
}

function Publish-OnboardingPipeline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Pipeline
    )

    Assert-OnboardingBuild

    $ErrorActionPreference = 'Stop'
    $PSNativeCommandUseErrorActionPreference = $false

    if (-not $Pipeline.Contains('steps') -or $null -eq $Pipeline['steps'] -or @($Pipeline['steps']).Count -eq 0) {
        throw 'The generated onboarding pipeline must contain at least one step.'
    }

    $agent = Get-Command buildkite-agent -CommandType Application |
            Select-Object -First 1

    $json = ConvertTo-Json -InputObject $Pipeline -Depth 30 -WarningAction Stop

    $temporaryPath = Join-Path ([System.IO.Path]::GetTempPath()) (
    'onboarding-pipeline-{0}.json' -f [guid]::NewGuid().ToString('N')
    )

    try {
        [System.IO.File]::WriteAllText(
                $temporaryPath,
                $json,
                [System.Text.UTF8Encoding]::new($false)
        )

        & $agent.Source pipeline upload --no-interpolation $temporaryPath
        $exitCode = $LASTEXITCODE

        if ($exitCode -ne 0) {
            throw "Unable to upload the generated onboarding pipeline (exit code $exitCode)."
        }
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath -PathType Leaf) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
}
