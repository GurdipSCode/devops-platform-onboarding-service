#requires -Version 7.4

function Assert-OnboardingBuild {
    [CmdletBinding()]
    param()

    if ($env:BUILDKITE -ne 'true') {
        throw 'This operation requires Buildkite.'
    }

    if ($env:BUILDKITE_BRANCH -cne 'main') {
        throw 'Onboarding is only permitted from main.'
    }

    if ($env:BUILDKITE_PULL_REQUEST -ne 'false') {
        throw 'Onboarding is not permitted from pull requests.'
    }

    if (-not (Get-Command buildkite-agent -ErrorAction SilentlyContinue)) {
        throw 'Buildkite agent CLI was not found.'
    }
}

function Get-OnboardingMetadatum {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Key
    )

    $result = @( & buildkite-agent meta-data get $Key )

    if ($LASTEXITCODE -ne 0) {
        throw "Unable to retrieve Buildkite metadata: $Key"
    }

    if ($result.Count -ne 1) {
        throw "Invalid Buildkite metadata: $Key"
    }

    $value = ([string]$result[0]).Trim()

    if ([string]::IsNullOrWhiteSpace($value)) {
        throw "Empty Buildkite metadata: $Key"
    }

    if ($value -match '[\r\n]') {
        throw "Multiline Buildkite metadata is not permitted: $Key"
    }

    return $value
}

function Publish-OnboardingPipeline {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$Pipeline
    )

    $path = Join-Path ([System.IO.Path]::GetTempPath()) `
        "onboarding-$([guid]::NewGuid()).json"

    try {
        $json = ConvertTo-Json -InputObject $Pipeline -Depth 30

        Set-Content `
            -LiteralPath $path `
            -Value $json `
            -Encoding utf8NoBOM

        & buildkite-agent pipeline upload --no-interpolation $path

        if ($LASTEXITCODE -ne 0) {
            throw 'Buildkite pipeline upload failed.'
        }
    }
    finally {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Force
        }
    }
}