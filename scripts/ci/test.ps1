#requires -Version 7.4

[CmdletBinding()]
param(
    [string]$RepositoryRoot = (
Join-Path $PSScriptRoot '../..'
),

    [ValidateRange(0, 100)]
    [int]$MinimumCoverage = 80
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Resolve repository paths.

$RepositoryRoot = (
Resolve-Path -LiteralPath $RepositoryRoot
).Path

$testsPath = Join-Path $RepositoryRoot 'tests'
$scriptsPath = Join-Path $RepositoryRoot 'scripts'
$reportsPath = Join-Path $RepositoryRoot 'reports/pester'

# Validate required directories.

foreach ($path in @($testsPath, $scriptsPath)) {
    if (-not (Test-Path -LiteralPath $path -PathType Container)) {
        throw "Required directory not found: $path"
    }
}

# Discover the latest installed Pester 6 version.

$pesterModule = Get-Module -Name Pester -ListAvailable |
        Where-Object {
            $_.Version.Major -eq 6
        } |
        Sort-Object Version -Descending |
        Select-Object -First 1

if (-not $pesterModule) {
    throw 'Pester 6.x is required but is not installed.'
}

# Remove previously loaded Pester modules.

Get-Module -Name Pester |
        Remove-Module -Force -ErrorAction Stop

# Import the selected Pester version.

Import-Module `
    -Name $pesterModule.Path `
    -Force `
    -ErrorAction Stop

$loadedPester = Get-Module -Name Pester

if ($loadedPester.Version.Major -ne 6) {
    throw 'Failed to load Pester 6.'
}

Write-Host "PowerShell version: $($PSVersionTable.PSVersion)"
Write-Host "Pester version: $($loadedPester.Version)"
Write-Host "Minimum coverage: $MinimumCoverage%"

# Create report directory.

New-Item `
    -Path $reportsPath `
    -ItemType Directory `
    -Force |
        Out-Null

# Configure Pester.

$config = New-PesterConfiguration

# Test execution.

$config.Run.Path = $testsPath
$config.Run.PassThru = $true
$config.Run.Exit = $false

# Console output.

$config.Output.Verbosity = 'Detailed'

# Exclude live infrastructure tests.

$config.Filter.ExcludeTag = @(
    'Integration'
    'Live'
    'Destructive'
)

# NUnit XML test reporting.

$config.TestResult.Enabled = $true
$config.TestResult.OutputFormat = 'NUnitXml'
$config.TestResult.OutputPath = Join-Path `
    $reportsPath 'results.xml'

# Code coverage reporting.

$config.CodeCoverage.Enabled = $true
$config.CodeCoverage.Path = $scriptsPath
$config.CodeCoverage.CoveragePercentTarget = $MinimumCoverage
$config.CodeCoverage.OutputFormat = 'JaCoCo'
$config.CodeCoverage.OutputPath = Join-Path `
    $reportsPath 'coverage.xml'

# Execute Pester.

Write-Host ''
Write-Host 'Starting Pester tests...'
Write-Host ''

$result = Invoke-Pester -Configuration $config

# Validate test results.

if ($null -eq $result) {
    throw 'Pester did not return test results.'
}

if ($result.TotalCount -eq 0) {
    throw 'No Pester tests were discovered.'
}

# Display test summary.

Write-Host ''
Write-Host '========================================'
Write-Host ' Pester Test Summary'
Write-Host '========================================'
Write-Host "Pester:       $($loadedPester.Version)"
Write-Host "Total:        $($result.TotalCount)"
Write-Host "Passed:       $($result.PassedCount)"
Write-Host "Failed:       $($result.FailedCount)"
Write-Host "Skipped:      $($result.SkippedCount)"
Write-Host "Not run:      $($result.NotRunCount)"
Write-Host "Result:       $($result.Result)"
Write-Host '========================================'

# Fail if any tests failed.

if ($result.Result -ne 'Passed') {
    throw "Pester tests failed. Result: $($result.Result)"
}

if ($result.PassedCount -eq 0) {
    throw 'No Pester tests passed.'
}

# Validate code coverage.

if ($null -eq $result.CodeCoverage) {
    throw 'Pester did not return code coverage results.'
}

$coverage = [double]$result.CodeCoverage.CoveragePercent
$roundedCoverage = [math]::Round($coverage, 2)

Write-Host ''
Write-Host '========================================'
Write-Host ' Code Coverage Summary'
Write-Host '========================================'
Write-Host "Actual:       $roundedCoverage%"
Write-Host "Required:     $MinimumCoverage%"
Write-Host '========================================'

# Enforce minimum coverage.

if ($coverage -lt $MinimumCoverage) {
    throw (
    "Code coverage $roundedCoverage% is below " +
            "the required $MinimumCoverage%."
    )
}

Write-Host ''
Write-Host 'All Pester quality requirements satisfied.' `
    -ForegroundColor Green

exit 0