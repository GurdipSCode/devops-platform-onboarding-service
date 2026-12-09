#requires -Version 7.2

[CmdletBinding()]
param(
    [string]$Path = (Join-Path $PSScriptRoot '../..'),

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
# Resolve repository path
# =========================================================

if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
    throw "Validation directory does not exist: $Path"
}

$rootPath = (
    Resolve-Path -LiteralPath $Path
).Path

Write-Host ''
Write-Host '=============================================='
Write-Host ' PowerShell Syntax Validation'
Write-Host '=============================================='
Write-Host " Root: $rootPath"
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
    throw 'No PowerShell files were found for validation.'
}

Write-Host "Discovered $($files.Count) PowerShell files."
Write-Host ''

# =========================================================
# Initialise validation results
# =========================================================

$passed = 0
$failed = 0
$totalErrors = 0

$validationErrors = [System.Collections.Generic.List[object]]::new()

# =========================================================
# Validate PowerShell syntax
# =========================================================

foreach ($file in $files) {

    $relativePath = [IO.Path]::GetRelativePath(
        $rootPath,
        $file.FullName
    )

    $tokens = $null
    $parseErrors = $null

    try {

        # Parse the file without executing its contents.

        [System.Management.Automation.Language.Parser]::ParseFile(
            $file.FullName,
            [ref]$tokens,
            [ref]$parseErrors
        ) | Out-Null

        if (@($parseErrors).Count -eq 0) {

            $passed++

            Write-Host "[PASS] $relativePath" `
                -ForegroundColor Green

            continue
        }

        $failed++

        Write-Host "[FAIL] $relativePath" `
            -ForegroundColor Red

        foreach ($parseError in $parseErrors) {

            $totalErrors++

            $result = [pscustomobject]@{
                File      = $relativePath
                Line      = $parseError.Extent.StartLineNumber
                Column    = $parseError.Extent.StartColumnNumber
                ErrorId   = $parseError.ErrorId
                Message   = $parseError.Message
            }

            $validationErrors.Add($result)

            Write-Host (
                "       Line $($result.Line), " +
                "Column $($result.Column): " +
                "$($result.Message)"
            ) -ForegroundColor Red
        }
    }
    catch {

        $failed++
        $totalErrors++

        $validationErrors.Add(
            [pscustomobject]@{
                File    = $relativePath
                Line    = 0
                Column  = 0
                ErrorId = 'ParserFailure'
                Message = 'Unable to parse PowerShell file.'
            }
        )

        Write-Host "[FAIL] $relativePath" `
            -ForegroundColor Red

        Write-Host '       Unable to parse PowerShell file.' `
            -ForegroundColor Red
    }
}

# =========================================================
# Display validation summary
# =========================================================

Write-Host ''
Write-Host '=============================================='
Write-Host ' Validation Summary'
Write-Host '=============================================='
Write-Host " Files checked: $($files.Count)"
Write-Host " Passed:        $passed" -ForegroundColor Green
Write-Host " Failed:        $failed"
Write-Host " Syntax errors: $totalErrors"
Write-Host '=============================================='
Write-Host ''

# =========================================================
# Fail CI if syntax errors exist
# =========================================================

if ($failed -gt 0) {

    Write-Host 'PowerShell syntax validation failed.' `
        -ForegroundColor Red

    exit 1
}

Write-Host 'All PowerShell files passed syntax validation.' `
    -ForegroundColor Green

exit 0
