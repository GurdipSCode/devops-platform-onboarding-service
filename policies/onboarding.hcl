# ============================================================
# Platform Onboarding Policy
# Namespace: DevOps
# Policy name: platform-onboarding
# ============================================================

# ------------------------------------------------------------
# Parent namespace
# ------------------------------------------------------------

path "sys/namespaces" {
  capabilities = ["list"]
}

path "sys/namespaces/opentofu-services" {
  capabilities = ["create", "read", "update", "sudo"]
}

# ------------------------------------------------------------
# Provider namespaces
# ------------------------------------------------------------

path "opentofu-services/sys/namespaces" {
  capabilities = ["list"]
}

path "opentofu-services/sys/namespaces/+" {
  capabilities = ["create", "read", "update", "sudo"]
}

# ------------------------------------------------------------
# Environment namespaces
# ------------------------------------------------------------

path "opentofu-services/+/sys/namespaces" {
  capabilities = ["list"]
}

path "opentofu-services/+/sys/namespaces/+" {
  capabilities = ["create", "read", "update", "sudo"]
}

# ------------------------------------------------------------
# KV v2 secrets engine
# ------------------------------------------------------------

path "opentofu-services/+/+/sys/mounts" {
  capabilities = ["read"]
}

path "opentofu-services/+/+/sys/mounts/kv" {
  capabilities = ["create", "read", "update", "sudo"]
}

path "opentofu-services/+/+/kv/config" {
  capabilities = ["read", "update"]
}

# ------------------------------------------------------------
# Deployment ACL policy
# ------------------------------------------------------------

path "opentofu-services/+/+/sys/policies/acl/opentofu-deployment" {
  capabilities = ["create", "read", "update"]
}

# ------------------------------------------------------------
# Configuration synchronisation ACL policy
# ------------------------------------------------------------

path "opentofu-services/+/+/sys/policies/acl/configuration-sync" {
  capabilities = ["create", "read", "update"]
}

# ------------------------------------------------------------
# AppRole authentication engine
# ------------------------------------------------------------

path "opentofu-services/+/+/sys/auth" {
  capabilities = ["read"]
}

path "opentofu-services/+/+/sys/auth/approle" {
  capabilities = ["create", "read", "update", "sudo"]
}

# ------------------------------------------------------------
# Deployment AppRole
# ------------------------------------------------------------

path "opentofu-services/+/+/auth/approle/role/buildkite-deployment" {
  capabilities = ["create", "read", "update"]
}

path "opentofu-services/+/+/auth/approle/role/buildkite-deployment/role-id" {
  capabilities = ["read"]
}

path "opentofu-services/+/+/auth/approle/role/buildkite-deployment/secret-id" {
  capabilities = ["update"]
}

path "opentofu-services/+/+/auth/approle/role/buildkite-deployment/secret-id-accessor/destroy" {
  capabilities = ["update"]
}

# ------------------------------------------------------------
# Configuration synchronisation AppRole
# ------------------------------------------------------------

path "opentofu-services/+/+/auth/approle/role/configuration-sync" {
  capabilities = ["create", "read", "update"]
}

path "opentofu-services/+/+/auth/approle/role/configuration-sync/role-id" {
  capabilities = ["read"]
}

path "opentofu-services/+/+/auth/approle/role/configuration-sync/secret-id" {
  capabilities = ["update"]
}

path "opentofu-services/+/+/auth/approle/role/configuration-sync/secret-id-accessor/destroy" {
  capabilities = ["update"]
}

# ------------------------------------------------------------
# Initial environment configuration
# ------------------------------------------------------------

path "opentofu-services/+/+/kv/data/config" {
  capabilities = ["create", "read"]
}

path "opentofu-services/+/+/kv/metadata/config" {
  capabilities = ["read"]
}

# ------------------------------------------------------------
# Lynx backend configuration
# ------------------------------------------------------------

path "opentofu-services/+/+/kv/data/backend" {
  capabilities = ["create", "read", "update"]
}

path "opentofu-services/+/+/kv/metadata/backend" {
  capabilities = ["read"]
}

# ------------------------------------------------------------
# Initial provider credentials
# ------------------------------------------------------------

path "opentofu-services/+/+/kv/data/providers/+" {
  capabilities = ["create"]
}

path "opentofu-services/+/+/kv/metadata/providers/+" {
  capabilities = ["read"]
}

# ------------------------------------------------------------
# Central Lynx configuration
# ------------------------------------------------------------

path "kv/data/platform/lynx/config" {
  capabilities = ["read"]
}

path "kv/data/platform/lynx/api-key" {
  capabilities = ["read"]
}

# ------------------------------------------------------------
# Central Buildkite management credentials
# ------------------------------------------------------------

path "kv/data/platform/buildkite/api-token" {
  capabilities = ["read"]
}

# ------------------------------------------------------------
# Token lifecycle
# ------------------------------------------------------------

path "auth/token/lookup-self" {
  capabilities = ["read"]
}

path "auth/token/revoke-self" {
  capabilities = ["update"]
}
