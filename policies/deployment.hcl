# ============================================================
# OpenTofu Deployment Policy
# Policy name: opentofu-deployment
# Scope: Provider environment namespace
# ============================================================

# ------------------------------------------------------------
# Runtime environment configuration
# ------------------------------------------------------------

path "kv/data/config" {
  capabilities = ["read"]
}

# ------------------------------------------------------------
# Lynx remote state backend credentials
# ------------------------------------------------------------

path "kv/data/backend" {
  capabilities = ["read"]
}

# ------------------------------------------------------------
# Provider-specific credentials
# ------------------------------------------------------------

path "kv/data/providers/__PROVIDER__" {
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
