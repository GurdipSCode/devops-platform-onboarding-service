#requires -Version 7.2

[CmdletBinding()]
param(
    [string]$TestsPath = (
        Join-Path $PSScriptRoot '../../tests'
    ),

    [string]$SourcePath = (
        Join-Path $PSScriptRoot '..'
    ),

    [string]$ReportDirectory = (
        Join-Path $PSScriptRoot '../../reports/pester'
    ),

    [ValidateRange(0, 100)]
    [double]$MinimumCoverage = 80,

    [ValidateSet('None', 'Normal', 'Detailed', 'Diagnostic')]
    [string]$Verbosity = 'Detailed',

    [string[]]$ExcludeTags = @(
        'Integration'
        'Live'
        'Destructive'
    ),

    [switch]$SkipCoverage
)

Set-StrictMode -Version Latest

$ErrorActionPreference = 'Stop'

# =========================================================
# Validate Pester dependency
# =========================================================

$minimumPesterVersion = [version]'5.5.0'

$pesterModule = Get-Module `
    -ListAvailable `
    -Name Pester |
    Where-Object {
        $_.Version -ge $minimumPesterVersion -and
        $_.Version.Major -eq 5
    } |
    Sort-Object Version -Descending |
    Select-Object -First 1

if ($null -eq $pesterModule) {
    throw 'Pester 5.5 or later within major version 5 is required.'
}

Import-Module `
    -Name $pesterModule.Path `
    -Force `
    -ErrorAction Stop

# =========================================================
# Validate paths
# =========================================================

if (-not (Test-Path -LiteralPath $TestsPath -PathType Container)) {
    throw "Tests directory does not exist: $TestsPath"
}

if (-not (Test-Path -LiteralPath $SourcePath -PathType Container)) {
    throw "Source directory does not exist: $SourcePath"
}

$TestsPath = (
    Resolve-Path -LiteralPath $TestsPath
).Path

$SourcePath = (
    Resolve-Path -LiteralPath $SourcePath
).Path

$ReportDirectory = [IO.Path]::GetFullPath(
    $ReportDirectory
)

New-Item `
    -Path $ReportDirectory `
    -ItemType Directory `
    -Force | Out-Null

# =========================================================
# Configure report paths
# =========================================================

$testReportPath = Join-Path `
    $ReportDirectory `
    'test-results.xml'

$coverageReportPath = Join-Path `
    $ReportDirectory `
    'coverage.xml'

$summaryReportPath = Join-Path `
    $ReportDirectory `
    'summary.json'

# Remove stale reports from previous executions.

foreach ($report in @(
        $testReportPath
        $coverageReportPath
        $summaryReportPath
    )) {

    if (Test-Path -LiteralPath $report) {
        Remove-Item -LiteralPath $report -Force
    }
}

# =========================================================
# Discover Pester tests
# =========================================================

$testFiles = @(
    Get-ChildItem `
        -LiteralPath $TestsPath `
        -Recurse `
        -File `
        -Filter '*.Tests.ps1' |
        Sort-Object FullName
)

if ($testFiles.Count -eq 0) {
    throw 'No Pester test files were discovered.'
}

# =========================================================
# Discover source files for coverage
# =========================================================

$sourceFiles = @(
    Get-ChildItem `
        -LiteralPath $SourcePath `
        -Recurse `
        -File |
        Where-Object {

            if ($_.Extension -notin @('.ps1', '.psm1')) {
                return $false
            }

            if ($_.Name -like '*.Tests.ps1') {
                return $false
            }

            $relativePath = [IO.Path]::GetRelativePath(
                $SourcePath,
                $_.FullName
            )

            $segments = $relativePath -split '[\\/]'

            # Exclude CI execution wrappers from
            # onboarding business logic coverage.

            if ($segments -contains 'ci') {
                return $false
            }

            return $true
        } |
        Sort-Object FullName
)

if (-not $SkipCoverage -and $sourceFiles.Count -eq 0) {
    throw 'No source files were discovered for code coverage.'
}

# =========================================================
# Display execution context
# =========================================================

Write-Host ''
Write-Host '=============================================='
Write-Host ' Platform Onboarding - Pester Tests'
Write-Host '=============================================='
Write-Host " Pester version:  $($pesterModule.Version)"
Write-Host " Tests directory: $TestsPath"
Write-Host " Source directory: $SourcePath"
Write-Host " Test files:      $($testFiles.Count)"
Write-Host " Source files:    $($sourceFiles.Count)"
Write-Host " Coverage target: $MinimumCoverage%"
Write-Host " Excluded tags:   $($ExcludeTags -join ', ')"
Write-Host '=============================================='
Write-Host ''

# =========================================================
# Configure Pester
# =========================================================

$configuration = New-PesterConfiguration

# Test execution

$configuration.Run.Path = @(
    $testFiles.FullName
)

$configuration.Run.PassThru = $true

$configuration.Run.Exit = $false

$configuration.Run.Throw = $false

# Test filtering

$configuration.Filter.ExcludeTag = $ExcludeTags

# Console output

$configuration.Output.Verbosity = $Verbosity

$configuration.Output.CIFormat = 'None'

# NUnit test report

$configuration.TestResult.Enabled = $true

$configuration.TestResult.OutputFormat = 'NUnitXml'

$configuration.TestResult.OutputPath = $testReportPath

$configuration.TestResult.OutputEncoding = 'UTF8'

$configuration.TestResult.TestSuiteName = (
    'Platform Onboarding Service'
)

# =========================================================
# Configure code coverage
# =========================================================

if (-not $SkipCoverage) {

    $configuration.CodeCoverage.Enabled = $true

    $configuration.CodeCoverage.Path = @(
        $sourceFiles.FullName
    )

    $configuration.CodeCoverage.CoveragePercentTarget = (
        $MinimumCoverage
    )

    $configuration.CodeCoverage.OutputFormat = 'JaCoCo'

    $configuration.CodeCoverage.OutputPath = (
        $coverageReportPath
    )

    $configuration.CodeCoverage.OutputEncoding = 'UTF8'

    $configuration.CodeCoverage.ExcludeTests = $true
}
else {

    $configuration.CodeCoverage.Enabled = $false

    Write-Warning 'Code coverage has been disabled.'
}

# =========================================================
# Execute Pester
# =========================================================

Write-Host 'Executing Pester tests.'
Write-Host ''

$stopwatch = [Diagnostics.Stopwatch]::StartNew()

try {

    $result = Invoke-Pester `
        -Configuration $configuration

}
finally {

    $stopwatch.Stop()
}

if ($null -eq $result) {
    throw 'Pester returned no test results.'
}

# =========================================================
# Evaluate test results
# =========================================================

$totalTests = [int]$result.TotalCount

$passedTests = [int]$result.PassedCount

$failedTests = [int]$result.FailedCount

$skippedTests = [int]$result.SkippedCount

$notRunTests = [int]$result.NotRunCount

$failedBlocks = [int]$result.FailedBlocksCount

$failedContainers = [int]$result.FailedContainersCount

$executedTests = $passedTests + $failedTests

$testsPassed = (
    $executedTests -gt 0 -and
    $failedTests -eq 0 -and
    $failedBlocks -eq 0 -and
    $failedContainers -eq 0 -and
    [string]$result.Result -eq 'Passed'
)

# =========================================================
# Evaluate code coverage
# =========================================================

$coveragePercent = $null

$commandsAnalyzed = 0

$commandsExecuted = 0

$commandsMissed = 0

$coveragePassed = $true

if (-not $SkipCoverage) {

    if ($null -eq $result.CodeCoverage) {

        $coveragePassed = $false

        Write-Warning 'Pester returned no code coverage results.'

    }
    else {

        $coverage = $result.CodeCoverage

        $coveragePercent = [double]$coverage.CoveragePercent

        $commandsAnalyzed = [int]$coverage.CommandsAnalyzedCount

        $commandsExecuted = [int]$coverage.CommandsExecutedCount

        $commandsMissed = [int]$coverage.CommandsMissedCount

        $coveragePassed = (
            $commandsAnalyzed -gt 0 -and
            $coveragePercent -ge $MinimumCoverage
        )
    }
}

# =========================================================
# Determine overall quality gate result
# =========================================================

$qualityGatePassed = (
    $testsPassed -and
    $coveragePassed
)

# =========================================================
# Generate JSON summary
# =========================================================

$summary = [ordered]@{

    generatedAt     = [DateTimeOffset]::UtcNow.ToString('o')

    pesterVersion   = $pesterModule.Version.ToString()

    durationSeconds = [Math]::Round(
        $stopwatch.Elapsed.TotalSeconds,
        2
    )

    result          = if ($qualityGatePassed) {
        'Passed'
    }
    else {
        'Failed'
    }

    tests           = [ordered]@{
        files            = $testFiles.Count
        total            = $totalTests
        executed         = $executedTests
        passed           = $passedTests
        failed           = $failedTests
        skipped          = $skippedTests
        notRun           = $notRunTests
        failedBlocks     = $failedBlocks
        failedContainers = $failedContainers
        qualityGate      = $testsPassed
    }

    coverage        = [ordered]@{
        enabled          = -not $SkipCoverage
        minimumPercent   = $MinimumCoverage
        actualPercent    = $coveragePercent
        commandsAnalyzed = $commandsAnalyzed
        commandsExecuted = $commandsExecuted
        commandsMissed   = $commandsMissed
        qualityGate      = $coveragePassed
    }

    excludedTags    = $ExcludeTags
}

$summary |
    ConvertTo-Json -Depth 10 |
    Set-Content `
        -LiteralPath $summaryReportPath `
        -Encoding utf8

# =========================================================
# Display test summary
# =========================================================

Write-Host ''
Write-Host '=============================================='
Write-Host ' Pester Test Summary'
Write-Host '=============================================='
Write-Host " Total tests:       $totalTests"
Write-Host " Executed:          $executedTests"
Write-Host " Passed:            $passedTests"
Write-Host " Failed:            $failedTests"
Write-Host " Skipped:           $skippedTests"
Write-Host " Not run:           $notRunTests"
Write-Host " Failed blocks:     $failedBlocks"
Write-Host " Failed containers: $failedContainers"
Write-Host " Duration:          $($summary.durationSeconds)s"
Write-Host '=============================================='

# =========================================================
# Display coverage summary
# =========================================================

if (-not $SkipCoverage) {

    Write-Host ''
    Write-Host '=============================================='
    Write-Host ' Code Coverage Summary'
    Write-Host '=============================================='
    Write-Host " Target:            $MinimumCoverage%"
    Write-Host " Actual:            $coveragePercent%"
    Write-Host " Commands analyzed: $commandsAnalyzed"
    Write-Host " Commands executed: $commandsExecuted"
    Write-Host " Commands missed:   $commandsMissed"
    Write-Host '=============================================='
}

Write-Host ''
Write-Host "Reports: $ReportDirectory"
Write-Host ''

# =========================================================
# Enforce quality gates
# =========================================================

if (-not $testsPassed) {

    Write-Host 'Pester test quality gate failed.' `
        -ForegroundColor Red
}

if (-not $coveragePassed) {

    Write-Host 'Code coverage quality gate failed.' `
        -ForegroundColor Red
}

if (-not $qualityGatePassed) {
    exit 1
}

Write-Host 'All Pester quality gates passed.' `
    -ForegroundColor Green

exit 0
