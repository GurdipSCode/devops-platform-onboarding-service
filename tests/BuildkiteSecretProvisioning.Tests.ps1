#requires -Version 7.4

BeforeAll {
    . "$PSScriptRoot/../scripts/common.ps1"
    . "$PSScriptRoot/../scripts/buildkite/secrets.ps1"
    . "$PSScriptRoot/../scripts/buildkite/configuration-secrets.ps1"

    $script:clusterId = [guid]'11111111-1111-1111-1111-111111111111'
    $script:queueId = [guid]'22222222-2222-2222-2222-222222222222'
    $script:secretId = [guid]'33333333-3333-3333-3333-333333333333'
    $script:policy = @"
- pipeline_slug: "platform-environment-config"
  build_branch: "main"
  cluster_queue_id: "$script:queueId"
"@
    $script:lookup = @{
        Organisation = 'example'
        ClusterId = $script:clusterId
        SecretKey = 'devops_terraform_services_axiom_prd_config_roleid'
        Token = 'synthetic-test-token'
    }
}

Describe 'Buildkite secret metadata discovery' {
    It 'finds a case-insensitive match inside a wrapped array' {
        Mock Invoke-BuildkiteApi {
            if ($Path -match 'page=1&') {
                Write-Output -NoEnumerate @(
                    [pscustomobject]@{ key = 'unrelated_key'; id = 'other' }
                    [pscustomobject]@{ key = $script:lookup.SecretKey.ToUpperInvariant(); id = [string]$script:secretId }
                )
            }
        }

        $lookup = $script:lookup
        $result = Get-BuildkiteClusterSecret @lookup
        $result.id | Should -Be ([string]$script:secretId)
        Should -Invoke Invoke-BuildkiteApi -Times 2 -Exactly
    }

    It 'searches later short pages instead of declaring the secret missing' {
        Mock Invoke-BuildkiteApi {
            if ($Path -match 'page=1&') {
                [pscustomobject]@{ key = 'unrelated_key'; id = 'other' }
            }
            elseif ($Path -match 'page=2&') {
                [pscustomobject]@{ key = $script:lookup.SecretKey; id = [string]$script:secretId }
            }
        }

        $lookup = $script:lookup
        $result = Get-BuildkiteClusterSecret @lookup
        $result.id | Should -Be ([string]$script:secretId)
        Should -Invoke Invoke-BuildkiteApi -Times 3 -Exactly
    }

    It 'returns null for a genuinely empty result' {
        Mock Invoke-BuildkiteApi {}
        $lookup = $script:lookup
        $result = Get-BuildkiteClusterSecret @lookup
        $result | Should -BeNullOrEmpty
    }

    It 'fails closed when a page is repeated' {
        Mock Invoke-BuildkiteApi {
            [pscustomobject]@{ key = 'repeated_key'; id = 'other' }
        }
        $lookup = $script:lookup
        { Get-BuildkiteClusterSecret @lookup } | Should -Throw '*repeated page*'
    }

    It 'does not interpret malformed API responses as absence' {
        Mock Invoke-BuildkiteApi {
            [pscustomobject]@{ message = 'unexpected' }
        }
        $lookup = $script:lookup
        { Get-BuildkiteClusterSecret @lookup } | Should -Throw '*Unexpected Buildkite secret list response*'
    }
}

Describe 'Guarded Buildkite secret creation' {
    BeforeEach {
        $script:create = $script:lookup.Clone()
        $script:create['SecretValue'] = 'synthetic-test-value'
        $script:create['Description'] = 'Test only'
        $script:create['AccessPolicy'] = $script:policy
    }

    It 'does not POST when an existing key is found just before creation' {
        Mock Get-BuildkiteClusterSecret {
            [pscustomobject]@{ key = $script:lookup.SecretKey; id = [string]$script:secretId }
        }
        Mock Invoke-BuildkiteApi { throw 'Unexpected network request' }

        $create = $script:create
        { New-BuildkiteClusterSecret @create -Confirm:$false } | Should -Throw '*Refusing duplicate*'
        Should -Invoke Invoke-BuildkiteApi -Times 0 -Exactly
    }

    It 'creates an absent key and returns metadata only' {
        Mock Get-BuildkiteClusterSecret {}
        Mock Invoke-BuildkiteApi {
            [pscustomobject]@{ key = $script:lookup.SecretKey; id = [string]$script:secretId }
        }

        $create = $script:create
        $result = New-BuildkiteClusterSecret @create -Confirm:$false
        $result.Key | Should -Be $script:lookup.SecretKey
        ($result | ConvertTo-Json -Compress) | Should -Not -Match 'synthetic-test-value'
        Should -Invoke Invoke-BuildkiteApi -Times 1 -Exactly -ParameterFilter { $Method -eq 'POST' }
    }

    It 'fails clearly on HTTP 422 without rotating or retrying creation' {
        Mock Get-BuildkiteClusterSecret {}
        Mock Invoke-BuildkiteApi { throw 'Buildkite API request failed: POST test (HTTP 422)' }

        $create = $script:create
        { New-BuildkiteClusterSecret @create -Confirm:$false } |
            Should -Throw '*HTTP 422*'
        Should -Invoke Invoke-BuildkiteApi -Times 1 -Exactly -ParameterFilter { $Method -eq 'POST' }
        Should -Invoke Invoke-BuildkiteApi -Times 0 -Exactly -ParameterFilter { $Method -eq 'PUT' }
    }
}

Describe 'Configuration-sync credential retry' {
    BeforeEach {
        Mock Get-ServiceNaming {
            [pscustomobject]@{
                Namespace = 'DevOps/opentofu-services/axiom/prd'
                ConfigRoleIdKey = 'devops_terraform_services_axiom_prd_config_roleid'
                ConfigSecretIdKey = 'devops_terraform_services_axiom_prd_config_secretid'
            }
        }
        Mock Get-BuildkiteManagementToken { 'synthetic-test-token' }
        Mock Invoke-BuildkiteApi {
            if ($Path -match '/pipelines/') {
                [pscustomobject]@{ cluster_id = [string]$script:clusterId }
            }
            elseif ($Path -match '/queues/') {
                [pscustomobject]@{ id = [string]$script:queueId }
            }
            else {
                throw 'Unexpected API write'
            }
        }
        Mock Invoke-VaultApi { throw 'Vault should not be called for existing credentials' }
        Mock New-BuildkiteClusterSecret { throw 'Existing secrets must not be recreated' }
        $script:configArgs = @{
            Session = [pscustomobject]@{}
            Provider = 'axiom'
            Environment = 'prd'
            Organisation = 'example'
            ClusterId = $script:clusterId
            QueueId = $script:queueId
        }
    }

    It 'reuses both existing secrets with equivalent access-policy formatting' {
        Mock Get-BuildkiteClusterSecret {
            $equivalent = "- build_branch: main`n  pipeline_slug: platform-environment-config`n  cluster_queue_id: $script:queueId"
            [pscustomobject]@{ key = $SecretKey; id = [string]$script:secretId; policy = $equivalent }
        }

        $configArgs = $script:configArgs
        Publish-BuildkiteConfigurationSecret @configArgs -Confirm:$false
        Should -Invoke New-BuildkiteClusterSecret -Times 0 -Exactly
        Should -Invoke Invoke-VaultApi -Times 0 -Exactly
        Should -Invoke Invoke-BuildkiteApi -Times 0 -Exactly -ParameterFilter { $Method -ne 'GET' }
    }

    It 'fails before creating secrets when only SecretID exists' {
        Mock Get-BuildkiteClusterSecret {
            if ($SecretKey -match '_secretid$') {
                [pscustomobject]@{ key = $SecretKey; id = [string]$script:secretId; policy = $script:policy }
            }
        }

        $configArgs = $script:configArgs
        { Publish-BuildkiteConfigurationSecret @configArgs -Confirm:$false } | Should -Throw
        Should -Invoke New-BuildkiteClusterSecret -Times 0 -Exactly
        Should -Invoke Invoke-VaultApi -Times 0 -Exactly
    }

    It 'fails closed if an existing policy references another pipeline' {
        Mock Get-BuildkiteClusterSecret {
            [pscustomobject]@{
                key = $SecretKey
                id = [string]$script:secretId
                policy = $script:policy.Replace('platform-environment-config', 'unapproved-pipeline')
            }
        }

        $configArgs = $script:configArgs
        { Publish-BuildkiteConfigurationSecret @configArgs -Confirm:$false } | Should -Throw
        Should -Invoke New-BuildkiteClusterSecret -Times 0 -Exactly
        Should -Invoke Invoke-VaultApi -Times 0 -Exactly
    }
}
