#requires -Version 7.4

BeforeAll {
    . "$PSScriptRoot/../scripts/vault/provider-readiness.ps1"

    $session = [pscustomobject]@{
        Address = 'https://vault.example.invalid'
        Namespace = 'DevOps'
        Token = 'test-session'
    }
}

Describe 'Provider-driven required credentials' {
    It 'selects required fields without hardcoding provider names' {
        $definition = @{
            credentials = @(
                @{ field = 'client_id'; required = $true }
                @{ field = 'client_secret'; required = $true }
                @{ field = 'optional_token'; required = $false }
            )
        }

        $fields = @(Get-RequiredProviderCredentialFields -Definition $definition)
        $fields.Count | Should -Be 2
        $fields[0] | Should -BeExactly 'client_id'
        $fields[1] | Should -BeExactly 'client_secret'
    }

    It 'allows providers with no required fields' {
        @(Get-RequiredProviderCredentialFields -Definition @{ credentials = @() }).Count |
            Should -Be 0
    }

    It 'treats malformed required flags as an error' {
        {
            Get-RequiredProviderCredentialFields -Definition @{
                credentials = @(@{ field = 'api_token'; required = 'true' })
            }
        } | Should -Throw
    }

    It 'rejects duplicate field definitions' {
        {
            Get-RequiredProviderCredentialFields -Definition @{
                credentials = @(
                    @{ field = 'api_token'; required = $true }
                    @{ field = 'API_TOKEN'; required = $false }
                )
            }
        } | Should -Throw
    }
}

Describe 'Provider credential completeness' {
    It 'accepts populated string credentials' {
        $missing = @(Get-MissingProviderCredentialFields `
            -RequiredFields @('client_id', 'client_secret') `
            -Data @{ client_id = 'example-id'; client_secret = 'example-value' })
        $missing.Count | Should -Be 0
    }

    It 'rejects absent, whitespace, null and non-string fields' {
        $missing = @(Get-MissingProviderCredentialFields `
            -RequiredFields @('absent', 'blank', 'null_field', 'wrong_type', 'valid') `
            -Data @{ blank = ' '; null_field = $null; wrong_type = 27; valid = 'example' })
        $missing.Count | Should -Be 4
        $missing | Should -Contain 'absent'
        $missing | Should -Contain 'blank'
        $missing | Should -Contain 'null_field'
        $missing | Should -Contain 'wrong_type'
        $missing | Should -Not -Contain 'valid'
    }

    It 'requires exact key casing' {
        @(Get-MissingProviderCredentialFields -RequiredFields @('api_token') `
            -Data @{ API_TOKEN = 'example' }) | Should -BeExactly 'api_token'
    }
}

Describe 'Vault provider readiness' {
    It 'does not contact Vault when no credentials are required' {
        Mock Invoke-WebRequest { throw 'Unexpected network call' }
        $result = Get-VaultProviderCredentialStatus -Session $session `
            -Provider 'axiom' -Environment 'prd' -RequiredFields @()
        $result.Ready | Should -BeTrue
        Should -Invoke Invoke-WebRequest -Times 0 -Exactly
    }

    It 'returns missing field names for a missing secret' {
        Mock Invoke-WebRequest { [pscustomobject]@{ StatusCode = 404; Content = '' } }
        $result = Get-VaultProviderCredentialStatus -Session $session `
            -Provider 'axiom' -Environment 'prd' -RequiredFields @('api_token')
        $result.Ready | Should -BeFalse
        $result.Missing | Should -Contain 'api_token'
    }

    It 'fails closed on forbidden Vault access' {
        Mock Invoke-WebRequest { [pscustomobject]@{ StatusCode = 403; Content = '' } }
        {
            Get-VaultProviderCredentialStatus -Session $session `
                -Provider 'axiom' -Environment 'prd' -RequiredFields @('api_token')
        } | Should -Throw '*HTTP 403*'
    }

    It 'never returns provider credential values' {
        Mock Invoke-WebRequest {
            if ($Headers['X-Vault-Namespace'] -ne 'DevOps/opentofu-services/axiom/prd') {
                throw 'Unexpected namespace'
            }
            [pscustomobject]@{
                StatusCode = 200
                Content = '{"data":{"metadata":{"version":1},"data":{"api_token":"example-value-that-must-not-be-output"}}}'
            }
        }

        $result = Get-VaultProviderCredentialStatus -Session $session `
            -Provider 'axiom' -Environment 'prd' -RequiredFields @('api_token')

        $result.Ready | Should -BeTrue
        $result.Missing.Count | Should -Be 0
        ($result | ConvertTo-Json -Compress) | Should -Not -Match 'example-value-that-must-not-be-output'
        Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter {
            $Uri -eq 'https://vault.example.invalid/v1/kv/data/providers/axiom'
        }
    }

    It 'fails closed on malformed response' {
        Mock Invoke-WebRequest {
            [pscustomobject]@{ StatusCode = 200; Content = '{"unexpected":true}' }
        }
        {
            Get-VaultProviderCredentialStatus -Session $session `
                -Provider 'axiom' -Environment 'prd' -RequiredFields @('api_token')
        } | Should -Throw '*unexpected KV v2 response*'
    }
}
