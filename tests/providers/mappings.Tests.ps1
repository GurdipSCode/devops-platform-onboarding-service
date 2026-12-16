#requires -Version 7.4
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    'PSUseDeclaredVarsMoreThanAssignments', '',
    Justification = 'Pester shares BeforeEach variables with It blocks.'
)]
param()

BeforeAll {
    . "$PSScriptRoot/../../scripts/common.ps1"
    . "$PSScriptRoot/../../scripts/provider/registry.ps1"
    . "$PSScriptRoot/../../scripts/vault/mappings.ps1"
}

Describe 'Initialize-VaultProviderMappings' {

    BeforeEach {

        $session = @{
            Address   = 'http://vaultdev.gssira.com:8200'
            Namespace = 'DevOps'
            Token     = 'test-token'
        }

        $namespace = 'DevOps/opentofu-services/axiom/dev'

        $definition = @{
            provider      = 'axiom'
            displayName   = 'Axiom'
            repository    = 'git@github.com:GurdipSCode/terraform-deploy-axiom.git'
            environments  = @('dev', 'prd')

            credentials   = @(
                @{
                    field               = 'api_token'
                    environmentVariable = 'TF_VAR_axiom_api_token'
                    required            = $true
                }
            )

            configuration = @()
        }

        Mock Assert-VaultNamespace {}

        Mock Invoke-VaultApi {
            return $null
        }
    }

    It 'Creates provider mappings when they do not exist' {

        Initialize-VaultProviderMappings `
            -Session $session `
            -Namespace $namespace `
            -Definition $definition

        Should -Invoke Invoke-VaultApi `
            -Times 1 `
            -Exactly `
            -ParameterFilter {
            $Method -eq 'POST' -and
            $Path -eq 'kv/data/mappings' -and
            $Body.options.cas -eq 0 -and
            $Body.data.provider -eq 'axiom'
        }
    }

    It 'Does not write mappings when WhatIf is supplied' {

        Initialize-VaultProviderMappings `
            -Session $session `
            -Namespace $namespace `
            -Definition $definition `
            -WhatIf

        Should -Invoke Invoke-VaultApi `
            -Times 0 `
            -Exactly `
            -ParameterFilter {
            $Method -eq 'POST'
        }
    }

    It 'Rejects protected environment variables' {

        $definition.credentials[0].environmentVariable = 'PATH'

        {
            Initialize-VaultProviderMappings `
                -Session $session `
                -Namespace $namespace `
                -Definition $definition
        } | Should -Throw

        Should -Invoke Invoke-VaultApi `
            -Times 0 `
            -Exactly `
            -ParameterFilter {
            $Method -eq 'POST'
        }
    }

    It 'Rejects a namespace belonging to another provider' {

        {
            Initialize-VaultProviderMappings `
                -Session $session `
                -Namespace 'DevOps/opentofu-services/github/dev' `
                -Definition $definition
        } | Should -Throw
    }

    It 'Updates existing mappings using the current version' {

        Mock Invoke-VaultApi {
            return @{
                data = @{
                    metadata = @{
                        version = 3
                    }

                    data     = @{
                        schema_version = 1
                        provider       = 'axiom'
                        configuration  = @()
                        credentials    = @()
                    }
                }
            }
        } -ParameterFilter {
            $Method -eq 'GET'
        }

        Initialize-VaultProviderMappings `
            -Session $session `
            -Namespace $namespace `
            -Definition $definition

        Should -Invoke Invoke-VaultApi `
            -Times 1 `
            -Exactly `
            -ParameterFilter {
            $Method -eq 'POST' -and
            $Body.options.cas -eq 3
        }
    }

    It 'Does not rewrite unchanged mappings' {

        Mock Invoke-VaultApi {
            return @{
                data = @{
                    metadata = @{
                        version = 3
                    }

                    data     = @{
                        schema_version = 1
                        provider       = 'axiom'
                        configuration  = @()

                        credentials    = @(
                            @{
                                field               = 'api_token'
                                environmentVariable = 'TF_VAR_axiom_api_token'
                                required            = $true
                            }
                        )
                    }
                }
            }
        } -ParameterFilter {
            $Method -eq 'GET'
        }

        Initialize-VaultProviderMappings `
            -Session $session `
            -Namespace $namespace `
            -Definition $definition

        Should -Invoke Invoke-VaultApi `
            -Times 0 `
            -Exactly `
            -ParameterFilter {
            $Method -eq 'POST'
        }
    }
}