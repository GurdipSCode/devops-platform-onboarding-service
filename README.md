# 🚀 DevOps Platform Onboarding Service

![PowerShell](https://img.shields.io/badge/PowerShell-7.4%2B-5391FE?logo=powershell&logoColor=white)
![Vault](https://img.shields.io/badge/HashiCorp%20Vault-AppRole%20%7C%20KV%20v2-FFEC6E?logo=vault&logoColor=black)
![Buildkite](https://img.shields.io/badge/Buildkite-CI%2FCD-14CC80?logo=buildkite&logoColor=white)
![OpenTofu](https://img.shields.io/badge/OpenTofu-services-FFDA18?logo=opentofu&logoColor=black)
![Pester](https://img.shields.io/badge/Pester-5.5%2B-blue)
![Coverage](https://img.shields.io/badge/coverage%20gate-80%25-brightgreen)

Automated, policy-driven onboarding of **OpenTofu service deployments** onto the DevOps platform.
One run takes a provider and an environment and sets up everything that service needs to deploy safely:

- 🔐 an isolated **HashiCorp Vault** namespace with KV v2, ACL policies and AppRoles
- 🗄️ a **Lynx** remote state backend
- 🏗️ a **Buildkite** deployment pipeline with its AppRole credentials published as cluster secrets

---

## 📑 Table of contents

- [How it works](#-how-it-works)
- [Repository layout](#-repository-layout)
- [Prerequisites](#-prerequisites)
- [Onboarding configuration](#-onboarding-configuration)
- [Usage](#-usage)
- [CI pipeline](#-ci-pipeline)
- [Vault policies](#-vault-policies)
- [Naming conventions](#-naming-conventions)
- [Security model](#-security-model)
- [Development](#-development)

---

## ⚙️ How it works

```mermaid
flowchart LR
    A["📝 Environment config<br/>platform-environment-config"] --> B["✅ JSON schema<br/>validation"]
    B --> C["🔑 Vault AppRole login"]
    C --> D["📦 Namespace + KV v2"]
    D --> E["🛡️ ACL policies"]
    E --> F["🎫 AppRoles"]
    F --> G["⚙️ Environment config"]
    G --> H["🗄️ Lynx backend"]
    H --> I["🔑 Provider credentials"]
    I --> J["🏗️ Buildkite pipeline"]
    J --> K["📤 Publish AppRole secrets"]
```

[`scripts/onboard.ps1`](scripts/onboard.ps1) runs ten steps:

| # | Step | What happens |
|---|------|--------------|
| 1 | 🔑 **Authenticate** | AppRole login to Vault; the target and source namespaces are checked against the session |
| 2 | 📦 **Namespace** | Creates `DevOps/opentofu-services/<provider>/<env>` |
| 3 | 🗃️ **Secrets engine** | Enables KV v2 at `kv` (max 10 versions, Check-And-Set required) |
| 4 | 🛡️ **ACL policies** | Writes `opentofu-deployment` and `configuration-sync` from [`policies/`](policies) |
| 5 | 🎫 **AppRoles** | Creates the `buildkite-deployment` and `configuration-sync` roles |
| 6 | ⚙️ **Configuration** | Seeds `kv/config` with the validated, non-sensitive variables |
| 7 | 🗄️ **Lynx backend** | Provisions the remote state backend and stores its credentials at `kv/backend` |
| 8 | 🔑 **Provider credentials** | Writes `kv/providers/<provider>` (skip with `-SkipProviderCredentials`) |
| 9 | 🏗️ **Buildkite pipeline** | Creates `terraform-deploy-<provider>-<env>` |
| 10 | 📤 **Publish secrets** | Publishes the deployment RoleID and SecretID as Buildkite secrets |

> [!NOTE]
> **Dry run is the default.** Without `-Apply`, the script validates everything, authenticates, prints the plan and changes nothing.

> [!WARNING]
> Steps are not rolled back on failure. Completed steps stay in place, so read the failed step before you retry.

---

## 📂 Repository layout

```text
.
├── 🏗️ .buildkite/
│   └── pipeline.yml                 # CI + gated onboarding pipeline
├── 🧰 config/
│   └── PSScriptAnalyzerSettings.psd1
├── 🛡️ policies/
│   ├── onboarding.hcl               # platform-onboarding (DevOps namespace)
│   ├── deployment.hcl               # opentofu-deployment (per service namespace)
│   └── configuration-sync.hcl       # configuration-sync (per service namespace)
├── 📐 schemas/
│   └── onboarding.schema.json       # Onboarding configuration contract
├── 📜 scripts/
│   ├── onboard.ps1                  # 🎯 Main orchestrator
│   ├── common.ps1                   # Shared helpers (HTTP, Vault KV, naming)
│   ├── bootstrap/
│   │   └── initialize-platform.ps1  # One-time platform bootstrap
│   ├── buildkite/
│   │   ├── pipeline.ps1             # Pipeline provisioning
│   │   ├── secrets.ps1              # Cluster secret publishing
│   │   └── rotate-approle.ps1       # SecretID rotation
│   ├── ci/
│   │   ├── validate-syntax.ps1      # PowerShell parser check
│   │   ├── analyze.ps1              # PSScriptAnalyzer
│   │   ├── test.ps1                 # Pester + coverage gate
│   │   ├── checkout-configuration.ps1
│   │   └── invoke-onboarding.ps1    # Buildkite wrapper around onboard.ps1
│   ├── lynx/
│   │   ├── lynx-onboard.ps1         # State backend provisioning
│   │   └── lynx-lock.ps1
│   └── vault/
│       ├── auth.ps1                 # AppRole login / token revoke
│       ├── namespace.ps1
│       ├── secret-engine.ps1
│       ├── policy.ps1
│       ├── approle.ps1
│       ├── configuration.ps1
│       ├── provider-secret.ps1
│       └── revoke.ps1
└── 🧪 tests/
    └── common.Tests.ps1
```

---

## 📋 Prerequisites

| Tool | Version | Purpose |
|------|---------|---------|
| <img src="https://cdn.simpleicons.org/powershell/5391FE" width="16"/> PowerShell | 7.4+ | Runs every script |
| <img src="https://cdn.simpleicons.org/vault/FFEC6E" width="16"/> HashiCorp Vault | Enterprise (namespaces) | Secrets, policies, AppRole auth |
| <img src="https://cdn.simpleicons.org/buildkite/14CC80" width="16"/> Buildkite agent | — | Runs the pipeline on the `OpenTofu` queue |
| 🧪 Pester | 5.5+ (major version 5) | Unit tests |
| 🔍 PSScriptAnalyzer | — | Static analysis |
| <img src="https://cdn.simpleicons.org/semgrep/2E9DF0" width="16"/> Semgrep | — | SAST scan |
| <img src="https://cdn.simpleicons.org/trivy/1904DA" width="16"/> Trivy | — | Vulnerability, secret and misconfiguration scan |
| <img src="https://cdn.simpleicons.org/git/F05032" width="16"/> Git | — | Checks out the environment configuration repo |

### 🔑 Environment variables

| Variable | Description |
|----------|-------------|
| `VAULT_ADDR` | Vault server address |
| `VAULT_NAMESPACE` | Root namespace for the onboarding session (`DevOps`) |
| `VAULT_APPROLE_ROLE_ID` | RoleID of the `platform-onboarding` AppRole |
| `VAULT_APPROLE_SECRET_ID` | SecretID of the `platform-onboarding` AppRole |

> [!TIP]
> In Buildkite these come from the cluster secrets `devops_terraform_services_onboarding_roleid` and `devops_terraform_services_onboarding_secretid`.

---

## 📐 Onboarding configuration

Each service environment is described by a JSON file kept in the **`platform-environment-config`** repository and validated against [`schemas/onboarding.schema.json`](schemas/onboarding.schema.json).

```json
{
  "provider": "octopus",
  "environment": "dev",
  "vault": {
    "namespace": "DevOps/opentofu-services/octopus/dev",
    "mount": "kv",
    "path": "config"
  },
  "variables": {
    "DEPLOY_ENV": "dev",
    "TF_VAR_FILE": "environments/dev.tfvars",
    "OCTOPUS_URL": "https://octopus.example.com"
  }
}
```

### 🧩 Supported providers

| Provider | Key | Extra variables |
|----------|-----|-----------------|
| 🐙 Octopus Deploy | `octopus` | `OCTOPUS_URL` **required** |
| 🌐 NetBox | `netbox` | `NETBOX_URL` **required** |
| ▲ Netlify | `netlify` | `NETLIFY_API_URL` optional |
| 🐱 GitHub | `github` | `GITHUB_BASE_URL` optional |
| 🔐 HashiCorp Vault | `vault` | — |
| 📊 Axiom | `axiom` | — |
| 🛡️ Mondoo | `mondoo` | `MONDOO_API_URL` optional |
| 🏗️ TeamCity | `teamcity` | — |
| 🕸️ GNS3 | `gns3` | — |
| 🪁 Buildkite | `buildkite` | — |
| 🚇 NGrok | `ngrok` | — |
| 🌊 Kestra | `kestra` | — |
| 🎼 Archestra | `archestra` | — |
| 🐙 ArgoCD | `argocd` | — |
| ☁️ Cloudflare | `cloudflare` | — |
| 🚪 PortIO | `portio` | — |
| 🖥️ iDRAC | `idrac` | — |
| ✅ Checkly | `checkly` | — |
| 🧰 OnManage | `onmanage` | — |
| 🐱‍👤 Lynx | `lynx` | — |

The provider list is kept in sync across `.buildkite/pipeline.yml`, the schema, `scripts/onboard.ps1` and `scripts/ci/invoke-onboarding.ps1`.

**Rules the schema enforces:**

- ✅ `environment` is `dev` or `prd`, and `DEPLOY_ENV` and `TF_VAR_FILE` must match it
- ✅ `vault.namespace` must be `DevOps/opentofu-services/<provider>/<environment>`
- ✅ `vault.mount` is always `kv` and `vault.path` is always `config`
- ✅ URLs must be HTTPS
- ❌ unknown properties are rejected, so secrets can't be slipped into the configuration

---

## 🛠️ Usage

### 1️⃣ Bootstrap the platform (one time)

Creates the `platform-onboarding` policy and AppRole in the `DevOps` namespace, the Buildkite pipeline for this repository and the onboarding secrets.

```powershell
# Preview
./scripts/bootstrap/initialize-platform.ps1 -ClusterId <guid> -QueueId <guid>

# Apply
./scripts/bootstrap/initialize-platform.ps1 -ClusterId <guid> -QueueId <guid> -Apply
```

### 2️⃣ Onboard a service

```powershell
$params = @{
    Provider          = 'octopus'
    Environment       = 'dev'
    ConfigurationPath = '.runtime/environment-config/environments/octopus/dev.json'
    Repository        = 'git@github.com:GurdipSCode/terraform-deploy-octopus.git'
    TeamName          = 'DevOps'
    TeamSlug          = 'devops'
    ClusterId         = '<buildkite-cluster-guid>'
    QueueId           = '<buildkite-queue-guid>'
    Queue             = 'OpenTofu'
}

# 🔍 Dry run (default)
./scripts/onboard.ps1 @params

# 🚀 Apply
./scripts/onboard.ps1 @params -Apply
```

<details>
<summary>📖 All parameters</summary>

| Parameter | Default | Description |
|-----------|---------|-------------|
| `-Provider` | *required* | One of the schema's providers |
| `-Environment` | *required* | `dev` or `prd` |
| `-ConfigurationPath` | *required* | Path to the onboarding JSON |
| `-Repository` | *required* | Git URL of the deployment repository |
| `-TeamName` / `-TeamSlug` | *required* | Lynx team |
| `-ClusterId` / `-QueueId` | *required* | Buildkite cluster and queue GUIDs |
| `-Queue` | *required* | Buildkite agent queue name |
| `-BuildkiteOrganisation` | `gurdipdevops` | Buildkite organisation slug |
| `-ParentNamespace` | `DevOps/opentofu-services` | Parent Vault namespace |
| `-SourceNamespace` | `DevOps` | Namespace holding the platform credentials |
| `-LynxKeyField` | `value` | Field name of the Lynx API key in Vault |
| `-DefaultBranch` | `main` | Deployment branch (`prd` requires `main`) |
| `-PipelineFile` | `.buildkite/pipeline.yml` | Pipeline file in the deployment repo |
| `-ProviderCredentials` | `@{}` | Hashtable of provider credentials |
| `-SkipProviderCredentials` | — | Leave provider credentials for later |
| `-Apply` / `-DryRun` | dry run | Execution mode |

</details>

### 3️⃣ Rotate a deployment SecretID

```powershell
. ./scripts/buildkite/rotate-approle.ps1
Update-BuildkiteAppRoleSecret -Session $session -Provider octopus -Environment dev `
    -Organisation gurdipdevops -ClusterId <guid>
```

---

## 🏗️ CI pipeline

[`.buildkite/pipeline.yml`](.buildkite/pipeline.yml) runs on the **`OpenTofu`** agent queue.

```mermaid
flowchart LR
    subgraph Quality gates
        S["⚡ Syntax"]
        A["🔍 PSScriptAnalyzer"]
        P["🧪 Pester ≥ 80%"]
        SG["🛡️ Semgrep"]
        T["🛡️ Trivy"]
    end
    S & A & P & SG & T --> I["📋 Onboarding input<br/>(block)"]
    I --> D["🔍 Dry run"]
    D --> AP["🔒 Approval<br/>(block)"]
    AP --> X["🚀 Apply"]
```

| Step | Icon | Runs on |
|------|------|---------|
| Validate PowerShell syntax | ⚡ | every build |
| PSScriptAnalyzer | 🔍 | every build → `reports/psscriptanalyzer/` |
| Pester tests (80% coverage gate) | 🧪 | every build → `reports/pester/` |
| Semgrep | 🛡️ | every build |
| Trivy (HIGH/CRITICAL vuln, secret, misconfig) | 🛡️ | every build |
| Configure service onboarding | 📋 | `main`, not a PR |
| Onboarding dry run | 🔍 | `main`, not a PR |
| Approve service onboarding | 🔒 | `main`, not a PR |
| Onboarding apply | 🚀 | `main`, not a PR, after approval |

The dry-run step checks out `platform-environment-config` and records the commit (`checkout-configuration.ps1 -RecordCommit`), then runs `invoke-onboarding.ps1 -DryRun`, which stores a hash of all inputs. After approval, the apply step checks out the **same** commit (`-UseRecordedCommit`) and runs `invoke-onboarding.ps1 -Apply`. Apply refuses to run if the inputs no longer match the approved hash. The wrapper also refuses to run outside Buildkite, off `main`, or in a pull request build.

> [!NOTE]
> The pipeline always onboards with `-SkipProviderCredentials`. Provider credentials must be written to `kv/providers/<provider>` separately.

---

## 🛡️ Vault policies

| Policy | Namespace | Grants |
|--------|-----------|--------|
| 🏛️ `platform-onboarding` ([onboarding.hcl](policies/onboarding.hcl)) | `DevOps` | Create namespaces, mounts, ACLs and AppRoles under `opentofu-services/*` |
| 🚀 `opentofu-deployment` ([deployment.hcl](policies/deployment.hcl)) | service | **Read** `kv/config`, `kv/backend`, `kv/providers/<provider>` |
| 🔄 `configuration-sync` ([configuration-sync.hcl](policies/configuration-sync.hcl)) | service | **Write** `kv/config` (Check-And-Set), read its metadata |

Both service policies may also look up and revoke their own token.

---

## 🏷️ Naming conventions

For provider `octopus` in environment `dev`:

| Resource | Name |
|----------|------|
| 📦 Vault namespace | `DevOps/opentofu-services/octopus/dev` |
| 🗃️ KV mount | `kv` |
| ⚙️ Config / backend / provider paths | `config` · `backend` · `providers/octopus` |
| 🎫 AppRoles | `buildkite-deployment` · `configuration-sync` |
| 🏗️ Buildkite pipeline | `terraform-deploy-octopus-dev` |
| 🔑 Buildkite secrets | `devops_terraform_services_octopus_dev_roleid` / `_secretid` |
| 🔄 Config-sync secrets | `devops_terraform_services_octopus_dev_config_roleid` / `_config_secretid` |

---

## 🔒 Security model

- 🧱 **Namespace isolation:** every provider/environment pair gets its own Vault namespace, and all API calls are checked against the authenticated session's namespace
- 🎯 **Least privilege:** deployments can only read, and only configuration sync can write config
- 🔁 **Check-And-Set:** KV writes must name the expected version, so concurrent updates can't silently overwrite each other
- 🧹 **Short-lived sessions:** the onboarding Vault token is revoked and the AppRole environment variables are cleared in a `finally` block
- 🚫 **No redirects:** HTTP calls use `MaximumRedirection = 0`, and URIs with embedded credentials are rejected
- 🔍 **Dry run first:** onboarding defaults to dry run, and the pipeline requires a manual approval
- 📌 **Pinned config:** the environment configuration comes only from an approved repo on `main`, at a recorded commit
- 🏭 **Production guard:** `prd` onboarding requires the `main` branch

---

## 🧑‍💻 Development

```powershell
# ⚡ Syntax check
pwsh -NoProfile -File scripts/ci/validate-syntax.ps1

# 🔍 Static analysis
pwsh -NoProfile -File scripts/ci/analyze.ps1

# 🧪 Tests with coverage gate
pwsh -NoProfile -File scripts/ci/test.ps1 -MinimumCoverage 80
```

Tests tagged `Integration`, `Live` or `Destructive` are excluded by default. Reports are written to `reports/`, which is git-ignored.

---

<p align="center">Made with ❤️ by the DevOps Platform team</p>
