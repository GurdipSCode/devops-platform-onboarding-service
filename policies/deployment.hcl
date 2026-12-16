# Read environment configuration

path "kv/data/config" {
  capabilities = ["read"]
}

# Read OpenTofu backend credentials

path "kv/data/backend" {
  capabilities = ["read"]
}

# Read provider credentials

path "kv/data/providers/__PROVIDER__" {
  capabilities = ["read"]
}

# Read provider environment variable mappings

path "kv/data/mappings" {
  capabilities = ["read"]
}

# Inspect current token

path "auth/token/lookup-self" {
  capabilities = ["read"]
}

# Revoke current token

path "auth/token/revoke-self" {
  capabilities = ["update"]
}