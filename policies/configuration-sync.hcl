# ============================================================
# Environment Configuration Synchronisation Policy
# Policy name: configuration-sync
# Scope: Provider environment namespace
# ============================================================

# ------------------------------------------------------------
# Environment configuration
# ------------------------------------------------------------

path "kv/data/config" {
  capabilities = ["create", "read", "update"]
}

# ------------------------------------------------------------
# KV v2 version metadata
# Required for Check-And-Set protection
# ------------------------------------------------------------

path "kv/metadata/config" {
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
