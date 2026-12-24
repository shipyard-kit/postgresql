# Secure Encrypted S3 Backups with Vault KV Decryption Key Management

This guide documents the **asymmetric, zero-plaintext-on-disk** encrypted S3 backup and Vault-backed restore workflow for **PostgreSQL 17, 18, and 19**.

## 1. Architecture & Separation of Duties

```text
Scheduled Backup CronJob (Encrypt-Only)
  pg_dumpall / pg_dump -Fc  ──(pipe)──▶  age -r <public_recipient>  ──▶  S3 / R2 / MinIO
                                              ▲                             (.age + .sha256 + .meta.json)
                                              │
                         Vault KV: backup-encryption-public
                         (age_public_recipient ONLY — zero decrypt capability!)

Break-Glass DR / Restore Drill Operator (Decrypt On-Demand)
  S3 Archive + .sha256  ──▶  SHA-256 verify (fail-closed)
                                 │
                                 ▼
                         Vault KV: backup-encryption-private
                         (age_private_key -> /dev/shm 0600 -> trap wipe on EXIT)
                                 │
                                 ▼
                         age -d  ──(pipe)──▶  gzip -t / pg_restore --list / psql
```

Key security properties:

1. **Asymmetric encryption (`age` default; `openssl-cms` fallback)**: Even if a backup CronJob pod or S3 bucket is compromised, attackers **cannot** decrypt any backup because the private key never exists on the backup host or in Kubernetes Secrets.
2. **Zero plaintext on disk**: `backup-s3-encrypted.sh` streams `pg_dumpall | gzip | age -r` (or `pg_dump -Fc | age -r`) directly to the encrypted output file; `restore-s3-encrypted.sh` streams decrypted bytes directly into `gzip -t`, `pg_restore --list`, `psql`, or `pg_restore`.
3. **Fail-closed integrity**: `backup-s3-encrypted.sh` writes a `.sha256` manifest and verifies remote S3 `ContentLength == local_bytes` via `aws s3api head-object`. `restore-s3-encrypted.sh` verifies `.sha256` **before** contacting Vault.
4. **Ephemeral key handling**: `restore-s3-encrypted.sh` writes the fetched private key into a `0600` file inside `/dev/shm` (Linux tmpfs) with `set +x` and overwrites/unlinks it in an `EXIT`/`INT`/`TERM` trap.
5. **Defense-in-depth S3 encryption**: Uploads pass `--sse AES256` by default (configurable via `S3_SSE_MODE=AES256|aws:kms|none` for R2/MinIO).

## 2. Vault KV v2 Schema & Least-Privilege Policies

Split public and private keys across **two distinct Vault KV paths** so IAM/Vault policies enforce strict separation of duties:

| Vault KV v2 Path | Field | Allowed Readers |
| :--- | :--- | :--- |
| `kv/<env>/database/postgresql/backup-encryption-public` | `age_public_recipient` | Backup CronJob (`pg-backup-writer.hcl`) + Restore operators |
| `kv/<env>/database/postgresql/backup-encryption-private` | `age_private_key` | Break-glass DR / Restore drill role ONLY (`pg-backup-restore-operator.hcl`) |

Reference HCL policies:
- [`scripts/backup/vault-policies/pg-backup-writer.hcl`](../../scripts/backup/vault-policies/pg-backup-writer.hcl)
- [`scripts/backup/vault-policies/pg-backup-restore-operator.hcl`](../../scripts/backup/vault-policies/pg-backup-restore-operator.hcl)

## 3. Key Generation & Rotation SOP (Zero Disk / Zero Shell History)

Run from a trusted admin workstation with `vault` authenticated as a key-custodian admin. **Never** redirect `age-keygen` to a persistent file or echo the private key to stdout/logs:

```bash
# 1. Prevent command recording in shell history
export HISTCONTROL=ignorespace
set +o history 2>/dev/null || true

# 2. Generate keypair strictly in RAM and write split paths directly into Vault KV
ENV="prod"
KEY_BUF="$(age-keygen 2>/dev/null)"
PUB_RECIPIENT="$(printf '%s\n' "$KEY_BUF" | awk '/^# public key:/ {print $4}')"
PRIV_KEY="$(printf '%s\n' "$KEY_BUF" | awk '!/^#/ && NF {print $0}')"

# Write public recipient (safe for backup CronJobs)
vault kv put "kv/${ENV}/database/postgresql/backup-encryption-public" \
  age_public_recipient="${PUB_RECIPIENT}" \
  rotated_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Write private key via stdin (never appears in process argv or disk!)
printf '%s' "${PRIV_KEY}" | vault kv put \
  "kv/${ENV}/database/postgresql/backup-encryption-private" \
  age_private_key=- \
  public_recipient="${PUB_RECIPIENT}" \
  rotated_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# Clear shell memory variables immediately
unset KEY_BUF PRIV_KEY
echo "Rotated backup keypair. Public recipient fingerprint: ${PUB_RECIPIENT:0:12}...${PUB_RECIPIENT: -6}"
```

### Rotation Notes
- Vault KV v2 keeps prior key versions automatically (`vault kv get -version=<N>`), allowing decryption of historical backups encrypted under an older recipient while all new backups immediately encrypt to the rotated recipient.
- After every rotation, run one backup + `--verify-only` drill before retiring the old key version.

## 4. Usage

### Encrypted Backup (`backup-s3-encrypted.sh`)

```bash
# Full cluster backup (PG 17 / 18 / 19) using public recipient from Vault or env
export AGE_PUBLIC_RECIPIENT="$(vault kv get -field=age_public_recipient kv/prod/database/postgresql/backup-encryption-public)"
export BACKUP_S3_BUCKET="my-pg-backups"
export BACKUP_S3_PREFIX="prod/postgresql"
export BACKUP_S3_ENDPOINT="https://<r2-or-s3-endpoint>"

PGHOST=127.0.0.1 PGPORT=5432 PGUSER=postgres \
  scripts/backup/backup-s3-encrypted.sh --mode dumpall
```

Single database custom-format (`pg_dump -Fc`):

```bash
PGHOST=127.0.0.1 PGPORT=5432 PGUSER=postgres \
  scripts/backup/backup-s3-encrypted.sh --mode custom --database appdb
```

### Restore Drill (`--verify-only`) & Full Restore (`restore-s3-encrypted.sh`)

```bash
# Non-destructive integrity verification (downloads, checks SHA-256, decrypts in memory)
export VAULT_KV_PRIVATE_PATH="kv/prod/database/postgresql/backup-encryption-private"
export BACKUP_S3_ENDPOINT="https://<r2-or-s3-endpoint>"

scripts/backup/restore-s3-encrypted.sh \
  --s3-uri "s3://my-pg-backups/prod/postgresql/pg_cluster_20261224T021500Z.sql.gz.age" \
  --verify-only

# Full restore into an isolated target PostgreSQL instance (requires --confirm-restore)
PGHOST=127.0.0.1 PGPORT=5432 PGUSER=postgres \
  scripts/backup/restore-s3-encrypted.sh \
  --s3-uri "s3://my-pg-backups/prod/postgresql/pg_cluster_20261224T021500Z.sql.gz.age" \
  --restore --confirm-restore
```

## 5. PostgreSQL 17 / 18 / 19 Compatibility Checklist

- **Authentication (`SCRAM-SHA-256`)**: All roles must use `scram-sha-256` password verifiers (PG18/PG19 deprecate/remove MD5). Never pass passwords on CLI args (`PGPASSFILE` or runtime `PGPASSWORD` env only).
- **`PGDATA` layout differences**:
  - **PG 17**: `/var/lib/postgresql/data` (mount `/var/lib/postgresql/data`, `PGDATA=/var/lib/postgresql/data/pgdata`)
  - **PG 18 / PG 19**: `/var/lib/postgresql/<major>/docker` (mount `/var/lib/postgresql`, `PGDATA=/var/lib/postgresql/18/docker` or `/var/lib/postgresql/19/docker`). Never reuse a PG17 PVC for a PG18/19 logical restore.
- **Cross-major logical migrations (e.g., PG17 → PG18 or PG18 → PG19)**: Always run `pg_dumpall` / `pg_restore` from the **target major version's** client binary (`ghcr.io/shipyard-kit/postgresql:<tag>-pg18` or `-pg19`, which bundles `age` natively).
- **`pgmq` upgrade guard (`1.8.0` → `1.13.2`)**: If restoring a PG17 (`pgmq 1.8.0`) logical dump into PG18/19 (`pgmq 1.13.2`), either run `ALTER EXTENSION pgmq UPDATE TO '1.13.2';` on PG17 beforehand or backfill `ADD COLUMN IF NOT EXISTS last_read_at timestamptz` on each `pgmq.q_*` / `pgmq.a_*` queue table right after restore.

## 6. Kubernetes Integration

See [`scripts/backup/k8s-cronjob-encrypted-backup.example.yaml`](../../scripts/backup/k8s-cronjob-encrypted-backup.example.yaml) for a ready-to-adapt `ExternalSecret` + non-root `CronJob` manifest.
