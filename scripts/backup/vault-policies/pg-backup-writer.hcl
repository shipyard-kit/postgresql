# Vault Policy: pg-backup-writer (Encrypt-Only Scheduled Backup CronJob)
# Separation of Duties:
#   - Can ONLY read the public encryption recipient (`age_public_recipient`)
#     and S3 upload credentials.
#   - Explicitly DENIED access to `backup-encryption-private`.
#
# Replace `<env>` with `sit`, `uat`, or `prod`.

path "kv/data/<env>/database/postgresql/backup-encryption-public" {
  capabilities = ["read"]
}

path "kv/data/<env>/database/postgresql/backup-s3" {
  capabilities = ["read"]
}

path "kv/data/<env>/database/postgresql/backup-encryption-private" {
  capabilities = ["deny"]
}
