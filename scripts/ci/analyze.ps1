#requires -Version 7.2

[CmdletBinding()]
param(
    [string]$Path = (Join-Path $PSScriptRoot '../..'),

    [string]$SettingsPath = (
        Join-Path $PSScriptRoot '../../config/PSScriptAnalyzerSettings.psd1'
    ),

    [string]$ReportPath = (
        Join-Path $PSScriptRoot '../../reports/psscriptanalyzer/results.json'
    ),

    [ValidateSet('Error', 'Warning', 'Information')]
    [string[]]$FailOnSeverity = @(
        'Error'
        'Warning'
    ),

    [string[]]$ExcludeDirectories = @(
        '.git'
        '.terraform'
        '.tofu'
        '.venv'
        'node_modules'
        'vendor'
        'reports'
        'artifacts'
        'coverage'
    )
)

Set-StrictMode -Version Latest

$ErrorActionPreference = 'Stop'

# =========================================================
# Validate dependencies
# =========================================================

if (-not (Get-Module -ListAvailable -Name PSScriptAnalyzer)) {
    throw (
        'PSScriptAnalyzer is not installed. ' +
        'Install it on the Buildkite agent before running analysis.'
    )
}

Import-Module PSScriptAnalyzer -ErrorAction Stop

$analyzerVersion = (
    Get-Module PSScriptAnalyzer
).Version

# =========================================================
# Validate paths
# =========================================================

if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
    throw "Analysis directory does not exist: $Path"
}

if (-not (Test-Path -LiteralPath $SettingsPath -PathType Leaf)) {
    throw "PSScriptAnalyzer settings file not found: $SettingsPath"
}

$rootPath = (
    Resolve-Path -LiteralPath $Path
).Path

$SettingsPath = (
    Resolve-Path -LiteralPath $SettingsPath
).Path

$ReportPath = [IO.Path]::GetFullPath($ReportPath)

$reportDirectory = Split-Path `
    -Path $ReportPath `
    -Parent

New-Item `
    -Path $reportDirectory `
    -ItemType Directory `
    -Force | Out-Null

# =========================================================
# Display execution context
# =========================================================

Write-Host ''
Write-Host '=============================================='
Write-Host ' PowerShell Static Analysis'
Write-Host '=============================================='
Write-Host " Root:     $rootPath"
Write-Host " Version:  $analyzerVersion"
Write-Host " Settings: $SettingsPath"
Write-Host " Fail on:  $($FailOnSeverity -join ', ')"
Write-Host '=============================================='
Write-Host ''

# =========================================================
# Discover PowerShell files
# =========================================================

$extensions = @(
    '.ps1'
    '.psm1'
    '.psd1'
)

$files = @(
    Get-ChildItem `
        -LiteralPath $rootPath `
        -Recurse `
        -File `
        -Force |
        Where-Object {

            if ($_.Extension -notin $extensions) {
                return $false
            }

            $relativePath = [IO.Path]::GetRelativePath(
                $rootPath,
                $_.FullName
            )

            $segments = $relativePath -split '[\\/]'

            foreach ($segment in $segments) {

                if ($segment -in $ExcludeDirectories) {
                    return $false
                }
            }

            return $true
        } |
        Sort-Object FullName
)

if ($files.Count -eq 0) {
    throw 'No PowerShell files were found for analysis.'
}

Write-Host "Discovered $($files.Count) PowerShell files."
Write-Host ''

# =========================================================
# Initialise analysis results
# =========================================================

$findings = [System.Collections.Generic.List[object]]::new()

$passed = 0
$failed = 0
$analysisFailures = 0

# =========================================================
# Analyse PowerShell files
# =========================================================

foreach ($file in $files) {

    $relativePath = [IO.Path]::GetRelativePath(
        $rootPath,
        $file.FullName
    )

    try {

        $results = @(
            Invoke-ScriptAnalyzer `
                -Path $file.FullName `
                -Settings $SettingsPath `
                -ErrorAction Stop
        )

    }
    catch {

        $analysisFailures++
        $failed++

        $findings.Add(
            [pscustomobject]@{
                File     = $relativePath
                Line     = 0
                Column   = 0
                Severity = 'Error'
                Rule     = 'AnalyzerExecutionFailure'
                Message  = 'PSScriptAnalyzer failed to analyse the file.'
            }
        )

        Write-Host "[FAIL] $relativePath" `
            -ForegroundColor Red

        continue
    }

    if ($results.Count -eq 0) {

        $passed++

        Write-Host "[PASS] $relativePath" `
            -ForegroundColor Green

        continue
    }

    $blockingResults = @(
        $results |
            Where-Object {
                [string]$_.Severity -in $FailOnSeverity
            }
    )

    if ($blockingResults.Count -gt 0) {

        $failed++

        Write-Host "[FAIL] $relativePath" `
            -ForegroundColor Red

    }
    else {

        $passed++

        Write-Host "[INFO] $relativePath" `
            -ForegroundColor Cyan
    }

    foreach ($result in $results) {

        $severity = [string]$result.Severity

        $finding = [pscustomobject]@{
            File     = $relativePath
            Line     = $result.Line
            Column   = $result.Column
            Severity = $severity
            Rule     = $result.RuleName
            Message  = $result.Message
        }

        $findings.Add($finding)

        $colour = switch ($severity) {
            'Error' { 'Red' }
            'Warning' { 'Yellow' }
            'Information' { 'Cyan' }
            default { 'White' }
        }

        Write-Host (
            "       [$severity] " +
            "Line $($finding.Line): " +
            "$($finding.Rule)"
        ) -ForegroundColor $colour

        Write-Host "       $($finding.Message)"
    }
}

# =========================================================
# Calculate summary
# =========================================================

$errorCount = @(
    $findings |
        Where-Object { $_.Severity -eq 'Error' }
).Count

$warningCount = @(
    $findings |
        Where-Object { $_.Severity -eq 'Warning' }
).Count

$informationCount = @(
    $findings |
        Where-Object { $_.Severity -eq 'Information' }
).Count

$blockingCount = @(
    $findings |
        Where-Object {
            $_.Severity -in $FailOnSeverity -or
            $_.Rule -eq 'AnalyzerExecutionFailure'
        }
).Count

# =========================================================
# Generate JSON report
# =========================================================

$report = [ordered]@{

    generatedAt     = (
        [DateTimeOffset]::UtcNow.ToString('o')
    )

    analyzerVersion = $analyzerVersion.ToString()

    summary         = [ordered]@{
        filesChecked     = $files.Count
        filesPassed      = $passed
        filesFailed      = $failed
        errors           = $errorCount
        warnings         = $warningCount
        information      = $informationCount
        blockingFindings = $blockingCount
        analysisFailures = $analysisFailures
    }

    failOnSeverity  = $FailOnSeverity

    findings        = @($findings.ToArray())
}

$report |
    ConvertTo-Json -Depth 10 |
    Set-Content `
        -LiteralPath $ReportPath `
        -Encoding utf8

# =========================================================
# Display summary
# =========================================================

Write-Host ''
Write-Host '=============================================='
Write-Host ' Static Analysis Summary'
Write-Host '=============================================='
Write-Host " Files checked:     $($files.Count)"
Write-Host " Passed:            $passed"
Write-Host " Failed:            $failed"
Write-Host " Errors:            $errorCount"
Write-Host " Warnings:          $warningCount"
Write-Host " Information:       $informationCount"
Write-Host " Blocking findings: $blockingCount"
Write-Host " Analysis failures: $analysisFailures"
Write-Host " Report:            $ReportPath"
Write-Host '=============================================='
Write-Host ''

# =========================================================
# Enforce quality gate
# =========================================================

if ($blockingCount -gt 0 -or $analysisFailures -gt 0) {

    Write-Host 'PowerShell static analysis failed.' `
        -ForegroundColor Red

    exit 1
}

Write-Host 'PowerShell static analysis passed.' `
    -ForegroundColor Green

exit 0
