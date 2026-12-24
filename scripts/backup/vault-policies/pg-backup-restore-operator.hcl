# Vault Policy: pg-backup-restore-operator (Break-Glass DR / Restore Drill Only)
# Separation of Duties:
#   - Assigned ONLY to audited break-glass DR operators or isolated restore-drill
#     identities — NEVER bound to runtime application workloads or backup CronJobs.
#   - Enables on-demand read of the decryption private key (`age_private_key`).
#
# Replace `<env>` with `sit`, `uat`, or `prod`.

path "kv/data/<env>/database/postgresql/backup-encryption-private" {
  capabilities = ["read"]
}

path "kv/data/<env>/database/postgresql/backup-encryption-public" {
  capabilities = ["read"]
}

path "kv/data/<env>/database/postgresql/backup-s3" {
  capabilities = ["read"]
}
