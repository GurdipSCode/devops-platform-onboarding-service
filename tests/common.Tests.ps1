#requires -Version 7.4
#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {

    $scriptPath = Join-Path `
        $PSScriptRoot `
        '../scripts/common.ps1'

    . $scriptPath

    $script:TestSession = [PSCustomObject]@{
        Address   = 'https://vault.example.com'
        Namespace = 'DevOps'
        Token     = 'unit-test-token'
    }

    $script:TestNamespace = (
        'DevOps/opentofu-services/octopus/prd'
    )
}

# =========================================================
# Vault namespace validation
# =========================================================

Describe 'Assert-VaultNamespace' -Tag 'Unit', 'Vault' {

    It 'Allows the authenticated namespace' {

        {
            Assert-VaultNamespace `
                -Session $script:TestSession `
                -Namespace 'DevOps'

        } | Should -Not -Throw
    }

    It 'Allows a child namespace' {

        {
            Assert-VaultNamespace `
                -Session $script:TestSession `
                -Namespace $script:TestNamespace

        } | Should -Not -Throw
    }

    It 'Rejects an unrelated namespace' {

        {
            Assert-VaultNamespace `
                -Session $script:TestSession `
                -Namespace 'Finance/Production'

        } | Should -Throw
    }

    It 'Rejects a namespace with a misleading prefix' {

        {
            Assert-VaultNamespace `
                -Session $script:TestSession `
                -Namespace 'DevOpsOther/opentofu-services'

        } | Should -Throw
    }

    It 'Rejects namespace traversal' {

        {
            Assert-VaultNamespace `
                -Session $script:TestSession `
                -Namespace 'DevOps/../Finance'

        } | Should -Throw
    }

    It 'Rejects an empty namespace' {

        {
            Assert-VaultNamespace `
                -Session $script:TestSession `
                -Namespace ''

        } | Should -Throw
    }
}

# =========================================================
# HTTPS endpoint validation
# =========================================================

Describe 'Assert-HttpsUri' -Tag 'Unit', 'Security' {

    It 'Accepts a valid HTTPS endpoint' {

        {
            Assert-HttpsUri `
                -Uri 'https://vault.example.com'

        } | Should -Not -Throw
    }

    It 'Accepts HTTPS with a custom port' {

        {
            Assert-HttpsUri `
                -Uri 'https://vault.example.com:8200'

        } | Should -Not -Throw
    }

    It 'Rejects insecure or invalid URI <Uri>' -ForEach @(
        @{ Uri = 'http://vault.example.com' }
        @{ Uri = 'ftp://vault.example.com' }
        @{ Uri = 'file:///etc/passwd' }
        @{ Uri = 'not-a-url' }
        @{ Uri = '/relative/path' }
        @{ Uri = '' }
    ) {

        {
            Assert-HttpsUri -Uri $Uri

        } | Should -Throw
    }

    It 'Rejects embedded authentication credentials' {

        {
            Assert-HttpsUri `
                -Uri 'https://user:password@vault.example.com'

        } | Should -Throw
    }
}

# =========================================================
# Service naming conventions
# =========================================================

Describe 'Get-ServiceNaming' -Tag 'Unit', 'Configuration' {

    BeforeAll {

        $script:Naming = Get-ServiceNaming `
            -Provider 'octopus' `
            -Environment 'prd'
    }

    It 'Returns the correct provider' {

        $script:Naming.Provider |
            Should -BeExactly 'octopus'
    }

    It 'Returns the correct environment' {

        $script:Naming.Environment |
            Should -BeExactly 'prd'
    }

    It 'Generates the expected Vault namespace' {

        $script:Naming.Namespace |
            Should -BeExactly (
                'DevOps/opentofu-services/octopus/prd'
            )
    }

    It 'Uses the standard KV mount' {

        $script:Naming.MountPath |
            Should -BeExactly 'kv'
    }

    It 'Uses the standard configuration path' {

        $script:Naming.ConfigurationPath |
            Should -BeExactly 'config'
    }

    It 'Uses the standard backend path' {

        $script:Naming.BackendPath |
            Should -BeExactly 'backend'
    }

    It 'Generates the provider secret path' {

        $script:Naming.ProviderSecretPath |
            Should -BeExactly 'providers/octopus'
    }

    It 'Generates the deployment policy name' {

        $script:Naming.DeploymentPolicy |
            Should -BeExactly 'opentofu-deployment'
    }

    It 'Generates the configuration policy name' {

        $script:Naming.ConfigurationPolicy |
            Should -BeExactly 'configuration-sync'
    }

    It 'Generates the deployment AppRole name' {

        $script:Naming.DeploymentRole |
            Should -BeExactly 'buildkite-deployment'
    }

    It 'Generates the configuration AppRole name' {

        $script:Naming.ConfigurationRole |
            Should -BeExactly 'configuration-sync'
    }

    It 'Generates the correct Buildkite pipeline slug' {

        $script:Naming.PipelineSlug |
            Should -BeExactly 'terraform-deploy-octopus-prd'
    }

    It 'Generates the correct Role ID secret name' {

        $script:Naming.RoleIdKey |
            Should -BeExactly (
                'devops_terraform_services_octopus_prd_roleid'
            )
    }

    It 'Generates the correct SecretID secret name' {

        $script:Naming.SecretIdKey |
            Should -BeExactly (
                'devops_terraform_services_octopus_prd_secretid'
            )
    }

    It 'Uses different credentials for dev and prd' {

        $development = Get-ServiceNaming `
            -Provider 'octopus' `
            -Environment 'dev'

        $development.RoleIdKey |
            Should -Not -Be $script:Naming.RoleIdKey

        $development.SecretIdKey |
            Should -Not -Be $script:Naming.SecretIdKey
    }

    It 'Uses different namespaces for dev and prd' {

        $development = Get-ServiceNaming `
            -Provider 'octopus' `
            -Environment 'dev'

        $development.Namespace |
            Should -BeExactly (
                'DevOps/opentofu-services/octopus/dev'
            )
    }

    It 'Uses different credentials for different providers' {

        $netbox = Get-ServiceNaming `
            -Provider 'netbox' `
            -Environment 'prd'

        $netbox.RoleIdKey |
            Should -Not -Be $script:Naming.RoleIdKey

        $netbox.SecretIdKey |
            Should -Not -Be $script:Naming.SecretIdKey
    }

    It 'Rejects an invalid environment' {

        {
            Get-ServiceNaming `
                -Provider 'octopus' `
                -Environment 'production'

        } | Should -Throw
    }

    It 'Rejects provider names containing traversal characters' {

        {
            Get-ServiceNaming `
                -Provider '../octopus' `
                -Environment 'prd'

        } | Should -Throw
    }

    It 'Supports provider <Provider>' -ForEach @(
        @{ Provider = 'octopus' }
        @{ Provider = 'netbox' }
        @{ Provider = 'netlify' }
        @{ Provider = 'github' }
        @{ Provider = 'vault' }
        @{ Provider = 'axiom' }
        @{ Provider = 'mondoo' }
        @{ Provider = 'teamcity' }
        @{ Provider = 'gns3' }
        @{ Provider = 'buildkite' }
        @{ Provider = 'ngrok' }
        @{ Provider = 'kestra' }
        @{ Provider = 'archestra' }
        @{ Provider = 'argocd' }
        @{ Provider = 'cloudflare' }
        @{ Provider = 'portio' }
        @{ Provider = 'idrac' }
        @{ Provider = 'checkly' }
        @{ Provider = 'onmanage' }
        @{ Provider = 'lynx' }
    ) {

        $result = Get-ServiceNaming `
            -Provider $Provider `
            -Environment 'prd'

        $result.Namespace |
            Should -BeExactly (
                "DevOps/opentofu-services/$Provider/prd"
            )

        $result.RoleIdKey |
            Should -BeExactly (
                "devops_terraform_services_${Provider}_prd_roleid"
            )

        $result.SecretIdKey |
            Should -BeExactly (
                "devops_terraform_services_${Provider}_prd_secretid"
            )
    }
}

# =========================================================
# Vault API requests
# =========================================================

Describe 'Invoke-VaultApi' -Tag 'Unit', 'Vault' {

    BeforeEach {

        Mock Invoke-PlatformApi {

            return @{
                data = @{
                    status = 'ok'
                }
            }
        }
    }

    It 'Returns the API response' {

        $result = Invoke-VaultApi `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -Method GET `
            -Path 'sys/mounts'

        $result.data.status |
            Should -Be 'ok'
    }

    It 'Constructs the correct Vault API URL' {

        Invoke-VaultApi `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -Method GET `
            -Path 'sys/mounts' |
            Out-Null

        Should -Invoke Invoke-PlatformApi `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Uri -eq (
                'https://vault.example.com/v1/sys/mounts'
            )
        }
    }

    It 'Supplies the Vault authentication token' {

        Invoke-VaultApi `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -Method GET `
            -Path 'sys/mounts' |
            Out-Null

        Should -Invoke Invoke-PlatformApi `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Headers['X-Vault-Token'] -eq 'unit-test-token'
        }
    }

    It 'Supplies the target Vault namespace' {

        Invoke-VaultApi `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -Method GET `
            -Path 'sys/mounts' |
            Out-Null

        Should -Invoke Invoke-PlatformApi `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Headers['X-Vault-Namespace'] -eq (
                'DevOps/opentofu-services/octopus/prd'
            )
        }
    }

    It 'Does not send requests outside the namespace boundary' {

        {
            Invoke-VaultApi `
                -Session $script:TestSession `
                -Namespace 'Finance' `
                -Method GET `
                -Path 'sys/mounts'

        } | Should -Throw

        Should -Invoke Invoke-PlatformApi `
            -Exactly `
            -Times 0
    }

    It 'Propagates API failures' {

        Mock Invoke-PlatformApi {

            throw 'Simulated API failure.'
        }

        {
            Invoke-VaultApi `
                -Session $script:TestSession `
                -Namespace $script:TestNamespace `
                -Method GET `
                -Path 'sys/mounts'

        } | Should -Throw
    }
}

# =========================================================
# Vault KV v2 secret retrieval
# =========================================================

Describe 'Get-VaultKvSecret' -Tag 'Unit', 'Vault', 'KV' {

    BeforeEach {

        Mock Invoke-VaultApi {

            return @{
                data = @{
                    data     = @{
                        DEPLOY_ENV  = 'prd'
                        OCTOPUS_URL = 'https://octopus.example.com'
                        TF_VAR_FILE = 'environments/prd.tfvars'
                    }

                    metadata = @{
                        version       = 3
                        created_time  = '2026-01-01T00:00:00Z'
                        deletion_time = ''
                        destroyed     = $false
                    }
                }
            }
        }
    }

    It 'Retrieves the expected configuration data' {

        $result = Get-VaultKvSecret `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'config'

        $result.Data.DEPLOY_ENV |
            Should -BeExactly 'prd'

        $result.Data.OCTOPUS_URL |
            Should -BeExactly 'https://octopus.example.com'
    }

    It 'Returns the current KV secret version' {

        $result = Get-VaultKvSecret `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'config'

        $result.Version |
            Should -Be 3
    }

    It 'Uses the KV v2 data endpoint' {

        Get-VaultKvSecret `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'config' |
            Out-Null

        Should -Invoke Invoke-VaultApi `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Method -eq 'GET' -and
            $Path -eq 'kv/data/config'
        }
    }

    It 'Uses the correct provider credential path' {

        Get-VaultKvSecret `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'providers/octopus' |
            Out-Null

        Should -Invoke Invoke-VaultApi `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Path -eq 'kv/data/providers/octopus'
        }
    }
}

# =========================================================
# Vault KV metadata
# =========================================================

Describe 'Get-VaultKvMetadatum' -Tag 'Unit', 'Vault', 'KV' {

    BeforeEach {

        Mock Invoke-VaultApi {

            return @{
                data = @{
                    current_version = 4
                    oldest_version  = 1
                    max_versions    = 10
                    cas_required    = $true
                }
            }
        }
    }

    It 'Uses the KV v2 metadata endpoint' {

        Get-VaultKvMetadatum `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'config' |
            Out-Null

        Should -Invoke Invoke-VaultApi `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Method -eq 'GET' -and
            $Path -eq 'kv/metadata/config'
        }
    }
}

# =========================================================
# Vault KV v2 writes and CAS protection
# =========================================================

Describe 'Set-VaultKvSecret' -Tag 'Unit', 'Vault', 'KV' {

    BeforeEach {

        Mock Invoke-VaultApi {

            return @{
                data = @{
                    version = 4
                }
            }
        }
    }

    It 'Writes configuration using the KV v2 data endpoint' {

        Set-VaultKvSecret `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'config' `
            -Data @{
            DEPLOY_ENV = 'prd'
        } `
            -Cas 3 `
            -Confirm:$false |
            Out-Null

        Should -Invoke Invoke-VaultApi `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Method -eq 'POST' -and
            $Path -eq 'kv/data/config'
        }
    }

    It 'Includes the expected CAS version' {

        Set-VaultKvSecret `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'config' `
            -Data @{
            DEPLOY_ENV = 'prd'
        } `
            -Cas 3 `
            -Confirm:$false |
            Out-Null

        Should -Invoke Invoke-VaultApi `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Body.options.cas -eq 3
        }
    }

    It 'Includes the expected configuration data' {

        Set-VaultKvSecret `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'config' `
            -Data @{
            DEPLOY_ENV = 'prd'
        } `
            -Cas 3 `
            -Confirm:$false |
            Out-Null

        Should -Invoke Invoke-VaultApi `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Body.data.DEPLOY_ENV -eq 'prd'
        }
    }

    It 'Does not write secrets when WhatIf is enabled' {

        Set-VaultKvSecret `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'config' `
            -Data @{
            DEPLOY_ENV = 'prd'
        } `
            -Cas 3 `
            -WhatIf |
            Out-Null

        Should -Invoke Invoke-VaultApi `
            -Exactly `
            -Times 0
    }

    It 'Propagates CAS conflicts without retrying unsafely' {

        Mock Invoke-VaultApi {

            throw 'Simulated CAS version mismatch.'
        }

        {
            Set-VaultKvSecret `
                -Session $script:TestSession `
                -Namespace $script:TestNamespace `
                -MountPath 'kv' `
                -Path 'config' `
                -Data @{
                DEPLOY_ENV = 'prd'
            } `
                -Cas 3 `
                -Confirm:$false

        } | Should -Throw

        Should -Invoke Invoke-VaultApi `
            -Exactly `
            -Times 1
    }
}

# =========================================================
# Create-only Vault secrets
# =========================================================

Describe 'New-VaultKvSecret' -Tag 'Unit', 'Vault', 'KV' {

    BeforeEach {

        Mock Set-VaultKvSecret {

            return @{
                data = @{
                    version = 1
                }
            }
        }
    }

    It 'Uses CAS zero to prevent overwriting existing secrets' {

        New-VaultKvSecret `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'backend' `
            -Data @{
            username = 'unit-test-user'
            password = 'unit-test-password'
        } |
            Out-Null

        Should -Invoke Set-VaultKvSecret `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Cas -eq 0
        }
    }

    It 'Uses the requested destination path' {

        New-VaultKvSecret `
            -Session $script:TestSession `
            -Namespace $script:TestNamespace `
            -MountPath 'kv' `
            -Path 'providers/octopus' `
            -Data @{
            api_key = 'unit-test-key'
        } |
            Out-Null

        Should -Invoke Set-VaultKvSecret `
            -Exactly `
            -Times 1 `
            -ParameterFilter {

            $Path -eq 'providers/octopus'
        }
    }
}

# =========================================================
# Required Vault secret fields
# =========================================================

Describe 'Assert-VaultKvField' -Tag 'Unit', 'Vault' {

    It 'Accepts a secret containing all required fields' {

        {
            Assert-VaultKvField `
                -Data @{
                username = 'unit-test-user'
                password = 'unit-test-password'
            } `
                -Fields @(
                'username'
                'password'
            )

        } | Should -Not -Throw
    }

    It 'Rejects a missing required field' {

        {
            Assert-VaultKvField `
                -Data @{
                username = 'unit-test-user'
            } `
                -Fields @(
                'username'
                'password'
            )

        } | Should -Throw
    }

    It 'Rejects an empty required field' {

        {
            Assert-VaultKvField `
                -Data @{
                username = 'unit-test-user'
                password = ''
            } `
                -Fields @(
                'username'
                'password'
            )

        } | Should -Throw
    }

    It 'Rejects a whitespace-only required field' {

        {
            Assert-VaultKvField `
                -Data @{
                username = 'unit-test-user'
                password = '   '
            } `
                -Fields @(
                'username'
                'password'
            )

        } | Should -Throw
    }
}

# =========================================================
# Cryptographically secure password generation
# =========================================================

Describe 'New-SecurePassword' -Tag 'Unit', 'Security' {

    It 'Generates a non-empty password' {

        $password = New-SecurePassword

        $password |
            Should -Not -BeNullOrEmpty
    }

    It 'Generates a 64-character password from 48 bytes' {

        $password = New-SecurePassword `
            -ByteLength 48

        $password.Length |
            Should -Be 64
    }

    It 'Generates a URL-safe password' {

        $password = New-SecurePassword

        $password |
            Should -Match '^[A-Za-z0-9_-]+$'
    }

    It 'Generates different passwords on successive calls' {

        $first = New-SecurePassword

        $second = New-SecurePassword

        $first |
            Should -Not -BeExactly $second
    }

    It 'Generates unique values across repeated calls' {

        $passwords = @(
            1..50 | ForEach-Object {

                New-SecurePassword
            }
        )

        $uniquePasswords = @(
            $passwords |
                Sort-Object -Unique
        )

        $uniquePasswords.Count |
            Should -Be 50
    }
}

# =========================================================
# SecureString conversion
# =========================================================

Describe 'ConvertFrom-PlatformSecureString' -Tag 'Unit', 'Security' {

    It 'Converts a SecureString to its original value' {

        $secureValue = [System.Security.SecureString]::new()

        foreach ($character in 'unit-test-value'.ToCharArray()) {

            $secureValue.AppendChar($character)
        }

        $secureValue.MakeReadOnly()

        try {

            $result = ConvertFrom-PlatformSecureString `
                -SecureString $secureValue

            $result |
                Should -BeExactly 'unit-test-value'

        }
        finally {

            $secureValue.Dispose()

            $result = $null
        }
    }
}

# =========================================================
# Environment variable cleanup
# =========================================================

Describe 'Clear-PlatformEnvironment' -Tag 'Unit', 'Security' {

    BeforeEach {

        $script:OriginalRoleId = (
            [Environment]::GetEnvironmentVariable(
                'VAULT_APPROLE_ROLE_ID',
                'Process'
            )
        )

        $script:OriginalSecretId = (
            [Environment]::GetEnvironmentVariable(
                'VAULT_APPROLE_SECRET_ID',
                'Process'
            )
        )

        $script:OriginalVaultAddress = (
            [Environment]::GetEnvironmentVariable(
                'VAULT_ADDR',
                'Process'
            )
        )

        $env:VAULT_APPROLE_ROLE_ID = 'unit-test-role-id'

        $env:VAULT_APPROLE_SECRET_ID = 'unit-test-secret-id'

        $env:VAULT_ADDR = 'https://vault.example.com'
    }

    AfterEach {

        [Environment]::SetEnvironmentVariable(
            'VAULT_APPROLE_ROLE_ID',
            $script:OriginalRoleId,
            'Process'
        )

        [Environment]::SetEnvironmentVariable(
            'VAULT_APPROLE_SECRET_ID',
            $script:OriginalSecretId,
            'Process'
        )

        [Environment]::SetEnvironmentVariable(
            'VAULT_ADDR',
            $script:OriginalVaultAddress,
            'Process'
        )
    }

    It 'Removes the Vault Role ID from the process environment' {

        Clear-PlatformEnvironment -Names @(
            'VAULT_APPROLE_ROLE_ID'
        )

        Test-Path Env:VAULT_APPROLE_ROLE_ID |
            Should -BeFalse
    }

    It 'Removes the Vault SecretID from the process environment' {

        Clear-PlatformEnvironment -Names @(
            'VAULT_APPROLE_SECRET_ID'
        )

        Test-Path Env:VAULT_APPROLE_SECRET_ID |
            Should -BeFalse
    }

    It 'Removes multiple credentials in a single call' {

        Clear-PlatformEnvironment -Names @(
            'VAULT_APPROLE_ROLE_ID'
            'VAULT_APPROLE_SECRET_ID'
        )

        Test-Path Env:VAULT_APPROLE_ROLE_ID |
            Should -BeFalse

        Test-Path Env:VAULT_APPROLE_SECRET_ID |
            Should -BeFalse
    }

    It 'Preserves unrelated environment variables' {

        Clear-PlatformEnvironment -Names @(
            'VAULT_APPROLE_ROLE_ID'
            'VAULT_APPROLE_SECRET_ID'
        )

        $env:VAULT_ADDR |
            Should -BeExactly 'https://vault.example.com'
    }

    It 'Does not fail when an environment variable is absent' {

        {
            Clear-PlatformEnvironment -Names @(
                'PLATFORM_UNIT_TEST_NONEXISTENT_VARIABLE'
            )

        } | Should -Not -Throw
    }
}
