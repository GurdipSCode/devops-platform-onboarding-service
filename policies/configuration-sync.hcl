path "kv/data/config" {
  capabilities = ["read", "update"]
}
path "auth/token/revoke-self" {
  capabilities = ["update"]
}
