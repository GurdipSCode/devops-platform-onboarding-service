#requires -Version 7.4

function Assert-ProviderEnvironmentVariable {
    param(
        [string]$Name
    )

    $allowed = (
        '^(TF_VAR_[a-zA-Z0-9_]+|' +
        'OCTOPUS_[A-Z0-9_]+|' +
        'NETBOX_[A-Z0-9_]+|' +
        'NETLIFY_[A-Z0-9_]+|' +
        'GITHUB_[A-Z0-9_]+|' +
        'ARM_[A-Z0-9_]+|' +
        'MONDOO_[A-Z0-9_]+|' +
        'PROXMOX_VE_[A-Z0-9_]+)$'
    )

    if ($Name -cnotmatch $allowed) {
        throw 'Unapproved environment variable.'
    }
}

function Assert-ProviderDefinition {
    param(
        [System.Collections.IDictionary]$Definition
    )

    $provider = $Definition.provider

    $expectedRepository = (
        'git@github.com:GurdipSCode/' +
        "devops-terraform-services-$provider.git"
    )

    if ($provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$' -or
        $Definition.repository -cne $expectedRepository) {
        throw 'Invalid provider or repository.'
    }

    if (@($Definition.environments).Count -eq 0) {
        throw 'No environments.'
    }

    foreach ($envName in $Definition.environments) {
        if ($envName -cnotin @('dev', 'prd')) {
            throw 'Invalid environment.'
        }
    }

    $names = @{}

    foreach ($section in @('credentials', 'configuration')) {

        $fields = @{}

        foreach ($mapping in $Definition[$section]) {

            Assert-ProviderEnvironmentVariable `
                -Name $mapping.environmentVariable

            if ($mapping.field -cnotmatch '^[a-zA-Z][a-zA-Z0-9_]*$' -or
                $fields.ContainsKey($mapping.field) -or
                $names.ContainsKey($mapping.environmentVariable)) {
                throw 'Invalid or duplicate mapping.'
            }

            $fields[$mapping.field] = $true
            $names[$mapping.environmentVariable] = $true
        }
    }
}

function Get-ProviderDefinition {
    param(
        [string]$ConfigurationRoot,
        [string]$Provider
    )

    if ($Provider -cnotmatch '^[a-z][a-z0-9-]{0,62}$') {
        throw 'Invalid provider.'
    }

    $definitionPath = Join-Path $ConfigurationRoot "providers/$Provider.json"

    $raw = Get-Content `
        -LiteralPath $definitionPath `
        -Raw

    $schema = Join-Path `
        -Path $ConfigurationRoot `
        -ChildPath 'schemas/provider.schema.json'

    if (-not (Test-Json -Json $raw -SchemaFile $schema)) {
        throw 'Invalid provider schema.'
    }

    $definition = ConvertFrom-Json `
        -InputObject $raw `
        -AsHashtable

    if ($definition.provider -cne $Provider) {
        throw 'Provider filename mismatch.'
    }

    Assert-ProviderDefinition -Definition $definition

    $definition
}

function Get-ProviderDefinitionList {
    param(
        [string]$ConfigurationRoot
    )

    $files = Get-ChildItem `
        -LiteralPath (Join-Path $ConfigurationRoot 'providers') `
        -Filter '*.json' `
        -File |
        Sort-Object -Property Name

    foreach ($file in $files) {
        Get-ProviderDefinition `
            -ConfigurationRoot $ConfigurationRoot `
            -Provider $file.BaseName
    }
}

function Get-ProviderEnvironmentList {
    param(
        [string]$ConfigurationRoot,
        [string]$Provider
    )

    $definition = Get-ProviderDefinition `
        -ConfigurationRoot $ConfigurationRoot `
        -Provider $Provider

    foreach ($environment in $definition.environments) {

        $path = Join-Path `
            -Path $ConfigurationRoot `
            -ChildPath "environments/$Provider/$environment.json"

        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw 'Missing environment configuration.'
        }

        $environment
    }
}
