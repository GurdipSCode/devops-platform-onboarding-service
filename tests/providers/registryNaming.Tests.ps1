#requires -Version 7.4
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSUseDeclaredVarsMoreThanAssignments', '',
    Justification = 'Pester shares BeforeEach variables with It blocks.'
)]
param()

BeforeAll {
    . "$PSScriptRoot/../scripts/providers/registry.ps1"
}

Describe 'Repository naming' {

    BeforeEach {

        $definition = @{
            provider      = 'axiom'

            repository    = (
                'git@github.com:GurdipSCode/' +
                'devops-terraform-services-axiom.git'
            )

            environments  = @('dev')

            credentials   = @()

            configuration = @()
        }
    }

    It 'Accepts service naming' {

        {
            Assert-ProviderDefinition `
                -Definition $definition
        } | Should -Not -Throw
    }

    It 'Rejects old naming' {

        $definition.repository = (
            'git@github.com:GurdipSCode/' +
            'terraform-deploy-axiom.git'
        )

        {
            Assert-ProviderDefinition `
                -Definition $definition
        } | Should -Throw
    }

    It 'Rejects protected variables' {

        # Splatted: PSUseCorrectCasing wrongly checks -Name against the enclosing It block.
        $arguments = @{ Name = 'VAULT_TOKEN' }

        {
            Assert-ProviderEnvironmentVariable @arguments
        } | Should -Throw
    }
}
